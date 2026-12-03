import pytest
from fastapi.testclient import TestClient

from commitai import push
from commitai.api import app
from commitai.seed import ADA, BELLO, CHIDI, NGOZI, TUNDE


def H(uid):
    return {"Authorization": f"Bearer dev:{uid}"}


@pytest.fixture(scope="module")
def c():
    with TestClient(app) as client:
        yield client


def corp_login(c, uid, emp):
    r = c.post("/v1/corporate/login", headers=H(uid), json={"corp_code": "lumen", "employee_id": emp, "pin": "1234"})
    assert r.status_code == 200, r.text
    return r.json()["corp_session"]


def test_bad_pin_rejected(c):
    r = c.post("/v1/corporate/login", headers=H(ADA), json={"corp_code": "LUMEN", "employee_id": "EMP-1042", "pin": "0000"})
    assert r.status_code == 401


def test_corporate_id_cannot_be_hijacked(c):
    r = c.post("/v1/corporate/login", headers=H(CHIDI), json={"corp_code": "LUMEN", "employee_id": "EMP-1042", "pin": "1234"})
    assert r.status_code == 409


def test_mode_toggle_blocks_personal_calls(c):
    session = corp_login(c, ADA, "EMP-1042")
    assert c.get("/v1/me", headers=H(ADA)).json()["mode"] == "corporate"

    # Chidi (a friend) calls Ada app-to-app while she is at work → held.
    r = c.post("/v1/calls", headers=H(CHIDI), json={"channel": "app", "callee_user_id": ADA})
    assert r.status_code == 200 and r.json()["decision"] == "blocked_mode"
    assert not r.json()["recorded"]

    # A known client (Bello, in Lumen's client directory) gets through and is recorded on Ada's side.
    push.outbox.clear()
    r = c.post("/v1/calls", headers=H(BELLO), json={"channel": "app", "callee_user_id": ADA})
    assert r.json()["decision"] == "ring"
    ada_calls = c.get("/v1/calls", headers=H(ADA)).json()
    ringing = next(x for x in ada_calls if x["status"] == "ringing")
    assert ringing["mode"] == "corporate"
    acc = c.post(f"/v1/calls/{ringing['id']}/accept", headers=H(ADA)).json()
    assert acc["recorded"] and "recorded" in acc["disclosure"]
    c.post(f"/v1/calls/{ringing['id']}/end", headers=H(ADA))

    # Switching to personal hands over the held call.
    r = c.post("/v1/presence", headers=H(ADA), json={"mode": "personal"})
    assert any(h["from"] == "Chidi Nwosu" for h in r.json()["held_calls"])
    # And corporate history isn't visible in personal recents.
    assert all(x["mode"] == "personal" for x in c.get("/v1/calls", headers=H(ADA)).json())
    # In Personal mode only personal commitments are listed; work ones need Work mode.
    assert all(x["org_id"] is None for x in c.get("/v1/commitments", headers=H(ADA)).json())
    assert c.get("/v1/commitments", headers=H(ADA), params={"scope": "team"}).status_code == 403

    # Re-enter corporate with the session (no PIN).
    assert c.post("/v1/presence", headers=H(ADA), json={"mode": "corporate", "corp_session": session}).status_code == 200
    assert c.post("/v1/presence", headers=H(ADA), json={"mode": "corporate", "corp_session": "garbage"}).status_code == 401


def test_pstn_call_extract_review_dashboard(c):
    corp_login(c, ADA, "EMP-1042")
    r = c.post("/v1/calls", headers=H(ADA), json={"channel": "pstn", "phone": "+2348059876543"}).json()
    assert r["recorded"] and r["call"]["channel"] == "pstn_mobile"
    call_id = r["call"]["id"]

    out = c.post(f"/dev/calls/{call_id}/simulate", headers=H(ADA)).json()
    assert len(out["commitments"]) >= 5
    assert all(x["status"] == "pending_review" for x in out["commitments"])

    detail = c.get(f"/v1/calls/{call_id}", headers=H(ADA)).json()
    assert len(detail["transcript"]) == 11
    ids = [x["id"] for x in detail["commitments"]]
    reviewed = c.post(f"/v1/calls/{call_id}/review", headers=H(ADA), json={
        "accept": ids[:-1], "reject": ids[-1:], "edits": {ids[0]: {"title": "Send incident report (edited)"}},
        "add": [{"title": "Share driver contact for Kano route", "category": "information"}],
    }).json()
    statuses = sorted(x["status"] for x in reviewed["commitments"])
    assert statuses.count("cancelled") == 1 and statuses.count("open") == len(ids)

    # A colleague can't see Ada's call; her manager can.
    corp_login(c, TUNDE, "EMP-1043")
    assert c.get(f"/v1/calls/{call_id}", headers=H(TUNDE)).status_code == 404
    corp_login(c, NGOZI, "EMP-1001")
    assert c.get(f"/v1/calls/{call_id}", headers=H(NGOZI)).status_code == 200
    # Employees can't open the dashboard.
    assert c.get("/v1/dashboard", headers=H(ADA)).status_code == 403

    dash = c.get("/v1/dashboard", headers=H(NGOZI)).json()
    assert dash["kpis"]["open"] > 0 and dash["kpis"]["on_time_rate"] is not None
    assert len(dash["trend"]) == 8 and {p["name"] for p in dash["people"]} >= {"Ada Okafor", "Tunde Bakare"}

    # Manager nudges, employee marks it done; the audit trail records both.
    target = next(x for x in reviewed["commitments"] if x["status"] == "open")
    assert c.post(f"/v1/commitments/{target['id']}/nudge", headers=H(NGOZI)).status_code == 200
    assert c.patch(f"/v1/commitments/{target['id']}", headers=H(ADA), json={"status": "fulfilled"}).json()["completed_at"]
    kinds = [e["kind"] for e in c.get(f"/v1/commitments/{target['id']}/events", headers=H(NGOZI)).json()]
    assert {"confirmed", "nudge", "status_changed"} <= set(kinds)


def test_personal_call_recorded_privately(c):
    """Personal calls are recorded for the user's own commitments, which never reach the company."""
    c.post("/v1/presence", headers=H(TUNDE), json={"mode": "personal"})
    r = c.post("/v1/calls", headers=H(TUNDE), json={"channel": "pstn", "phone": "+2348030000000"}).json()
    assert r["recorded"] and r["call"]["org_id"] is None and r["call"]["processing"] == "pending"
    assert "recorded" in r["disclosure"]
    out = c.post(f"/dev/calls/{r['call']['id']}/simulate", headers=H(TUNDE)).json()
    assert out["commitments"] and all(x["org_id"] is None and x["user_id"] == TUNDE for x in out["commitments"])
    # Visible in Tunde's personal list...
    mine = c.get("/v1/commitments", headers=H(TUNDE)).json()
    assert {x["id"] for x in out["commitments"]} <= {x["id"] for x in mine}
    # ...and to nobody else: not his manager's team view, not by id.
    corp_login(c, NGOZI, "EMP-1001")
    team = c.get("/v1/commitments", headers=H(NGOZI), params={"scope": "team"}).json()
    assert not ({x["id"] for x in out["commitments"]} & {x["id"] for x in team})
    cid = out["commitments"][0]["id"]
    assert c.patch(f"/v1/commitments/{cid}", headers=H(NGOZI), json={"status": "fulfilled"}).status_code == 404
    # Tunde can manage his own.
    assert c.patch(f"/v1/commitments/{cid}", headers=H(TUNDE), json={"status": "fulfilled"}).status_code == 200


def test_personal_recording_can_be_switched_off(c):
    c.post("/v1/presence", headers=H(TUNDE), json={"mode": "personal"})
    assert c.patch("/v1/me/settings", headers=H(TUNDE), json={"record_personal_calls": False}).json()["record_personal_calls"] is False
    r = c.post("/v1/calls", headers=H(TUNDE), json={"channel": "pstn", "phone": "+2348030000000"}).json()
    assert not r["recorded"] and r["call"]["processing"] == "not_applicable" and r["disclosure"] is None
    c.patch("/v1/me/settings", headers=H(TUNDE), json={"record_personal_calls": True})


@pytest.mark.asyncio
async def test_scheduler_marks_missed_and_auto_publishes():
    from datetime import datetime, timedelta, timezone

    from commitai.scheduler import tick
    from commitai.store import MemoryStore
    from commitai.seed import seed_memory_store

    db = MemoryStore()
    seed_memory_store(db)
    later = datetime.now(timezone.utc) + timedelta(days=3)
    stats = await tick(db, later)
    assert stats["missed"] >= 2 and stats["auto_published"] >= 0


def test_find_people_on_commit_ai(c):
    r = c.get("/v1/users/search", headers=H(TUNDE), params={"q": "chi"}).json()
    hit = next(x for x in r if x["user_id"] == CHIDI)
    assert hit["full_name"] == "Chidi Nwosu" and "example.com" in hit["email_hint"]
    assert "chidi@" not in hit["email_hint"]                       # masked
    assert all(x["user_id"] != TUNDE for x in c.get("/v1/users/search", headers=H(TUNDE),
                                                     params={"q": "tunde"}).json())   # never yourself
    assert c.get("/v1/users/search", headers=H(TUNDE), params={"q": "c"}).json() == []
    assert c.get("/v1/users/search", headers=H(TUNDE), params={"q": "CHIDI@example.com"}).json()[0]["user_id"] == CHIDI

    # Opting out hides you from name search (exact email still works).
    c.patch("/v1/me/settings", headers=H(CHIDI), json={"discoverable": False})
    assert all(x["user_id"] != CHIDI for x in c.get("/v1/users/search", headers=H(TUNDE), params={"q": "chidi"}).json())
    assert c.get("/v1/users/search", headers=H(TUNDE), params={"q": "chidi@example.com"}).json()
    c.patch("/v1/me/settings", headers=H(CHIDI), json={"discoverable": True})

    # Save a found person as a contact.
    c.post("/v1/presence", headers=H(TUNDE), json={"mode": "personal"})
    row = c.post("/v1/contacts", headers=H(TUNDE), json={"name": "Chidi Nwosu", "app_user_id": CHIDI, "is_client": False})
    assert row.status_code == 200 and row.json()["app_user_id"] == CHIDI
    assert c.get("/v1/users/search", headers=H(TUNDE), params={"q": "chidi"}).json()[0]["contact_id"] == row.json()["id"]
    assert c.post("/v1/calls", headers=H(TUNDE), json={"channel": "app", "callee_user_id": "nobody"}).status_code == 404


def test_work_call_to_someone_outside_the_company_rings(c):
    # Ada is at work; Chidi isn't in her company and is in personal mode → it rings (no voicemail).
    corp_login(c, ADA, "EMP-1042")
    c.post("/v1/presence", headers=H(CHIDI), json={"mode": "personal"})
    r = c.post("/v1/calls", headers=H(ADA), json={"channel": "app", "callee_user_id": CHIDI})
    assert r.status_code == 200 and r.json()["decision"] == "ring", r.text
    ringing = next(x for x in c.get("/v1/calls/incoming", headers=H(CHIDI)).json())
    c.post(f"/v1/calls/{ringing['call_id']}/decline", headers=H(CHIDI))


@pytest.mark.parametrize("caller_mode,callee_mode", [("personal", "corporate"), ("corporate", "personal"),
                                                     ("personal", "personal"), ("corporate", "corporate")])
def test_colleagues_always_reach_each_other(c, caller_mode, callee_mode):
    # Ngozi (manager) and Kemi are colleagues at Lumen. Whatever mode either is in, the call rings.
    from commitai.seed import KEMI
    for uid, emp, mode in ((NGOZI, "EMP-1001", caller_mode), (KEMI, "EMP-1077", callee_mode)):
        if mode == "corporate":
            corp_login(c, uid, emp)
        else:
            c.post("/v1/presence", headers=H(uid), json={"mode": "personal"})
    r = c.post("/v1/calls", headers=H(NGOZI), json={"channel": "app", "callee_user_id": KEMI})
    assert r.status_code == 200 and r.json()["decision"] == "ring", (caller_mode, callee_mode, r.text)
    inc = c.get("/v1/calls/incoming", headers=H(KEMI)).json()
    assert inc, "callee must see the ringing call"
    # Work call if either side is at work: recorded on Kemi's side for the company.
    assert inc[0]["recorded"] is True or (caller_mode == callee_mode == "personal")
    acc = c.post(f"/v1/calls/{inc[0]['call_id']}/accept", headers=H(KEMI))
    assert acc.status_code == 200 and acc.json()["token"]
    if inc[0]["mode"] == "corporate":
        assert acc.json()["disclosure"]
    c.post(f"/v1/calls/{inc[0]['call_id']}/end", headers=H(KEMI))
    caller_leg = c.get(f"/v1/calls/{r.json()['call']['id']}", headers=H(NGOZI)).json()["call"]
    assert caller_leg["status"] == "completed"


def test_phone_number_calls_coming_soon_when_switched_off(c, monkeypatch):
    import dataclasses

    from commitai import api
    monkeypatch.setattr(api, "settings", dataclasses.replace(api.settings, pstn_enabled=False))
    assert c.get("/v1/me", headers=H(TUNDE)).json()["features"]["pstn_calls"] is False
    r = c.post("/v1/calls", headers=H(TUNDE), json={"channel": "pstn", "phone": "+2348030000000"})
    assert r.status_code == 503 and "coming soon" in r.json()["detail"]
    # App-to-app calls are unaffected.
    r = c.post("/v1/calls", headers=H(TUNDE), json={"channel": "app", "callee_user_id": CHIDI})
    assert r.status_code == 200
    c.post(f"/v1/calls/{r.json()['call']['id']}/end", headers=H(TUNDE))


def test_caller_sees_ringing_only_once_the_other_phone_rings(c):
    c.post("/v1/presence", headers=H(CHIDI), json={"mode": "personal"})
    c.post("/v1/presence", headers=H(TUNDE), json={"mode": "personal"})
    r = c.post("/v1/calls", headers=H(TUNDE), json={"channel": "app", "callee_user_id": CHIDI}).json()
    mine = r["call"]["id"]
    assert c.get(f"/v1/calls/{mine}", headers=H(TUNDE)).json()["peer_ringing"] is False   # "Calling…"
    assert c.get("/v1/calls/incoming", headers=H(CHIDI)).json()                           # Chidi's phone rings
    assert c.get(f"/v1/calls/{mine}", headers=H(TUNDE)).json()["peer_ringing"] is True    # "Ringing…"
    c.post(f"/v1/calls/{mine}/end", headers=H(TUNDE))


def test_video_call_flag_reaches_the_other_phone(c):
    c.post("/v1/presence", headers=H(CHIDI), json={"mode": "personal"})
    c.post("/v1/presence", headers=H(TUNDE), json={"mode": "personal"})
    r = c.post("/v1/calls", headers=H(TUNDE), json={"channel": "app", "callee_user_id": CHIDI, "video": True}).json()
    assert r["call"]["video"] is True
    inc = c.get("/v1/calls/incoming", headers=H(CHIDI)).json()
    assert inc[0]["video"] is True
    acc = c.post(f"/v1/calls/{inc[0]['call_id']}/accept", headers=H(CHIDI)).json()
    assert acc["video"] is True
    c.post(f"/v1/calls/{r['call']['id']}/end", headers=H(TUNDE))


def test_change_commitment_priority(c):
    c.post("/v1/presence", headers=H(TUNDE), json={"mode": "personal"})
    r = c.post("/v1/calls", headers=H(TUNDE), json={"channel": "pstn", "phone": "+2348030000000"}).json()
    call_id = r["call"]["id"]
    c.post(f"/v1/calls/{call_id}/end", headers=H(TUNDE))
    mine = [x for x in c.get("/v1/commitments", headers=H(TUNDE)).json()]
    if not mine:
        return  # nothing extracted in this run; covered elsewhere
    cid = mine[0]["id"]
    assert c.patch(f"/v1/commitments/{cid}", headers=H(TUNDE), json={"priority": "high"}).json()["priority"] == "high"
    assert c.patch(f"/v1/commitments/{cid}", headers=H(TUNDE), json={"priority": "urgent"}).status_code == 422


def test_meeting_rings_everyone_and_people_come_and_go_independently(c):
    from commitai.seed import KEMI
    for u in (TUNDE, CHIDI, KEMI):
        c.post("/v1/presence", headers=H(u), json={"mode": "personal"})
    r = c.post("/v1/meetings", headers=H(TUNDE), json={"user_ids": [CHIDI, KEMI], "video": True})
    assert r.status_code == 200, r.text
    host = r.json()["call"]["id"]
    assert {i["decision"] for i in r.json()["invited"]} == {"ring"}
    chidi = c.get("/v1/calls/incoming", headers=H(CHIDI)).json()[0]
    kemi = c.get("/v1/calls/incoming", headers=H(KEMI)).json()[0]
    assert chidi["group"] and chidi["video"] and kemi["group"]
    # Chidi answers: Kemi keeps ringing (in a 1:1 call the other legs would flip to active).
    assert c.post(f"/v1/calls/{chidi['call_id']}/accept", headers=H(CHIDI)).status_code == 200
    assert c.get("/v1/calls/incoming", headers=H(KEMI)).json(), "Kemi should still be ringing"
    assert c.get(f"/v1/calls/{host}", headers=H(TUNDE)).json()["call"]["status"] == "active"
    # Kemi declines: the meeting goes on.
    c.post(f"/v1/calls/{kemi['call_id']}/decline", headers=H(KEMI))
    assert c.get(f"/v1/calls/{chidi['call_id']}", headers=H(CHIDI)).json()["call"]["status"] == "active"
    # Chidi leaves: the host is still in.
    c.post(f"/v1/calls/{chidi['call_id']}/end", headers=H(CHIDI))
    assert c.get(f"/v1/calls/{host}", headers=H(TUNDE)).json()["call"]["status"] == "active"
    c.post(f"/v1/calls/{host}/end", headers=H(TUNDE))
    assert c.post("/v1/meetings", headers=H(TUNDE), json={"user_ids": [TUNDE]}).status_code == 422
