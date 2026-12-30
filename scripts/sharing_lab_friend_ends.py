"""Two more scenarios for chapters with friends (docs/sharing-lab.md): ending a
chapter while things are under way (`friend-stop`), and many pictures in one
request (`friend-many`). `sharing_lab.py` calls `friend_ends` with itself.
"""
from __future__ import annotations

import time
import uuid
from concurrent.futures import ThreadPoolExecutor

TOO_LARGE, CANCELLED = 27, 20  # CKError.limitExceeded, .operationCancelled
INVITED, IS_IN = 1, 2  # CKShare.ParticipantAcceptanceStatus.pending, .accepted


def friend_ends(lab) -> tuple[type, ...]:
    LabError, GateRound = lab.LabError, lab.GateRound
    Leave = lab.FRIEND_CASES[0]

    class NothingToJoin(Exception):
        """The yes itself let the person in."""

    def accepted(answer: dict | None) -> bool:
        """Whether iCloud took any of it."""
        return lab.taken((answer or {}).get("request", answer) or {})

    def names(args: dict) -> list[str]:
        """The records a command sends, each of which must have its answer."""
        return [args[key] for key in ("gate", "word", "photo") if key in args] + ([lab.SHARE] if "person" in args else [])

    def judge_stop(stop: dict, others: dict[str, dict], sent: dict[str, list[str]]) -> GateRound:
        """Requests beside the end of the chapter. Taking one that was under
        way is no fault, the chapter goes with it; taking one that was sent
        after the end was confirmed is."""
        out = GateRound(first="change")
        if stop.get("code") != 0:
            out.unclear = f"ending the chapter: {stop.get('code')}"
            return out
        for what, answer in others.items():
            request = answer.get("request", answer)
            if accepted(answer):
                out.first = "act"
                if request.get("started", 0) >= stop["ended"]:
                    out.faults.append(f"{what}: accepted although sent after the end was confirmed")
            else:
                out.unclear = out.unclear or no_answer(what, answer, sent.get(what, []))
        return out

    def no_answer(what: str, answer: dict, sent: list[str]) -> str:
        """Why something iCloud did not take was not plainly refused either; "" if it was."""
        why = lab.not_refused(answer.get("request", answer), sent)
        return f"{what}: {answer.get('failed') or why}" if why else ""

    def judge_after(what: str, answer: dict, sent: list[str]) -> GateRound:
        """Something old, sent once the chapter has ended: only a plain no counts."""
        out = GateRound(first="change", lands=False)
        if accepted(answer):
            out.faults.append(f"{what}: accepted after the end")
        else:
            out.unclear = no_answer(what, answer, sent)
        return out

    def settled_by_answer(answer: dict) -> bool:
        """Whether the answer alone says that nothing is on its way any more."""
        request = answer.get("request", {})
        codes = set(request.get("saved", {}).values())
        return request.get("whole") == 0 and codes <= {0} or TOO_LARGE in {request.get("whole"), *codes}

    def judge_many(answer: dict, read: dict, *, gate: str, value: str, before: str, prefix: str, count: int) -> GateRound:
        """Pictures, words and the person's record in one request: all of it
        with the right bytes, or nothing. Without a settling answer the
        record was changed again before the read (`before` is that change), so
        the read is final but the record no longer tells which came."""
        out, request = GateRound(), answer.get("request", {})
        names = {f"{prefix}-{kind}-{index}" for kind in ("photo", "word") for index in range(count)}
        said, settled = request.get("saved", {}), settled_by_answer(answer)
        codes = {request.get("whole"), *said.values()} - {2, lab.IN_FAILED_BATCH}
        if 0 in said.values() and (lab.ASK_REFUSED | {lab.STALE_TAG, lab.IN_FAILED_BATCH, TOO_LARGE}) & set(said.values()):
            out.faults.append("a part of the request was saved")
        if "texts" not in read:
            out.unclear = "the read failed"
            return out
        there, text = names & set(read["texts"]), read["texts"].get(gate)
        out.first, out.lands = ("act", True) if there else ("change", False)
        if there and there != names:
            out.faults.append(f"only {len(there)} of {len(names)} records are there")
        if not settled and text == value:
            out.faults.append("the old request was taken after the record had been changed")
        elif text not in (value, before) or settled and bool(there) != (text == value):
            out.faults.append("the pictures and the record with them do not match")
        if request.get("whole") == 0 and settled and not there:
            out.faults.append("saved, and nothing of it can be read")
        wrong = [name for name in there if "-photo-" in name and read["pictures"].get(name) != answer.get("hashes", {}).get(name)]
        if wrong and answer.get("hashes"):
            out.faults.append(f"{len(wrong)} picture(s) without the right bytes")
        elif wrong:
            out.unclear = "the pictures are there, but what was sent is not known"
        if not settled:
            out.unclear = (f"no yes and no \"too large\" ({sorted(str(code) for code in codes) or answer.get('failed')}), "
                           f"{'landed all the same' if there else 'nothing landed'}")
        return out

    class FriendStopScenario(Leave):
        """The owner ends a chapter for good (its zone is deleted) while posts,
        an approval or a joining are under way; then everything old is tried
        again. Every round is a chapter of its own."""

        name = "friend-stop"
        core = ("posts", "approval", "joining", "late")
        beside = ()
        needed = {"ready", "clean"}
        close = 3
        offsets = (0, 150, -150, 0, 0, 0)

        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            self.ended: list[tuple] = []
            self.label = ""  # what this round's chapter holds its tags under

        def steps(self):
            return [step for step in super().steps() if step[0] in ("ready", "clean")] + [
                ("posts", "Ended while the owner and a member post / 停止的同时主人和成员都在发", self.step_posts),
                ("approval", "Ended while somebody is being approved / 停止的同时在同意别人加入", self.step_approval),
                ("joining", "Ended while somebody approved comes in / 停止的同时被同意的人正在加入", self.step_joining),
                ("late", "Nothing of it comes back later / 之后也不会再出现", self.step_late),
            ]

        def both_send(self, stopping: dict, op: str | None, joining: dict) -> tuple[dict, dict | None]:
            def answer(future):
                try:
                    return future.result()
                except (LabError, OSError) as error:
                    return {"failed": str(error)}
            with ThreadPoolExecutor(max_workers=2) as pool:
                owner = pool.submit(self.owner.send, "stopWhile", chapter=self.chapter, **stopping)
                partner = pool.submit(self.partner.send, op, chapter=self.chapter, **joining) if op else None
                return answer(owner), answer(partner) if partner else None

        def gone(self) -> bool:
            return not self.ask(self.owner, "stopThere")["there"]

        def rounds(self, case: str, play) -> str:
            """Three rounds in which all of it was under way at the same moment."""
            good = number = 0
            why = []
            while good < self.close and number < len(self.offsets):
                offset = self.offsets[number]
                number += 1
                self.label = f"{case}-{number}"
                try:
                    result, met = play(case, number, offset)
                except (LabError, OSError) as error:
                    result, met = GateRound(unclear=str(error)), False
                    self.report.rounds.append({"case": case, "round": number, **result.__dict__})
                self.faults += [f"{case} {number}: {fault}" for fault in result.faults]
                good += not result.unclear and met
                why += [result.unclear or "the two never met"] if result.unclear or not met else []
            text = f"{good} close rounds of {number}"
            return self.finish([text], [f"{case}: {'; '.join(why)}"] if good < self.close else [])

        def end(self, case: str, number: int, offset: int, stop: dict, others: dict[str, dict], sent: dict[str, list[str]],
                old) -> tuple[GateRound, bool]:
            """What was answered, then the look afterwards: nothing to read
            for either, and every request `old(when)` gives refused, now ("soon")
            and in `step_late`."""
            result = judge_stop(stop.get("stop", {}), others, sent)
            self.report.rounds.append({"case": case, "round": number, "offset": offset, "stop": stop, "others": others, **result.__dict__})
            met = all(lab.overlapped(answer.get("request", answer), stop.get("stop", {})) for answer in others.values())
            if stop.get("stop", {}).get("code") != 0:
                return result, met
            self.ended.append((self.label, self.chapter, self.url, self.person, old))
            # The faults so far are kept whatever happens now.
            try:
                self.look_at_end(case, result)
            except (LabError, OSError) as error:
                result.unclear = result.unclear or str(error)
            self.old_again(case, old("soon"), result)
            self.nothing_back(f"{case}, afterwards", result)
            return result, met

        def look_at_end(self, case: str, result) -> None:
            if self.shut(self.access_wait)["readable"]:
                result.faults.append(f"the member still reads {self.access_wait:.0f} s after the end")

        def old_again(self, case: str, old: list, result) -> None:
            for what, device, op, args in old:
                try:
                    answer = device.send(op, chapter=self.chapter, **args)
                except (LabError, OSError) as error:
                    answer = {"failed": str(error)}
                one = judge_after(what, answer, names(args))
                self.report.rounds.append({"case": f"{case}, afterwards", "what": what, "answer": answer, **one.__dict__})
                result.faults += one.faults
                result.unclear = result.unclear or one.unclear

        def nothing_back(self, case: str, result) -> None:
            """Each look by itself: one that fails must not hide the other."""
            for look in (self.gone, lambda: self.outside(case)):
                try:
                    if look() is False:
                        result.faults.append("the owner's chapter is there again")
                except (LabError, OSError) as error:
                    result.unclear = result.unclear or str(error)

        def old_upload(self, device) -> tuple:
            return (f"{device.name}'s held upload", device, "gateSave",
                    {"gate": self.person, "tag": self.label, "value": uuid.uuid4().hex, "word": self.fresh_name("word")})

        def new_word(self, device) -> tuple:
            return f"{device.name}'s new word", device, "gateSave", {"word": self.fresh_name("word")}

        def step_posts(self) -> str:
            def play(case, number, offset):
                self.ask_anew()
                self.let_in()
                self.record()
                self.hold(self.owner, self.person, self.label)
                self.hold(self.partner, self.person, self.label)
                start = int(time.time() * 1000) + 1500
                at, stop_at = start + max(-offset, 0), start + max(offset, 0)
                word, photo = self.fresh_name("word"), self.fresh_name("photo")
                stop, post = self.both_send(
                    {"stopAt": stop_at, "with": "gateSave", "at": at, "word": word},
                    "gateSave", {"gate": self.person, "tag": self.label, "value": uuid.uuid4().hex, "at": at, "photo": photo})
                return self.end(case, number, offset, stop, {"the member's photo": post, "the owner's word": stop.get("with") or {}},
                                {"the member's photo": [self.person, photo], "the owner's word": [word]},
                                lambda when: [make(device) for device in (self.partner, self.owner) for make in (self.old_upload, self.new_word)])
            return self.rounds("posts", play)

        def step_approval(self) -> str:
            def play(case, number, offset):
                self.ask_anew()
                if self.waiting is None:
                    raise LabError("UNCLEAR: nobody asked")
                told = self.waiting["requesters"][0]["gate"] or "untold"
                self.record()
                self.hold(self.owner, self.person, self.label)
                # The share as it was before the end: for the approval beside it, and for two after it.
                for when in ("beside", "soon", "late"):
                    self.ask(self.owner, "askHold", label=f"{self.label}-{when}")
                label = self.label

                def approve(when: str) -> dict:
                    return {"answer": "approve", "person": told, "gate": self.person, "tag": label, "label": f"{label}-{when}",
                            "value": uuid.uuid4().hex}
                start = int(time.time() * 1000) + 3000  # An approval looks the person up first.
                stop, _ = self.both_send({"stopAt": start + max(offset, 0), "with": "askMixed", "at": start + max(-offset, 0),
                                           **approve("beside")},
                                         None, {})

                def old(when: str) -> list:
                    return [self.old_upload(self.owner), ("the held approval", self.owner, "askMixed", approve(when))]
                return self.end(case, number, offset, stop, {"the approval": stop.get("with") or {}},
                                {"the approval": [lab.SHARE, self.person]}, old)
            return self.rounds("approval", play)

        def step_joining(self) -> str:
            def play(case, number, offset):
                self.ask_anew()
                self.answer("approve")
                self.record()
                self.hold(self.owner, self.person, self.label)
                deadline = self.clock() + self.access_wait
                while True:  # Measured 12-30: the link says "in" right after the yes, 6 of 6.
                    try:
                        status = self.ask(self.partner, "stopHoldLink", url=self.url)["status"]
                    except LabError as error:
                        status = error
                    if status == IS_IN:
                        raise NothingToJoin
                    if status == INVITED:
                        break
                    if self.clock() >= deadline:
                        raise LabError(f"UNCLEAR: the link does not show the yes: {status}")
                    self.sleep(5)
                start = int(time.time() * 1000) + 1500
                stop, joined = self.both_send({"stopAt": start + max(offset, 0)}, "stopAccept", {"at": start + max(-offset, 0)})

                def old(when: str) -> list:
                    return [("accepting with the held link", self.partner, "stopAccept", {}), self.old_upload(self.owner)]
                return self.end(case, number, offset, stop, {"the joining": joined}, {}, old)
            try:
                return self.rounds("joining", play)
            except NothingToJoin:
                self.core = tuple(name for name in self.core if name != "joining")  # The FACTS claim nothing about it.
                self.report.rounds.append({"case": "joining", "existsByRequest": False, "link": IS_IN})
                return "does not exist by request: the yes itself lets the person in, nothing is left to accept (not a race that was tried)"

        def step_late(self) -> str:
            if not self.ended:
                raise LabError("UNCLEAR: no chapter was ended")
            self.sleep(self.late_wait)
            unclear = []
            for case, self.chapter, self.url, self.person, old in self.ended:
                self.label, result = case, GateRound()
                self.nothing_back(f"{case}, later", result)
                self.old_again(f"{case}, later", old("late"), result)
                self.nothing_back(f"{case}, at the very end", result)
                self.faults += [f"{case}, later: {fault}" for fault in result.faults]
                unclear += [f"{case}: {result.unclear}"] if result.unclear else []
            return self.finish([f"{len(self.ended)} ended chapters looked at again"], unclear)

    class FriendManyScenario(lab.FriendGateScenario):
        """1, 30 and 60 pictures of 400 to 800 KB, each with a word, in one
        request: does it go through, how long does it take, is it whole when
        given up, and does somebody else's writing beside it matter."""

        name = "friend-many"
        core = ("sizes", "given-up", "beside", "late")
        beside = ("controls",)
        sizes = (1, 30, 60)
        few = 8

        def steps(self):
            kept = ("ready", "clean", "chapter", "controls")
            return [step for step in super().steps() if step[0] in kept] + [
                ("sizes", "1, 30 and 60 pictures in one request / 一次发 1、30、60 张", self.step_sizes),
                ("given-up", "Given up on the way: all of it or nothing / 途中放弃：要么全有，要么全无", self.step_given_up),
                ("beside", "While the other person keeps writing / 对方同时不停在写", self.step_beside),
                ("late", "Nothing changes later / 之后没有变化", self.step_late),
            ]

        def look(self, device, prefix: str) -> dict:
            try:
                return device.send("manyRead", wait=900, chapter=self.chapter, prefix=prefix)
            except (LabError, OSError) as error:
                return {"failed": str(error)}

        def many(self, case: str, number: int, count: int, *, beside=None, **extra) -> tuple[GateRound, dict, dict]:
            gate, value, prefix = self.gates[self.partner], uuid.uuid4().hex, self.fresh_name("many")
            self.hold(self.partner, gate)
            before, broke = self.known[gate], None

            def post() -> dict:
                try:
                    return self.partner.send("manySave", wait=960, chapter=self.chapter, gate=gate, tag="old", value=value,
                                             prefix=prefix, count=count, **extra)
                except (LabError, OSError) as error:
                    return {"failed": str(error)}
            if beside is None:
                answer = post()
            else:
                with ThreadPoolExecutor(max_workers=1) as pool:
                    posting = pool.submit(post)
                    try:
                        beside(posting)
                    except (LabError, OSError, KeyError, TypeError, ValueError) as error:
                        broke = error
                    answer = posting.result()
            try:
                if not settled_by_answer(answer):
                    # It may still land. A confirmed change of the record ends that; only then a read is final.
                    self.settle(gate)
                    before = self.known[gate]
                read = self.look(self.owner, prefix)
            except (LabError, OSError, KeyError, TypeError, ValueError) as error:
                broke, read = broke or error, {"failed": str(error)}
            # What broke off is raised only after the answer was judged and written down.
            result = judge_many(answer, read, gate=gate, value=value, before=before, prefix=prefix, count=count)
            for name in (f"{prefix}-photo-0", f"{prefix}-word-{count - 1}"):
                if result.lands is not None:
                    self.ledger[name] = result.lands
            if settled_by_answer(answer):
                self.known.pop(gate, None)
                if not result.unclear and not result.faults:
                    self.known[gate] = value if result.lands else before
            self.faults += [f"{case} {number}: {fault}" for fault in result.faults]
            request = answer.get("request", {})
            self.report.rounds.append({"case": case, "round": number, "count": count, "bytes": answer.get("bytes"),
                                       "whole": request.get("whole"),
                                       "codes": sorted({str(code) for code in request.get("saved", {}).values()}), "failed": answer.get("failed"),
                                       "sendSeconds": (request.get("ended", 0) - request.get("started", 0)) / 1000,
                                       "readSeconds": (read.get("ended", 0) - read.get("started", 0)) / 1000,
                                       "listSeconds": (read.get("listed", 0) - read.get("started", 0)) / 1000,
                                       "pages": read.get("pages"), **result.__dict__})
            if broke:
                raise broke
            self.breathe(request)
            return result, answer, self.report.rounds[-1]

        def step_sizes(self) -> str:
            lines, unclear = [], []
            for count in self.sizes:
                for number in (1, 2):
                    result, answer, row = self.many("sizes", number, count)
                    if not result.unclear:
                        break
                size = (answer.get("bytes") or 0) / 1e6
                if result.unclear:
                    unclear.append(f"{count}: {result.unclear}")
                elif result.lands:
                    lines.append(f"{count} ({size:.0f} MB): sent in {row['sendSeconds']:.0f} s, listed in {row['listSeconds']:.1f} s, "
                                 f"all loaded in {row['readSeconds']:.0f} s")
                else:
                    lines.append(f"{count} ({size:.0f} MB): TOO LARGE for one request (code {TOO_LARGE}), nothing of it saved")
            return self.finish(lines, unclear)

        def step_given_up(self) -> str:
            landed = clear = 0
            times = (300, 1500, 4000, 8000)
            for number, moment in enumerate(times, 1):
                result, answer, _ = self.many("given up", number, self.few, cancelAfter=moment)
                request = answer.get("request", {})
                really = CANCELLED in {request.get("whole"), *request.get("saved", {}).values()}
                # An answer in time is no giving up; another error may mean that nothing was ever sent.
                clear += really and result.lands is not None
                landed += really and bool(result.lands)
            text = f"{clear} given up of {len(times)}, landed all the same: {landed}"
            return self.finish([text], [] if clear >= 2 else ["fewer than two were given up on the way"])

        def step_beside(self) -> str:
            gate, words, refused = self.gates[self.owner], [], []  # words: the requests

            def writing(posting) -> None:
                self.hold(self.owner, gate)
                tag = "old"
                while not posting.done() or not words:
                    word, value = self.fresh_name("word"), uuid.uuid4().hex
                    request = self.save(self.owner, gate=gate, tag=tag, value=value, keep="kept", word=word)
                    if lab.gate_verdict(request, gate, [word]) != "saved":
                        refused.append(lab.gate_verdict(request, gate, [word]))
                        return
                    words.append(request)
                    self.ledger[word] = True
                    tag = "kept"
                    self.sleep(0.5)
            result, answer, row = self.many("beside", 1, self.few, beside=writing)
            met = sum(lab.overlapped(one, answer.get("request", {})) for one in words)
            text = f"{self.few} pictures in {row['sendSeconds']:.0f} s while the other posted {met} words"
            if refused:
                raise LabError(f"UNCLEAR: the other person's word was not saved: {refused[0]}; {text}")
            unclear = [result.unclear] if result.unclear else [] if result.lands else ["the pictures did not land"]
            return self.finish([text], unclear + ([] if met else ["no word was under way beside them"]))

    return FriendStopScenario, FriendManyScenario
