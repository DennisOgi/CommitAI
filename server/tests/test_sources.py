"""Commitments from chats and meetings, not only calls."""

import asyncio
import uuid
from datetime import datetime, timedelta, timezone

import pytest
from fastapi.testclient import TestClient

from commitai import api
from commitai.api import app
from commitai.config import settings
from commitai.seed import ADA, BELLO, CHIDI, KEMI, TUNDE


def H(uid):
    return {"Authorization": f"Bearer dev:{uid}"}


@pytest.fixture(scope="module")
def c():
    with TestClient(app) as client:
        yield client


def _run(coro):
    return asyncio.run(coro)


def make_chat(a: str, b: str) -> str:
    lo, hi = sorted([a, b])
    conv = _run(api.db.insert("conversations", {"id": str(uuid.uuid4()), "user_a": lo, "user_b": hi}))[0]
    return conv["id"]


T0 = datetime.now(timezone.utc) - timedelta(hours=1)


def say(conv: str, sender: str, body: str, minutes: int) -> str:
    row = _run(api.db.insert("messages", {
        "id": str(uuid.uuid4()), "conversation_id": conv, "sender_id": sender, "client_id": str(uuid.uuid4()),
        "body": body, "created_at": (T0 + timedelta(minutes=minutes)).isoformat()}))[0]
    return row["id"]


def test_chat_scan_finds_a_promise_once_and_keeps_personal_chats_private(c):
    c.post("/v1/presence", headers=H(ADA), json={"mode": "personal"})
    conv = make_chat(ADA, CHIDI)
    say(conv, CHIDI, "Hey, did you get the pictures from Saturday?", 0)
    msg = say(conv, ADA, "Not yet. I'll send you the full album by Friday.", 1)

    r = c.post(f"/v1/chats/{conv}/scan", headers=H(ADA))
    assert r.status_code == 200, r.text
    found = r.json()["found"]
    assert len(found) == 1
    item = found[0]
    assert item["source"] == "chat" and item["conversation_id"] == conv and item["message_id"] == msg
    assert item["status"] == "pending_review" and item["org_id"] is None   # private to Ada
    assert item["due_at"] and item["client_name"] == "Chidi Nwosu"

    # Already-scanned messages are never read again.
    again = c.post(f"/v1/chats/{conv}/scan", headers=H(ADA)).json()
    assert again["scanned"] == 0 and again["found"] == []
    # Small talk doesn't reach the AI at all.
    say(conv, CHIDI, "ok cool, thanks!", 2)
    chit = c.post(f"/v1/chats/{conv}/scan", headers=H(ADA)).json()
    assert chit["scanned"] == 1 and chit["used_ai"] is False and chit["found"] == []

    # It shows in Ada's Personal commitments and can be confirmed right there.
    mine = c.get("/v1/commitments", headers=H(ADA)).json()
    assert any(x["id"] == item["id"] for x in mine)
    ok = c.patch(f"/v1/commitments/{item['id']}", headers=H(ADA), json={"status": "open"}).json()
    assert ok["status"] == "open" and ok["confirmed_by_employee"] is True


def test_only_people_in_the_chat_can_scan_it(c):
    conv = make_chat(ADA, CHIDI)
    assert c.post(f"/v1/chats/{conv}/scan", headers=H(TUNDE)).status_code == 404


def test_work_chat_with_a_client_goes_to_the_company_but_a_friend_chat_does_not(c):
    c.post("/v1/corporate/login", headers=H(ADA), json={"corp_code": "LUMEN", "employee_id": "EMP-1042", "pin": "1234"})
    client_chat = make_chat(ADA, BELLO)
    say(client_chat, BELLO, "Can you share the revised quote?", 0)
    say(client_chat, ADA, "Yes, I will send the revised quote tomorrow morning.", 1)
    work = c.post(f"/v1/chats/{client_chat}/scan", headers=H(ADA)).json()["found"]
    assert work and all(x["org_id"] and x["membership_id"] for x in work)

    friend_chat = make_chat(ADA, CHIDI)
    say(friend_chat, ADA, "I'll call you tonight after work.", 0)
    private = c.post(f"/v1/chats/{friend_chat}/scan", headers=H(ADA)).json()["found"]
    assert private and all(x["org_id"] is None for x in private)
    c.post("/v1/presence", headers=H(ADA), json={"mode": "personal"})


def test_track_a_message_by_hand(c):
    conv = make_chat(ADA, CHIDI)
    msg = say(conv, CHIDI, "I'll return your drill on Sunday", 0)
    due = (datetime.now(timezone.utc) + timedelta(days=3)).isoformat()
    r = c.post("/v1/commitments", headers=H(ADA), json={
        "title": "Chidi returns the drill", "owner": "client", "due_at": due,
        "quote": "I'll return your drill on Sunday", "conversation_id": conv, "message_id": msg})
    assert r.status_code == 200, r.text
    row = r.json()
    assert row["status"] == "open" and row["source"] == "chat" and row["owner"] == "client" and row["org_id"] is None
    # A message from another chat can't be attached.
    other = make_chat(ADA, KEMI)
    assert c.post("/v1/commitments", headers=H(ADA), json={
        "title": "x", "conversation_id": other, "message_id": msg}).status_code == 404


def test_meeting_is_transcribed_and_each_person_gets_their_own_view(c):
    for u in (TUNDE, CHIDI, KEMI):
        c.post("/v1/presence", headers=H(u), json={"mode": "personal"})
    r = c.post("/v1/meetings", headers=H(TUNDE), json={"user_ids": [CHIDI, KEMI], "title": "Weekend plan"})
    assert r.status_code == 200, r.text
    assert r.json()["recorded"] and r.json()["disclosure"]
    chidi_leg = c.get("/v1/calls/incoming", headers=H(CHIDI)).json()[0]
    assert chidi_leg["recorded"]
    c.post(f"/v1/calls/{chidi_leg['call_id']}/accept", headers=H(CHIDI))

    # The bot posts Chidi's view: his own lines are "employee", everyone else's carry a name.
    segments = [
        {"speaker": "client", "speaker_name": "Tunde Bakare", "text": "Who is booking the venue?", "offset_ms": 0},
        {"speaker": "employee", "speaker_name": "Chidi Nwosu", "text": "I'll book the venue by Friday.", "offset_ms": 4000},
        {"speaker": "client", "speaker_name": "Kemi Lawal", "text": "Great, thanks Chidi.", "offset_ms": 8000},
    ]
    r = c.post(f"/internal/calls/{chidi_leg['call_id']}/complete", headers={"X-Internal-Key": settings.internal_api_key},
               json={"segments": segments})
    assert r.status_code == 200, r.text
    found = r.json()["commitments"]
    assert found and all(x["source"] == "meeting" and x["org_id"] is None for x in found)
    assert any("venue" in x["title"].lower() for x in found)

    # Without tracking, nobody's leg is recorded.
    r = c.post("/v1/meetings", headers=H(TUNDE), json={"user_ids": [KEMI], "track": False})
    assert r.json()["recorded"] is False


def test_someone_who_declines_a_meeting_gets_nothing_from_it(c):
    for u in (TUNDE, CHIDI, KEMI):
        c.post("/v1/presence", headers=H(u), json={"mode": "personal"})
    host = c.post("/v1/meetings", headers=H(TUNDE), json={"user_ids": [CHIDI, KEMI]}).json()["call"]["id"]
    chidi = c.get("/v1/calls/incoming", headers=H(CHIDI)).json()[0]["call_id"]
    kemi = c.get("/v1/calls/incoming", headers=H(KEMI)).json()[0]["call_id"]
    c.post(f"/v1/calls/{chidi}/accept", headers=H(CHIDI))
    c.post(f"/v1/calls/{kemi}/decline", headers=H(KEMI))
    key = {"X-Internal-Key": settings.internal_api_key}
    # The bot says the meeting connected: Kemi, who declined, must not be put "in" it.
    c.post(f"/internal/calls/{host}/events", headers=key, json={"kind": "answered"})
    assert c.get(f"/v1/calls/{kemi}", headers=H(KEMI)).json()["call"]["status"] == "rejected"
    segs = {"segments": [{"speaker": "client", "speaker_name": "Tunde Bakare", "text": "I'll send the deck tomorrow.", "offset_ms": 0}]}
    assert c.post(f"/internal/calls/{kemi}/complete", headers=key, json=segs).status_code in (404, 409)
    assert c.post(f"/internal/calls/{chidi}/complete", headers=key, json=segs).status_code == 200


def test_meeting_invites_say_meeting_and_video_from_the_start(c):
    for u in (TUNDE, CHIDI):
        c.post("/v1/presence", headers=H(u), json={"mode": "personal"})
    c.post("/v1/meetings", headers=H(TUNDE), json={"user_ids": [CHIDI], "video": True})
    leg = c.get("/v1/calls/incoming", headers=H(CHIDI)).json()[0]
    assert leg["group"] is True and leg["video"] is True
    from commitai.push import outbox
    pushed = [m for m in outbox if (m.get("data") or {}).get("call_id") == leg["call_id"]]
    for m in pushed:   # (no devices registered in tests means nothing may be pushed)
        assert m["data"]["group"] == "true" and m["data"]["video"] == "true"
    c.post(f"/v1/calls/{leg['call_id']}/decline", headers=H(CHIDI))


def test_host_hears_declined_when_everyone_says_no(c):
    for u in (TUNDE, CHIDI, KEMI):
        c.post("/v1/presence", headers=H(u), json={"mode": "personal"})
    host = c.post("/v1/meetings", headers=H(TUNDE), json={"user_ids": [CHIDI, KEMI]}).json()["call"]["id"]
    legs = {u: c.get("/v1/calls/incoming", headers=H(u)).json()[0]["call_id"] for u in (CHIDI, KEMI)}
    c.post(f"/v1/calls/{legs[CHIDI]}/decline", headers=H(CHIDI))
    assert c.get(f"/v1/calls/{host}", headers=H(TUNDE)).json()["call"]["status"] == "ringing"   # Kemi may still answer
    c.post(f"/v1/calls/{legs[KEMI]}/decline", headers=H(KEMI))
    assert c.get(f"/v1/calls/{host}", headers=H(TUNDE)).json()["call"]["status"] == "rejected"


def test_host_hanging_up_before_anyone_joins_stops_the_ringing(c):
    for u in (TUNDE, CHIDI, KEMI):
        c.post("/v1/presence", headers=H(u), json={"mode": "personal"})
    host = c.post("/v1/meetings", headers=H(TUNDE), json={"user_ids": [CHIDI, KEMI]}).json()["call"]["id"]
    legs = {u: c.get("/v1/calls/incoming", headers=H(u)).json()[0]["call_id"] for u in (CHIDI, KEMI)}
    c.post(f"/v1/calls/{host}/end", headers=H(TUNDE))
    for u, leg in legs.items():
        assert c.get(f"/v1/calls/{leg}", headers=H(u)).json()["call"]["status"] == "missed"
    assert c.get("/v1/calls/incoming", headers=H(CHIDI)).json() == []


def test_host_leaving_a_live_meeting_does_not_end_it_for_others(c):
    for u in (TUNDE, CHIDI, KEMI):
        c.post("/v1/presence", headers=H(u), json={"mode": "personal"})
    host = c.post("/v1/meetings", headers=H(TUNDE), json={"user_ids": [CHIDI, KEMI]}).json()["call"]["id"]
    legs = {u: c.get("/v1/calls/incoming", headers=H(u)).json()[0]["call_id"] for u in (CHIDI, KEMI)}
    c.post(f"/v1/calls/{legs[CHIDI]}/accept", headers=H(CHIDI))
    c.post(f"/v1/calls/{host}/end", headers=H(TUNDE))
    assert c.get(f"/v1/calls/{legs[CHIDI]}", headers=H(CHIDI)).json()["call"]["status"] == "active"
    assert c.get(f"/v1/calls/{legs[KEMI]}", headers=H(KEMI)).json()["call"]["status"] == "ringing"   # can still join Chidi
    c.post(f"/v1/calls/{legs[CHIDI]}/end", headers=H(CHIDI))
    assert c.get(f"/v1/calls/{legs[KEMI]}", headers=H(KEMI)).json()["call"]["status"] == "missed"


def test_signed_webhook_timestamps_must_be_fresh():
    from datetime import datetime, timedelta, timezone
    now = datetime.now(timezone.utc)
    assert not api._stale_timestamp(str(int(now.timestamp())))
    assert not api._stale_timestamp(str(int(now.timestamp() * 1000)))
    assert not api._stale_timestamp(now.isoformat())
    assert api._stale_timestamp(str(int((now - timedelta(hours=1)).timestamp())))
    assert not api._stale_timestamp("not-a-time")   # unreadable: the signature check decides


def test_recents_list_who_was_in_a_meeting(c):
    for u in (TUNDE, CHIDI, KEMI):
        c.post("/v1/presence", headers=H(u), json={"mode": "personal"})
    host = c.post("/v1/meetings", headers=H(TUNDE), json={"user_ids": [CHIDI, KEMI]}).json()["call"]["id"]
    row = next(r for r in c.get("/v1/calls", headers=H(TUNDE)).json() if r["id"] == host)
    assert row["group_call"] and {p["user_id"] for p in row["participants"]} == {CHIDI, KEMI}
    chidi = c.get("/v1/calls/incoming", headers=H(CHIDI)).json()[0]["call_id"]
    mine = c.get(f"/v1/calls/{chidi}", headers=H(CHIDI)).json()["call"]
    assert [p["user_id"] for p in mine["participants"]][0] == TUNDE and KEMI in {p["user_id"] for p in mine["participants"]}
    c.post(f"/v1/calls/{host}/end", headers=H(TUNDE))


def test_a_commitment_noted_after_a_phone_call_names_who_it_was_with(c):
    r = c.post("/v1/commitments", headers=H(ADA), json={
        "title": "Send the revised quote", "client_name": "Bello Foods", "quote": "Noted after a phone call with Bello Foods"})
    assert r.status_code == 200, r.text
    row = r.json()
    assert row["client_name"] == "Bello Foods" and row["source"] == "manual" and row["status"] == "open"


def test_a_chat_message_reaches_the_other_phone_once(c):
    from commitai.push import outbox
    _run(api.db.insert("devices", {"id": str(uuid.uuid4()), "user_id": CHIDI, "platform": "android", "push_token": "tok-chidi"}))
    conv = make_chat(ADA, CHIDI)
    msg = say(conv, ADA, "Running 10 minutes late", 59)
    r = c.post(f"/v1/chats/{conv}/notify", headers=H(ADA), json={"message_id": msg})
    assert r.status_code == 200 and r.json()["pushed"] is True
    pushed = [m for m in outbox if (m.get("data") or {}).get("conversation_id") == conv]
    assert len(pushed) == 1 and pushed[0]["body"] == "Running 10 minutes late" and "tok-chidi" in pushed[0]["tokens"]
    assert c.post(f"/v1/chats/{conv}/notify", headers=H(ADA), json={"message_id": msg}).json()["pushed"] is False
    # Only the sender can ask, and only for their own message.
    assert c.post(f"/v1/chats/{conv}/notify", headers=H(CHIDI), json={"message_id": msg}).status_code == 404
    assert c.post(f"/v1/chats/{conv}/notify", headers=H(TUNDE), json={"message_id": msg}).status_code == 404
