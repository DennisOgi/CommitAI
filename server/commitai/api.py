"""Commit Call HTTP API.

Run:  uvicorn commitai.api:app --reload
"""

from __future__ import annotations

import asyncio
import base64
import hashlib
import hmac
import logging
import re
import difflib
import secrets
import time
from collections import Counter, defaultdict, deque
from contextlib import asynccontextmanager
from datetime import datetime, timedelta, timezone
from typing import Literal
from zoneinfo import ZoneInfo

import phonenumbers
from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from phonenumbers import PhoneNumberType
from pydantic import BaseModel, Field

from . import actions, bot_runner
from .auth import CurrentUser, InternalOnly, check_pin, hash_pin, mint_corp_session, read_corp_session
from .config import settings
from .daily import daily
from .extractor import CATEGORIES, Segment, extract, merge_fragments, resolve_due
from .push import pusher
from .routing import Decision, InboundContext, Mode, RoutingResult, route_inbound, should_record_outbound
from .store import Store, make_store, now_iso

logging.basicConfig(level=settings.log_level, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
log = logging.getLogger("commitai")
# Per-request HTTP client lines (every DB query, every 3s poll) drown real errors.
logging.getLogger("httpx").setLevel(logging.WARNING)


class _QuietPolls(logging.Filter):
    """Drop access-log lines for the app's every-3-seconds incoming-call poll."""

    def filter(self, record: logging.LogRecord) -> bool:
        return "/v1/calls/incoming" not in record.getMessage()


logging.getLogger("uvicorn.access").addFilter(_QuietPolls())
db: Store = make_store()


def utcnow() -> datetime:
    return datetime.now(timezone.utc)


def parse_dt(s: str | None) -> datetime | None:
    return datetime.fromisoformat(s.replace("Z", "+00:00")) if s else None


def valid_iso(s: str | None) -> str | None:
    """Validate a client-supplied timestamp; it must carry a timezone."""
    if s is None:
        return None
    try:
        d = parse_dt(s)
    except (ValueError, AttributeError) as e:
        raise HTTPException(422, f"invalid date: {s!r}") from e
    if d is None or d.tzinfo is None:
        raise HTTPException(422, "dates must include a timezone offset")
    return d.isoformat()


@asynccontextmanager
async def lifespan(_: FastAPI):
    from .scheduler import run_scheduler

    problems = settings.problems()
    if problems:
        raise RuntimeError("Refusing to start in production:\n  - " + "\n  - ".join(problems))
    if settings.dev_auth:
        log.warning("DEV_AUTH is on: 'Bearer dev:<user_id>' tokens are accepted. Never use this in production.")
    log.info("Commit Call API starting (env=%s, store=%s, daily=%s, llm=%s, bots=%s)", settings.app_env,
             type(db).__name__, daily.enabled, settings.ai_provider or "off (rule-based)", settings.bots_enabled)
    task = asyncio.create_task(run_scheduler(db))
    push_check = asyncio.create_task(pusher.check())   # never holds up the start
    yield
    push_check.cancel()
    task.cancel()


app = FastAPI(title="Commit Call", version="1.0.0", lifespan=lifespan,
              docs_url=None if settings.is_production else "/docs",
              redoc_url=None, openapi_url=None if settings.is_production else "/openapi.json")
if settings.cors_origins:
    app.add_middleware(CORSMiddleware, allow_origins=settings.cors_origins, allow_credentials=False,
                       allow_methods=["GET", "POST", "PATCH", "DELETE"], allow_headers=["Authorization", "Content-Type"])


@app.exception_handler(Exception)
async def unhandled(request: Request, exc: Exception):
    log.exception("unhandled error on %s %s", request.method, request.url.path)
    return JSONResponse({"detail": "Something went wrong on our side. Please try again."}, status_code=500)


class RateLimiter:
    """Sliding-window limiter (per process). Use a shared store if you run several replicas."""

    def __init__(self, limit: int, window_s: int) -> None:
        self.limit, self.window = limit, window_s
        self._hits: dict[str, deque] = defaultdict(deque)

    def check(self, *keys: str) -> None:
        now = time.monotonic()
        for key in keys:
            q = self._hits[key]
            while q and q[0] < now - self.window:
                q.popleft()
            if len(q) >= self.limit:
                retry = int(self.window - (now - q[0])) + 1
                raise HTTPException(429, f"Too many attempts. Try again in {max(1, retry // 60)} min.",
                                    headers={"Retry-After": str(retry)})

    def hit(self, *keys: str) -> None:
        now = time.monotonic()
        for key in keys:
            self._hits[key].append(now)

    def reset(self, *keys: str) -> None:
        for key in keys:
            self._hits.pop(key, None)


login_limiter = RateLimiter(settings.login_max_attempts, settings.login_window_s)


def client_ip(request: Request) -> str:
    # First forwarded address. A client can fake it, but every limit that uses it is also keyed by
    # the signed-in user, so faking it only skips the per-address bucket. (The last entry would be
    # Render's own proxy, shared by many people.)
    fwd = request.headers.get("x-forwarded-for")
    return (fwd.split(",")[0].strip() if fwd else None) or (request.client.host if request.client else "?")


def _stale_timestamp(ts: str, max_age_s: int = 300) -> bool:
    """True when a signed webhook's timestamp is clearly old (a replay). Accepts epoch seconds,
    epoch milliseconds or ISO-8601; anything unreadable is left to the signature check."""
    try:
        n = float(ts)
        when = datetime.fromtimestamp(n / 1000 if n > 1e11 else n, timezone.utc)
    except (TypeError, ValueError, OverflowError, OSError):
        try:
            when = parse_dt(ts)
        except ValueError:
            return False
    if when is None:
        return False
    if when.tzinfo is None:
        when = when.replace(tzinfo=timezone.utc)
    return abs((utcnow() - when).total_seconds()) > max_age_s


# =============================================================== helpers ===
async def presence_of(user_id: str) -> dict:
    p = await db.get("presence", user_id=user_id)
    return p or {"user_id": user_id, "mode": "personal", "membership_id": None}


async def active_membership(user_id: str) -> dict | None:
    p = await presence_of(user_id)
    if p["mode"] != "corporate" or not p.get("membership_id"):
        return None
    return await db.get("memberships", id=p["membership_id"])


PERSONAL_DISCLOSURE = "This call is recorded so we can keep track of what we agree."


async def records_personal(user_id: str) -> bool:
    """Whether this user records their personal calls (for their own commitments). Default on."""
    prof = await db.get("profiles", id=user_id)
    return bool((prof or {}).get("record_personal_calls", True))


def is_recorded(call: dict) -> bool:
    return call.get("processing", "not_applicable") != "not_applicable"


async def require_membership(user_id: str) -> dict:
    m = await active_membership(user_id)
    if not m:
        raise HTTPException(403, "switch to corporate mode first")
    return m


async def visible_member_ids(viewer: dict) -> set[str]:
    """Membership ids whose work this viewer may see: self + reports (transitively); admins see the org."""
    members = await db.select("memberships", org_id=viewer["org_id"])
    if viewer["role"] == "admin":
        return {m["id"] for m in members}
    children = defaultdict(list)
    for m in members:
        if m.get("manager_id"):
            children[m["manager_id"]].append(m["id"])
    seen, stack = {viewer["id"]}, [viewer["id"]]
    while stack:
        for c in children[stack.pop()]:
            if c not in seen:
                seen.add(c)
                stack.append(c)
    return seen


async def device_tokens(user_id: str) -> list[str]:
    return [d["push_token"] for d in await db.select("devices", user_id=user_id) if d.get("push_token")]


async def name_of(user_id: str | None) -> str:
    if not user_id:
        return "Unknown"
    p = await db.get("profiles", id=user_id)
    return p["full_name"] if p else "Unknown"


async def org_of(membership: dict | None) -> dict | None:
    return await db.get("organizations", id=membership["org_id"]) if membership else None


async def can_view_call(user_id: str, call: dict) -> bool:
    if call["user_id"] == user_id:
        return True
    if call["mode"] != "corporate":
        return False
    m = await active_membership(user_id)
    return bool(m and m["org_id"] == call["org_id"] and call["membership_id"] in await visible_member_ids(m))


# ================================================================= me ======
@app.get("/health")
async def health():
    if settings.is_production:
        return {"ok": True, "push": pusher.status}
    return {"ok": True, "push": pusher.status, "env": settings.app_env, "store": type(db).__name__, "daily": daily.enabled,
            "llm": settings.ai_provider, "bots": settings.bots_enabled, "dev_auth": settings.dev_auth}


@app.get("/v1/me")
async def me(user_id: str = CurrentUser):
    profile = await db.get("profiles", id=user_id)
    if not profile:
        raise HTTPException(404, "profile not found")
    presence = await presence_of(user_id)
    membership = await active_membership(user_id)
    org = await org_of(membership)
    return {
        "profile": profile,
        "features": {"pstn_calls": settings.pstn_enabled, "invite_url": settings.invite_url or None,
                     "push": pusher.enabled, "billing": billing.enforced()},
        "mode": presence["mode"],
        "membership": _public_member(membership) if membership else None,
        "organization": org,
    }


class SettingsBody(BaseModel):
    record_personal_calls: bool | None = None
    discoverable: bool | None = None          # "Let people find me" in search
    phone: str | None = Field(default=None, max_length=32)   # the user's own number ("" removes it)
    region: str = Field(default="NG", min_length=2, max_length=2)


@app.patch("/v1/me/settings")
async def update_settings(body: SettingsBody, user_id: str = CurrentUser):
    patch = body.model_dump(exclude_none=True, exclude={"phone", "region"})
    if body.phone is not None:
        await set_my_phone(user_id, body.phone, body.region)
    if patch:
        await db.update("profiles", patch, id=user_id)
    prof = await db.get("profiles", id=user_id) or {}
    return {"record_personal_calls": prof.get("record_personal_calls", True),
            "discoverable": prof.get("discoverable", True), "phone_e164": prof.get("phone_e164")}


async def set_my_phone(user_id: str, raw: str, region: str = "NG") -> str | None:
    """Save the user's own number. Everyone who has it in their imported contacts now sees them
    as "on Commit Call" (free app calls), the way Telegram shows contacts who joined."""
    prof = await db.get("profiles", id=user_id) or {}
    old = prof.get("phone_e164")
    phone = None
    if raw.strip():
        parsed = _e164(raw, region)
        if not parsed:
            raise HTTPException(422, "That phone number isn't valid. Include the area code, e.g. 0803 123 4567.")
        phone = parsed[0]
        other = await db.get("profiles", phone_e164=phone)
        if other and other["id"] != user_id:
            raise HTTPException(409, "That number is already used by another Commit Call account.")
    if phone == old:
        return phone
    await db.update("profiles", {"phone_e164": phone}, id=user_id)
    if old:                                     # the old number isn't theirs any more
        for c in await db.select("contacts", phone_e164=old, app_user_id=user_id):
            await db.update("contacts", {"app_user_id": None}, id=c["id"])
    if phone:
        for c in await db.select("contacts", phone_e164=phone):
            if not c.get("app_user_id") and c.get("owner_id") != user_id:
                await db.update("contacts", {"app_user_id": user_id}, id=c["id"])
    return phone


def _public_member(m: dict) -> dict:
    return {k: v for k, v in m.items() if k != "pin_hash"}


class CorporateLogin(BaseModel):
    corp_code: str = Field(min_length=1, max_length=32)
    employee_id: str = Field(min_length=1, max_length=64)
    pin: str = Field(min_length=1, max_length=12)


@app.post("/v1/corporate/login")
async def corporate_login(body: CorporateLogin, request: Request, user_id: str = CurrentUser):
    keys = (f"user:{user_id}", f"ip:{client_ip(request)}")
    login_limiter.check(*keys)
    org = await db.get("organizations", corp_code=body.corp_code.strip().upper())
    member = org and await db.get("memberships", org_id=org["id"], employee_id=body.employee_id.strip().upper())
    if not member or not member.get("active") or not check_pin(body.pin, member.get("pin_hash")):
        login_limiter.hit(*keys)
        log.warning("failed corporate login for user %s from %s", user_id, keys[1])
        raise HTTPException(401, "corporate code, employee ID or PIN is incorrect")
    login_limiter.reset(keys[0])
    if member.get("user_id") and member["user_id"] != user_id:
        raise HTTPException(409, "this corporate ID is already linked to another account — ask your admin")
    if not member.get("user_id"):
        member = (await db.update("memberships", {"user_id": user_id}, id=member["id"]))[0]
    await db.upsert("presence", {"user_id": user_id, "mode": "corporate", "membership_id": member["id"],
                                 "updated_at": now_iso()}, key="user_id")
    return {"corp_session": mint_corp_session(user_id, member["id"]),
            "membership": _public_member(member), "organization": org,
            "must_change_pin": bool(member.get("must_change_pin")),
            "held_calls": await _held_calls(user_id)}


class PresenceBody(BaseModel):
    mode: Mode
    corp_session: str | None = None


@app.post("/v1/presence")
async def set_presence(body: PresenceBody, user_id: str = CurrentUser):
    """The mode toggle. Corporate needs a valid corporate session (minted at login)."""
    if body.mode is Mode.corporate:
        if not body.corp_session:
            raise HTTPException(401, "corporate login required")
        mid = read_corp_session(body.corp_session, user_id)
        member = await db.get("memberships", id=mid)
        if not member or not member.get("active") or member.get("user_id") != user_id:
            raise HTTPException(401, "corporate access was revoked — sign in with your corporate ID again")
        await db.upsert("presence", {"user_id": user_id, "mode": "corporate", "membership_id": mid,
                                     "updated_at": now_iso()}, key="user_id")
        return {"mode": "corporate", "held_calls": []}
    await db.upsert("presence", {"user_id": user_id, "mode": "personal", "membership_id": None,
                                 "updated_at": now_iso()}, key="user_id")
    # Coming off duty: hand over the personal calls we held back.
    return {"mode": "personal", "held_calls": await _held_calls(user_id)}


async def _held_calls(user_id: str) -> list[dict]:
    rows = await db.select("calls", user_id=user_id, status="blocked_mode", order="started_at", desc=True, limit=20)
    return [{"id": r["id"], "from": r["counterpart_name"], "at": r["started_at"]} for r in rows]


# ====================================================== company onboarding ======
# Anyone can register a company (they become its admin). Admins add employees with a role,
# title, department and manager; each gets an employee ID and a one-time PIN, or joins from an
# email invite and picks their own PIN. First-time PINs must be changed after the first sign-in.

PIN_RE = r"^\d{4,8}$"
org_create_limiter = RateLimiter(5, 24 * 3600)


def _temp_pin() -> str:
    return f"{secrets.randbelow(10**6):06d}"


def _clean_email(e: str | None) -> str | None:
    e = (e or "").strip().lower()
    return e or None


async def _new_corp_code(name: str) -> str:
    letters = "".join(ch for ch in name.upper() if ch.isalnum())[:8] or "TEAM"
    if len(letters) < 3:
        letters = (letters + "TEAM")[:4]
    code = letters
    while await db.get("organizations", corp_code=code):
        code = f"{letters[:6]}{secrets.randbelow(90) + 10}"
    return code


async def require_admin(user_id: str) -> dict:
    m = await active_membership(user_id)
    if not m or not m.get("active"):
        raise HTTPException(403, "Switch to Work mode first.")
    if m["role"] != "admin":
        raise HTTPException(403, "Only your company's admins can do this.")
    return m


async def _member_view(m: dict, profiles: dict | None = None, by_id: dict | None = None) -> dict:
    prof = (profiles or {}).get(m.get("user_id")) if profiles is not None else (
        await db.get("profiles", id=m["user_id"]) if m.get("user_id") else None)
    mgr = (by_id or {}).get(m.get("manager_id")) if by_id is not None else (
        await db.get("memberships", id=m["manager_id"]) if m.get("manager_id") else None)
    return {
        "id": m["id"], "employee_id": m["employee_id"], "role": m["role"],
        "full_name": (prof or {}).get("full_name") or m.get("full_name") or m["employee_id"],
        "email": (prof or {}).get("email") or m.get("invite_email"),
        "title": m.get("title"), "department": m.get("department"),
        "manager_id": m.get("manager_id"),
        "manager_name": (mgr or {}).get("full_name") if mgr else None,
        "active": bool(m.get("active", True)), "joined": bool(m.get("user_id")),
        "must_change_pin": bool(m.get("must_change_pin")),
    }


class OrgCreate(BaseModel):
    name: str = Field(min_length=2, max_length=120)
    pin: str = Field(pattern=PIN_RE)                       # the admin's own Work-mode PIN
    title: str | None = Field(default=None, max_length=80)
    timezone: str = Field(default="Africa/Lagos", max_length=64)


@app.post("/v1/orgs")
async def create_org(body: OrgCreate, user_id: str = CurrentUser):
    """Register a company. The creator becomes its first admin and is switched into Work mode."""
    org_create_limiter.check(f"org:{user_id}")
    org_create_limiter.hit(f"org:{user_id}")
    prof = await db.get("profiles", id=user_id) or {}
    org = (await db.insert("organizations", {
        "name": body.name.strip(), "corp_code": await _new_corp_code(body.name), "timezone": body.timezone,
    }))[0]
    member = (await db.insert("memberships", {
        "org_id": org["id"], "user_id": user_id, "employee_id": "EMP-0001", "pin_hash": hash_pin(body.pin),
        "role": "admin", "title": body.title or "Admin", "full_name": prof.get("full_name"),
        "invite_email": prof.get("email"), "active": True, "must_change_pin": False,
    }))[0]
    await db.upsert("presence", {"user_id": user_id, "mode": "corporate", "membership_id": member["id"],
                                 "updated_at": now_iso()}, key="user_id")
    log.info("company %s (%s) registered by %s", org["name"], org["corp_code"], user_id)
    return {"corp_session": mint_corp_session(user_id, member["id"]),
            "membership": _public_member(member), "organization": org, "held_calls": []}


class OrgPatch(BaseModel):
    name: str | None = Field(default=None, min_length=2, max_length=120)
    timezone: str | None = Field(default=None, max_length=64)
    recording_disclosure: str | None = Field(default=None, min_length=10, max_length=300)
    announce_recording: bool | None = None
    off_duty_policy: Literal["ring", "voicemail"] | None = None


@app.get("/v1/org")
async def get_org(user_id: str = CurrentUser):
    m = await require_membership(user_id)
    org = await db.get("organizations", id=m["org_id"])
    members = await db.select("memberships", org_id=m["org_id"])
    return {"organization": org, "role": m["role"],
            "counts": {"members": sum(1 for x in members if x.get("active", True)),
                       "joined": sum(1 for x in members if x.get("user_id") and x.get("active", True)),
                       "admins": sum(1 for x in members if x["role"] == "admin" and x.get("active", True))}}


@app.patch("/v1/org")
async def update_org(body: OrgPatch, user_id: str = CurrentUser):
    m = await require_admin(user_id)
    patch = body.model_dump(exclude_none=True)
    if patch:
        await db.update("organizations", patch, id=m["org_id"])
    return await db.get("organizations", id=m["org_id"])


@app.get("/v1/org/members")
async def list_members(user_id: str = CurrentUser):
    """Admins see everyone; managers see their own reporting line."""
    m = await require_membership(user_id)
    rows = await db.select("memberships", org_id=m["org_id"])
    if m["role"] != "admin":
        visible = await visible_member_ids(m)
        rows = [r for r in rows if r["id"] in visible]
    uids = [r["user_id"] for r in rows if r.get("user_id")]
    profiles = {p["id"]: p for p in (await db.select("profiles", in_={"id": uids}) if uids else [])}
    by_id = {r["id"]: {**r, "full_name": (profiles.get(r.get("user_id")) or {}).get("full_name") or r.get("full_name")}
             for r in await db.select("memberships", org_id=m["org_id"])}
    out = [await _member_view(r, profiles, by_id) for r in rows]
    order = {"admin": 0, "manager": 1, "employee": 2}
    return sorted(out, key=lambda x: (not x["active"], order.get(x["role"], 3), x["full_name"].lower()))


class MemberIn(BaseModel):
    full_name: str = Field(min_length=1, max_length=120)
    email: str | None = Field(default=None, max_length=254)
    role: Literal["employee", "manager", "admin"] = "employee"
    title: str | None = Field(default=None, max_length=80)
    department: str | None = Field(default=None, max_length=80)
    manager_id: str | None = Field(default=None, max_length=64)
    employee_id: str | None = Field(default=None, max_length=64)


def _member_row(admin: dict, body: MemberIn, existing: list[dict]) -> tuple[dict, str]:
    """Validate one new person against the team (`existing`, updated in place) → (row, one-time PIN)."""
    email = _clean_email(body.email)
    if email and "@" not in email:
        raise HTTPException(422, f"“{body.email}” isn't an email address.")
    if email and any((x.get("invite_email") or "").lower() == email for x in existing):
        raise HTTPException(409, f"{email} is already on your team.")
    taken = {x["employee_id"] for x in existing}
    emp = (body.employee_id or "").strip().upper()
    if not emp:
        n = len(taken) + 1
        while f"EMP-{n:04d}" in taken:
            n += 1
        emp = f"EMP-{n:04d}"
    if emp in taken:
        raise HTTPException(409, f"Employee ID {emp} is already used.")
    if body.manager_id and not any(x.get("id") == body.manager_id for x in existing):
        raise HTTPException(422, "That manager isn't in your company.")
    pin = _temp_pin()
    row = {
        "org_id": admin["org_id"], "employee_id": emp, "pin_hash": hash_pin(pin, rounds=10), "role": body.role,
        "full_name": body.full_name.strip(), "invite_email": email,
        "title": (body.title or "").strip() or None, "department": (body.department or "").strip() or None,
        "manager_id": body.manager_id, "active": True, "must_change_pin": True,
    }
    existing.append(row)
    return row, pin


async def _add_member(admin: dict, body: MemberIn) -> dict:
    existing = await db.select("memberships", org_id=admin["org_id"])
    row, pin = _member_row(admin, body, existing)
    row = (await db.insert("memberships", row))[0]
    return {"member": await _member_view(row), "temp_pin": pin}


@app.post("/v1/org/members")
async def add_member(body: MemberIn, user_id: str = CurrentUser):
    admin = await require_admin(user_id)
    org = await db.get("organizations", id=admin["org_id"])
    return {**await _add_member(admin, body), "corp_code": org["corp_code"]}


class MembersBulk(BaseModel):
    members: list[MemberIn] = Field(min_length=1, max_length=500)


@app.post("/v1/org/members/bulk")
async def add_members_bulk(body: MembersBulk, user_id: str = CurrentUser):
    """Add a whole list at once (e.g. pasted from a spreadsheet). Each row succeeds or fails alone."""
    admin = await require_admin(user_id)
    org = await db.get("organizations", id=admin["org_id"])
    existing = await db.select("memberships", org_id=admin["org_id"])     # read once for the whole list
    results, rows = [], []
    for item in body.members:
        try:
            row, pin = await asyncio.to_thread(_member_row, admin, item, existing)   # PIN hashing is CPU work
            rows.append((len(results), row, pin))
            results.append(None)
        except HTTPException as e:
            results.append({"ok": False, "full_name": item.full_name, "error": e.detail})
    inserted = (await db.insert("memberships", [r for _, r, _ in rows])) if rows else []
    for (i, _, pin), saved in zip(rows, inserted):
        results[i] = {"ok": True, "member": await _member_view(saved), "temp_pin": pin}
    return {"corp_code": org["corp_code"], "results": results}


class MemberPatch(BaseModel):
    full_name: str | None = Field(default=None, min_length=1, max_length=120)
    email: str | None = Field(default=None, max_length=254)
    role: Literal["employee", "manager", "admin"] | None = None
    title: str | None = Field(default=None, max_length=80)
    department: str | None = Field(default=None, max_length=80)
    manager_id: str | None = Field(default=None, max_length=64)   # "" clears it
    active: bool | None = None


@app.patch("/v1/org/members/{member_id}")
async def update_member(member_id: str, body: MemberPatch, user_id: str = CurrentUser):
    admin = await require_admin(user_id)
    target = await db.get("memberships", id=member_id)
    if not target or target["org_id"] != admin["org_id"]:
        raise HTTPException(404, "member not found")
    patch = body.model_dump(exclude_unset=True)
    if "email" in patch:
        patch["invite_email"] = _clean_email(patch.pop("email"))
    if "manager_id" in patch:
        mgr = patch["manager_id"] or None
        patch["manager_id"] = mgr
        if mgr:
            members = {m["id"]: m for m in await db.select("memberships", org_id=admin["org_id"])}
            if mgr not in members:
                raise HTTPException(422, "That manager isn't in your company.")
            seen, cur = set(), mgr                       # no reporting loops (A → B → A)
            while cur:
                if cur == member_id:
                    raise HTTPException(422, "That would make a reporting loop.")
                if cur in seen:
                    break
                seen.add(cur)
                cur = members.get(cur, {}).get("manager_id")
    losing_admin = target["role"] == "admin" and (
        patch.get("role") not in (None, "admin") or patch.get("active") is False)
    if losing_admin:
        admins = [m for m in await db.select("memberships", org_id=admin["org_id"], role="admin") if m.get("active", True)]
        if len(admins) <= 1:
            raise HTTPException(422, "A company needs at least one admin. Make someone else an admin first.")
    for k in ("title", "department"):
        if k in patch and patch[k] is not None:
            patch[k] = patch[k].strip() or None
    if patch:
        target = (await db.update("memberships", patch, id=member_id))[0]
    if patch.get("active") is False and target.get("user_id"):
        # Deactivated: drop them out of Work mode right away.
        p = await db.get("presence", user_id=target["user_id"])
        if p and p.get("membership_id") == member_id:
            await db.upsert("presence", {"user_id": target["user_id"], "mode": "personal", "membership_id": None,
                                         "updated_at": now_iso()}, key="user_id")
    return await _member_view(target)


class ResetPin(BaseModel):
    unlink_account: bool = False      # they're moving to a new account / phone


@app.post("/v1/org/members/{member_id}/reset-pin")
async def reset_member_pin(member_id: str, body: ResetPin, user_id: str = CurrentUser):
    admin = await require_admin(user_id)
    target = await db.get("memberships", id=member_id)
    if not target or target["org_id"] != admin["org_id"]:
        raise HTTPException(404, "member not found")
    pin = _temp_pin()
    patch = {"pin_hash": hash_pin(pin), "must_change_pin": True}
    if body.unlink_account:
        patch["user_id"] = None
    row = (await db.update("memberships", patch, id=member_id))[0]
    org = await db.get("organizations", id=admin["org_id"])
    return {"member": await _member_view(row), "temp_pin": pin, "corp_code": org["corp_code"]}


@app.get("/v1/me/invites")
async def my_invites(user_id: str = CurrentUser):
    """Companies that added this user's email and are waiting for them to join."""
    prof = await db.get("profiles", id=user_id) or {}
    email = _clean_email(prof.get("email"))
    if not email:
        return []
    out = []
    for m in await db.select("memberships", invite_email=email):
        if m.get("user_id") or not m.get("active", True):
            continue
        org = await db.get("organizations", id=m["org_id"])
        if org:
            out.append({"membership_id": m["id"], "organization": org["name"], "corp_code": org["corp_code"],
                        "employee_id": m["employee_id"], "role": m["role"], "title": m.get("title")})
    return out


class JoinBody(BaseModel):
    membership_id: str = Field(max_length=64)
    pin: str = Field(pattern=PIN_RE)


@app.post("/v1/org/join")
async def join_org(body: JoinBody, user_id: str = CurrentUser):
    """Accept an email invite: link the account and set your own PIN (no codes to type)."""
    prof = await db.get("profiles", id=user_id) or {}
    m = await db.get("memberships", id=body.membership_id)
    if (not m or m.get("user_id") or not m.get("active", True)
            or (m.get("invite_email") or "").lower() != (_clean_email(prof.get("email")) or "-")):
        raise HTTPException(404, "That invite isn't available any more. Ask your admin.")
    m = (await db.update("memberships", {"user_id": user_id, "pin_hash": hash_pin(body.pin),
                                         "must_change_pin": False}, id=m["id"]))[0]
    await db.upsert("presence", {"user_id": user_id, "mode": "corporate", "membership_id": m["id"],
                                 "updated_at": now_iso()}, key="user_id")
    org = await db.get("organizations", id=m["org_id"])
    return {"corp_session": mint_corp_session(user_id, m["id"]), "membership": _public_member(m),
            "organization": org, "held_calls": await _held_calls(user_id)}


class PinChange(BaseModel):
    current_pin: str = Field(min_length=1, max_length=12)
    new_pin: str = Field(pattern=PIN_RE)


@app.post("/v1/corporate/pin")
async def change_pin(body: PinChange, request: Request, user_id: str = CurrentUser):
    m = await require_membership(user_id)
    keys = (f"user:{user_id}", f"ip:{client_ip(request)}")
    login_limiter.check(*keys)
    if not check_pin(body.current_pin, m.get("pin_hash")):
        login_limiter.hit(*keys)
        raise HTTPException(401, "Your current PIN is incorrect.")
    if body.new_pin == body.current_pin:
        raise HTTPException(422, "Choose a PIN different from the current one.")
    await db.update("memberships", {"pin_hash": hash_pin(body.new_pin), "must_change_pin": False}, id=m["id"])
    return {"ok": True}


class DeviceBody(BaseModel):
    platform: Literal["android", "ios"]
    push_token: str | None = Field(default=None, max_length=4096)
    voip_token: str | None = Field(default=None, max_length=4096)


@app.post("/v1/devices")
async def register_device(body: DeviceBody, user_id: str = CurrentUser):
    if body.push_token:
        # A phone belongs to whoever is signed in on it now: the last user must not get its calls.
        for d in await db.select("devices", push_token=body.push_token):
            if d["user_id"] != user_id:
                await db.update("devices", {"push_token": None, "updated_at": now_iso()}, id=d["id"])
    existing = await db.get("devices", user_id=user_id, platform=body.platform)
    row = {"user_id": user_id, **body.model_dump(), "updated_at": now_iso()}
    if existing:
        await db.update("devices", row, id=existing["id"])
    else:
        await db.insert("devices", row)
    return {"ok": True}


# =========================================================== contacts ======
@app.get("/v1/contacts")
async def list_contacts(user_id: str = CurrentUser):
    m = await active_membership(user_id)
    if m:
        rows = await db.select("contacts", org_id=m["org_id"], order="name")
    else:
        rows = await db.select("contacts", org_id=None, owner_id=user_id, order="name")
    return rows


E164 = r"^\+[1-9]\d{6,14}$"


class ContactBody(BaseModel):
    name: str = Field(min_length=1, max_length=120)
    company: str | None = Field(default=None, max_length=120)
    phone_e164: str | None = Field(default=None, pattern=E164)
    # Email of a Commit Call user: links the contact to their account so they can be app-called.
    email: str | None = Field(default=None, max_length=254, pattern=r"^[^@\s]+@[^@\s]+\.[^@\s]+$")
    # Or the account id of someone found with /v1/users/search.
    app_user_id: str | None = Field(default=None, max_length=64)
    is_client: bool = True


@app.post("/v1/contacts")
async def add_contact(body: ContactBody, user_id: str = CurrentUser):
    m = await active_membership(user_id)
    app_user = None
    if body.app_user_id:
        app_user = await db.get("profiles", id=body.app_user_id)
        if not app_user:
            raise HTTPException(404, "That person no longer has a Commit Call account.")
    elif body.email:
        app_user = await db.get("profiles", email=body.email.strip().lower())
    if app_user and app_user["id"] == user_id:
        raise HTTPException(422, "That's you.")
    if not body.phone_e164 and not app_user:
        raise HTTPException(422, "No Commit Call account uses that email. Add a phone number instead, "
                                 "or ask them to sign up first." if body.email else "Add a phone number or an email.")
    row = {**body.model_dump(exclude={"email", "app_user_id"}), "owner_id": user_id, "org_id": m["org_id"] if m else None,
           "app_user_id": app_user["id"] if app_user else None}
    return (await db.insert("contacts", row))[0]


def _mask_email(email: str | None) -> str | None:
    if not email or "@" not in email:
        return None
    local, domain = email.split("@", 1)
    return local[:2] + "•" * max(1, len(local) - 2) + "@" + domain


@app.get("/v1/users/search")
async def search_users(q: str = "", user_id: str = CurrentUser):
    """Find people on Commit Call to call: by name (2+ characters) or by exact email.
    Anyone with an account can be found unless they turned "Let people find me" off;
    an exact email always matches. Emails are masked so the list can't be harvested."""
    q = " ".join(q.split())[:80]
    if len(q) < 2:
        return []
    found: dict[str, dict] = {}
    digits = "".join(ch for ch in q if ch.isdigit())
    if len(digits) >= 7 and not any(ch.isalpha() for ch in q):
        parsed = _e164(q, "NG")                   # a phone number: exact match only
        for p in (await db.select("profiles", phone_e164=parsed[0], limit=1) if parsed else []):
            found[p["id"]] = p
    elif "@" in q:
        for p in await db.select("profiles", email=q.lower(), limit=1):
            found[p["id"]] = p
    else:
        for p in await db.select("profiles", contains={"full_name": q}, order="full_name", limit=40):
            if p.get("discoverable", True) is not False:
                found[p["id"]] = p
    found.pop(user_id, None)
    saved = {c["app_user_id"]: c["id"] for c in await db.select("contacts", owner_id=user_id)
             if c.get("app_user_id")}
    return [{"user_id": p["id"], "full_name": p.get("full_name") or "Commit Call user",
             "email_hint": _mask_email(p.get("email")), "contact_id": saved.get(p["id"])}
            for p in list(found.values())[:20]]


class PhoneContact(BaseModel):
    name: str = Field(min_length=1, max_length=120)
    phones: list[str] = Field(default_factory=list, max_length=10)
    emails: list[str] = Field(default_factory=list, max_length=10)


class ContactImport(BaseModel):
    contacts: list[PhoneContact] = Field(max_length=5000)
    default_region: str = Field(default="NG", min_length=2, max_length=2)   # for local numbers like 0803…
    relink: bool = True     # also link earlier imports to people who joined since (app: first chunk only)


def _e164(raw: str, region: str) -> tuple[str, bool] | None:
    """(E.164, is_mobile) for a dialable number, else None."""
    try:
        n = phonenumbers.parse(raw, region.upper())
    except phonenumbers.NumberParseException:
        return None
    if not phonenumbers.is_possible_number(n):
        return None
    kind = phonenumbers.number_type(n)
    return (phonenumbers.format_number(n, phonenumbers.PhoneNumberFormat.E164),
            kind in (PhoneNumberType.MOBILE, PhoneNumberType.FIXED_LINE_OR_MOBILE))


_import_locks: dict[str, asyncio.Lock] = defaultdict(asyncio.Lock)


async def _profiles_by(column: str, values: list[str], exclude: str | None = None) -> dict[str, str]:
    """value → profile id, for profiles whose `column` is one of `values` (looked up in batches)."""
    found: dict[str, str] = {}
    vals = sorted(set(values))
    for i in range(0, len(vals), 300):           # batches: the lookup goes in the URL (~5 KB max)
        for prof in await db.select("profiles", in_={column: vals[i:i + 300]}):
            if prof["id"] != exclude and prof.get(column):
                found[prof[column]] = prof["id"]
    return found


@app.post("/v1/contacts/import")
async def import_contacts(body: ContactImport, user_id: str = CurrentUser):
    """The user's phone address book, imported into their PERSONAL contacts (never the company's).
    Safe to repeat (the app re-syncs quietly): numbers are normalised to E.164 and anything already
    imported is skipped. Contacts who use Commit Call, matched by phone number or email, are linked so
    they can be app-called; that includes earlier imports of people who have joined since."""
    async with _import_locks[user_id]:           # one import at a time per user: no double inserts
        existing = await db.select("contacts", owner_id=user_id, org_id=None)
        have_phones = {c["phone_e164"] for c in existing if c.get("phone_e164")}
        have_users = {c["app_user_id"] for c in existing if c.get("app_user_id")}

        parsed = []
        for pc in body.contacts:
            numbers = [x for x in (_e164(p, body.default_region) for p in pc.phones) if x]
            numbers.sort(key=lambda x: not x[1])        # prefer a mobile number
            parsed.append((pc, [n for n, _ in numbers]))
        relink = [c["phone_e164"] for c in existing if c.get("phone_e164") and not c.get("app_user_id")] if body.relink else []
        by_phone = await _profiles_by("phone_e164", [n for _, ns in parsed for n in ns] + relink, exclude=user_id)
        by_email = await _profiles_by("email", [e.strip().lower() for pc in body.contacts for e in pc.emails if "@" in e],
                                      exclude=user_id)

        rows, skipped = [], 0
        for pc, numbers in parsed:
            phone = numbers[0] if numbers else None
            app_user = (next((by_phone[n] for n in numbers if n in by_phone), None)
                        or next((by_email[e.strip().lower()] for e in pc.emails if e.strip().lower() in by_email), None))
            if (phone and phone in have_phones) or (not phone and not app_user) or (app_user and app_user in have_users):
                skipped += 1
                continue
            rows.append({"name": pc.name.strip()[:120], "company": None, "phone_e164": phone, "is_client": False,
                         "owner_id": user_id, "org_id": None, "app_user_id": app_user, "source": "phone"})
            if phone:
                have_phones.add(phone)
            if app_user:
                have_users.add(app_user)
        for i in range(0, len(rows), 500):
            await db.insert("contacts", rows[i:i + 500])

        # Contacts imported earlier whose owner has joined Commit Call since.
        linked = 0
        for c in existing:
            uid = by_phone.get(c.get("phone_e164") or "")
            if uid and not c.get("app_user_id") and uid not in have_users:
                await db.update("contacts", {"app_user_id": uid}, id=c["id"])
                have_users.add(uid)
                linked += 1
        return {"imported": len(rows), "skipped": skipped, "linked": linked,
                "on_app": len(have_users)}


# ============================================================== calls ======
def channel_for(phone: str) -> str:
    """GSM (mobile) or landline, for any country, from libphonenumber's numbering plans."""
    try:
        n = phonenumbers.parse(phone.replace(" ", ""), None)
    except phonenumbers.NumberParseException:
        return "pstn_mobile"
    kind = phonenumbers.number_type(n)
    if kind in (PhoneNumberType.FIXED_LINE, PhoneNumberType.TOLL_FREE, PhoneNumberType.SHARED_COST,
                PhoneNumberType.UAN, PhoneNumberType.PREMIUM_RATE):
        return "pstn_landline"
    return "pstn_mobile"   # MOBILE, FIXED_LINE_OR_MOBILE (e.g. US/CA), VOIP, unknown


def dialable(phone: str) -> str:
    """Normalise to E.164 and reject numbers that cannot exist."""
    try:
        n = phonenumbers.parse(phone.replace(" ", ""), None)
    except phonenumbers.NumberParseException as e:
        raise HTTPException(422, "That phone number isn't valid. Use the international format, e.g. +2348012345678.") from e
    if not phonenumbers.is_possible_number(n):
        raise HTTPException(422, "That phone number has the wrong number of digits for its country.")
    return phonenumbers.format_number(n, phonenumbers.PhoneNumberFormat.E164)


class OutboundCall(BaseModel):
    channel: Literal["app", "pstn"]
    callee_user_id: str | None = Field(default=None, max_length=64)
    phone: str | None = Field(default=None, pattern=E164)
    contact_id: str | None = Field(default=None, max_length=64)
    display_name: str | None = Field(default=None, max_length=120)
    video: bool = False          # app calls only: camera on both sides
    scheduled_call_id: str | None = Field(default=None, max_length=64)   # the approved call this makes


async def contact_visible(user_id: str, contact_id: str) -> dict:
    """A contact the caller may dial: their own personal contact, or their active org's directory."""
    contact = await db.get("contacts", id=contact_id)
    if contact:
        if contact.get("org_id") is None and contact.get("owner_id") == user_id:
            return contact
        m = await active_membership(user_id)
        if m and contact.get("org_id") == m["org_id"]:
            return contact
    raise HTTPException(404, "contact not found")


@app.post("/v1/calls")
async def start_call(body: OutboundCall, user_id: str = CurrentUser):
    presence = await presence_of(user_id)
    caller_mode = Mode(presence["mode"])
    member = await active_membership(user_id)
    org = await org_of(member)
    corp_record = should_record_outbound(caller_mode)
    # Personal calls are recorded too (unless the user switched it off); their commitments
    # stay private to the user and never reach the company.
    personal_record = not corp_record and await records_personal(user_id)
    record = corp_record or personal_record
    contact = await contact_visible(user_id, body.contact_id) if body.contact_id else None
    caller_name = await name_of(user_id)

    if body.channel == "pstn":
        phone = body.phone or (contact or {}).get("phone_e164")
        if not phone:
            raise HTTPException(422, "phone number required")
        phone = dialable(phone)
        if not settings.pstn_enabled:
            raise HTTPException(503, "Calls to regular phone numbers are coming soon. "
                                     "You can call anyone on Commit Call for free.")
        # GSM / landline calls are dialled out of the Daily room by the call bot. Without it the
        # call could never connect, so say so instead of ringing forever.
        if daily.enabled and not settings.bots_enabled:
            raise HTTPException(503, "Calls to mobile and landline numbers are switched off on this server (BOTS_ENABLED=false).")
        if settings.is_production and not daily.enabled:
            raise HTTPException(503, "Calls to mobile and landline numbers aren't configured yet.")
        channel, counterpart = channel_for(phone), body.display_name or (contact or {}).get("name") or phone
    else:
        callee = body.callee_user_id or (contact or {}).get("app_user_id")
        if not callee:
            raise HTTPException(422, "This person isn't linked to a Commit Call account, so an app call isn't possible. Call their phone number instead.")
        if callee == user_id:
            raise HTTPException(422, "you can't call yourself")
        if not await db.get("profiles", id=callee):
            raise HTTPException(404, "That person no longer has a Commit Call account.")
        phone, channel, counterpart = None, "app", await name_of(callee)
        await billing.require_minutes(user_id)

    planned = await _planned_call(body.scheduled_call_id, user_id, callee) if body.channel == "app" else None

    # App calls: the callee may record even if the caller doesn't, so allow recording in the room
    # (the bot only starts a recording when someone on the call records).
    room = await daily.create_room(dialout=body.channel == "pstn", record=record or body.channel == "app",
                                   video=body.video and body.channel == "app")
    base = {
        "mode": caller_mode.value, "org_id": org["id"] if corp_record else None,
        "membership_id": member["id"] if corp_record else None, "channel": channel,
        "daily_room": room.name, "daily_room_url": room.url, "started_at": now_iso(),
        "processing": "pending" if record else "not_applicable",
    }
    caller_call = (await db.insert("calls", {
        **base, "user_id": user_id, "direction": "outbound", "contact_id": body.contact_id,
        "counterpart_name": counterpart, "counterpart_number": phone,
        "counterpart_user_id": body.callee_user_id or (contact or {}).get("app_user_id"),
        "video": body.video and body.channel == "app",
    }))[0]

    if planned:
        await db.update("scheduled_calls", {"call_id": caller_call["id"], "updated_at": now_iso()}, id=planned["id"])

    employees = [{"user_id": user_id, "call_id": caller_call["id"]}] if record else []
    # Audio is kept only for work calls (the company's record). Personal calls are transcribed
    # live for their commitments and never stored as audio; their transcript is deleted after.
    work_audio = corp_record
    result: dict = {"call": caller_call, "room_url": room.url,
                    "token": await daily.token(room.name, user_id=user_id, user_name=caller_name),
                    "recorded": record, "decision": "ring",
                    "disclosure": (org["recording_disclosure"] if corp_record and org
                                   else PERSONAL_DISCLOSURE if personal_record else None)}

    if body.channel == "app":
        callee_id = caller_call["counterpart_user_id"]
        decision, callee_call = await _ring_app_user(callee_id, caller_call, caller_name, user_id, member, room.url,
                                                     expected=bool(planned and planned["response"] == "accepted"))
        result["decision"] = decision.value
        if decision is not Decision.ring:
            await db.update("calls", {"status": decision.value, "ended_at": now_iso(),
                                      "processing": "not_applicable"}, id=caller_call["id"])
            result["call"]["status"] = decision.value
            result["call"]["processing"] = "not_applicable"
            result["recorded"], result["disclosure"] = False, None   # no conversation happens
            result["message"] = (f"{counterpart} is at work right now. We'll let them know you called."
                                 if decision is Decision.blocked_mode else
                                 f"{counterpart} is off duty. Your call has been logged for their team.")
            return result
        if callee_call and is_recorded(callee_call):
            employees.append({"user_id": callee_id, "call_id": callee_call["id"]})
            work_audio = work_audio or callee_call["mode"] == "corporate"

    if settings.bots_enabled and daily.enabled and (employees or body.channel == "pstn"):
        org_for_bot = org
        if not org_for_bot and employees:
            org_for_bot = await org_of(await active_membership(employees[0]["user_id"]))
        await bot_runner.spawn({
            "call_id": caller_call["id"], "room_url": room.url,
            "token": await daily.token(room.name, user_id="commit-ai-bot", user_name="Commit Call", owner=True),
            "record": bool(employees), "employees": employees, "keep_audio": work_audio,
            "dialout": {"phoneNumber": phone, **({"callerId": settings.daily_caller_id} if settings.daily_caller_id else {})}
                       if body.channel == "pstn" else None,
            # Anyone recording means both sides hear the notice: the company's wording on work
            # calls, a neutral one on personal calls.
            "disclosure": (None if not employees
                           else (org_for_bot["recording_disclosure"] if org_for_bot.get("announce_recording", True) else None)
                           if org_for_bot else PERSONAL_DISCLOSURE),
            "timezone": (org_for_bot or {}).get("timezone", "Africa/Lagos"),
            "employee_name": caller_name, "client_name": counterpart,
        })
    return result


async def _ring_app_user(callee_id, caller_call, caller_name, caller_id, caller_member, room_url,
                         group=False, track=True, label=None, expected=False):
    """Ring one person on Commit Call. For a meeting (``group``) the leg is created as a meeting
    leg straight away, so the push and the incoming screen already say "meeting" and video."""
    callee_presence = await presence_of(callee_id)
    callee_member = await active_membership(callee_id)
    callee_org = await org_of(callee_member)
    caller_is_client = False
    if callee_member:
        caller_is_client = any(c.get("app_user_id") == caller_id and c.get("is_client")
                               for c in await db.select("contacts", org_id=callee_member["org_id"]))
    # If the callee belongs to an org but is off duty, policy comes from their org.
    off_duty_org = callee_org
    colleague, colleague_member = False, None
    if caller_member or caller_call["mode"] != "corporate":
        # Colleagues: the callee belongs to the caller's org (the caller's active one, or any org
        # the caller is a member of when they're calling from Personal mode).
        caller_orgs = ([caller_member["org_id"]] if caller_member else
                       [m["org_id"] for m in await db.select("memberships", user_id=caller_id)])
        mships = [m for m in await db.select("memberships", user_id=callee_id) if m["org_id"] in caller_orgs]
        colleague = bool(mships)
        colleague_member = callee_member if callee_member and callee_member["org_id"] in caller_orgs else (mships or [None])[0]
        if not off_duty_org and mships:
            off_duty_org = await org_of(mships[0])
    callee_mode = Mode(callee_presence["mode"])
    # A work call only counts as "corporate" for the callee when they're at work themselves
    # (B2B: any org) or they're the caller's colleague. A work-mode caller ringing someone
    # outside their company who is in personal mode is an ordinary call: it rings.
    corporate_for_callee = caller_call["mode"] == "corporate" and (callee_mode is Mode.corporate or colleague)
    ctx = InboundContext(
        callee_mode=callee_mode,
        callee_org_id=callee_member["org_id"] if callee_member else None,
        call_is_corporate=corporate_for_callee,
        caller_org_id=caller_member["org_id"] if caller_member else None,
        caller_is_org_client=caller_is_client,
        off_duty_policy=(off_duty_org or {}).get("off_duty_policy", "voicemail"),
    )
    routing = route_inbound(ctx)
    record_member = callee_member
    if colleague:
        # Colleagues always reach each other, whatever mode either is in. It's a work call
        # (recorded for the company) if either side is at work; otherwise an ordinary call.
        work = callee_mode is Mode.corporate or caller_call["mode"] == "corporate"
        routing = RoutingResult(Decision.ring, record=work, reason="colleague")
        record_member = colleague_member
    if expected and routing.decision is not Decision.ring:
        # They accepted this very call: it rings, whatever mode they're in (and stays private to them).
        routing = RoutingResult(Decision.ring, record=False, reason="agreed in advance")
    corp_record = routing.record and record_member is not None
    personal_record = (not corp_record and routing.decision is Decision.ring
                       and await records_personal(callee_id))
    callee_record = track and (corp_record or personal_record)
    callee_call = (await db.insert("calls", {
        "mode": "corporate" if corp_record else "personal",
        "org_id": record_member["org_id"] if corp_record else None,
        "membership_id": record_member["id"] if corp_record else None,
        "user_id": callee_id, "direction": "inbound", "channel": "app",
        "counterpart_name": (label or caller_name)[:120], "counterpart_user_id": caller_id,
        "daily_room": caller_call["daily_room"], "daily_room_url": room_url, "started_at": now_iso(),
        "video": bool(caller_call.get("video")), "group_call": group,
        "status": "ringing" if routing.decision is Decision.ring else routing.decision.value,
        "processing": "pending" if callee_record else "not_applicable",
    }))[0]
    if routing.decision is Decision.ring:
        await pusher.send(await device_tokens(callee_id), high_priority=True, data={
            "type": "incoming_call", "call_id": callee_call["id"], "caller_name": caller_name,
            "room_url": room_url, "mode": callee_call["mode"], "recorded": str(callee_record).lower(),
            "video": str(bool(caller_call.get("video"))).lower(), "group": str(group).lower(),
            "device_key": _device_key(callee_call["id"]),
        })
    elif routing.decision is Decision.off_duty and off_duty_org:
        log.info("off-duty corporate call to %s logged", callee_id)
    return routing.decision, callee_call


@app.get("/v1/calls/incoming")
async def incoming_calls(user_id: str = CurrentUser):
    """Calls ringing for this user right now. The app polls this when push isn't configured."""
    cutoff = utcnow() - timedelta(seconds=settings.ring_timeout_s)
    rows = await db.select("calls", user_id=user_id, status="ringing", direction="inbound",
                           order="started_at", desc=True, limit=5)
    rows = [r for r in rows if (parse_dt(r.get("started_at")) or utcnow()) >= cutoff]
    for r in rows:
        if not r.get("delivered_at"):
            # This phone now knows about the call and is ringing: the caller's screen can say
            # "Ringing…" instead of "Calling…".
            await db.update("calls", {"delivered_at": now_iso()}, id=r["id"])
    return [{"call_id": r["id"], "caller_name": r.get("counterpart_name") or "Caller", "mode": r["mode"],
             "recorded": is_recorded(r), "room_url": r.get("daily_room_url"), "video": bool(r.get("video")),
             "group": bool(r.get("group_call"))} for r in rows]


def _device_key(call_id: str) -> str:
    """Lets a phone woken by a push answer for that one call without the user's sign-in, which a
    closed app can't renew. Good only for saying "ringing here" or "declined"."""
    return hmac.new(settings.internal_api_key.encode(), f"device:{call_id}".encode(), hashlib.sha256).hexdigest()


class DeviceAnswer(BaseModel):
    key: str = Field(max_length=128)
    event: Literal["ringing", "declined"]


@app.post("/v1/calls/{call_id}/device")
async def device_answer(call_id: str, body: DeviceAnswer):
    """From a phone whose app is closed: it's ringing, or the user declined on the lock screen."""
    if not hmac.compare_digest(body.key.encode(), _device_key(call_id).encode()):
        raise HTTPException(403, "not for this call")
    call = await db.get("calls", id=call_id)
    if not call or call["status"] != "ringing" or call["direction"] != "inbound":
        return {"ringing": False}      # over (or answered in the app) already: nothing to decline
    if body.event == "declined":
        await decline_call(call_id, call["user_id"])
        return {"ringing": False}
    if not call.get("delivered_at"):
        await db.update("calls", {"delivered_at": now_iso()}, id=call_id)
    return {"ringing": True}


async def _stop_ringing(leg: dict) -> None:
    """The caller hung up first: a closed app has no other way to know."""
    if leg.get("direction") == "inbound" and leg.get("user_id"):
        await pusher.send(await device_tokens(leg["user_id"]), high_priority=True, data={
            "type": "call_ended", "call_id": leg["id"], "caller_name": leg.get("counterpart_name") or "Caller"})


class MeetingBody(BaseModel):
    user_ids: list[str] = Field(min_length=1, max_length=5)   # up to 6 people with the host
    video: bool = False
    title: str | None = Field(default=None, max_length=80)
    # Find the commitments made in the meeting (each person reviews their own).
    track: bool = True
    scheduled_call_id: str | None = Field(default=None, max_length=64)   # a booked meeting this starts


@app.post("/v1/meetings")
async def start_meeting(body: MeetingBody, user_id: str = CurrentUser):
    """A conference call: the host and up to 5 people on Commit Call, voice or video.
    Everyone is rung at once; anyone can leave without ending it for the others.

    With ``track`` on (the default) the meeting is transcribed like a call, and each person gets
    the commitments from *their* point of view: what they promised, and what others promised them.
    Each leg follows that person's own rules: Work mode → their company (their manager sees it
    after review), Personal mode → private to them (unless they switched personal recording off)."""
    invitees = list(dict.fromkeys(u for u in body.user_ids if u != user_id))
    if not invitees:
        raise HTTPException(422, "Add at least one other person.")
    await billing.require_minutes(user_id)
    profiles = {p["id"]: p for p in await db.select("profiles", in_={"id": invitees})}
    missing = [u for u in invitees if u not in profiles]
    if missing:
        raise HTTPException(404, "Someone you added isn't on Commit Call any more.")
    presence = await presence_of(user_id)
    member = await active_membership(user_id)
    org = await org_of(member)
    corp_record = body.track and presence["mode"] == "corporate" and member is not None
    personal_record = body.track and not corp_record and await records_personal(user_id)
    host = await name_of(user_id)
    names = [profiles[u].get("full_name") or "Commit Call user" for u in invitees]
    label = body.title or ("Meeting with " + ", ".join(n.split(" ")[0] for n in names))
    room = await daily.create_room(record=body.track, video=body.video)
    host_call = (await db.insert("calls", {
        "mode": presence["mode"],
        "org_id": member["org_id"] if corp_record else None,
        "membership_id": member["id"] if corp_record else None, "channel": "app",
        "daily_room": room.name, "daily_room_url": room.url, "started_at": now_iso(),
        "processing": "pending" if corp_record or personal_record else "not_applicable",
        "user_id": user_id, "direction": "outbound",
        "counterpart_name": label[:120], "video": body.video, "group_call": True,
    }))[0]
    employees = [{"user_id": user_id, "call_id": host_call["id"]}] if is_recorded(host_call) else []
    work_audio = corp_record
    invited = []
    for uid, name in zip(invitees, names):
        decision, leg = await _ring_app_user(uid, host_call, f"{host} · meeting", user_id, member, room.url,
                                             group=True, track=body.track, label=label)
        if leg:
            if decision is Decision.ring and is_recorded(leg):
                employees.append({"user_id": uid, "call_id": leg["id"]})
                work_audio = work_audio or leg["mode"] == "corporate"
        invited.append({"user_id": uid, "name": name, "decision": decision.value})
    if not any(i["decision"] == "ring" for i in invited):
        await db.update("calls", {"status": "missed", "ended_at": now_iso(), "processing": "not_applicable"},
                        id=host_call["id"])
        raise HTTPException(409, "No one you invited can take a call right now.")
    if planned := await _planned_call(body.scheduled_call_id, user_id, invitees[0] if len(invitees) == 1 else None):
        await db.update("scheduled_calls", {"call_id": host_call["id"], "updated_at": now_iso()}, id=planned["id"])
    disclosure = None
    if employees:
        disclosure = ((org["recording_disclosure"] if org.get("announce_recording", True) else None)
                      if corp_record and org else PERSONAL_DISCLOSURE)
    if settings.bots_enabled and daily.enabled and employees:
        await bot_runner.spawn({
            "call_id": host_call["id"], "room_url": room.url,
            "token": await daily.token(room.name, user_id="commit-ai-bot", user_name="Commit Call", owner=True),
            "record": True, "group": True, "employees": employees, "keep_audio": work_audio,
            "disclosure": disclosure, "timezone": (org or {}).get("timezone", "Africa/Lagos"),
            "employee_name": host, "client_name": label,
        })
    elif not employees and is_recorded(host_call):
        await db.update("calls", {"processing": "not_applicable"}, id=host_call["id"])
    return {"call": host_call, "room_url": room.url, "recorded": bool(employees), "disclosure": disclosure,
            "decision": "ring", "token": await daily.token(room.name, user_id=user_id, user_name=host),
            "invited": invited}


@app.post("/v1/calls/{call_id}/accept")
async def accept_call(call_id: str, user_id: str = CurrentUser):
    call = await db.get("calls", id=call_id)
    if not call or call["user_id"] != user_id:
        raise HTTPException(404, "call not found")
    if call["status"] != "ringing":
        raise HTTPException(409, f"call is {call['status']}")
    now = now_iso()
    for c in await db.select("calls", daily_room=call["daily_room"]):
        mine = c["id"] == call_id
        if call.get("group_call"):
            # Meeting: I join; the host's leg goes live with the first person in; others still ring.
            if mine or (c["direction"] == "outbound" and c["status"] == "ringing"):
                await db.update("calls", {"status": "active", "answered_at": c.get("answered_at") or now}, id=c["id"])
        elif c["status"] == "ringing" or mine:
            await db.update("calls", {"status": "active", "answered_at": now}, id=c["id"])
            if c["direction"] == "outbound":
                await _planned_call_kept(c["id"])
    org = await db.get("organizations", id=call["org_id"]) if call["mode"] == "corporate" and call.get("org_id") else None
    recorded = is_recorded(call)
    return {"room_url": call.get("daily_room_url") or f"https://demo.daily.co/{call['daily_room']}",
            "token": await daily.token(call["daily_room"], user_id=user_id, user_name=await name_of(user_id)),
            "recorded": recorded, "video": bool(call.get("video")),
            "disclosure": (org["recording_disclosure"] if org else PERSONAL_DISCLOSURE) if recorded else None}


@app.post("/v1/calls/{call_id}/decline")
async def decline_call(call_id: str, user_id: str = CurrentUser):
    call = await db.get("calls", id=call_id)
    if not call or call["user_id"] != user_id:
        raise HTTPException(404, "call not found")
    if call["status"] not in ("ringing", "active"):
        return {"ok": True}   # already over (it timed out, or the caller hung up first)
    legs = [call] if call.get("group_call") else await db.select("calls", daily_room=call["daily_room"])
    for c in legs:
        await db.update("calls", {"status": "rejected", "ended_at": now_iso(), "processing": "not_applicable"}, id=c["id"])
    if call.get("group_call"):
        await _settle_meeting(call["daily_room"])
    return {"ok": True}


async def _settle_meeting(room: str) -> None:
    """After someone in a meeting declines or leaves:
    * everyone invited said no, and the host is still "Calling…" → the host's call was declined;
    * nobody is in the meeting any more and the host has gone → stop ringing the others."""
    legs = await db.select("calls", daily_room=room)
    host = next((c for c in legs if c["direction"] == "outbound"), None)
    others = [c for c in legs if c["direction"] == "inbound"]
    now = now_iso()
    if host and host["status"] == "ringing" and not any(c["status"] in ("ringing", "active") for c in others):
        await db.update("calls", {"status": "rejected", "ended_at": now, "processing": "not_applicable"}, id=host["id"])
        return
    if host and host["status"] not in ("ringing", "active") and not any(c["status"] == "active" for c in legs):
        for c in others:
            if c["status"] == "ringing":
                await db.update("calls", {"status": "missed", "ended_at": now, "processing": "not_applicable"},
                                id=c["id"])
                await _stop_ringing(c)
    await billing.settle_room(room)


@app.post("/v1/calls/{call_id}/end")
async def end_call(call_id: str, user_id: str = CurrentUser):
    call = await db.get("calls", id=call_id)
    if not call or call["user_id"] != user_id:
        raise HTTPException(404, "call not found")
    legs = [call] if call.get("group_call") else await db.select("calls", daily_room=call["daily_room"])
    for c in legs:
        if c["status"] in ("ringing", "active"):
            patch = {"status": "completed" if c.get("answered_at") else "missed", "ended_at": now_iso()}
            if not c.get("answered_at"):
                patch["processing"] = "not_applicable"   # nobody talked: nothing to transcribe
            await db.update("calls", patch, id=c["id"])
            if c["status"] == "ringing" and c["id"] != call_id:
                await _stop_ringing(c)
    if call.get("group_call"):
        await _settle_meeting(call["daily_room"])
    await billing.settle_room(call["daily_room"])
    return {"ok": True}


@app.get("/v1/calls")
async def list_calls(user_id: str = CurrentUser, limit: int = Query(50, ge=1, le=200)):
    """Recents for the current mode only — personal and corporate histories never mix."""
    mode = (await presence_of(user_id))["mode"]
    rows = await db.select("calls", user_id=user_id, mode=mode, order="started_at", desc=True, limit=limit)
    if mode == "personal":
        rows += await db.select("calls", user_id=user_id, status="blocked_mode", mode="personal")
    seen, out = set(), []
    for r in sorted(rows, key=lambda r: r["started_at"], reverse=True):
        if r["id"] not in seen:
            seen.add(r["id"])
            out.append(r)
    for r in out:
        r["commitment_count"] = len(await db.select("commitments", call_id=r["id"])) if is_recorded(r) else 0
    await _add_participants(out, user_id)
    return out


async def _add_participants(rows: list[dict], user_id: str) -> None:
    """Meetings: who else was invited, so Recents can message, call or meet them again."""
    meetings = [r for r in rows if r.get("group_call") and r.get("daily_room")]
    if not meetings:
        return
    legs = {r["daily_room"]: await db.select("calls", daily_room=r["daily_room"]) for r in meetings}
    ids = list({leg["user_id"] for ls in legs.values() for leg in ls if leg.get("user_id") and leg["user_id"] != user_id})
    names = {p["id"]: p.get("full_name") or "Commit Call user"
             for p in (await db.select("profiles", in_={"id": ids}) if ids else [])}
    for r in meetings:
        seen: list[str] = []
        for leg in sorted(legs[r["daily_room"]], key=lambda x: x["direction"] != "outbound"):   # host first
            uid = leg.get("user_id")
            if uid and uid != user_id and uid not in seen and uid in names:
                seen.append(uid)
        r["participants"] = [{"user_id": u, "name": names[u]} for u in seen]


@app.get("/v1/calls/{call_id}")
async def call_detail(call_id: str, user_id: str = CurrentUser):
    call = await db.get("calls", id=call_id)
    if not call or not await can_view_call(user_id, call):
        raise HTTPException(404, "call not found")
    await _add_participants([call], user_id)
    detail = {"call": call, "transcript": [], "commitments": [], "peer_ringing": False}
    if call.get("direction") == "outbound" and call.get("channel") == "app" and call.get("status") == "ringing":
        legs = await db.select("calls", daily_room=call["daily_room"], direction="inbound")
        detail["peer_ringing"] = any(leg.get("delivered_at") for leg in legs)
    if is_recorded(call):
        detail["transcript"] = await db.select("transcript_segments", call_id=call_id, order="offset_ms")
        detail["commitments"] = await db.select("commitments", call_id=call_id, order="created_at")
        if call["user_id"] == user_id:
            await _add_actions(detail["commitments"], user_id)
    return detail


@app.get("/v1/calls/{call_id}/recording")
async def call_recording(call_id: str, user_id: str = CurrentUser):
    call = await db.get("calls", id=call_id)
    if not call or not is_recorded(call) or not await can_view_call(user_id, call):
        raise HTTPException(404, "call not found")
    if call.get("mode") != "corporate":
        raise HTTPException(404, "personal calls keep only the transcript, not the audio")
    rid = await daily.recording_for_room(call.get("daily_room")) or call.get("recording_id")
    if rid and rid != call.get("recording_id"):
        await db.update("calls", {"recording_id": rid}, id=call_id)
    link = await daily.recording_link(rid)
    if not link:
        raise HTTPException(404, "recording not available yet")
    return {"url": link}


class NewCommitment(BaseModel):
    title: str = Field(min_length=1, max_length=200)
    due_at: str | None = None
    category: Literal["deliverable", "follow_up", "pricing", "meeting", "information", "support", "other"] = "other"


class Diagnostic(BaseModel):
    where: str = Field(max_length=40)
    message: str = Field(max_length=2000)
    call_id: str | None = Field(default=None, max_length=64)


diag_limiter = RateLimiter(30, 600)


@app.post("/v1/diagnostics")
async def client_diagnostic(body: Diagnostic, user_id: str = CurrentUser):
    """A phone reports a failure it hit (e.g. couldn't join the call audio), so it shows up in the server log."""
    try:
        diag_limiter.check(f"diag:{user_id}")
    except HTTPException:
        return {"ok": False}
    diag_limiter.hit(f"diag:{user_id}")
    log.warning("APP PROBLEM [%s] user=%s call=%s: %s", body.where, user_id, body.call_id, body.message)
    return {"ok": True}


class FlagBody(BaseModel):
    offset_ms: int = Field(ge=0, le=6 * 3600 * 1000)


@app.post("/v1/calls/{call_id}/flags")
async def flag_moment(call_id: str, body: FlagBody, user_id: str = CurrentUser):
    """The employee tapped "Flag commitment" during a work call. Extraction looks hardest there."""
    call = await db.get("calls", id=call_id)
    if not call or call["user_id"] != user_id or not is_recorded(call):
        raise HTTPException(404, "call not found")
    flags = list(call.get("flags") or [])
    if len(flags) < 50:
        flags.append(body.offset_ms)
        await db.update("calls", {"flags": flags}, id=call_id)
    return {"flags": flags}


class ReviewBody(BaseModel):
    """Post-call review: the employee confirms, edits or rejects what the AI found."""
    accept: list[str] = Field(default_factory=list, max_length=100)
    reject: list[str] = Field(default_factory=list, max_length=100)
    edits: dict[str, dict] = Field(default_factory=dict)   # id → {title?, due_at?, category?, priority?}
    add: list[NewCommitment] = Field(default_factory=list, max_length=50)


@app.post("/v1/calls/{call_id}/review")
async def review_call(call_id: str, body: ReviewBody, user_id: str = CurrentUser):
    call = await db.get("calls", id=call_id)
    if not call or call["user_id"] != user_id or not is_recorded(call):
        raise HTTPException(404, "call not found")
    for cid in body.accept:
        patch = {"status": "open", "confirmed_by_employee": True}
        edit = body.edits.get(cid) or {}
        if isinstance(edit.get("title"), str) and edit["title"].strip():
            patch["title"] = edit["title"].strip()[:200]
        if "due_at" in edit:
            patch["due_at"] = valid_iso(edit["due_at"])
        if edit.get("category") in CATEGORIES:
            patch["category"] = edit["category"]
        if edit.get("priority") in ("low", "medium", "high"):
            patch["priority"] = edit["priority"]
        await db.update("commitments", patch, id=cid, call_id=call_id)
        await _event(cid, user_id, "confirmed", {})
    reject = list(body.reject)
    if not body.accept and not body.add and reject:
        # Ignored: nothing from this call may stay waiting, even what the phone hadn't loaded yet.
        reject += [k["id"] for k in await db.select("commitments", call_id=call_id, status="pending_review")
                   if k["id"] not in reject]
    for cid in reject:
        await db.update("commitments", {"status": "cancelled"}, id=cid, call_id=call_id)
        await _event(cid, user_id, "status_changed", {"to": "cancelled", "reason": "rejected in review"})
    for item in body.add:
        row = await _new_commitment(call, title=item.title.strip(), due_at=valid_iso(item.due_at),
                                    category=item.category, status="open", confirmed=True)
        await _event(row["id"], user_id, "created", {"manual": True})
    return await call_detail(call_id, user_id)


# ============================================ commitments from chats =======
# Chats are scanned on demand, not per message: the app asks when the user leaves a conversation
# that has new messages (or taps "Find commitments"). Only messages since this user's last scan
# are read, a cheap word check skips the AI entirely for chit-chat, and everything found waits in
# review, so nothing reaches a manager until the user has seen it (or 24 h pass, as for calls).
CHAT_SCAN_MAX = 200
_CHAT_PROMISE = re.compile(
    r"\b(i'?ll|i will|i'?m going to|i am going to|we'?ll|we will|let me|i can|gonna|promise|i'?d send|"
    r"will (send|call|share|pay|deliver|get|do|bring|finish|check|confirm)|by (mon|tue|wed|thu|fri|sat|sun|"
    r"tomorrow|tonight|next|end|the|noon|eod|cob)|tomorrow|tonight|deadline|asap|later today|this (week|evening|afternoon))\b",
    re.IGNORECASE)


async def _conversation_for(user_id: str, conversation_id: str) -> tuple[dict, str]:
    conv = await db.get("conversations", id=conversation_id)
    if not conv or user_id not in (conv.get("user_a"), conv.get("user_b")):
        raise HTTPException(404, "conversation not found")
    return conv, conv["user_b"] if conv["user_a"] == user_id else conv["user_a"]


async def _chat_scope(user_id: str, other_id: str) -> dict | None:
    """Where a chat commitment belongs. Work (the user's company, seen by their manager) only when
    the user is in Work mode AND the other person is a colleague or one of the company's clients;
    otherwise it's private to the user, so a chat with a friend never reaches the company."""
    m = await active_membership(user_id)
    if not m:
        return None
    colleague = any(x["org_id"] == m["org_id"] and x.get("active", True)
                    for x in await db.select("memberships", user_id=other_id))
    client = any(c.get("app_user_id") == other_id for c in await db.select("contacts", org_id=m["org_id"]))
    return m if colleague or client else None


async def _chat_commitment(user_id: str, member: dict | None, other_name: str, conv_id: str, **kw) -> dict:
    row = {"org_id": member["org_id"] if member else None, "membership_id": member["id"] if member else None,
           "user_id": user_id, "call_id": None, "client_name": other_name, "source": "chat",
           "conversation_id": conv_id, **{k: v for k, v in kw.items() if v is not None}}
    return (await db.insert("commitments", row))[0]


_scan_locks: dict[tuple[str, str], asyncio.Lock] = defaultdict(asyncio.Lock)


async def _save_scan_cursor(user_id: str, conversation_id: str, upto: str, existing: dict | None) -> None:
    if existing:
        await db.update("chat_scans", {"scanned_upto": upto}, user_id=user_id, conversation_id=conversation_id)
    else:
        await db.insert("chat_scans", {"user_id": user_id, "conversation_id": conversation_id, "scanned_upto": upto})


class ChatNotifyIn(BaseModel):
    message_id: str = Field(min_length=1, max_length=64)


_chat_notified: dict[str, float] = {}   # message id → when it was pushed (a resend never pushes twice)


@app.post("/v1/chats/{conversation_id}/notify")
async def notify_chat(conversation_id: str, body: ChatNotifyIn, user_id: str = CurrentUser):
    """The sender's app calls this right after a message is saved, so the other person's phone
    shows it even when Commit Call is closed. Only the message's own sender can ask, once per
    message, for a message sent in the last few minutes."""
    _conv, other_id = await _conversation_for(user_id, conversation_id)
    msg = await db.get("messages", id=body.message_id)
    if not msg or msg["conversation_id"] != conversation_id or msg["sender_id"] != user_id:
        raise HTTPException(404, "message not found")
    sent = parse_dt(msg.get("created_at")) or utcnow()
    if (utcnow() - sent).total_seconds() > 600 or body.message_id in _chat_notified:
        return {"pushed": False}
    now = time.monotonic()
    for k in [k for k, t in _chat_notified.items() if now - t > 900]:
        _chat_notified.pop(k, None)
    _chat_notified[body.message_id] = now
    if await db.select("chat_blocks", blocker=other_id, blocked=user_id):
        return {"pushed": False}   # blocked: the message is kept from them, so is the alert
    tokens = await device_tokens(other_id)
    if not tokens:
        return {"pushed": False}
    text = (msg.get("body") or "").strip()
    await pusher.send(tokens, title=await name_of(user_id), body=text[:140] + ("…" if len(text) > 140 else ""),
                      tag=f"chat-{conversation_id}", data={
                          "type": "chat_message", "conversation_id": conversation_id,
                          "sender_id": user_id, "sender_name": await name_of(user_id)})
    return {"pushed": True}


@app.post("/v1/chats/{conversation_id}/scan")
async def scan_chat(conversation_id: str, user_id: str = CurrentUser):
    """Find commitments in the messages of this chat that this user hasn't had scanned yet."""
    _conv, other_id = await _conversation_for(user_id, conversation_id)
    # One scan per person and chat at a time (leaving the chat while tapping "Find commitments"
    # must not file the same promise twice).
    async with _scan_locks[(user_id, conversation_id)]:
        return await _scan_chat(user_id, conversation_id, other_id)


async def _scan_chat(user_id: str, conversation_id: str, other_id: str) -> dict:
    cursor_row = await db.get("chat_scans", user_id=user_id, conversation_id=conversation_id)
    since = parse_dt((cursor_row or {}).get("scanned_upto"))
    recent = await db.select("messages", conversation_id=conversation_id, order="created_at", desc=True,
                             limit=CHAT_SCAN_MAX)
    new = sorted((m for m in recent if since is None or (parse_dt(m["created_at"]) or utcnow()) > since),
                 key=lambda m: m["created_at"])
    if not new:
        return {"scanned": 0, "found": [], "used_ai": False}
    last = new[-1]["created_at"]
    if not any(_CHAT_PROMISE.search(m.get("body") or "") for m in new):
        await _save_scan_cursor(user_id, conversation_id, last, cursor_row)
        return {"scanned": len(new), "found": [], "used_ai": False}   # small talk: no AI call at all

    member = await _chat_scope(user_id, other_id)
    org = await org_of(member) if member else None
    tz = (org or {}).get("timezone", "Africa/Lagos")
    zone = ZoneInfo(tz)
    t0 = parse_dt(new[0]["created_at"]) or utcnow()
    segments = [Segment(speaker="employee" if m["sender_id"] == user_id else "client", text=m["body"],
                        offset_ms=int(((parse_dt(m["created_at"]) or t0) - t0).total_seconds() * 1000)) for m in new]
    other_name = await name_of(other_id)
    result = await extract(segments, t0, tz=tz, employee_name=await name_of(user_id), client_name=other_name,
                           personal=member is None, medium="chat")
    existing = {(c.get("message_id"), (c.get("title") or "").lower())
                for c in await db.select("commitments", conversation_id=conversation_id, user_id=user_id)}
    found = []
    for c in result.commitments:
        # The message the quote came from: its own send time anchors "tomorrow", "by Friday"...
        msg = next((m for m in new if c.quote and _norm_text(c.quote) in _norm_text(m["body"])), None)
        due_at = c.due_at
        if msg and c.due_text:
            resolved = resolve_due(c.due_text, (parse_dt(msg["created_at"]) or t0).astimezone(zone))
            due_at = resolved.isoformat() if resolved else due_at
        try:
            due_at = valid_iso(due_at)
        except HTTPException:
            due_at = None
        key = ((msg or {}).get("id"), c.title[:200].lower())
        if key in existing:
            continue
        existing.add(key)
        row = await _chat_commitment(
            user_id, member, other_name, conversation_id, message_id=(msg or {}).get("id"), title=c.title[:200],
            detail=c.detail, quote=c.quote, due_at=due_at, due_text=c.due_text,
            category=c.category if c.category in CATEGORIES else "other", priority=c.priority,
            confidence=max(0.0, min(1.0, float(c.confidence))), owner=c.owner, status="pending_review")
        await _event(row["id"], None, "created", {"title": row["title"], "source": "chat"})
        found.append(row)
    # Only now: if anything above failed, these messages are looked at again next time.
    await _save_scan_cursor(user_id, conversation_id, last, cursor_row)
    return {"scanned": len(new), "found": found, "used_ai": True}


def _norm_text(s: str) -> str:
    return re.sub(r"[^a-z0-9 ]+", "", re.sub(r"\s+", " ", (s or "").lower())).strip()


class CommitmentIn(BaseModel):
    """A commitment the user adds by hand, e.g. from a chat message ("Track as commitment")."""
    title: str = Field(min_length=1, max_length=200)
    due_at: str | None = None
    category: Literal["deliverable", "follow_up", "pricing", "meeting", "information", "support", "other"] = "other"
    owner: Literal["employee", "client"] = "employee"
    quote: str | None = Field(default=None, max_length=2000)
    conversation_id: str | None = None
    message_id: str | None = None
    # Who it's with, for one added after an ordinary phone call ("Bello Foods").
    client_name: str | None = Field(default=None, max_length=120)


@app.post("/v1/commitments")
async def create_commitment(body: CommitmentIn, user_id: str = CurrentUser):
    due_at = valid_iso(body.due_at)
    if body.conversation_id:
        _conv, other_id = await _conversation_for(user_id, body.conversation_id)
        if body.message_id:
            msg = await db.get("messages", id=body.message_id)
            if not msg or msg["conversation_id"] != body.conversation_id:
                raise HTTPException(404, "message not found")
        row = await _chat_commitment(user_id, await _chat_scope(user_id, other_id), await name_of(other_id),
                                     body.conversation_id, message_id=body.message_id, title=body.title.strip(),
                                     quote=body.quote, due_at=due_at, category=body.category, owner=body.owner,
                                     status="open", confirmed_by_employee=True, confidence=1.0)
    else:
        m = await active_membership(user_id)
        row = (await db.insert("commitments", {
            "org_id": m["org_id"] if m else None, "membership_id": m["id"] if m else None, "user_id": user_id,
            "title": body.title.strip(), "due_at": due_at, "category": body.category, "owner": body.owner,
            "quote": body.quote, "source": "manual", "status": "open", "confirmed_by_employee": True,
            "client_name": (body.client_name or "").strip() or None, "confidence": 1.0}))[0]
    await _event(row["id"], user_id, "created", {"manual": True, "source": row.get("source")})
    return row


# ===================================================== PSTN dial-in ========
@app.post("/webhooks/daily/dialin")
async def daily_dialin(request: Request):
    """Daily pinless dial-in (room_creation_api): a GSM/landline caller rang a corporate number."""
    raw = await request.body()
    if settings.daily_dialin_hmac:
        ts = request.headers.get("x-pinless-timestamp", "")
        sig = request.headers.get("x-pinless-signature", "")
        try:
            key = base64.b64decode(settings.daily_dialin_hmac, validate=True)
        except ValueError:
            key = settings.daily_dialin_hmac.encode()
        expected = base64.b64encode(hmac.new(key, f"{ts}.".encode() + raw, hashlib.sha256).digest()).decode()
        if not sig or not hmac.compare_digest(sig, expected):
            raise HTTPException(401, "bad signature")
        if _stale_timestamp(ts):
            raise HTTPException(401, "stale signature")
    elif settings.is_production:
        raise HTTPException(503, "dial-in webhook signing (DAILY_DIALIN_HMAC) is not configured")
    try:
        payload = await request.json()
    except ValueError as e:
        raise HTTPException(400, "invalid JSON") from e
    if not isinstance(payload, dict) or "Test" in payload or not payload.get("To"):
        return {"ok": True}   # Daily sends a test ping when the webhook is configured
    to, frm = payload.get("To"), payload.get("From")
    call_id, call_domain = payload.get("callId"), payload.get("callDomain")
    member = await db.get("memberships", corporate_did=to)
    if not member or not member.get("user_id") or not member.get("active", True):
        raise HTTPException(404, "number not assigned")
    org = await db.get("organizations", id=member["org_id"])
    employee = member["user_id"]
    presence = await presence_of(employee)
    contact = next((c for c in await db.select("contacts", org_id=org["id"]) if c.get("phone_e164") == frm), None)
    routing = route_inbound(InboundContext(
        callee_mode=Mode(presence["mode"]), callee_org_id=org["id"], call_is_corporate=True,
        caller_is_org_client=bool(contact), off_duty_policy=org["off_duty_policy"],
    ))
    on_duty = routing.decision is Decision.ring
    room = await daily.create_room(sip_dialin=True, record=True)
    row = (await db.insert("calls", {
        "mode": "corporate", "org_id": org["id"], "membership_id": member["id"], "user_id": employee,
        "direction": "inbound", "channel": channel_for(frm or "+0"), "contact_id": (contact or {}).get("id"),
        "counterpart_name": (contact or {}).get("name") or frm, "counterpart_number": frm,
        "daily_room": room.name, "daily_room_url": room.url, "started_at": now_iso(),
        "status": "ringing" if on_duty else "off_duty", "processing": "pending",
    }))[0]
    if settings.bots_enabled and daily.enabled:
        await bot_runner.spawn({
            "call_id": row["id"], "room_url": room.url,
            "token": await daily.token(room.name, user_id="commit-ai-bot", user_name="Commit Call", owner=True),
            "record": True, "employees": [{"user_id": employee, "call_id": row["id"]}],
            "dialin": {"call_id": call_id, "call_domain": call_domain},
            "voicemail": None if on_duty else
                f"Hi, you've reached {await name_of(employee)} at {org['name']}. They're away right now. "
                "Please leave a message after the tone and they'll get back to you.",
            "disclosure": org["recording_disclosure"] if org.get("announce_recording", True) else None,
            "timezone": org.get("timezone", "Africa/Lagos"),
            "employee_name": await name_of(employee), "client_name": row["counterpart_name"],
        })
    if on_duty:
        await pusher.send(await device_tokens(employee), high_priority=True, data={
            "type": "incoming_call", "call_id": row["id"], "caller_name": row["counterpart_name"],
            "room_url": room.url, "mode": "corporate", "recorded": "true",
            "device_key": _device_key(row["id"]),
        })
    return {"ok": True}


# ================================================ bot → API (internal) =====
class BotEvent(BaseModel):
    kind: Literal["answered", "consent_announced", "recording_started", "live_commitment", "unanswered", "ended"]
    data: dict = Field(default_factory=dict)


@app.post("/internal/calls/{call_id}/events", dependencies=[InternalOnly])
async def bot_event(call_id: str, ev: BotEvent):
    call = await db.get("calls", id=call_id)
    if not call:
        raise HTTPException(404)
    room_calls = await db.select("calls", daily_room=call["daily_room"])
    if ev.kind == "answered":
        for c in room_calls:
            if call.get("group_call"):
                # Meeting: each person's leg goes live when *they* accept; people still ringing,
                # or who declined, must not be marked as in the meeting.
                if c["status"] == "active" and not c.get("answered_at"):
                    await db.update("calls", {"answered_at": now_iso()}, id=c["id"])
                continue
            await db.update("calls", {"status": "active", "answered_at": now_iso()}, id=c["id"])
    elif ev.kind == "consent_announced":
        for c in room_calls:
            await db.update("calls", {"consent_announced": True}, id=c["id"])
    elif ev.kind == "recording_started":
        # Resolve the real recording id from Daily (the bot only knows a stream id).
        rid = await daily.recording_for_room(call["daily_room"])
        if rid:
            for c in room_calls:
                if c["mode"] == "corporate":
                    await db.update("calls", {"recording_id": rid}, id=c["id"])
    elif ev.kind == "unanswered":
        # Nobody picked up an inbound GSM/landline call; the bot is now taking a voicemail.
        # Stop ringing the employee; the message is still transcribed into follow-ups.
        for c in room_calls:
            if c["status"] == "ringing":
                await db.update("calls", {"status": "missed"}, id=c["id"])
    elif ev.kind == "ended":
        for c in room_calls:
            if c["status"] in ("ringing", "active"):
                patch = {"status": "completed" if c.get("answered_at") else "missed", "ended_at": now_iso()}
                if not c.get("answered_at"):
                    patch["processing"] = "not_applicable"   # never joined: nothing of theirs to transcribe
                await db.update("calls", patch, id=c["id"])
        await billing.settle_room(call["daily_room"])
    return {"ok": True}


class SegmentIn(BaseModel):
    speaker: Literal["employee", "client", "unknown"]
    text: str
    offset_ms: int
    speaker_name: str | None = Field(default=None, max_length=120)   # meetings: who said it


class BotComplete(BaseModel):
    segments: list[SegmentIn]
    voicemail: bool = False


@app.post("/internal/calls/{call_id}/complete", dependencies=[InternalOnly])
async def bot_complete(call_id: str, body: BotComplete):
    """The bot posts the final transcript for one employee's view of the call; we extract and store."""
    call = await db.get("calls", id=call_id)
    group = bool((call or {}).get("group_call"))
    if group and call and not call.get("answered_at"):
        # Someone invited to a meeting who never joined gets nothing from it.
        raise HTTPException(409, "this person never joined the meeting")
    # In a meeting several people are "the other side": keep who said each line, so the AI can
    # tell Tunde's promise from Bisi's.
    segments = [Segment(speaker=s.speaker, offset_ms=s.offset_ms,
                        text=f"[{s.speaker_name}] {s.text}" if group and s.speaker == "client" and s.speaker_name else s.text)
                for s in body.segments]
    return await process_transcript(call_id, segments, body.voicemail)


class MeetingSegmentIn(BaseModel):
    user_id: str | None = Field(default=None, max_length=64)      # who said it (None: unknown)
    name: str | None = Field(default=None, max_length=120)
    text: str
    offset_ms: int
    present: list[str] = Field(default_factory=list)              # who was in the meeting then


class MeetingParticipantIn(BaseModel):
    user_id: str = Field(max_length=64)
    call_id: str = Field(max_length=64)


class MeetingComplete(BaseModel):
    segments: list[MeetingSegmentIn]
    participants: list[MeetingParticipantIn]


def _norm(t: str) -> str:
    return " ".join("".join(ch.lower() if ch.isalnum() else " " for ch in t).split())


def _speaker_of(quote: str, offset: int | None, segs: list[MeetingSegmentIn]) -> MeetingSegmentIn | None:
    """The line a commitment's quote comes from (the closest match in time if it appears twice)."""
    q = _norm(quote)
    if not q:
        return None
    hits = [s for s in segs if q in _norm(s.text) or (len(_norm(s.text)) > 12 and _norm(s.text) in q)]
    if not hits:
        words = set(q.split())
        scored = [(len(words & set(_norm(s.text).split())) / max(1, len(words)), s) for s in segs]
        best = max(scored, key=lambda x: x[0], default=(0, None))
        hits = [best[1]] if best[0] >= .6 else []
    if not hits:
        return None
    return min(hits, key=lambda s: abs(s.offset_ms - (offset if offset is not None else s.offset_ms)))


@app.post("/internal/meetings/{call_id}/complete", dependencies=[InternalOnly])
async def meeting_complete(call_id: str, body: MeetingComplete):
    """A meeting's transcript, read ONCE, then shared out: everyone who took part gets the same
    commitments, each from their own side (their own promises as "I promised", the others' as
    "they promised"), and only for what was said while they were there. Who promised is taken
    from the transcript line the promise was said in, not guessed per person, so the copies
    always agree."""
    legs = []
    for p in body.participants:
        leg = await db.get("calls", id=p.call_id)
        if leg and leg["user_id"] == p.user_id and leg.get("group_call") and is_recorded(leg) and leg.get("answered_at"):
            legs.append(leg)
    if not legs or not body.segments:
        for leg in legs:
            await db.update("calls", {"processing": "done", "summary": "Nothing was said in this meeting."}, id=leg["id"])
        return {"participants": len(legs), "commitments": 0}
    for leg in legs:
        await db.update("calls", {"processing": "processing"}, id=leg["id"])

    # Read it once, from the point of view of one participant (the host when they track it).
    view = next((l for l in legs if l["direction"] == "outbound"), legs[0])
    me = view["user_id"]
    names = {s.user_id: s.name for s in body.segments if s.user_id and s.name}
    neutral = [Segment(speaker="employee" if s.user_id == me else "client", offset_ms=s.offset_ms,
                       text=s.text if s.user_id == me else f"[{s.name or 'Someone'}] {s.text}")
               for s in body.segments]
    neutral = merge_fragments(neutral)
    org = (await db.get("organizations", id=view["org_id"]) if view.get("org_id") else None) or {}
    try:
        result = await extract(neutral, parse_dt(view.get("answered_at") or view["started_at"]),
                               tz=org.get("timezone", "Africa/Lagos"), employee_name=await name_of(me),
                               client_name="the other people in the meeting", medium="meeting",
                               personal=view.get("mode") == "personal")
    except Exception:
        for leg in legs:
            await db.update("calls", {"processing": "failed"}, id=leg["id"])
        raise

    findings = []
    for c in result.commitments:
        line = _speaker_of(c.quote, c.quote_offset_ms, body.segments)
        promiser = line.user_id if line and line.user_id else (me if c.owner == "employee" else None)
        others = {s.user_id for s in body.segments if s.user_id and s.user_id != me}
        if promiser is None and c.owner == "client" and len(others) == 1:
            promiser = next(iter(others))     # only one other person spoke: it was them
        present = set(line.present) if line and line.present else None
        findings.append((c, promiser, present))

    created_total = 0
    for leg in legs:
        uid = leg["user_id"]
        for old in await db.select("commitments", call_id=leg["id"], status="pending_review"):
            await db.delete("commitment_events", commitment_id=old["id"])
            await db.delete("commitments", id=old["id"])
        await db.delete("transcript_segments", call_id=leg["id"])
        if leg.get("mode") == "corporate":
            # Work: keep the transcript (labelled from this person's side) for the company record.
            mine = [{"call_id": leg["id"], "speaker": "employee" if s.user_id == uid else "client",
                     "text": s.text if s.user_id == uid else f"[{s.name or 'Someone'}] {s.text}", "offset_ms": s.offset_ms}
                    for s in body.segments if not s.present or uid in s.present]
            if mine:
                await db.insert("transcript_segments", mine)
        created = []
        for c, promiser, present in findings:
            if present is not None and uid not in present:
                continue   # said before they joined or after they left
            due_at = c.due_at
            try:
                due_at = valid_iso(due_at)
            except HTTPException:
                due_at = None
            title = c.title
            first = (names.get(promiser) or "").split(" ")[0]
            if promiser == uid and first and title.lower().startswith(first.lower() + " to "):
                title = title[len(first) + 4:].strip().capitalize()   # "Stella to send money" -> "Send money" for Stella
            created.append(await _new_commitment(
                {**leg, "counterpart_name": (names.get(promiser) if promiser and promiser != uid else leg.get("counterpart_name"))},
                title=title[:200], detail=c.detail, quote=c.quote, quote_offset_ms=c.quote_offset_ms,
                due_at=due_at, due_text=c.due_text, category=c.category if c.category in CATEGORIES else "other",
                priority=c.priority, confidence=max(0.0, min(1.0, float(c.confidence))),
                owner="employee" if promiser == uid else "client", status="pending_review"))
            await _event(created[-1]["id"], None, "created", {"title": created[-1]["title"], "source": "ai"})
        await db.update("calls", {"processing": "done", "summary": result.summary, "sentiment": result.sentiment}, id=leg["id"])
        if created:
            await pusher.send(await device_tokens(uid), data={"type": "review_call", "call_id": leg["id"]},
                              title=f"{len(created)} commitment{'s' if len(created) != 1 else ''} from your meeting",
                              body="Tap to review and approve.")
        created_total += len(created)
    return {"participants": len(legs), "commitments": created_total}


async def process_transcript(call_id: str, segments: list[Segment], voicemail: bool = False) -> dict:
    call = await db.get("calls", id=call_id)
    if not call or not is_recorded(call):
        raise HTTPException(404, "recorded call not found")
    await db.update("calls", {"processing": "processing"}, id=call_id)
    org = (await db.get("organizations", id=call["org_id"]) if call.get("org_id") else None) or {}
    segments = merge_fragments(segments)   # re-join sentences split by live speech-to-text
    await db.delete("transcript_segments", call_id=call_id)
    if segments:
        await db.insert("transcript_segments", [{"call_id": call_id, "speaker": s.speaker, "text": s.text,
                                                 "offset_ms": s.offset_ms} for s in segments])
    try:
        result = await extract(segments, parse_dt(call.get("answered_at") or call["started_at"]),
                               tz=org.get("timezone", "Africa/Lagos"),
                               employee_name=await name_of(call["user_id"]),
                               client_name=("the other people in the meeting" if call.get("group_call")
                                            else call.get("counterpart_name") or "the client"),
                               medium="meeting" if call.get("group_call") else "call",
                               flags=[int(f) for f in (call.get("flags") or [])],
                               voicemail=voicemail, personal=call.get("mode") == "personal")
    except Exception:
        await db.update("calls", {"processing": "failed"}, id=call_id)
        raise
    # Idempotent: a retried bot post replaces the AI findings nobody has reviewed yet.
    for old in await db.select("commitments", call_id=call_id, status="pending_review"):
        await db.delete("commitment_events", commitment_id=old["id"])
        await db.delete("commitments", id=old["id"])
    if call["mode"] == "personal":
        # Personal calls are only transcribed temporarily, to find the commitments.
        await db.delete("transcript_segments", call_id=call_id)
    peers = await _peer_commitments(call)
    created = []
    for c in result.commitments:
        due_at = c.due_at
        try:
            due_at = valid_iso(due_at)
        except HTTPException:
            due_at = None
        # Both people on the call heard the same words: they get the same deadline.
        if (twin := _same_words(c.quote, peers)) and twin.get("due_at"):
            due_at = twin["due_at"]
        created.append(await _new_commitment(
            call, title=c.title[:200], detail=c.detail, quote=c.quote, quote_offset_ms=c.quote_offset_ms,
            due_at=due_at, due_text=c.due_text, category=c.category if c.category in CATEGORIES else "other",
            priority=c.priority, confidence=max(0.0, min(1.0, float(c.confidence))), owner=c.owner,
            # Low-confidence items wait for the employee; clear promises go live immediately.
            # Everything starts in review; the scheduler auto-publishes confident items the
            # employee hasn't reviewed within 24h so management is never left blind.
            status="pending_review",
        ))
        await _event(created[-1]["id"], None, "created", {"title": created[-1]["title"], "source": "ai"})
    summary = ("Voicemail: " if voicemail else "") + result.summary
    await db.update("calls", {"processing": "done", "summary": summary, "sentiment": result.sentiment,
                              "employee_talk_ratio": result.employee_talk_ratio}, id=call_id)
    # Nudge the employee to review on their phone.
    if created:
        await pusher.send(await device_tokens(call["user_id"]), data={"type": "review_call", "call_id": call_id},
                          title=f"{len(created)} commitment{'s' if len(created) != 1 else ''} from your call",
                          body=f"With {call.get('counterpart_name') or 'client'} — tap to confirm.")
    return {"call_id": call_id, "commitments": created, "summary": summary, "sentiment": result.sentiment}


async def _peer_commitments(call: dict) -> list[dict]:
    """What the other person's copy of this same call found (two-person app calls)."""
    if call.get("group_call") or not call.get("daily_room"):
        return []
    out = []
    for leg in await db.select("calls", daily_room=call["daily_room"]):
        if leg["id"] != call["id"] and leg.get("user_id") != call.get("user_id"):
            out += [k for k in await db.select("commitments", call_id=leg["id"]) if k.get("status") != "cancelled"]
    return out


def _same_words(quote: str | None, others: list[dict]) -> dict | None:
    q = _norm(quote or "")
    if len(q) < 8:
        return None
    best = max(others, key=lambda k: difflib.SequenceMatcher(None, q, _norm(k.get("quote") or "")).ratio(), default=None)
    if best and difflib.SequenceMatcher(None, q, _norm(best.get("quote") or "")).ratio() >= 0.8:
        return best
    return None


async def _new_commitment(call: dict, *, title: str, status: str, confirmed: bool = False, **kw) -> dict:
    contact = await db.get("contacts", id=call["contact_id"]) if call.get("contact_id") else None
    row = {
        # Personal calls: no org / membership; the commitment belongs to the user alone.
        "org_id": call.get("org_id"), "call_id": call["id"], "membership_id": call.get("membership_id"),
        "user_id": call["user_id"],
        "contact_id": call.get("contact_id"), "client_name": (contact or {}).get("company") or call.get("counterpart_name"),
        "title": title, "status": status, "confirmed_by_employee": confirmed,
        "source": "meeting" if call.get("group_call") else "call",
        "owner": kw.pop("owner", "employee"), **{k: v for k, v in kw.items() if v is not None},
    }
    return (await db.insert("commitments", row))[0]


async def _event(commitment_id: str, actor: str | None, kind: str, payload: dict) -> None:
    await db.insert("commitment_events", {"commitment_id": commitment_id, "actor_id": actor, "kind": kind,
                                          "payload": payload, "created_at": now_iso()})


# ========================================================= commitments =====
async def commitment_for(user_id: str, cid: str) -> tuple[dict, dict | None]:
    """The commitment if this user may see it: their own personal one, or a work one in their
    visible team (in Work mode). Returns (row, membership-or-None)."""
    row = await db.get("commitments", id=cid)
    if row and row.get("org_id") is None:
        if row.get("user_id") == user_id:
            return row, None
        raise HTTPException(404)
    m = await require_membership(user_id)
    if not row or row["membership_id"] not in await visible_member_ids(m):
        raise HTTPException(404)
    return row, m


@app.get("/v1/commitments")
async def list_commitments(user_id: str = CurrentUser, scope: Literal["mine", "team"] = "mine",
                           status: str | None = None, member_id: str | None = None):
    m = await active_membership(user_id)
    if m is None:
        # Personal mode: the user's own commitments from personal calls (never a team view).
        if scope == "team":
            raise HTTPException(403, "switch to corporate mode first")
        rows = [r for r in await db.select("commitments", user_id=user_id) if r.get("org_id") is None]
        if status:
            rows = [r for r in rows if r["status"] in set(status.split(","))]
        me_name = await name_of(user_id)
        for r in rows:
            r["employee_name"] = me_name
        far = utcnow() + timedelta(days=3650)
        rank = {"pending_review": 0, "missed": 1, "open": 2, "in_progress": 2, "disputed": 3, "fulfilled": 5, "cancelled": 6}
        rows.sort(key=lambda r: (rank.get(r["status"], 4), parse_dt(r.get("due_at")) or far))
        return await _add_actions(rows, user_id)
    if scope == "mine":
        ids = {m["id"]}
    else:
        ids = await visible_member_ids(m)
        if member_id:
            ids &= {member_id}
    rows = await db.select("commitments", org_id=m["org_id"], in_={"membership_id": list(ids)})
    if status:
        wanted = set(status.split(","))
        rows = [r for r in rows if r["status"] in wanted]
    members = await db.select("memberships", org_id=m["org_id"])
    uids = [x["user_id"] for x in members if x.get("user_id")]
    profs = {p["id"]: p.get("full_name") for p in (await db.select("profiles", in_={"id": uids}) if uids else [])}
    names = {x["id"]: profs.get(x.get("user_id")) or x.get("full_name") or "Unknown" for x in members}
    for r in rows:
        r["employee_name"] = names.get(r["membership_id"])
    now = utcnow()
    rank = {"pending_review": 0, "missed": 1, "open": 2, "in_progress": 2, "disputed": 3, "fulfilled": 5, "cancelled": 6}
    rows.sort(key=lambda r: (rank.get(r["status"], 4), parse_dt(r.get("due_at")) or now + timedelta(days=3650)))
    return await _add_actions(rows, user_id) if scope == "mine" else rows


class CommitmentPatch(BaseModel):
    status: Literal["open", "in_progress", "fulfilled", "missed", "disputed", "cancelled"] | None = None
    title: str | None = Field(default=None, min_length=1, max_length=200)
    due_at: str | None = None
    note: str | None = Field(default=None, max_length=2000)
    # How hard the app reminds: low = quiet notification, medium = alarm beep, high = rings like a call.
    priority: Literal["low", "medium", "high"] | None = None


@app.patch("/v1/commitments/{cid}")
async def update_commitment(cid: str, body: CommitmentPatch, user_id: str = CurrentUser):
    row, _m = await commitment_for(user_id, cid)
    patch = body.model_dump(exclude_none=True, exclude={"note"})
    if body.due_at:
        patch["due_at"] = valid_iso(body.due_at)
    if body.status == "fulfilled":
        patch["completed_at"] = now_iso()
    if row["status"] == "pending_review" and body.status == "open":
        # Confirmed from the commitment itself (chat findings have no call review screen). Only
        # the person it belongs to confirms it as theirs; a manager publishing it doesn't.
        owner_user = row.get("user_id") or ((await db.get("memberships", id=row.get("membership_id")) or {})
                                            .get("user_id") if row.get("membership_id") else None)
        if owner_user == user_id:
            patch["confirmed_by_employee"] = True
        await _event(cid, user_id, "confirmed", {"by_manager": owner_user != user_id})
    elif body.status and body.status != row["status"]:
        await _event(cid, user_id, "status_changed", {"from": row["status"], "to": body.status, "note": body.note})
    if body.due_at and body.due_at != row.get("due_at"):
        await _event(cid, user_id, "due_changed", {"from": row.get("due_at"), "to": body.due_at})
    if body.priority and body.priority != row.get("priority"):
        await _event(cid, user_id, "priority_changed", {"from": row.get("priority"), "to": body.priority})
    if patch:
        row = (await db.update("commitments", patch, id=cid))[0]
    if body.status in ("fulfilled", "cancelled"):      # kept some other way, or dropped: no call to make
        for s in await db.select("scheduled_calls", commitment_id=cid, status="scheduled"):
            await _cancel_planned(s, user_id)
    if row.get("user_id") == user_id:
        await _add_actions([row], user_id)
    return row


# ====================================== calls made for a commitment ========
# "I'll call you tomorrow at 2" → the app offers to make that call. Once approved, the caller's own
# phone rings at 2 (an alarm on the phone, so it works with the app closed); answering it starts an
# ordinary call to the other person, who was told beforehand and could accept or suggest a time.
_LATE_GRACE = timedelta(minutes=15)      # connected at 14:03 for "at 14:00" is on time


async def _call_people(rows: list[dict], user_id: str) -> dict[str, dict]:
    """Commitment id → who to call ({name, user_id} or {name, phone}), for the promises to call that
    are clear enough. One query per table, however many commitments there are."""
    said = {r["id"]: who for r in rows if (who := actions.call_target(r.get("title") or "")) is not None}
    rows = [r for r in rows if r["id"] in said]
    if not rows:
        return {}

    async def by_id(table: str, key: str) -> dict[str, dict]:
        ids = list({r[key] for r in rows if r.get(key)})
        return {x["id"]: x for x in (await db.select(table, in_={"id": ids}) if ids else [])}

    calls = await by_id("calls", "call_id")
    convs = await by_id("conversations", "conversation_id")
    contacts = await by_id("contacts", "contact_id")
    rooms = list({c["daily_room"] for c in calls.values() if c.get("group_call") and c.get("daily_room")})
    legs = await db.select("calls", in_={"daily_room": rooms}) if rooms else []
    others: dict[str, list[str]] = {}
    for r in rows:
        call, conv = calls.get(r.get("call_id")), convs.get(r.get("conversation_id"))
        if call and call.get("group_call"):
            ids = {leg["user_id"] for leg in legs if leg["daily_room"] == call["daily_room"]}
        elif call:
            ids = {call.get("counterpart_user_id")}
        elif conv:
            ids = {conv["user_a"], conv["user_b"]}
        else:
            ids = set()
        others[r["id"]] = sorted(i for i in ids if i and i != user_id)
    uids = list({i for ids in others.values() for i in ids})
    names = {p["id"]: p.get("full_name") or "Commit Call user"
             for p in (await db.select("profiles", in_={"id": uids}) if uids else [])}

    def reachable(c: dict, name: str) -> bool:
        return (actions.same_person(name, c.get("name") or "") and c.get("app_user_id") != user_id
                and bool(c.get("app_user_id") or c.get("phone_e164")))

    out: dict[str, dict] = {}
    for r in rows:
        who, people = said[r["id"]], [i for i in others[r["id"]] if i in names]
        # The other person may be known to the user (and so to the AI) under another name.
        known_as = r.get("client_name") or ""
        if len(people) == 1 and (not who or actions.same_person(who, names[people[0]])
                                 or actions.same_person(who, known_as)):
            out[r["id"]] = {"name": names[people[0]], "user_id": people[0]}
            continue
        hits = [i for i in people if who and actions.same_person(who, names[i])]
        if hits:
            if len(hits) == 1:      # two Stellas in one meeting: we can't tell, so no offer
                out[r["id"]] = {"name": names[hits[0]], "user_id": hits[0]}
            continue
        call, contact = calls.get(r.get("call_id")), contacts.get(r.get("contact_id"))
        if call and not people and not call.get("group_call") and (
                not who or actions.same_person(who, call.get("counterpart_name") or "")):
            phone = call.get("counterpart_number") or (contact or {}).get("phone_e164")
            if phone:      # an ordinary phone call: their number, dialled from the user's own line
                out[r["id"]] = {"name": call.get("counterpart_name") or phone, "phone": phone}
            continue
        # Somebody else by name, or a commitment typed in by hand: only if exactly one contact fits.
        name = who or (known_as if r.get("source") == "manual" else "")
        if not name:
            continue
        found = await db.select("contacts", owner_id=user_id, org_id=None, contains={"name": name}, limit=20)
        if r.get("org_id"):
            found += await db.select("contacts", org_id=r["org_id"], contains={"name": name}, limit=20)
        unique = {c.get("app_user_id") or c["phone_e164"]: c for c in found if reachable(c, name)}
        if len(unique) == 1:
            c = next(iter(unique.values()))
            out[r["id"]] = {"name": c["name"], **({"user_id": c["app_user_id"]} if c.get("app_user_id")
                                                  else {"phone": c["phone_e164"]})}
    return out


async def _add_actions(rows: list[dict], user_id: str) -> list[dict]:
    """Attach ``action`` to the user's own promises to call: who, when, and the call if approved."""
    mine = [r for r in rows if r.get("owner") != "client" and r.get("user_id") == user_id
            and r["status"] in ("pending_review", "open", "in_progress", "missed")]
    people = await _call_people(mine, user_id)
    if not people:
        return rows
    live = {s["commitment_id"]: s for s in
            await db.select("scheduled_calls", status="scheduled", in_={"commitment_id": list(people)})}
    for r in mine:
        who = people.get(r["id"])
        if not who:
            continue
        due, sched = parse_dt(r.get("due_at")), live.get(r["id"])
        r["action"] = {
            "type": "call", "name": who["name"], "user_id": who.get("user_id"), "phone": who.get("phone"),
            "video": bool(who.get("user_id")) and actions.is_video(r["title"]),
            # Only a time that was really said, and is still ahead. Otherwise the app asks for one.
            "at": r["due_at"] if due and due > utcnow() and actions.exact_time(r, ZoneInfo("Africa/Lagos")) else None,
            "scheduled": await _planned_view(sched, user_id) if sched else None,
        }
    return rows


async def _planned_view(s: dict, user_id: str) -> dict:
    """A planned call as one side sees it. The person being called sees who and when, never the
    commitment (it's the caller's own, and may be their company's)."""
    out = s["from_user"] == user_id
    return {"id": s["id"], "outgoing": out, "commitment_id": s["commitment_id"] if out else None,
            "name": s["to_name"] if out else await name_of(s["from_user"]),
            "user_id": s.get("to_user") if out else s["from_user"], "phone": s.get("phone") if out else None,
            "at": s["at"], "video": bool(s.get("video")), "status": s["status"], "response": s["response"],
            "suggested_at": s.get("suggested_at"), "updated_at": s.get("updated_at") or s.get("created_at"),
            "meeting": bool(s.get("meeting")), "appointment_id": s.get("appointment_id")}


async def _tell(s: dict, to: str | None, title: str) -> None:
    """Push to the other side (phones without push see it at the app's next check)."""
    if to:
        await pusher.send(await device_tokens(to), data={"type": "scheduled_call", "id": s["id"]}, title=title,
                          body="Open Commit Call to see the time.", tag=f"planned-{s['id']}")


async def _planned_call(sid: str | None, user_id: str, callee: str | None) -> dict | None:
    if not sid:
        return None
    s = await db.get("scheduled_calls", id=sid)
    if not s or s["from_user"] != user_id or s["status"] != "scheduled" or s.get("to_user") != callee:
        return None       # cancelled or changed meanwhile: it's then simply an ordinary call
    return s


async def _planned_call_kept(call_id: str) -> None:
    """The planned call was answered: the promise is kept."""
    for s in await db.select("scheduled_calls", call_id=call_id, status="scheduled"):
        await db.update("scheduled_calls", {"status": "done", "updated_at": now_iso()}, id=s["id"])
        if not s.get("commitment_id"):
            continue                                       # a booked call: no promise to mark kept
        c = await db.get("commitments", id=s["commitment_id"])
        if not c or c["status"] in ("fulfilled", "cancelled"):
            continue
        now, due = utcnow(), parse_dt(c.get("due_at"))
        done = due if due and due < now <= due + _LATE_GRACE else now
        await db.update("commitments", {"status": "fulfilled", "completed_at": done.isoformat()}, id=c["id"])
        await _event(c["id"], s["from_user"], "status_changed",
                     {"from": c["status"], "to": "fulfilled", "reason": "call made"})


async def _cancel_planned(s: dict, user_id: str) -> None:
    await db.update("scheduled_calls", {"status": "cancelled", "updated_at": now_iso()}, id=s["id"])
    await booking.planned_call_cancelled(s, user_id)
    if s["response"] != "declined":
        await _tell(s, s.get("to_user"), f"{await name_of(s['from_user'])} cancelled the planned call")


def _call_time(value: str) -> str:
    at = valid_iso(value)
    when = parse_dt(at)
    if when < utcnow() - timedelta(minutes=1):
        raise HTTPException(422, "That time has already passed. Pick a later one.")
    if when > utcnow() + timedelta(days=366):
        raise HTTPException(422, "Pick a time within the next year.")
    return at


async def _move_commitment(cid: str, user_id: str, at: str) -> None:
    """The promise's deadline follows the call's time (and a missed one is live again)."""
    c = await db.get("commitments", id=cid)
    if not c:
        return
    patch: dict = {}
    if parse_dt(c.get("due_at")) != parse_dt(at):
        patch["due_at"] = at
        await _event(cid, user_id, "due_changed", {"from": c.get("due_at"), "to": at})
    if c["status"] == "missed":
        patch["status"] = "open"
        await _event(cid, user_id, "status_changed", {"from": "missed", "to": "open"})
    if patch:
        await db.update("commitments", patch, id=cid)


class PlanCall(BaseModel):
    at: str = Field(max_length=40)
    video: bool = False


@app.post("/v1/commitments/{cid}/call")
async def plan_call(cid: str, body: PlanCall, user_id: str = CurrentUser):
    """Approve: Commit Call makes this call at that time. Approving it again changes it."""
    row = await db.get("commitments", id=cid)
    if not row or row.get("user_id") != user_id:
        raise HTTPException(404, "commitment not found")       # only the person who promised
    if row["status"] in ("fulfilled", "cancelled") or row.get("owner") == "client":
        raise HTTPException(409, "There's no call to make for this commitment any more.")
    at = _call_time(body.at)
    who = (await _call_people([row], user_id)).get(cid)
    if not who:
        raise HTTPException(422, "Commit Call can't tell who this call is to.")
    to = who.get("user_id")
    if to and await db.get("chat_blocks", blocker=to, blocked=user_id):
        raise HTTPException(409, f"{who['name']} can't be called right now.")
    if row["status"] == "pending_review":
        await db.update("commitments", {"status": "open", "confirmed_by_employee": True}, id=cid)
        await _event(cid, user_id, "confirmed", {})
    await _move_commitment(cid, user_id, at)
    patch = {"at": at, "video": body.video and bool(to), "to_user": to, "to_name": who["name"],
             "phone": who.get("phone"), "response": "pending", "suggested_at": None, "updated_at": now_iso()}
    old = next(iter(await db.select("scheduled_calls", commitment_id=cid, status="scheduled")), None)
    unchanged = False
    if old:
        if old.get("suggested_at") and parse_dt(old["suggested_at"]) == parse_dt(at):
            patch["response"] = "accepted"                     # their own suggestion: nothing left to ask
        elif parse_dt(old["at"]) == parse_dt(at) and old.get("to_user") == to:
            patch["response"], patch["suggested_at"], unchanged = old["response"], old.get("suggested_at"), True
        s = (await db.update("scheduled_calls", patch, id=old["id"]))[0]
    else:
        s = (await db.insert("scheduled_calls", {"commitment_id": cid, "from_user": user_id, **patch}))[0]
    if not unchanged:
        me = await name_of(user_id)
        await _tell(s, to, f"{me} will call you at the time you suggested" if patch["response"] == "accepted"
                    else f"{me} plans to call you")
    return await _planned_view(s, user_id)


@app.get("/v1/scheduled-calls")
async def planned_calls(user_id: str = CurrentUser):
    """Calls planned with me, both ways and in any mode; plus ones cancelled in the last day, so the
    other phone can say so. Ones whose time passed long ago are left out."""
    now = utcnow()
    rows = await db.select("scheduled_calls", from_user=user_id, order="updated_at", desc=True, limit=100)
    rows += await db.select("scheduled_calls", to_user=user_id, order="updated_at", desc=True, limit=100)

    def shown(s: dict) -> bool:
        if s["status"] == "scheduled":
            return parse_dt(s["at"]) > now - timedelta(hours=12)
        return (s["status"] == "cancelled" and s["from_user"] != user_id and s["response"] != "declined"
                and parse_dt(s["at"]) > now and parse_dt(s["updated_at"]) > now - timedelta(days=1))

    return [await _planned_view(s, user_id) for s in sorted(filter(shown, rows), key=lambda s: parse_dt(s["at"]))]


class PlannedPatch(BaseModel):
    # The person being called answers:
    response: Literal["accepted", "suggested", "declined"] | None = None
    suggested_at: str | None = Field(default=None, max_length=40)
    # The caller:
    cancel: bool = False
    delay_minutes: int | None = Field(default=None, ge=1, le=60)      # "Snooze" when their phone rings
    dialled: bool = False                                              # opened in the phone's own dialler


@app.patch("/v1/scheduled-calls/{sid}")
async def change_planned_call(sid: str, body: PlannedPatch, user_id: str = CurrentUser):
    s = await db.get("scheduled_calls", id=sid)
    if not s or user_id not in (s["from_user"], s.get("to_user")):
        raise HTTPException(404, "planned call not found")
    if s["status"] != "scheduled":
        raise HTTPException(409, "This call has already been made or cancelled.")
    me, patch = await name_of(user_id), {"updated_at": now_iso()}
    if user_id == s["from_user"]:
        if body.cancel:
            await _cancel_planned(s, user_id)
            return await _planned_view(await db.get("scheduled_calls", id=sid), user_id)
        if body.dialled and not s.get("to_user"):
            patch["status"] = "done"
        elif body.delay_minutes:
            # From now, not from the planned time: they press it while the phone is ringing.
            patch["at"] = (utcnow() + timedelta(minutes=body.delay_minutes)).isoformat()
            if s.get("commitment_id"):
                await _move_commitment(s["commitment_id"], user_id, patch["at"])
        else:
            raise HTTPException(422, "nothing to change")
        s = (await db.update("scheduled_calls", patch, id=sid))[0]
        if body.delay_minutes and s["response"] != "declined":
            await _tell(s, s.get("to_user"), f"{me} will call you {body.delay_minutes} minutes later")
        return await _planned_view(s, user_id)
    if not body.response:
        raise HTTPException(422, "accept, suggest another time, or decline")
    patch["response"], patch["suggested_at"] = body.response, None
    if body.response == "suggested":
        if not body.suggested_at:
            raise HTTPException(422, "suggest a time")
        patch["suggested_at"] = _call_time(body.suggested_at)
    s = (await db.update("scheduled_calls", patch, id=sid))[0]
    if body.response == "declined":
        await booking.planned_call_cancelled(s, user_id)
    await _tell(s, s["from_user"], {"accepted": f"{me} is expecting your call",
                                    "suggested": f"{me} suggests another time for your call",
                                    "declined": f"{me} can't take the planned call"}[body.response])
    return await _planned_view(s, user_id)


class CommentBody(BaseModel):
    text: str = Field(min_length=1, max_length=2000)


@app.post("/v1/commitments/{cid}/comments")
async def comment(cid: str, body: CommentBody, user_id: str = CurrentUser):
    await commitment_for(user_id, cid)
    await _event(cid, user_id, "comment", {"text": body.text, "author": await name_of(user_id)})
    return {"ok": True}


@app.post("/v1/commitments/{cid}/nudge")
async def nudge(cid: str, user_id: str = CurrentUser):
    """Manager taps 'Nudge' — the employee gets a push with the exact promise."""
    m = await require_membership(user_id)
    row = await db.get("commitments", id=cid)
    if not row or row["membership_id"] not in await visible_member_ids(m) or row["membership_id"] == m["id"]:
        raise HTTPException(404)
    owner = await db.get("memberships", id=row["membership_id"])
    await pusher.send(await device_tokens(owner["user_id"]), data={"type": "commitment", "commitment_id": cid},
                      title=f"{await name_of(user_id)} is following up",
                      body=f"“{row['title']}” for {row.get('client_name') or 'your client'}")
    await _event(cid, user_id, "nudge", {"by": await name_of(user_id)})
    return {"ok": True}


@app.get("/v1/commitments/{cid}/events")
async def commitment_events(cid: str, user_id: str = CurrentUser):
    await commitment_for(user_id, cid)
    events = await db.select("commitment_events", commitment_id=cid, order="created_at")
    for e in events:
        e["actor_name"] = await name_of(e.get("actor_id")) if e.get("actor_id") else "Commit Call"
    return events


# =========================================================== dashboard =====
@app.get("/v1/dashboard")
async def dashboard(user_id: str = CurrentUser, days: int = Query(30, ge=1, le=365)):
    m = await require_membership(user_id)
    if m["role"] == "employee":
        raise HTTPException(403, "managers only")
    ids = await visible_member_ids(m)
    members = [x for x in await db.select("memberships", org_id=m["org_id"]) if x["id"] in ids]
    rows = [c for c in await db.select("commitments", org_id=m["org_id"], in_={"membership_id": list(ids)})
            if c["owner"] == "employee"]
    calls = [c for c in await db.select("calls", org_id=m["org_id"]) if c.get("membership_id") in ids]
    now, since = utcnow(), utcnow() - timedelta(days=days)

    def due(c):
        return parse_dt(c.get("due_at"))

    def kept_on_time(c):
        done_at = parse_dt(c.get("completed_at"))
        return c["status"] == "fulfilled" and (not due(c) or not done_at or done_at <= due(c))

    live = [c for c in rows if c["status"] in ("open", "in_progress")]
    closed = [c for c in rows if c["status"] in ("fulfilled", "missed") and (due(c) or now) >= since]
    on_time = [c for c in closed if kept_on_time(c)]
    overdue = [c for c in live if due(c) and due(c) < now] + [c for c in rows if c["status"] == "missed" and (due(c) or now) >= since]
    recent_calls = [c for c in calls if c.get("started_at") and parse_dt(c["started_at"]) >= since]

    weeks = []
    for w in range(7, -1, -1):
        start = now - timedelta(days=7 * (w + 1))
        end = now - timedelta(days=7 * w)
        weeks.append({
            "week_start": start.date().isoformat(),
            "made": sum(1 for c in rows if start <= parse_dt(c["created_at"]) < end),
            "kept": sum(1 for c in rows if c["status"] == "fulfilled" and c.get("completed_at")
                        and start <= parse_dt(c["completed_at"]) < end),
            "missed": sum(1 for c in rows if c["status"] == "missed" and due(c) and start <= due(c) < end),
        })

    people = []
    for mem in members:
        mine = [c for c in rows if c["membership_id"] == mem["id"]]
        done = [c for c in mine if c["status"] in ("fulfilled", "missed")]
        kept = [c for c in done if kept_on_time(c)]
        people.append({
            "membership_id": mem["id"], "name": await name_of(mem["user_id"]), "title": mem.get("title"),
            "open": sum(1 for c in mine if c["status"] in ("open", "in_progress")),
            "overdue": sum(1 for c in mine if c["status"] == "missed" or
                           (c["status"] in ("open", "in_progress") and due(c) and due(c) < now)),
            "pending_review": sum(1 for c in mine if c["status"] == "pending_review"),
            "reliability": round(100 * len(kept) / len(done)) if done else None,
            "calls": sum(1 for c in recent_calls if c["membership_id"] == mem["id"]),
        })
    people.sort(key=lambda p: (-(p["overdue"]), p["reliability"] or 0))

    at_risk = sorted(
        [c for c in live if due(c) and due(c) < now + timedelta(hours=48)] +
        [c for c in rows if c["status"] == "missed" and (due(c) or now) >= now - timedelta(days=7)],
        key=lambda c: due(c) or now)
    names = {mem["id"]: next(p["name"] for p in people if p["membership_id"] == mem["id"]) for mem in members}
    for c in at_risk:
        c["employee_name"] = names.get(c["membership_id"])

    return {
        "range_days": days,
        "kpis": {
            "open": len(live),
            "due_this_week": sum(1 for c in live if due(c) and now <= due(c) < now + timedelta(days=7)),
            "overdue": len(overdue),
            "pending_review": sum(1 for c in rows if c["status"] == "pending_review"),
            "on_time_rate": round(100 * len(on_time) / len(closed)) if closed else None,
            "calls": len(recent_calls),
            "commitments_per_call": round(sum(1 for c in rows if c.get("call_id") and parse_dt(c["created_at"]) >= since)
                                          / max(1, len(recent_calls)), 1),
            "off_duty_attempts": sum(1 for c in recent_calls if c["status"] == "off_duty"),
        },
        "trend": weeks,
        "by_category": Counter(c["category"] for c in live),
        "people": people,
        "at_risk": at_risk[:15],
        "attention_calls": [c for c in sorted(recent_calls, key=lambda c: c["started_at"], reverse=True)
                            if c.get("sentiment") in ("negative", "mixed")][:5],
    }


# =============================================================== dev =======
@app.post("/dev/calls/{call_id}/simulate")
async def simulate(call_id: str, user_id: str = CurrentUser):
    """Feed the sample Bello Foods transcript through extraction (no Daily needed)."""
    if not settings.dev_auth:
        raise HTTPException(404)
    from .seed import DEMO_TRANSCRIPT

    call = await db.get("calls", id=call_id)
    if not call or call["user_id"] != user_id:
        raise HTTPException(404)
    if not call.get("answered_at"):
        await db.update("calls", {"answered_at": call["started_at"], "status": "completed", "ended_at": now_iso()}, id=call_id)
    segs = [Segment(sp, text, i * 21000) for i, (sp, text) in enumerate(DEMO_TRANSCRIPT)]
    return await process_transcript(call_id, segs)


# Booking calls on calendars, and minutes / billing (they use the helpers above).
from . import billing, booking  # noqa: E402

app.include_router(booking.router)
app.include_router(billing.router)
