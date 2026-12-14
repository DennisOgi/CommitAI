"""Ringing phones whose app is closed (Firebase push)."""

import asyncio
import base64
import dataclasses
import json

import pytest
from fastapi.testclient import TestClient

from commitai import api, push
from commitai.api import app
from commitai.seed import ADA, CHIDI


def H(uid):
    return {"Authorization": f"Bearer dev:{uid}"}


@pytest.fixture(scope="module")
def c():
    with TestClient(app) as client:
        for u in (ADA, CHIDI):
            client.post("/v1/presence", headers=H(u), json={"mode": "personal"})
        yield client


def ring(c):
    push.outbox.clear()
    r = c.post("/v1/calls", headers=H(ADA), json={"channel": "app", "callee_user_id": CHIDI}).json()
    assert r["decision"] == "ring"
    data = next(m["data"] for m in push.outbox if m["data"]["type"] == "incoming_call")
    return r["call"]["id"], data


def test_closed_phone_says_it_rings_then_declines(c):
    call, data = ring(c)
    key, url = data["device_key"], f"/v1/calls/{data['call_id']}/device"
    assert all(isinstance(v, str) for v in data.values())                     # FCM refuses anything else
    assert c.post(url, json={"key": "0" * 64, "event": "declined"}).status_code == 403
    assert not c.get(f"/v1/calls/{call}", headers=H(ADA)).json()["peer_ringing"]
    assert c.post(url, json={"key": key, "event": "ringing"}).json() == {"ringing": True}
    assert c.get(f"/v1/calls/{call}", headers=H(ADA)).json()["peer_ringing"]
    assert c.post(url, json={"key": key, "event": "declined"}).json() == {"ringing": False}
    assert c.get(f"/v1/calls/{call}", headers=H(ADA)).json()["call"]["status"] == "rejected"


def test_one_calls_key_is_no_use_for_another(c):
    first, a = ring(c)
    call, b = ring(c)
    c.post(f"/v1/calls/{first}/end", headers=H(ADA))
    assert c.post(f"/v1/calls/{b['call_id']}/device", json={"key": a["device_key"], "event": "declined"}).status_code == 403
    c.post(f"/v1/calls/{call}/end", headers=H(ADA))


def test_a_late_decline_never_ends_an_answered_call(c):
    call, data = ring(c)
    assert c.post(f"/v1/calls/{data['call_id']}/accept", headers=H(CHIDI)).status_code == 200
    r = c.post(f"/v1/calls/{data['call_id']}/device", json={"key": data["device_key"], "event": "declined"})
    assert r.json() == {"ringing": False}
    assert c.get(f"/v1/calls/{call}", headers=H(ADA)).json()["call"]["status"] == "active"
    push.outbox.clear()
    c.post(f"/v1/calls/{call}/end", headers=H(ADA))
    assert not [m for m in push.outbox if m["data"]["type"] == "call_ended"]   # it wasn't ringing any more


def test_caller_hanging_up_stops_the_ringing(c):
    call, data = ring(c)
    c.post(f"/v1/calls/{call}/end", headers=H(ADA))
    ended = [m["data"] for m in push.outbox if m["data"]["type"] == "call_ended"]
    assert [m["call_id"] for m in ended] == [data["call_id"]]


def test_a_phone_belongs_to_whoever_is_signed_in_on_it(c):
    for u in (ADA, CHIDI):
        c.post("/v1/devices", headers=H(u), json={"platform": "android", "push_token": "same-phone"})
    assert asyncio.run(api.device_tokens(CHIDI)) == ["same-phone"]
    assert asyncio.run(api.device_tokens(ADA)) == []
    c.post("/v1/devices", headers=H(CHIDI), json={"platform": "android", "push_token": None})     # signed out
    assert asyncio.run(api.device_tokens(CHIDI)) == []


def test_app_is_told_whether_push_works(c):
    assert c.get("/v1/me", headers=H(ADA)).json()["features"]["push"] is False


def _key() -> dict:
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric import rsa

    pem = rsa.generate_private_key(public_exponent=65537, key_size=2048).private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()).decode()
    return {"type": "service_account", "project_id": "commit-call-test", "private_key_id": "x", "private_key": pem,
            "client_email": "push@commit-call-test.iam.gserviceaccount.com", "token_uri": "https://oauth2.googleapis.com/token"}


def paste(monkeypatch, value: str) -> None:
    monkeypatch.setattr(push, "settings", dataclasses.replace(push.settings, fcm_service_account_json=value))


def test_the_pasted_key_is_enough(monkeypatch):
    text = json.dumps(_key())
    for value in (text, base64.b64encode(text.encode()).decode()):
        paste(monkeypatch, value)
        p = push.Pusher()
        assert p.enabled and p.project == "commit-call-test"
    paste(monkeypatch, '{"half": "pasted')
    assert not push.Pusher().enabled                                           # starts anyway, without push


def test_start_up_check_says_what_is_wrong(monkeypatch):
    class Answer:
        def __init__(self, code):
            self.code = code

        def __call__(self, **_kw):
            return self

        async def __aenter__(self):
            return self

        async def __aexit__(self, *_a):
            return False

        async def post(self, _url, json, headers):
            assert json["validate_only"] is True                              # never reaches a real phone
            return type("R", (), {"status_code": self.code})()

    assert asyncio.run(push.Pusher().check()) == "off"
    paste(monkeypatch, "{oops")
    assert asyncio.run(push.Pusher().check()) == "key_unreadable"
    paste(monkeypatch, json.dumps(_key()))
    for code, status in ((400, "ready"), (403, "refused"), (503, "unreachable")):
        async def go():
            p = push.Pusher()

            async def token():
                return "t"
            p._access_token = token
            return await p.check()
        monkeypatch.setattr(push.httpx, "AsyncClient", Answer(code))
        assert asyncio.run(go()) == status


def test_a_google_failure_never_breaks_a_call(monkeypatch):
    paste(monkeypatch, json.dumps(_key()))

    async def go():
        p = push.Pusher()

        async def boom():
            raise RuntimeError("no network")
        p._access_token = boom
        await p.send(["t"], data={"type": "incoming_call"}, high_priority=True)
        await asyncio.gather(*p._tasks)
    asyncio.run(go())


def test_message_shape():
    m = push.Pusher.message("t", {"type": "incoming_call"}, None, None, True, None)
    assert "notification" not in m and m["android"] == {"priority": "high", "ttl": "45s"}
    m = push.Pusher.message("t", {"type": "chat_message"}, "Ada", "Hi", False, "chat-1")
    assert m["android"]["notification"] == {"channel_id": "chat_messages", "tag": "chat-1"}


def test_google_sign_in_really_runs(monkeypatch):
    """The real token refresh, up to the network: a missing package here means push never works."""
    from google.auth.exceptions import TransportError
    from google.auth.transport.requests import Request

    asked = []

    def no_network(self, url, **_kw):
        asked.append(url)
        raise TransportError("offline")
    monkeypatch.setattr(Request, "__call__", no_network)
    paste(monkeypatch, json.dumps(_key()))
    p = push.Pusher()
    with pytest.raises(TransportError):
        asyncio.run(p._access_token())
    assert asked and asked[0] == "https://oauth2.googleapis.com/token"
