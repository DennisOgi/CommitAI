"""The call bot's meeting rule, without a real Daily room: who gets which lines."""

import asyncio

from commitai.bot import CallBot


class FakeApi:
    def __init__(self):
        self.posts = []

    async def post(self, url, json=None):
        self.posts.append((url, json))

        class R:
            status_code = 200
        return R()


class FakeTask:
    async def queue_frame(self, _frame):
        pass


def make_bot(employees):
    bot = CallBot.__new__(CallBot)   # skip the Daily transport
    bot.cfg = {"keep_audio": False}
    bot.call_id = "host"
    bot.record, bot.voicemail_greeting, bot.group = True, None, True
    bot.employees = {u: f"call-{u}" for u in employees}
    bot.participants, bot.ever, bot.names, bot.segments = {}, {}, {}, []
    bot.t0, bot.answered, bot.announced, bot.finished = 0.0, True, True, False
    bot.api, bot.task = FakeApi(), FakeTask()
    bot.live = None
    bot.alone_timer = None
    return bot


def test_people_only_get_the_meeting_lines_said_while_they_were_there():
    bot = make_bot(["tunde", "chidi", "kemi"])
    bot.ever = {"p1": "tunde", "p2": "chidi", "p3": "kemi"}
    everyone = frozenset({"tunde", "chidi", "kemi"})
    bot.segments = [
        ("p1", "Let's start.", 0, everyone),
        ("p2", "I'll send the photos tonight.", 1000, everyone),
        # Chidi has left; Kemi never joined (she declined and isn't in `ever`).
        ("p1", "Between us, I'll fix the budget.", 5000, frozenset({"tunde"})),
    ]
    bot.ever.pop("p3")
    asyncio.run(bot.finish())
    # The meeting is posted ONCE (so everyone's commitments agree), with who said each line and
    # who was there at the time; the server hands each person only their part.
    [(url, body)] = [(u, b) for u, b in bot.api.posts if u.endswith("/complete")]
    assert url == "/internal/meetings/host/complete"
    assert {p["user_id"] for p in body["participants"]} == {"tunde", "chidi"}     # Kemi never joined
    lines = body["segments"]
    assert [l["user_id"] for l in lines] == ["tunde", "chidi", "tunde"]
    assert lines[2]["present"] == ["tunde"]                                        # Chidi had left


def test_a_meeting_left_with_one_person_waits_before_ending():
    async def run():
        bot = make_bot(["tunde", "chidi"])
        ended = []

        async def finish():
            ended.append(True)
        bot.finish = finish
        bot.participants = {"p1": "tunde"}           # Chidi just left; Kemi may still join
        await bot._finish_if_still_alone(wait_s=0.01)
        assert ended == [True]

        ended.clear()
        bot.participants = {"p1": "tunde"}
        waiting = asyncio.ensure_future(bot._finish_if_still_alone(wait_s=0.05))
        bot.participants["p3"] = "kemi"               # someone joined in time
        await waiting
        assert ended == []
    asyncio.run(run())


def test_nothing_is_transcribed_before_someone_picks_up():
    async def run():
        bot = make_bot(["tunde", "chidi"])
        bot.answered = False
        bot.participants = {"p1": "tunde"}
        bot.ever = dict(bot.participants)
        await bot._on_transcript({"participantId": "p1", "text": "Hello? Is this ringing?"})
        assert bot.segments == []
        bot.answered = True
        bot.participants["p2"] = "chidi"
        bot.ever["p2"] = "chidi"

        class Quiet:
            def detect(self, *_a):
                return []
        bot.live = Quiet()
        await bot._on_transcript({"participantId": "p1", "text": "Hi Chidi, I'll send it today."})
        assert len(bot.segments) == 1
    asyncio.run(run())


def test_meeting_is_read_once_and_everyone_gets_the_same_commitments_from_their_side():
    """Server side: the same promise is 'mine' for the person who made it and 'theirs' for the
    others; a promise made after someone left doesn't reach them."""
    from fastapi.testclient import TestClient

    from commitai.api import app, db
    from commitai.seed import CHIDI, TUNDE
    H = {"X-Internal-Key": __import__("commitai.config", fromlist=["settings"]).settings.internal_api_key}
    with TestClient(app) as c:
        def leg(uid, direction):
            row = {"user_id": uid, "direction": direction, "mode": "personal", "channel": "app", "group_call": True,
                   "status": "completed", "processing": "pending", "daily_room": "m1", "started_at": "2026-12-11T09:00:00+00:00",
                   "answered_at": "2026-12-11T09:00:05+00:00", "counterpart_name": "meeting"}
            return asyncio.run(db.insert("calls", row))[0]["id"]
        t_call, c_call = leg(TUNDE, "outbound"), leg(CHIDI, "inbound")
        both = [TUNDE, CHIDI]
        r = c.post(f"/internal/meetings/{t_call}/complete", headers=H, json={
            "participants": [{"user_id": TUNDE, "call_id": t_call}, {"user_id": CHIDI, "call_id": c_call}],
            "segments": [
                {"user_id": TUNDE, "name": "Tunde Bakare", "text": "Welcome everyone.", "offset_ms": 0, "present": both},
                {"user_id": CHIDI, "name": "Chidi Nwosu", "text": "I will send you the photos tomorrow.", "offset_ms": 2000, "present": both},
                {"user_id": TUNDE, "name": "Tunde Bakare", "text": "I will send the invoice by Friday.", "offset_ms": 9000, "present": [TUNDE]},
            ]})
        assert r.status_code == 200, r.text
        tunde = {m["quote"]: m for m in asyncio.run(db.select("commitments", call_id=t_call))}
        chidi = {m["quote"]: m for m in asyncio.run(db.select("commitments", call_id=c_call))}
        photos = next(q for q in tunde if "photos" in q)
        assert tunde[photos]["owner"] == "client" and chidi[photos]["owner"] == "employee"   # Chidi promised
        assert tunde[photos]["source"] == "meeting" and chidi[photos]["status"] == "pending_review"
        assert any("invoice" in q for q in tunde)                                              # Tunde's own, after Chidi left
        assert not any("invoice" in q for q in chidi)
        assert asyncio.run(db.get("calls", id=c_call))["processing"] == "done"
