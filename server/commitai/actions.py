"""What the app can do about a commitment. Today: make the call the user promised.

Only words here, no database: is this a promise to call, who is to be called, and was a clock
time said? A wrong call is worse than no offer, so anything unclear means no offer.
"""

from __future__ import annotations

import re
from datetime import datetime
from zoneinfo import ZoneInfo

from .extractor import spoken_time

_VERB = r"(?:(?:video|voice|phone)[ -]?call|call|phone|ring)"
# "Call Stella at 9pm", "Call back", "Dr Bello to call at midnight"
_CALL = re.compile(
    rf"^(?:(?P<subject>[^,;:]{{1,60}}?) to )?(?P<verb>{_VERB})\b"
    r"(?!\s*[-']|\s+(?:off|out|in sick|cent|log|record|note))(?P<rest>.*)$", re.I)
# "Give Stella a call", "Have a call with Stella"
_GIVE = re.compile(
    r"^(?:(?P<subject>[^,;:]{1,60}?) to )?give\s+(?:(?P<who>.+?)\s+)?(?:a|another)\s+"
    r"(?:(?:quick|short|video|phone)\s+)*(?:call|ring)\b", re.I)
_HAVE = re.compile(
    r"\b(?:have|do|hold|make|place)\s+(?:a|another)\s+(?:(?:quick|short|video|phone|follow-up)\s+)*call\s+"
    r"(?:with|to)\s+(?P<rest>.*)$", re.I)
_STOP = re.compile(
    r"\s*(?:$|[,.;:!?(]|\b(?:back|again|later|now|at|by|on|in|before|after|around|about|regarding|concerning|for|to|"
    r"with|when|once|if|and|or|tomorrow|today|tonight|this|next|every|first|immediately|asap|soon|shortly|via|from|"
    r"noon|midnight|monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b)", re.I)
# The person on the other side of the conversation. "him"/"her"/"them" may be somebody else: not here.
_YOU = {"", "you", "client", "the client", "customer", "the customer", "caller", "the caller"}
_TITLES = {"dr", "mr", "mrs", "ms", "miss", "prof", "chief", "engr", "barr", "alhaji", "pastor", "sir", "madam"}


def _name_in(rest: str) -> str:
    """The name at the start of "Stella Obi tomorrow at 2pm"."""
    rest = rest.strip()
    # "Dr. Bello": the dot is part of the title, not the end of the sentence.
    rest = re.sub(r"^(dr|mr|mrs|ms|prof|engr|barr)\.\s*", r"\1 ", rest, flags=re.I)
    m = _STOP.search(rest)
    return rest[:m.start()] if m else rest


def call_target(title: str) -> str | None:
    """Who a commitment says will be called: a name, "" for the other person in the conversation,
    or None when it isn't a promise to call."""
    t = re.sub(r"\s+", " ", title or "").strip()
    if m := _GIVE.match(t):
        who = m.group("who") or ""
    elif m := _CALL.match(t):
        who = _name_in(re.sub(r"^\s*back\b", "", m.group("rest"), flags=re.I))
    elif m := _HAVE.search(t):
        who = _name_in(m.group("rest"))
    else:
        return None
    who = who.strip()
    return "" if who.lower() in _YOU else who


def _words(name: str) -> set[str]:
    return {w for w in re.findall(r"[^\W\d_]+", name.lower()) if w not in _TITLES}


def same_person(said: str, full_name: str) -> bool:
    """"Stella" is "Stella Obi", "Dr Bello" is "Bello Musa": every word said is in the name."""
    a = _words(said)
    return bool(a) and a <= _words(full_name)


def is_video(title: str) -> bool:
    return bool(re.search(r"\bvideo\b", title or "", re.I))


def exact_time(c: dict, tz: ZoneInfo) -> bool:
    """Is the deadline a real clock time ("at 2pm", "in 20 minutes") and not "some time tomorrow"?"""
    due = c.get("due_at")
    if not due:
        return False
    for said in (c.get("due_text"), c.get("title"), c.get("quote")):
        if said and (spoken_time(said) or re.search(r"\bin (an?|\d+|[a-z]+) (minute|hour)s?\b", said, re.I)):
            return True
    local = datetime.fromisoformat(due.replace("Z", "+00:00")).astimezone(tz)
    # The hours we fill in ourselves when only a day was said; anything else was picked by the user.
    return (local.hour, local.minute) not in {(17, 0), (10, 0), (21, 0), (0, 0)}
