"""Booking calls on someone's calendar, the way Calendly works.

* A user marks the hours they're free each week (by the hour), can change single days, and can
  let their phone's calendar block times it already has (sent as busy blocks, never titles).
* Other Commit Call users open their calendar from their profile and see only free slots.
* They ask for an audio call, video call or meeting at a slot. The host approves or declines.
* Approved: at that time the booker's phone rings like an alarm; when they answer, Commit Call
  calls the host (or starts the meeting). This is the same machinery as a planned call.
"""

from __future__ import annotations

from datetime import date, datetime, time, timedelta
from typing import Literal
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from fastapi import APIRouter, HTTPException
from pydantic import BaseModel, Field

from .api import CurrentUser, db, device_tokens, name_of, now_iso, parse_dt, pusher, utcnow, valid_iso

router = APIRouter()
DAYS = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
DURATIONS = (15, 30, 60)
STEP = timedelta(minutes=30)          # slots start on the hour and half hour
LIVE = ("pending", "confirmed")


def _zone(name: str | None) -> ZoneInfo:
    try:
        return ZoneInfo(name or "Africa/Lagos")
    except (ZoneInfoNotFoundError, ValueError):
        return ZoneInfo("Africa/Lagos")


def _hours(v) -> set[int]:
    return {h for h in (v or []) if isinstance(h, int) and 0 <= h <= 23}


async def _availability(user_id: str) -> dict | None:
    return await db.get("availability", user_id=user_id)


def free_hours(av: dict, day: date) -> set[int]:
    """The hours this person is free on that day: that day's own setting, else their weekly one."""
    over = av.get("overrides") or {}
    if day.isoformat() in over:
        return _hours(over[day.isoformat()])
    return _hours((av.get("weekly") or {}).get(DAYS[day.weekday()]))


def _taken(blocks: list[tuple[datetime, datetime]], s: datetime, e: datetime) -> bool:
    return any(s < b_end and b_start < e for b_start, b_end in blocks)


async def _blocked_times(user_id: str, av: dict | None) -> list[tuple[datetime, datetime]]:
    """Times already used: their calendar's busy blocks and calls already booked or asked for."""
    out = []
    for b in (av or {}).get("busy") or []:
        try:
            out.append((parse_dt(b[0]), parse_dt(b[1])))
        except (TypeError, ValueError, IndexError):
            continue
    for col in ("host_id", "guest_id"):
        for a in await db.select("appointments", **{col: user_id}):
            if a["status"] in LIVE:
                out.append((parse_dt(a["start_at"]), parse_dt(a["end_at"])))
    return out


def slots(av: dict, blocked: list[tuple[datetime, datetime]], minutes: int, now: datetime) -> list[datetime]:
    """Start times (every 30 minutes) where a call of that length fits inside free hours."""
    if not av or not av.get("open", True):
        return []
    tz, length = _zone(av.get("timezone")), timedelta(minutes=minutes)
    earliest = now + timedelta(hours=av.get("min_notice_hours", 2))
    today = now.astimezone(tz).date()
    out = []
    for d in range(int(av.get("days_ahead") or 30)):
        day = today + timedelta(days=d)
        hours = free_hours(av, day)
        for h in sorted(hours):
            for m in (0, 30):
                s = datetime.combine(day, time(h, m), tz)
                e = s + length
                # Every part of the call inside free hours of that same day.
                t, fits = s, True
                while t < e:
                    if t.date() != day or t.hour not in hours:
                        fits = False
                        break
                    t += STEP if minutes > 15 else timedelta(minutes=15)
                if fits and (e - timedelta(seconds=1)).hour not in hours:
                    fits = False
                if fits and s >= earliest and not _taken(blocked, s, e):
                    out.append(s)
    return out


# --------------------------------------------------------------- my calendar ---
class AvailabilityBody(BaseModel):
    timezone: str = Field(default="Africa/Lagos", max_length=64)
    weekly: dict[str, list[int]] = Field(default_factory=dict)
    overrides: dict[str, list[int]] = Field(default_factory=dict)
    days_ahead: int = Field(default=30, ge=1, le=90)
    min_notice_hours: int = Field(default=2, ge=0, le=72)
    open: bool = True


class BusyBody(BaseModel):
    busy: list[list[str]] = Field(default_factory=list, max_length=500)


def _view(av: dict | None) -> dict:
    av = av or {}
    return {"timezone": av.get("timezone", "Africa/Lagos"), "weekly": av.get("weekly") or {},
            "overrides": av.get("overrides") or {}, "days_ahead": av.get("days_ahead", 30),
            "min_notice_hours": av.get("min_notice_hours", 2), "open": av.get("open", True),
            "set": bool(av.get("weekly") or av.get("overrides"))}


@router.get("/v1/availability")
async def my_availability(user_id: str = CurrentUser):
    return _view(await _availability(user_id))


@router.put("/v1/availability")
async def set_availability(body: AvailabilityBody, user_id: str = CurrentUser):
    weekly = {d: sorted(_hours(body.weekly.get(d))) for d in DAYS if _hours(body.weekly.get(d))}
    overrides = {}
    for k, v in body.overrides.items():
        try:
            day = date.fromisoformat(k)
        except ValueError:
            raise HTTPException(422, f"{k} is not a date") from None
        if day >= utcnow().date() - timedelta(days=1):          # old days are dropped
            overrides[day.isoformat()] = sorted(_hours(v))
    row = {"user_id": user_id, "timezone": _zone(body.timezone).key, "weekly": weekly, "overrides": overrides,
           "days_ahead": body.days_ahead, "min_notice_hours": body.min_notice_hours, "open": body.open,
           "updated_at": now_iso()}
    return _view(await db.upsert("availability", row, key="user_id"))


@router.put("/v1/availability/busy")
async def set_busy(body: BusyBody, user_id: str = CurrentUser):
    """Busy times from the phone's own calendar (start and end only)."""
    busy = []
    for b in body.busy:
        if len(b) == 2:
            s, e = parse_dt(valid_iso(b[0])), parse_dt(valid_iso(b[1]))
            if e > s and e > utcnow():
                busy.append([s.isoformat(), e.isoformat()])
    av = await _availability(user_id)
    if av:
        await db.update("availability", {"busy": busy, "updated_at": now_iso()}, user_id=user_id)
    return {"busy": len(busy)}


# --------------------------------------------------------- someone's calendar ---
async def _can_book(user_id: str, host: str) -> dict:
    if host == user_id:
        raise HTTPException(422, "That's your own calendar.")
    if not await db.get("profiles", id=host):
        raise HTTPException(404, "person not found")
    if await db.get("chat_blocks", blocker=host, blocked=user_id):
        raise HTTPException(404, "calendar not found")
    av = await _availability(host)
    if not av or not av.get("open", True) or not _view(av)["set"]:
        raise HTTPException(404, "They haven't shared when they're free yet.")
    return av


@router.get("/v1/users/{host}/calendar")
async def their_calendar(host: str, minutes: int = 30, user_id: str = CurrentUser):
    """Only free times: never what fills the rest of their day."""
    if minutes not in DURATIONS:
        raise HTTPException(422, "Calls can be 15, 30 or 60 minutes.")
    av = await _can_book(user_id, host)
    tz = _zone(av.get("timezone"))
    free = slots(av, await _blocked_times(host, av), minutes, utcnow())
    days: dict[str, list[str]] = {}
    for s in free:
        days.setdefault(s.astimezone(tz).date().isoformat(), []).append(s.isoformat())
    return {"name": await name_of(host), "timezone": tz.key, "minutes": minutes, "durations": list(DURATIONS),
            "days": [{"date": d, "slots": v} for d, v in days.items()]}


class BookBody(BaseModel):
    start: str = Field(max_length=40)
    minutes: int = 30
    kind: Literal["audio", "video", "meeting"] = "audio"
    note: str | None = Field(default=None, max_length=500)


@router.post("/v1/users/{host}/appointments")
async def book(host: str, body: BookBody, user_id: str = CurrentUser):
    if body.minutes not in DURATIONS:
        raise HTTPException(422, "Calls can be 15, 30 or 60 minutes.")
    av = await _can_book(user_id, host)
    start = parse_dt(valid_iso(body.start))
    free = slots(av, await _blocked_times(host, av), body.minutes, utcnow())
    if start not in free:
        raise HTTPException(409, "That time isn't free any more. Pick another.")
    mine = await _blocked_times(user_id, None)
    if _taken(mine, start, start + timedelta(minutes=body.minutes)):
        raise HTTPException(409, "You already have a call booked then.")
    a = (await db.insert("appointments", {
        "host_id": host, "guest_id": user_id, "start_at": start.isoformat(),
        "end_at": (start + timedelta(minutes=body.minutes)).isoformat(), "kind": body.kind,
        "note": (body.note or "").strip() or None, "status": "pending", "updated_at": now_iso()}))[0]
    await _tell(a, host, f"{await name_of(user_id)} asked for a {_label(a)}")
    return await _appt_view(a, user_id)


def _label(a: dict) -> str:
    return {"audio": "call", "video": "video call", "meeting": "meeting"}[a["kind"]]


async def _tell(a: dict, to: str, title: str) -> None:
    await pusher.send(await device_tokens(to), data={"type": "appointment", "id": a["id"]}, title=title,
                      body="Open Commit Call to see the time.", tag=f"appt-{a['id']}")


async def _appt_view(a: dict, user_id: str) -> dict:
    hosting = a["host_id"] == user_id
    other = a["guest_id"] if hosting else a["host_id"]
    return {"id": a["id"], "hosting": hosting, "user_id": other, "name": await name_of(other),
            "start": a["start_at"], "end": a["end_at"], "kind": a["kind"], "note": a.get("note"),
            "status": a["status"], "scheduled_call_id": a.get("scheduled_call_id")}


@router.get("/v1/appointments")
async def my_appointments(user_id: str = CurrentUser):
    """Booked and asked-for calls, both ways: upcoming ones, and recent answers."""
    now = utcnow()
    rows = await db.select("appointments", host_id=user_id) + await db.select("appointments", guest_id=user_id)
    keep = [a for a in rows if parse_dt(a["end_at"]) > now - timedelta(hours=12)
            and (a["status"] in LIVE or parse_dt(a["updated_at"]) > now - timedelta(days=2))]
    return [await _appt_view(a, user_id) for a in sorted(keep, key=lambda a: parse_dt(a["start_at"]))]


class AnswerBody(BaseModel):
    action: Literal["confirm", "decline", "cancel"]


@router.patch("/v1/appointments/{aid}")
async def answer(aid: str, body: AnswerBody, user_id: str = CurrentUser):
    a = await db.get("appointments", id=aid)
    if not a or user_id not in (a["host_id"], a["guest_id"]):
        raise HTTPException(404, "booking not found")
    if a["status"] not in LIVE:
        raise HTTPException(409, "This booking was already cancelled or declined.")
    hosting, me = a["host_id"] == user_id, await name_of(user_id)
    patch: dict = {"updated_at": now_iso()}
    if body.action in ("confirm", "decline"):
        if not hosting or a["status"] != "pending":
            raise HTTPException(409, "Only the person whose calendar it is can answer, once.")
        if body.action == "decline":
            patch["status"] = "declined"
        else:
            if parse_dt(a["start_at"]) < utcnow():
                raise HTTPException(409, "That time has passed.")
            # The booker's phone rings at the time; answering it calls the host.
            s = (await db.insert("scheduled_calls", {
                "appointment_id": a["id"], "commitment_id": None, "from_user": a["guest_id"], "to_user": a["host_id"],
                "to_name": await name_of(a["host_id"]), "at": a["start_at"], "video": a["kind"] == "video",
                "meeting": a["kind"] == "meeting", "status": "scheduled", "response": "accepted",
                "updated_at": now_iso()}))[0]
            patch.update(status="confirmed", scheduled_call_id=s["id"])
        a = (await db.update("appointments", patch, id=aid))[0]
        await _tell(a, a["guest_id"], f"{me} {'accepted' if body.action == 'confirm' else 'declined'} your {_label(a)}")
        return await _appt_view(a, user_id)
    patch["status"] = "cancelled"
    a = (await db.update("appointments", patch, id=aid))[0]
    await cancel_call_of(a)
    await _tell(a, a["guest_id"] if hosting else a["host_id"], f"{me} cancelled the {_label(a)}")
    return await _appt_view(a, user_id)


async def cancel_call_of(a: dict) -> None:
    if a.get("scheduled_call_id"):
        await db.update("scheduled_calls", {"status": "cancelled", "updated_at": now_iso()},
                        id=a["scheduled_call_id"], status="scheduled")


async def planned_call_cancelled(s: dict, user_id: str) -> None:
    """The planned call behind a booking was cancelled or declined: so is the booking."""
    if s.get("appointment_id"):
        await db.update("appointments", {"status": "cancelled", "updated_at": now_iso()},
                        id=s["appointment_id"], status="confirmed")
