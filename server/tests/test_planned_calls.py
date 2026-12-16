"""Calls Commit Call makes for a commitment, once the user approves."""

import asyncio
from datetime import datetime, timedelta, timezone

import pytest
from fastapi.testclient import TestClient

from commitai import api
from commitai.actions import call_target, same_person
from commitai.api import app
from commitai.seed import ADA, CHIDI, TUNDE


def H(uid):
    return {"Authorization": f"Bearer dev:{uid}"}


def run(coro):
    return asyncio.run(coro)


def soon(**kw):
    return (datetime.now(timezone.utc) + timedelta(**kw)).replace(microsecond=0)


@pytest.fixture(scope="module")
def c():
    with TestClient(app) as client:
        for u in (ADA, CHIDI):
            client.post("/v1/presence", headers=H(u), json={"mode": "personal"})
        yield client
        client.post("/v1/presence", headers=H(ADA), json={"mode": "personal"})


def a_call(me=ADA, other=CHIDI, **kw):
    return run(api.db.insert("calls", {
        "mode": "personal", "user_id": me, "direction": "outbound", "channel": "app", "counterpart_name": "Chidi Nwosu",
        "counterpart_user_id": other, "status": "completed", "daily_room": "r", "processing": "done",
        "started_at": soon(hours=-1).isoformat(), **kw}))[0]["id"]


def promise(title="Call Chidi at 2pm", due=None, due_text="tomorrow at 2pm", me=ADA, call=None, **kw):
    """Something Ada said on a call with Chidi."""
    return run(api.db.insert("commitments", {
        "user_id": me, "org_id": None, "membership_id": None, "call_id": call or a_call(), "client_name": "Chidi Nwosu",
        "title": title, "due_at": due and due.isoformat(), "due_text": due_text if due else None,
        "owner": "employee", "status": "open", "source": "call", **kw}))[0]["id"]


def action(c, cid, uid=ADA):
    return next(x for x in c.get("/v1/commitments", headers=H(uid)).json() if x["id"] == cid).get("action")


def approve(c, cid, at, uid=ADA):
    r = c.post(f"/v1/commitments/{cid}/call", headers=H(uid), json={"at": at.isoformat()})
    assert r.status_code == 200, r.text
    return r.json()


def get(table, id_):
    return run(api.db.get(table, id=id_))


def test_who_is_to_be_called():
    for title, who in {
        "Call at 2pm": "", "Call back": "", "Call you back tomorrow": "", "Ring you at 3 o'clock": "",
        "Call Stella at 9pm": "Stella", "Call Dr Chimaroke Udeichi back": "Dr Chimaroke Udeichi",
        "Call Dr. Bello tomorrow": "Dr Bello", "Dr Chimaroke to call at midnight": "", "Give Stella a call": "Stella",
        "Give a call": "", "Video call Stella tomorrow": "Stella", "Call the bank about the loan": "the bank",
        "Call client": "", "Have a call with Stella on Friday": "Stella", "Call Stella and send the invoice": "Stella",
    }.items():
        assert call_target(title) == who, title
    for title in ("Send the call recording", "Call off the meeting", "Join the call at 2pm", "Pay the call-out fee",
                  "Send ₦50,000", "Call-out fee to be paid", "Recall the faulty units", "Call centre report by Friday"):
        assert call_target(title) is None, title
    assert same_person("Dr Bello", "Bello Musa")
    assert not same_person("Stella", "Chidi Nwosu") and not same_person("Dr", "Dr Bello")


def test_offered_only_when_clear(c):
    due = soon(days=1)
    a = action(c, promise(due=due))
    assert (a["name"], a["user_id"], a["scheduled"]) == ("Chidi Nwosu", CHIDI, None)
    assert datetime.fromisoformat(a["at"]) == due
    assert action(c, promise("Call back"))["at"] is None                       # no time said: the app asks for one
    five_pm = soon(days=2).replace(hour=16, minute=0, second=0)                # 17:00 in Lagos: our own default
    assert action(c, promise("Call back", due=five_pm, due_text="in two days"))["at"] is None
    assert action(c, promise("Call the bank", due=due)) is None                # somebody else: never Chidi
    assert action(c, promise("Send the contract", due=due)) is None
    assert action(c, promise(due=due, owner="client")) is None                 # Chidi's promise, not mine
    assert action(c, promise(due=due, status="cancelled")) is None


def test_someone_not_on_the_app_is_dialled_by_phone(c):
    call = a_call(other=None, channel="mobile", counterpart_name="Mama Nkechi", counterpart_number="+2348030000001")
    cid = promise("Call Mama Nkechi back", call=call, client_name="Mama Nkechi")
    a = action(c, cid)
    assert a["user_id"] is None and a["phone"] == "+2348030000001"
    s = approve(c, cid, soon(hours=1))
    assert s["phone"] == "+2348030000001"
    assert c.patch(f"/v1/scheduled-calls/{s['id']}", headers=H(ADA), json={"dialled": True}).json()["status"] == "done"
    assert get("commitments", cid)["status"] == "open"                         # only the user knows if they spoke


def test_meeting_calls_the_person_named(c):
    host = a_call(other=None, group_call=True, daily_room="m1", counterpart_name="Meeting with Chidi, Tunde")
    for uid in (CHIDI, TUNDE):
        a_call(me=uid, other=ADA, group_call=True, daily_room="m1", direction="inbound")
    tunde = run(api.name_of(TUNDE))
    assert action(c, promise(f"Call {tunde.split()[0]} at 2pm", call=host, client_name="Meeting"))["user_id"] == TUNDE
    assert action(c, promise("Call back at 2pm", call=host, client_name="Meeting")) is None   # which of the two?


def test_approve_accept_call_and_keep(c):
    cid, at = promise(due=soon(days=1), status="pending_review"), soon(minutes=5)
    r = c.post(f"/v1/commitments/{cid}/call", headers=H(CHIDI), json={"at": at.isoformat()})
    assert r.status_code == 404                                                 # only the person who promised
    sid = approve(c, cid, at)["id"]
    row = get("commitments", cid)
    assert row["status"] == "open" and datetime.fromisoformat(row["due_at"]) == at
    assert action(c, cid)["scheduled"]["id"] == sid

    theirs = next(x for x in c.get("/v1/scheduled-calls", headers=H(CHIDI)).json() if x["id"] == sid)
    assert not theirs["outgoing"] and theirs["name"].startswith("Ada") and theirs["commitment_id"] is None
    url = f"/v1/scheduled-calls/{sid}"
    assert c.patch(url, headers=H(TUNDE), json={"response": "accepted"}).status_code == 404
    assert c.patch(url, headers=H(CHIDI), json={"cancel": True}).status_code == 422
    assert c.patch(url, headers=H(CHIDI), json={"response": "accepted"}).json()["response"] == "accepted"

    dial = {"channel": "app", "callee_user_id": CHIDI, "scheduled_call_id": sid}
    call = c.post("/v1/calls", headers=H(ADA), json=dial).json()
    assert call["decision"] == "ring"
    assert get("commitments", cid)["status"] == "open"                          # ringing isn't talking
    ring = c.get("/v1/calls/incoming", headers=H(CHIDI)).json()[0]
    assert c.post(f"/v1/calls/{ring['call_id']}/accept", headers=H(CHIDI)).status_code == 200
    assert get("commitments", cid)["status"] == "fulfilled"
    assert get("scheduled_calls", sid)["status"] == "done"
    c.post(f"/v1/calls/{call['call']['id']}/end", headers=H(ADA))


def test_no_answer_keeps_the_promise_open(c):
    cid = promise(due=soon(days=1))
    sid = approve(c, cid, soon(minutes=5))["id"]
    dial = {"channel": "app", "callee_user_id": CHIDI, "scheduled_call_id": sid}
    call = c.post("/v1/calls", headers=H(ADA), json=dial).json()["call"]["id"]
    c.post(f"/v1/calls/{call}/end", headers=H(ADA))
    assert get("commitments", cid)["status"] == "open" and get("scheduled_calls", sid)["status"] == "scheduled"
    # The same id can't be used to get through to someone else.
    other = c.post("/v1/calls", headers=H(ADA), json={**dial, "callee_user_id": TUNDE}).json()["call"]["id"]
    assert get("scheduled_calls", sid)["call_id"] == call
    c.post(f"/v1/calls/{other}/end", headers=H(ADA))


def test_suggest_another_time_then_agree(c):
    cid = promise(due=soon(days=1))
    sid = approve(c, cid, soon(hours=2))["id"]
    later = soon(hours=4)
    r = c.patch(f"/v1/scheduled-calls/{sid}", headers=H(CHIDI),
                json={"response": "suggested", "suggested_at": later.isoformat()})
    assert r.json()["response"] == "suggested"
    r = approve(c, cid, later)
    assert r["id"] == sid and r["response"] == "accepted" and datetime.fromisoformat(r["at"]) == later
    r = approve(c, cid, soon(hours=6))                                          # yet another time: ask Chidi again
    assert r["id"] == sid and r["response"] == "pending"
    r = c.patch(f"/v1/scheduled-calls/{sid}", headers=H(ADA), json={"delay_minutes": 10}).json()
    assert datetime.fromisoformat(r["at"]) < soon(minutes=11)


def test_cancelling(c):
    cid, at = promise(due=soon(days=1)), soon(hours=2)
    sid = approve(c, cid, at)["id"]
    c.patch(f"/v1/scheduled-calls/{sid}", headers=H(ADA), json={"cancel": True})
    assert action(c, cid)["scheduled"] is None                                  # offered again
    assert not [x for x in c.get("/v1/scheduled-calls", headers=H(ADA)).json() if x["id"] == sid]
    theirs = [x for x in c.get("/v1/scheduled-calls", headers=H(CHIDI)).json() if x["id"] == sid]
    assert theirs[0]["status"] == "cancelled"
    sid = approve(c, cid, at)["id"]                                             # kept some other way: call dropped
    c.patch(f"/v1/commitments/{cid}", headers=H(ADA), json={"status": "fulfilled"})
    assert get("scheduled_calls", sid)["status"] == "cancelled"
    assert c.post(f"/v1/commitments/{cid}/call", headers=H(ADA), json={"at": at.isoformat()}).status_code == 409


def test_bad_times_are_refused(c):
    cid = promise(due=soon(days=1))
    for at in (soon(hours=-1).isoformat(), soon(days=800).isoformat(), "tomorrow", "2026-12-20T14:00:00"):
        assert c.post(f"/v1/commitments/{cid}/call", headers=H(ADA), json={"at": at}).status_code == 422, at


def test_an_accepted_call_rings_even_in_work_mode(c):
    """Chidi promised to call Ada; she accepted, and is at work when it comes."""
    cid = promise("Call back", me=CHIDI, call=a_call(me=CHIDI, other=ADA), client_name="Ada")
    sid = approve(c, cid, soon(minutes=5), uid=CHIDI)["id"]
    login = {"corp_code": "lumen", "employee_id": "EMP-1042", "pin": "1234"}
    assert c.post("/v1/corporate/login", headers=H(ADA), json=login).status_code == 200
    dial = {"channel": "app", "callee_user_id": ADA, "scheduled_call_id": sid}
    assert c.post("/v1/calls", headers=H(CHIDI), json=dial).json()["decision"] == "blocked_mode"   # not accepted: held
    c.patch(f"/v1/scheduled-calls/{sid}", headers=H(ADA), json={"response": "accepted"})
    r = c.post("/v1/calls", headers=H(CHIDI), json=dial).json()
    assert r["decision"] == "ring"
    c.post(f"/v1/calls/{r['call']['id']}/end", headers=H(CHIDI))


def test_both_people_get_the_same_deadline():
    """Each phone reads its own copy of the call; the second takes the first one's deadline."""
    theirs = a_call(me=CHIDI, other=ADA, daily_room="same-call", direction="inbound")
    due = soon(minutes=9)
    promise(title="Call Ada back", me=CHIDI, call=theirs, due=due, due_text="in ten minutes", owner="client",
            quote="I'm gonna call you back in ten minutes", status="pending_review")
    mine = a_call(daily_room="same-call", processing="pending")
    from commitai.extractor import Segment
    out = run(api.process_transcript(mine, [Segment("employee", "I'm gonna call you back in ten minutes.", 600_000)]))
    got = [x for x in out["commitments"] if "back" in x["title"].lower()]
    assert got and datetime.fromisoformat(got[0]["due_at"]) == due
