"""Free monthly minutes, then prepaid minutes bought by card (Paystack)."""

import asyncio
import dataclasses
import hashlib
import hmac
import json
from datetime import timedelta

import pytest
from fastapi.testclient import TestClient

from commitai import api, billing
from commitai.api import app, utcnow
from commitai.seed import ADA, CHIDI, TUNDE

SECRET = "sk_test_commitcall"


def H(uid):
    return {"Authorization": f"Bearer dev:{uid}"}


def run(x):
    return asyncio.run(x)


@pytest.fixture()
def c(monkeypatch):
    monkeypatch.setattr(billing, "settings", dataclasses.replace(billing.settings, paystack_secret_key=SECRET,
                                                                  free_minutes_per_user=3))
    billing._pool_cache = None
    with TestClient(app) as client:
        for u in (ADA, CHIDI, TUNDE):
            client.post("/v1/presence", headers=H(u), json={"mode": "personal"})
            run(api.db.delete("billing_ledger", user_id=u))
        run(api.db.update("profiles", {"email": "ada@example.com"}, id=ADA))
        yield client


def talk(c, caller, callee, seconds):
    """A call that was answered and lasted `seconds`."""
    r = c.post("/v1/calls", headers=H(caller), json={"channel": "app", "callee_user_id": callee})
    assert r.status_code == 200, r.text
    call = r.json()["call"]
    leg = next(x for x in run(api.db.select("calls", daily_room=call["daily_room"])) if x["direction"] == "inbound")
    c.post(f"/v1/calls/{leg['id']}/accept", headers=H(callee))
    then = (utcnow() - timedelta(seconds=seconds)).isoformat()
    run(api.db.update("calls", {"answered_at": then}, daily_room=call["daily_room"]))
    c.post(f"/v1/calls/{call['id']}/end", headers=H(caller))
    return call


def summary(c, uid):
    return c.get("/v1/billing", headers=H(uid)).json()


def test_the_caller_pays_in_whole_minutes_from_the_free_allowance(c):
    talk(c, ADA, CHIDI, 61)                               # 2 minutes, rounded up
    s = summary(c, ADA)
    assert s["enforced"] and s["free_allowance_minutes"] == 3 and s["free_left_minutes"] == 1
    assert summary(c, CHIDI)["free_left_minutes"] == 3    # being called is free
    assert s["history"][0]["minutes"] == -2 and s["history"][0]["free"]
    # Ending again never charges twice.
    run(billing.settle_room(run(api.db.select("calls", user_id=ADA))[-1]["daily_room"]))
    assert summary(c, ADA)["free_left_minutes"] == 1


def test_out_of_minutes_then_top_up(c):
    talk(c, ADA, CHIDI, 170)                              # 3 minutes: the whole allowance
    r = c.post("/v1/calls", headers=H(ADA), json={"channel": "app", "callee_user_id": CHIDI})
    assert r.status_code == 402 and "Top up" in r.json()["detail"]
    assert c.post("/v1/meetings", headers=H(ADA), json={"user_ids": [CHIDI]}).status_code == 402
    # Paid by card (what Paystack's webhook sends).
    run(api.db.insert("payments", {"reference": "ref-1", "user_id": ADA, "bundle": "starter", "amount_kobo": 100000,
                                   "seconds": 3600, "created_at": api.now_iso()}))
    event = {"event": "charge.success", "data": {"reference": "ref-1", "status": "success", "amount": 100000,
             "currency": "NGN", "metadata": {"save_card": True}, "customer": {"email": "ada@example.com"},
             "authorization": {"authorization_code": "AUTH_x", "reusable": True, "card_type": "visa ",
                               "last4": "4081", "exp_month": "12", "exp_year": "2030"}}}
    raw = json.dumps(event).encode()
    assert c.post("/webhooks/paystack", content=raw, headers={"x-paystack-signature": "nope"}).status_code == 401
    sig = hmac.new(SECRET.encode(), raw, hashlib.sha512).hexdigest()
    for _ in range(2):                                    # Paystack may send it twice
        assert c.post("/webhooks/paystack", content=raw, headers={"x-paystack-signature": sig}).status_code == 200
    s = summary(c, ADA)
    assert s["paid_minutes"] == 60 and s["card"] == {"brand": "Visa", "last4": "4081", "exp": "12/30"}
    talk(c, ADA, CHIDI, 30)
    assert summary(c, ADA)["paid_minutes"] == 59


def test_a_payment_for_the_wrong_amount_gives_nothing(c):
    run(api.db.insert("payments", {"reference": "ref-2", "user_id": ADA, "bundle": "plus", "amount_kobo": 500000,
                                   "seconds": 22800, "created_at": api.now_iso()}))
    assert not run(billing.credit("ref-2", {"status": "success", "amount": 100, "currency": "NGN"}))
    assert summary(c, ADA)["paid_minutes"] == 0


def test_free_minutes_stop_before_dailys_pool_runs_out(c, monkeypatch):
    monkeypatch.setattr(billing, "settings", dataclasses.replace(billing.settings, free_pool_minutes=1))
    billing._pool_cache = None
    talk(c, TUNDE, CHIDI, 60)
    r = c.post("/v1/calls", headers=H(ADA), json={"channel": "app", "callee_user_id": CHIDI})
    assert r.status_code == 402 and "everyone" in r.json()["detail"]
    assert summary(c, ADA)["free_paused"]


def test_auto_top_up_charges_the_saved_card(c, monkeypatch):
    run(api.db.upsert("wallets", {"user_id": ADA, "card_auth": "AUTH_x", "card_email": "ada@example.com",
                                  "card_brand": "Visa", "card_last4": "4081"}, key="user_id"))
    charged = []

    async def paystack(method, path, **kw):
        charged.append(kw["json"])
        return {"status": "success", "amount": kw["json"]["amount"], "currency": "NGN", "reference": kw["json"]["reference"]}
    monkeypatch.setattr(billing, "_paystack", paystack)
    s = c.post("/v1/billing/auto", headers=H(ADA), json={"on": True, "bundle": "standard"}).json()
    assert s["auto_topup"] and charged and charged[0]["amount"] == 250000
    assert s["paid_minutes"] == 170


def test_counting_only_until_payments_are_set_up(c, monkeypatch):
    monkeypatch.setattr(billing, "settings", dataclasses.replace(billing.settings, paystack_secret_key=""))
    talk(c, ADA, CHIDI, 400)
    r = c.post("/v1/calls", headers=H(ADA), json={"channel": "app", "callee_user_id": CHIDI})
    assert r.status_code == 200
    c.post(f"/v1/calls/{r.json()['call']['id']}/end", headers=H(ADA))
    assert c.post("/v1/billing/topup", headers=H(ADA), json={"bundle": "starter"}).status_code == 503
