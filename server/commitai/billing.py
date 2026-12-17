"""Minutes and billing.

* Everyone gets FREE_MINUTES_PER_USER free minutes a month, paid for by Daily's 10,000 free
  participant-minutes. Free use stops for everyone when FREE_POOL_RESERVE of that pool is used,
  so Daily never bills us for free users.
* After that, prepaid minutes: bundles bought with a card through Paystack, and (optionally)
  an automatic top-up from the saved card when the balance runs low.
* The person who places a call (a meeting's host) pays, for each other person's connected time,
  rounded up to the minute. People who are called never pay.
* Everything given or used is a row in ``billing_ledger``; balances are sums of it. Unique keys
  (one row per call leg, one per payment reference) make charging or crediting twice impossible.

Until PAYSTACK_SECRET_KEY is set, usage is counted but nobody is stopped from calling.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import logging
import math
import time as _time
import uuid
from datetime import datetime, timezone

import httpx
from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import HTMLResponse
from pydantic import BaseModel, Field

from .api import CurrentUser, db, device_tokens, name_of, now_iso, parse_dt, pusher, utcnow
from .config import settings

log = logging.getLogger(__name__)
router = APIRouter()
PAYSTACK = "https://api.paystack.co"

DEFAULT_BUNDLES = [
    {"id": "starter", "name": "Starter", "naira": 1000, "minutes": 60},
    {"id": "standard", "name": "Standard", "naira": 2500, "minutes": 170},
    {"id": "plus", "name": "Plus", "naira": 5000, "minutes": 380},
]


def bundles() -> list[dict]:
    if settings.billing_bundles.strip():
        try:
            out = [{"id": str(b["id"]), "name": str(b["name"]), "naira": int(b["naira"]), "minutes": int(b["minutes"])}
                   for b in json.loads(settings.billing_bundles)]
            if out:
                return out
        except (ValueError, KeyError, TypeError):
            log.error("BILLING_BUNDLES is not valid JSON; using the defaults")
    return DEFAULT_BUNDLES


def enforced() -> bool:
    return bool(settings.paystack_secret_key)


def month_of(when: datetime | None = None) -> str:
    return (when or utcnow()).astimezone(timezone.utc).strftime("%Y-%m")


def _next_month(m: str) -> str:
    y, mo = map(int, m.split("-"))
    return f"{y + mo // 12}-{mo % 12 + 1:02d}-01"


# ------------------------------------------------------------------ balances ---
async def balance(user_id: str) -> dict:
    rows = await db.select("billing_ledger", user_id=user_id)
    month = month_of()
    free_used = -sum(r.get("free_seconds") or 0 for r in rows if r.get("month") == month and r["kind"] == "call")
    allowance = settings.free_minutes_per_user * 60
    return {
        "free_allowance_s": allowance,
        "free_left_s": max(0, allowance - free_used),
        "paid_s": sum(r.get("paid_seconds") or 0 for r in rows),
    }


_pool_cache: tuple[float, str, int] | None = None


async def pool_used(fresh: bool = False) -> int:
    """Daily participant-seconds used by free minutes this month (cached for a minute)."""
    global _pool_cache
    month = month_of()
    if not fresh and _pool_cache and _pool_cache[1] == month and _time.monotonic() - _pool_cache[0] < 60:
        return _pool_cache[2]
    used = sum(r.get("pool_seconds") or 0 for r in await db.select("billing_ledger", kind="call", month=month))
    _pool_cache = (_time.monotonic(), month, used)
    return used


async def pool_open() -> bool:
    return await pool_used() < settings.free_pool_minutes * 60 * settings.free_pool_reserve


async def require_minutes(user_id: str) -> None:
    """Before a call or meeting starts: the caller must have minutes left."""
    if not enforced():
        return
    b = await balance(user_id)
    if b["paid_s"] > 0 or (b["free_left_s"] > 0 and await pool_open()):
        return
    raise HTTPException(402, "You've used your free minutes for this month. Top up to keep calling."
                        if b["free_left_s"] <= 0 else
                        "This month's free minutes have run out for everyone. Top up to keep calling.")


# ------------------------------------------------------------------- charging ---
async def settle_room(room: str | None) -> None:
    """Charge for every answered, finished leg of a call or meeting. Safe to call repeatedly."""
    if not room:
        return
    try:
        legs = await db.select("calls", daily_room=room)
        payer = next((c for c in legs if c["direction"] == "outbound" and c.get("channel", "app") == "app"), None)
        if not payer:
            return
        group = bool(payer.get("group_call"))
        for leg in legs:
            if leg["direction"] != "inbound" or leg.get("user_id") == payer["user_id"]:
                continue
            start, end = parse_dt(leg.get("answered_at")), parse_dt(leg.get("ended_at"))
            if not start or not end or end <= start:
                continue
            await _charge(payer, leg, (end - start).total_seconds(), group)
    except Exception:  # noqa: BLE001 - billing must never break ending a call
        log.exception("billing: could not settle room %s", room)


async def _charge(payer: dict, leg: dict, seconds: float, group: bool) -> None:
    if await db.get("billing_ledger", call_id=leg["id"], kind="call"):
        return
    billed = math.ceil(seconds / 60) * 60
    uid = payer["user_id"]
    b = await balance(uid)
    free = min(b["free_left_s"], billed) if await pool_open() else 0
    paid = billed - free
    # What Daily counts: both people (plus the note-taking bot when it listened), per second.
    people = (1 if group else 2) + (1 if leg.get("processing", "not_applicable") != "not_applicable" else 0)
    pool = round(seconds * people * free / billed) if billed else 0
    try:
        await db.insert("billing_ledger", {
            "user_id": uid, "kind": "call", "free_seconds": -free, "paid_seconds": -paid, "pool_seconds": pool,
            "call_id": leg["id"], "month": month_of(parse_dt(leg.get("ended_at"))),
            "note": leg.get("counterpart_name") or await name_of(leg["user_id"])})
    except Exception:  # noqa: BLE001 - the unique key: another worker charged it first
        return
    global _pool_cache
    _pool_cache = None
    if paid:
        await maybe_auto_topup(uid)


# -------------------------------------------------------------------- Paystack ---
async def _paystack(method: str, path: str, **kw) -> dict:
    async with httpx.AsyncClient(timeout=20) as http:
        r = await http.request(method, PAYSTACK + path, headers={"Authorization": f"Bearer {settings.paystack_secret_key}"}, **kw)
    try:
        body = r.json()
    except ValueError:
        body = {}
    if r.status_code >= 400 or not body.get("status"):
        log.warning("Paystack %s %s failed: %s %s", method, path, r.status_code, (body.get("message") or "")[:200])
        raise HTTPException(502, "The payment service isn't answering. Please try again.")
    return body["data"]


def _bundle(bid: str | None) -> dict:
    b = next((x for x in bundles() if x["id"] == bid), None)
    if not b:
        raise HTTPException(422, "Pick one of the bundles.")
    return b


async def _email(user_id: str) -> str:
    p = await db.get("profiles", id=user_id) or {}
    if not p.get("email"):
        raise HTTPException(409, "Add an email address to your account to pay by card.")
    return p["email"]


async def credit(reference: str, data: dict) -> bool:
    """A payment Paystack says succeeded: give the minutes (once) and keep the card if asked."""
    pay = await db.get("payments", reference=reference)
    if not pay:
        return False
    if pay["status"] == "success":
        return True
    if data.get("status") != "success" or int(data.get("amount") or 0) != pay["amount_kobo"] \
            or (data.get("currency") or "NGN") != "NGN":
        await db.update("payments", {"status": "failed"}, reference=reference)
        return False
    try:
        await db.insert("billing_ledger", {
            "user_id": pay["user_id"], "kind": "topup", "paid_seconds": pay["seconds"], "amount_kobo": pay["amount_kobo"],
            "reference": reference, "month": month_of(), "note": next(
                (b["name"] for b in bundles() if b["id"] == pay["bundle"]), pay["bundle"])})
    except Exception:  # noqa: BLE001 - already credited by the webhook / the app's check
        pass
    await db.update("payments", {"status": "success", "paid_at": now_iso()}, reference=reference)
    auth = data.get("authorization") or {}
    meta = data.get("metadata") if isinstance(data.get("metadata"), dict) else {}
    if auth.get("reusable") and auth.get("authorization_code") and (meta.get("save_card") or pay.get("auto")):
        await _save_wallet(pay["user_id"], {
            "card_auth": auth["authorization_code"], "card_brand": (auth.get("card_type") or "card").strip().title(),
            "card_last4": auth.get("last4"), "card_exp": f"{auth.get('exp_month')}/{str(auth.get('exp_year'))[-2:]}",
            "card_email": (data.get("customer") or {}).get("email")})
    return True


async def _save_wallet(user_id: str, patch: dict) -> dict:
    return await db.upsert("wallets", {"user_id": user_id, **patch, "updated_at": now_iso()}, key="user_id")


async def maybe_auto_topup(user_id: str) -> None:
    """Low on prepaid minutes and auto top-up is on: charge the saved card for the chosen bundle."""
    w = await db.get("wallets", user_id=user_id)
    if not enforced() or not w or not w.get("auto_topup") or not w.get("card_auth"):
        return
    if (await balance(user_id))["paid_s"] >= settings.low_balance_minutes * 60:
        return
    recent = [p for p in await db.select("payments", user_id=user_id, auto=True)
              if (utcnow() - parse_dt(p["created_at"])).total_seconds() < 600 and p["status"] != "failed"]
    if recent:
        return                                   # one at a time
    b = next((x for x in bundles() if x["id"] == w.get("auto_bundle")), bundles()[0])
    ref = f"cc_auto_{uuid.uuid4().hex[:20]}"
    await db.insert("payments", {"reference": ref, "user_id": user_id, "bundle": b["id"], "amount_kobo": b["naira"] * 100,
                                 "seconds": b["minutes"] * 60, "auto": True, "created_at": now_iso()})
    try:
        data = await _paystack("POST", "/transaction/charge_authorization", json={
            "email": w.get("card_email") or await _email(user_id), "amount": b["naira"] * 100,
            "authorization_code": w["card_auth"], "reference": ref, "currency": "NGN",
            "metadata": {"user_id": user_id, "bundle": b["id"], "auto": True}})
    except HTTPException:
        data = {}
    if not await credit(ref, data) and data.get("status") not in ("pending", "ongoing", "send_otp"):
        await db.update("payments", {"status": "failed"}, reference=ref)
        await _save_wallet(user_id, {"auto_topup": False})
        await pusher.send(await device_tokens(user_id), data={"type": "billing"}, title="Automatic top-up failed",
                          body="Your card was declined, so auto top-up is off. Top up in the app to keep calling.")


# --------------------------------------------------------------------- routes ---
class TopUp(BaseModel):
    bundle: str = Field(max_length=40)
    save_card: bool = True


class AutoTopUp(BaseModel):
    on: bool
    bundle: str | None = Field(default=None, max_length=40)


@router.get("/v1/billing")
async def billing_summary(user_id: str = CurrentUser):
    b = await balance(user_id)
    w = await db.get("wallets", user_id=user_id) or {}
    history = await db.select("billing_ledger", user_id=user_id, order="created_at", desc=True, limit=30)
    return {
        "enforced": enforced(),
        "free_allowance_minutes": b["free_allowance_s"] // 60,
        "free_left_minutes": b["free_left_s"] // 60,
        "paid_minutes": b["paid_s"] // 60 if b["paid_s"] >= 0 else -math.ceil(-b["paid_s"] / 60),
        "free_paused": not await pool_open(),
        "resets_on": _next_month(month_of()),
        "bundles": bundles(),
        "card": {"brand": w["card_brand"], "last4": w["card_last4"], "exp": w.get("card_exp")} if w.get("card_auth") else None,
        "auto_topup": bool(w.get("auto_topup")) and bool(w.get("card_auth")),
        "auto_bundle": w.get("auto_bundle") or bundles()[0]["id"],
        "low_balance_minutes": settings.low_balance_minutes,
        "history": [{"kind": r["kind"], "at": r["created_at"], "note": r.get("note"),
                     "minutes": round(((r.get("free_seconds") or 0) + (r.get("paid_seconds") or 0)) / 60),
                     "free": bool(r.get("free_seconds")), "naira": (r.get("amount_kobo") or 0) // 100} for r in history],
    }


@router.post("/v1/billing/topup")
async def start_topup(body: TopUp, user_id: str = CurrentUser):
    """Starts a card payment: the app opens the returned page (Paystack's), then checks back."""
    if not enforced():
        raise HTTPException(503, "Payments aren't switched on yet.")
    b = _bundle(body.bundle)
    ref = f"cc_{uuid.uuid4().hex[:24]}"
    await db.insert("payments", {"reference": ref, "user_id": user_id, "bundle": b["id"], "amount_kobo": b["naira"] * 100,
                                 "seconds": b["minutes"] * 60, "created_at": now_iso()})
    data = await _paystack("POST", "/transaction/initialize", json={
        "email": await _email(user_id), "amount": b["naira"] * 100, "currency": "NGN", "reference": ref,
        "callback_url": f"{settings.public_url.rstrip('/')}/billing/return",
        "channels": ["card", "bank", "ussd", "bank_transfer"],
        "metadata": {"user_id": user_id, "bundle": b["id"], "save_card": body.save_card}})
    return {"reference": ref, "authorization_url": data["authorization_url"]}


@router.get("/v1/billing/payments/{reference}")
async def check_payment(reference: str, user_id: str = CurrentUser):
    """Back from the payment page: did it go through? (The webhook usually got there first.)"""
    pay = await db.get("payments", reference=reference)
    if not pay or pay["user_id"] != user_id:
        raise HTTPException(404, "payment not found")
    if pay["status"] == "pending" and enforced():
        data = await _paystack("GET", f"/transaction/verify/{reference}")
        if data.get("status") in ("success", "failed", "abandoned", "reversed"):
            await credit(reference, data)
        pay = await db.get("payments", reference=reference)
    return {"status": pay["status"], "minutes": pay["seconds"] // 60}


@router.post("/v1/billing/auto")
async def set_auto_topup(body: AutoTopUp, user_id: str = CurrentUser):
    w = await db.get("wallets", user_id=user_id) or {}
    if body.on and not w.get("card_auth"):
        raise HTTPException(409, "Top up once with your card (and keep it saved) to switch this on.")
    await _save_wallet(user_id, {"auto_topup": body.on, "auto_bundle": _bundle(body.bundle)["id"] if body.bundle else
                                 w.get("auto_bundle") or bundles()[0]["id"]})
    if body.on:
        await maybe_auto_topup(user_id)
    return await billing_summary(user_id)


@router.delete("/v1/billing/card")
async def forget_card(user_id: str = CurrentUser):
    await _save_wallet(user_id, {"card_auth": None, "card_brand": None, "card_last4": None, "card_exp": None,
                                 "auto_topup": False})
    return await billing_summary(user_id)


@router.post("/webhooks/paystack")
async def paystack_webhook(request: Request):
    raw = await request.body()
    sig = request.headers.get("x-paystack-signature", "")
    want = hmac.new(settings.paystack_secret_key.encode(), raw, hashlib.sha512).hexdigest()
    if not enforced() or not hmac.compare_digest(sig, want):
        raise HTTPException(401, "bad signature")
    event = json.loads(raw or b"{}")
    data = event.get("data") or {}
    if event.get("event") == "charge.success" and data.get("reference"):
        await credit(data["reference"], data)
    return {"ok": True}


@router.get("/billing/return", response_class=HTMLResponse)
async def payment_return():
    """Where Paystack sends the browser after paying."""
    return ("<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'>"
            "<title>Commit Call</title><body style='font-family:sans-serif;text-align:center;padding:48px 20px;"
            "background:#0e1114;color:#e8ecef'><h2>Thank you</h2><p>Go back to Commit Call. "
            "Your minutes appear there in a moment.</p></body>")
