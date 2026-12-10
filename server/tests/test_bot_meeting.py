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
    sent = {url: body for url, body in bot.api.posts if url.endswith("/complete")}
    assert "/internal/calls/call-kemi/complete" not in sent            # never joined: nothing
    chidi = sent["/internal/calls/call-chidi/complete"]["segments"]
    assert [s["text"] for s in chidi] == ["Let's start.", "I'll send the photos tonight."]   # not what came after
    assert len(sent["/internal/calls/call-tunde/complete"]["segments"]) == 3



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
