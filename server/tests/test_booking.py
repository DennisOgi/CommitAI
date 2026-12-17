"""Booking calls on someone's calendar (Calendly-style)."""

import asyncio
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

import pytest
from fastapi.testclient import TestClient

from commitai import api, booking
from commitai.api import app
from commitai.seed import ADA, CHIDI, TUNDE

LAGOS = ZoneInfo("Africa/Lagos")
ALL_DAY = {d: list(range(8, 20)) for d in booking.DAYS}


def H(uid):
    return {"Authorization": f"Bearer dev:{uid}"}


@pytest.fixture(scope="module")
def c():
    with TestClient(app) as client:
        yield client


def test_slots_fit_inside_free_hours():
    av = {"timezone": "Africa/Lagos", "weekly": {"mon": [9, 10]}, "days_ahead": 7, "min_notice_hours": 0}
    now = datetime(2026, 12, 13, 12, 0, tzinfo=LAGOS)          # a Sunday
    starts = lambda m: [s.strftime("%H:%M") for s in booking.slots(av, [], m, now)]     # noqa: E731
    assert starts(30) == ["09:00", "09:30", "10:00", "10:30"]
    assert starts(60) == ["09:00", "09:30", "10:00"]
    # A single day can be changed: away on that Monday.
    av["overrides"] = {"2026-12-14": []}
    assert starts(30) == []
    # Busy in the phone's calendar 9:30-10:00 (no title is ever sent).
    av["overrides"] = {}
    busy = [(datetime(2026, 12, 14, 9, 30, tzinfo=LAGOS), datetime(2026, 12, 14, 10, 0, tzinfo=LAGOS))]
    assert [s.strftime("%H:%M") for s in booking.slots(av, busy, 30, now)] == ["09:00", "10:00", "10:30"]


def test_book_approve_and_the_call_is_planned(c):
    assert c.put("/v1/availability", headers=H(CHIDI), json={"weekly": ALL_DAY}).json()["set"]
    cal = c.get(f"/v1/users/{CHIDI}/calendar", headers=H(ADA)).json()
    assert cal["days"] and cal["name"]
    first = cal["days"][0]["slots"][0]
    r = c.post(f"/v1/users/{CHIDI}/appointments", headers=H(ADA), json={"start": first, "kind": "video", "note": "Budget"})
    assert r.status_code == 200, r.text
    appt = r.json()
    assert appt["status"] == "pending" and not appt["hosting"]
    # The slot is no longer offered, and can't be taken twice.
    again = c.get(f"/v1/users/{CHIDI}/calendar", headers=H(TUNDE)).json()
    assert first not in [s for d in again["days"] for s in d["slots"]]
    assert c.post(f"/v1/users/{CHIDI}/appointments", headers=H(TUNDE), json={"start": first}).status_code == 409
    # Only the host answers.
    assert c.patch(f"/v1/appointments/{appt['id']}", headers=H(ADA), json={"action": "confirm"}).status_code == 409
    done = c.patch(f"/v1/appointments/{appt['id']}", headers=H(CHIDI), json={"action": "confirm"}).json()
    assert done["status"] == "confirmed" and done["hosting"]
    # Ada's phone will ring at that time and call Chidi (video).
    planned = [p for p in c.get("/v1/scheduled-calls", headers=H(ADA)).json() if p["appointment_id"] == appt["id"]]
    assert planned and planned[0]["outgoing"] and planned[0]["video"] and planned[0]["response"] == "accepted"
    assert planned[0]["user_id"] == CHIDI
    # Ada cancels the planned call: the booking goes too, and the slot is free again.
    c.patch(f"/v1/scheduled-calls/{planned[0]['id']}", headers=H(ADA), json={"cancel": True})
    mine = {a["id"]: a for a in c.get("/v1/appointments", headers=H(CHIDI)).json()}
    assert mine[appt["id"]]["status"] == "cancelled"
    assert first in [s for d in c.get(f"/v1/users/{CHIDI}/calendar", headers=H(TUNDE)).json()["days"] for s in d["slots"]]


def test_declined_and_private(c):
    c.put("/v1/availability", headers=H(CHIDI), json={"weekly": ALL_DAY})
    slot = c.get(f"/v1/users/{CHIDI}/calendar", headers=H(ADA)).json()["days"][0]["slots"][1]
    a = c.post(f"/v1/users/{CHIDI}/appointments", headers=H(ADA), json={"start": slot, "kind": "meeting"}).json()
    assert c.patch(f"/v1/appointments/{a['id']}", headers=H(CHIDI), json={"action": "decline"}).json()["status"] == "declined"
    assert not [p for p in c.get("/v1/scheduled-calls", headers=H(ADA)).json() if p["appointment_id"] == a["id"]]
    # Nobody shared hours: no calendar. Blocked people can't see it either.
    assert c.get(f"/v1/users/{TUNDE}/calendar", headers=H(ADA)).status_code == 404
    asyncio.run(api.db.insert("chat_blocks", {"blocker": CHIDI, "blocked": TUNDE}))
    assert c.get(f"/v1/users/{CHIDI}/calendar", headers=H(TUNDE)).status_code == 404
    asyncio.run(api.db.delete("chat_blocks", blocker=CHIDI, blocked=TUNDE))


def test_phone_calendar_blocks_times(c):
    c.put("/v1/availability", headers=H(CHIDI), json={"weekly": ALL_DAY})
    slot = c.get(f"/v1/users/{CHIDI}/calendar", headers=H(ADA)).json()["days"][0]["slots"][0]
    start = datetime.fromisoformat(slot)
    c.put("/v1/availability/busy", headers=H(CHIDI), json={"busy": [[start.isoformat(), (start + timedelta(hours=1)).isoformat()]]})
    left = [s for d in c.get(f"/v1/users/{CHIDI}/calendar", headers=H(ADA)).json()["days"] for s in d["slots"]]
    assert slot not in left
    c.put("/v1/availability/busy", headers=H(CHIDI), json={"busy": []})
