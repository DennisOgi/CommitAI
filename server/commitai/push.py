"""Push delivery (FCM HTTP v1). Ring payloads are data-only so the app's
background handler can show the native incoming-call UI (CallKit / Android
full-screen intent) through flutter_callkit_incoming.

If FCM isn't configured, pushes are logged and kept in ``outbox`` so the demo
and tests can see what would have been sent.

Configure with one setting: FCM_SERVICE_ACCOUNT_JSON, the whole contents of the key file
Firebase gives you (Project settings → Service accounts → Generate new private key). It names the
project itself. FCM_SERVICE_ACCOUNT_FILE (a path) works too.
"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
from collections import deque
from typing import Any

import httpx

from .config import settings

log = logging.getLogger(__name__)
outbox: deque[dict[str, Any]] = deque(maxlen=500)
_SCOPE = "https://www.googleapis.com/auth/firebase.messaging"
# Notification channels the app creates (importance and sound belong to the channel on Android).
_CHANNELS = {"chat_message": "chat_messages"}
_DEFAULT_CHANNEL = "commitments_ready"


def _account() -> dict | None:
    """The service account, from the pasted JSON (plain or base64) or the file."""
    raw = settings.fcm_service_account_json.strip()
    if not raw and settings.fcm_service_account_file:
        with open(settings.fcm_service_account_file, encoding="utf-8") as f:
            raw = f.read()
    if not raw:
        return None
    if not raw.startswith("{"):
        raw = base64.b64decode(raw).decode()
    return json.loads(raw)


class Pusher:
    def __init__(self) -> None:
        self._creds = None
        self.status = "off"       # off | key_unreadable | not_checked | ready | refused | unreachable
        self.project = settings.fcm_project_id
        self._lock = asyncio.Lock()
        self._tasks: set[asyncio.Task] = set()
        try:
            if info := _account():
                from google.oauth2 import service_account

                self._creds = service_account.Credentials.from_service_account_info(info, scopes=[_SCOPE])
                self.project = self.project or info.get("project_id", "")
                self.status = "not_checked"
        except Exception as e:  # noqa: BLE001
            # Never log the exception itself: it can quote the key.
            log.error("FCM credentials could not be loaded (%s); pushes will only be logged", type(e).__name__)
            self._creds = None
            self.status = "key_unreadable"

    @property
    def enabled(self) -> bool:
        """Can this server really reach closed phones? The app keeps its own background check if not."""
        return bool(self._creds and self.project)

    async def _access_token(self) -> str:
        from google.auth.transport.requests import Request

        async with self._lock:
            if not self._creds.valid:
                await asyncio.to_thread(self._creds.refresh, Request())   # blocking HTTP
            return self._creds.token

    async def check(self) -> str:
        """At start-up: does Google accept the key for this project? A trial send ("validate_only", to
        a made-up phone) reaches nobody; being told the phone is invalid means everything else is right."""
        if not self.enabled:
            return self.status
        try:
            from google.auth.exceptions import RefreshError

            try:
                access = await self._access_token()
            except RefreshError:
                self.status = "refused"
            else:
                async with httpx.AsyncClient(timeout=10) as http:
                    r = await http.post(f"https://fcm.googleapis.com/v1/projects/{self.project}/messages:send",
                                        json={"validate_only": True, "message": {"token": "start-up-check"}},
                                        headers={"Authorization": f"Bearer {access}"})
                self.status = "ready" if r.status_code in (200, 400) else "refused" if r.status_code < 500 else "unreachable"
        except Exception as e:  # noqa: BLE001
            log.warning("push check failed: %s", type(e).__name__)
            self.status = "unreachable"
        log.info("push: %s", self.status)
        return self.status

    @staticmethod
    def message(token: str, data: dict[str, str], title: str | None, body: str | None,
                high_priority: bool, tag: str | None) -> dict[str, Any]:
        android: dict[str, Any] = {"priority": "high" if high_priority or title else "normal"}
        if data.get("type") in ("incoming_call", "call_ended"):
            android["ttl"] = "45s"           # a ring that arrives late is worse than none
        out: dict[str, Any] = {"token": token, "data": data, "android": android,
                               "apns": {"headers": {"apns-priority": "10" if high_priority else "5"}}}
        if title:
            out["notification"] = {"title": title, "body": body or ""}
            android["notification"] = {"channel_id": _CHANNELS.get(data.get("type", ""), _DEFAULT_CHANNEL)}
            if tag:   # a newer message from the same chat replaces the older alert
                android["notification"]["tag"] = tag
        return out

    async def send(self, tokens: list[str], *, data: dict[str, str], title: str | None = None,
                   body: str | None = None, high_priority: bool = False, tag: str | None = None) -> None:
        """Queue a push. Never raises and never waits for Google: a call must not fail or be slow
        because a notification was."""
        outbox.append({"tokens": tokens, "data": data, "title": title, "body": body})
        if not self.enabled:
            log.info("push (not sent, FCM off) → %s", data.get("type"))
            return
        if tokens:
            task = asyncio.create_task(self._deliver(
                [self.message(t, data, title, body, high_priority, tag) for t in tokens]))
            self._tasks.add(task)
            task.add_done_callback(self._tasks.discard)

    async def _deliver(self, messages: list[dict]) -> None:
        kind = messages[0]["data"].get("type")
        try:
            headers = {"Authorization": f"Bearer {await self._access_token()}"}
            url = f"https://fcm.googleapis.com/v1/projects/{self.project}/messages:send"
            async with httpx.AsyncClient(timeout=10) as http:
                for m in messages:
                    r = await http.post(url, json={"message": m}, headers=headers)
                    if r.status_code >= 400:
                        log.warning("FCM send failed (%s, %s): %s", kind, r.status_code, r.text[:300])
        except Exception as e:  # noqa: BLE001
            log.warning("FCM send failed (%s): %s", kind, type(e).__name__)


pusher = Pusher()
