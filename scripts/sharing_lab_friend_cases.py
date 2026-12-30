"""More questions to iCloud for chapters with friends (docs/sharing-lab.md):
leaving and returning (`friend-leave`), approving and removing together with
the person's record (`friend-approve`), and writing under a photo that is
being taken out (`friend-caption`), and leaving in System Settings
(`friend-settings`, a person does that). In a file of its own because of its
size; `sharing_lab.py` calls `friend_cases` with itself.
"""
from __future__ import annotations

import plistlib
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

IN = 2  # CKShare.ParticipantAcceptanceStatus.accepted (1 is pending, 3 removed)


def friend_cases(lab) -> tuple[type, ...]:
    LabError, GateRound = lab.LabError, lab.GateRound
    STALE, REST, SHARE = lab.STALE_TAG, lab.IN_FAILED_BATCH, lab.SHARE

    def judge_mixed(request: dict, *, gate: str, stale: str, text: str | None, before: str, members: int, were: int):
        """The share and a person's record in one request, `stale` ("share" or
        "record") with an old tag: neither may change, for that reason."""
        out = GateRound(first="change")
        said = request.get("saved", {})
        refuser, other = (SHARE, gate) if stale == "share" else (gate, SHARE)
        if 0 in said.values():
            out.faults.append(f"a request with an old {stale} was accepted, at least in part")
        elif said.get(refuser) != STALE:
            out.unclear = f"request {request.get('whole')}, {stale} {said.get(refuser)}"
        elif said.get(other) not in (REST, None):
            out.unclear = f"refused for the other half too ({said.get(other)})"
        if text != before:
            out.faults.append("the person's record changed all the same")
        if members != were:
            out.faults.append("the list of people changed all the same")
        return out

    def judge_out(request: dict, read: dict, *, gate: str, content: str, before: str):
        """An upload sent by somebody who has left. Only the owner can look."""
        out = GateRound(first="change", lands=False)
        if lab.taken(request):
            out.faults.append("an upload was accepted after its sender had left")
        elif why := lab.not_refused(request, [gate, content]):
            out.unclear = f"upload while out: {why}"
        if not lab.read_worked(read):
            out.unclear = out.unclear or "the read failed"
            return out
        if lab.gate_text(read, content) is not None:
            out.faults.append("the upload of somebody who had left is there")
        if lab.gate_text(read, gate) != before:
            out.faults.append("somebody who had left changed the record")
        return out

    def judge_leave_race(answer: dict, read: dict, *, gate: str, content: str, value: str, before: str):
        """An upload under way while its sender leaves, and the owner's read
        begun after both were answered: all of it or nothing, and no change
        later (`step_late`)."""
        out, act = GateRound(), answer["act"]
        said = lab.gate_verdict(act, gate, [content])
        if said == "half":
            out.faults.append("a part of the upload was saved")
        too_late = answer["left"].get("code") == 0 and act.get("started", 0) >= answer["left"]["ended"]
        if too_late and said == "saved":  # Said by iCloud itself, whatever the read shows.
            out.faults.append("an upload sent after leaving was confirmed was accepted")
        if not lab.read_worked(read):
            out.unclear = "the read failed"
            return out
        there, text = lab.gate_text(read, content) is not None, lab.gate_text(read, gate)
        out.first = "act" if there else "change"
        if there != (text == value) or text not in (value, before):
            out.faults.append("the upload and the record with it do not match")
        if said == "saved" and not there:
            out.faults.append("the upload was saved and cannot be read")
        if too_late and there and said != "saved":
            out.faults.append("an upload sent after leaving was confirmed was accepted")
        if there or said == "saved":
            out.lands = True
        elif not lab.taken(act) and not lab.not_refused(act, [gate, content]):
            out.lands = False
        else:
            out.unclear = f"upload: {said}"
        if answer["left"].get("code") != 0:
            out.unclear = out.unclear or f"leaving: {answer['left'].get('code')}"
        return out

    def judge_caption(post: dict, delete: dict, reads: list[dict], *, gate: str, word: str, photo: str):
        """A word posted under a photo while the photo is deleted: the two
        have nothing to do with each other, so both must happen."""
        out = GateRound()
        if delete.get("deleted", {}).get(photo) != 0:
            out.unclear = f"delete {delete.get('whole')}"
        said = lab.gate_verdict(post, gate, [word])
        worked = [read for read in reads if lab.read_worked(read)]
        if len(worked) < len(reads) or not reads:
            out.unclear = out.unclear or "a read failed"
        there = [lab.gate_text(read, word) is not None for read in worked]
        if not out.unclear and any(lab.gate_text(read, photo) is not None for read in worked):
            out.faults.append("the deleted photo is there")
        if said == "half":
            out.faults.append("a part of the post was saved")
        if said == "saved" and not all(there):
            out.faults.append("the word was saved and cannot be read")
        elif said == "refused" and there and not any(there):
            # Refused although it landed: CloudKit sent it twice.
            out.faults.append("the word was refused for an old tag that was current")
        elif said == "refused" and any(there) and not all(there):
            out.faults.append("only one of the two reads the word")
        elif said not in ("saved", "refused"):
            out.unclear = out.unclear or f"post {said}"
        out.lands = True if there and all(there) else None
        out.first = "act" if post.get("ended", 0) <= delete.get("ended", 0) else "change"
        return out

    class Cases(lab.FriendLinkScenario, lab.FriendDeleteScenario):
        """One chapter whose starter made the person's writing record."""

        beside = ()

        def record(self) -> None:
            """As a starter's app would: made with the approval, for the ID
            of the person who asked."""
            self.gates[self.partner] = self.person
            value = uuid.uuid4().hex
            said = lab.gate_verdict(self.save(self.owner, gate=self.person, tag="new", value=value), self.person, [])
            if said != "saved":
                raise LabError(f"UNCLEAR: the person's record could not be made: {said}")

        def members(self) -> list[dict]:
            return [one for one in self.ask(self.owner, "askList")["members"] if one["status"] != 3]

        def owner_read(self) -> dict:
            try:
                return self.read(self.owner)
            except (LabError, OSError) as error:
                return {"failed": str(error)}

        def step_late(self) -> str:
            """The starter looks once more; the other may be out by now."""
            self.sleep(self.late_wait)
            read = self.read(self.owner)
            names = {record["name"] for record in read["records"]}
            for name, lands in sorted(self.ledger.items()):
                if lands != (name in names):
                    self.faults.append(f"{name} is missing" if lands else f"{name} appeared later")
            unclear = ["nothing refused to look for"] if all(self.ledger.values()) else []
            if self.known.get(self.person) is None:
                unclear.append("what the person's record should say is not known")
            self.shown(self.owner, self.person, lab.gate_text(read, self.person))
            text = f"{sum(self.ledger.values())} there, {len(self.ledger) - sum(self.ledger.values())} not"
            return self.finish([text], unclear)

    class FriendLeaveScenario(Cases):
        """An approved requester leaves in the app: what tells the starter
        and the person's own app, the return, and uploads held across it."""

        name = "friend-leave"
        core = ("in", "leave", "back", "old-upload", "race", "late")
        needed = {"ready", "clean", "in"}
        clear_rounds, each_first, most_rounds = 6, 2, 16

        def steps(self):
            return [
                ("ready", "Both apps signed in, development environment / 两边已登录、开发环境", self.step_ready),
                ("clean", "Leftovers from earlier runs removed / 清掉上次留下的", self.step_clean),
                ("in", "Asked, approved, in / 申请、同意、加入", self.step_in),
                ("leave", "After leaving, both sides can tell before the link is accepted again / 退出后，再次接受之前两边都看得出来",
                 self.step_leave),
                ("back", "The old link lets the same person back in / 用旧链接能回来", self.step_back),
                ("old-upload", "An upload held across leaving never lands / 退出前留下的上传不会再成功", self.step_old_upload),
                ("race", "Leaving while an upload is under way: all of it or nothing / 上传途中退出，要么全有要么全无", self.step_race),
                ("late", "Nothing changes later / 之后没有变化", self.step_late),
            ]

        def look(self) -> dict:
            """What the person's app is told by the link WITHOUT accepting,
            and what stands in the starter's list."""
            opened = self.ask(self.partner, "askOpen", url=self.url)
            code = opened.get("lookedAt")
            if code != 0 and code not in lab.ASK_REFUSED:
                raise LabError(f"UNCLEAR: looking at the link: {code}")
            people = self.ask(self.owner, "askList")["members"]
            return {"link": opened.get("status") if code == 0 else f"refused {code}",
                    "list": people[0]["status"] if people else "nobody", "told": people[0]["gate"] == self.person if people else None}

        def step_in(self) -> str:
            self.ask_anew()
            how = self.let_in()
            self.record()
            deadline = self.clock() + self.access_wait
            while True:
                self.inside_look = self.look()
                if self.inside_look["link"] == self.inside_look["list"] == IN:
                    break
                if self.clock() >= deadline:
                    raise LabError(f"UNCLEAR: somebody who is in is not shown as in: {self.inside_look}")
                self.sleep(5)
            self.report.rounds.append({"case": "in", "firstStatus": self.first_status, **self.inside_look})
            return f"{how}; before the first accept the link said {self.first_status}, now link and list say {IN}"

        left = False

        def leave(self) -> None:
            self.left = False
            self.ask(self.partner, "gateLeave")
            access = self.shut(self.access_wait)
            if access["readable"] or access.get("readCode", 26) not in lab.ASK_REFUSED:
                raise LabError(f"UNCLEAR: still reads {self.access_wait:.0f} s after leaving, or nobody knows: {access.get('readCode')}")
            self.left = True

        def step_leave(self) -> str:
            self.leave()
            return self.told_after_leaving("left")

        def told_after_leaving(self, case: str) -> str:
            deadline = self.clock() + self.access_wait
            while True:
                try:
                    seen = self.look()
                except (LabError, OSError):
                    # A moment offline: there is time left, and a person's leaving is not repeated.
                    if self.clock() >= deadline:
                        raise
                    seen = {"link": IN, "list": IN}
                if IN not in (seen["link"], seen["list"]) or self.clock() >= deadline:
                    break
                self.sleep(5)
            if "told" not in seen:
                raise LabError("UNCLEAR: no look at link and list after leaving went through")
            self.report.rounds.append({"case": case, **seen})
            text = (f"after leaving the link says {seen['link']} and the starter's list {seen['list']} (its ID told: {seen['told']}); "
                    f"the link says the same to somebody approved who never accepted: {seen['link'] == self.first_status}")
            still = [name for name in ("link", "list") if seen[name] == IN]
            if still:
                raise LabError(f"UNCLEAR: {' and '.join(still)} still say 'in' {self.access_wait:.0f} s after leaving "
                               f"(if a second run says the same, take it as: it cannot be told); {text}")
            return text

        def step_back(self) -> str:
            if not self.left:
                raise LabError("UNCLEAR: nobody had left")
            text, seen = self.enter(), self.look()
            self.report.rounds.append({"case": "back", **seen})
            return f"{text}; then the link says {seen['link']} and the list {seen['list']}"

        def again(self) -> None:
            """In, whatever the round before did."""
            if self.outcome.get("back") != "holds":
                raise LabError("UNCLEAR: nobody comes back, so leaving cannot be repeated")
            if not self.inside():
                self.enter()

        def old_upload_round(self, case: str, number: int):
            gate = self.person
            self.again()
            self.hold(self.partner, gate)
            before = self.known[gate]
            self.leave()
            photo = self.fresh_name("photo")
            self.ledger[photo] = False
            request = self.ask(self.partner, "gateSave", gate=gate, tag="old", value=uuid.uuid4().hex, photo=photo)["request"]
            read = self.owner_read()
            out = judge_out(request, read, gate=gate, content=photo, before=before)
            self.note(case + ", while out", number, out, gate, photo, request=request, look={"read": read}, before=before)
            if out.faults:
                return out, False
            # What a starter's app does with somebody who left: a new record state.
            current, late = uuid.uuid4().hex, self.fresh_name("photo")
            if lab.gate_verdict(self.save(self.owner, gate=gate, tag="fresh", value=current), gate, []) != "saved":
                raise LabError("UNCLEAR: the starter could not change the record")
            self.enter()
            self.ledger[late] = False
            request = self.save(self.partner, gate=gate, tag="old", value=uuid.uuid4().hex, photo=late)
            back = lab.judge_stale(request, self.both(), gate=gate, content=late, current=current)
            self.note(case + ", after the return", number, back, gate, late, request=request)
            back.unclear = back.unclear or out.unclear
            return back, False

        def step_old_upload(self) -> str:
            self.again()
            return self.repeat_all([("an upload held across leaving", self.person, self.old_upload_round)])

        def race_round_leaving(self, case: str, number: int, offset: int):
            gate, photo, value = self.person, self.fresh_name("photo"), uuid.uuid4().hex
            self.again()
            self.hold(self.partner, gate)
            before = self.known[gate]
            answer = self.ask(self.partner, "gateLeaveWhile", gate=gate, tag="old", value=value, photo=photo,
                              actAfter=str(max(-offset, 0)), leaveAfter=str(max(offset, 0)))
            read = self.owner_read()
            result = judge_leave_race(answer, read, gate=gate, content=photo, value=value, before=before)
            if not result.unclear:
                self.known[gate] = value if result.first == "act" else before
            after = result.first == "act" and answer["act"].get("ended", 0) > answer["left"].get("ended", 0)
            self.after_leaving += after
            self.note(case, number, result, gate, photo, offset=offset, answer=answer, look={"read": read}, before=before, value=value)
            self.breathe(answer["act"])
            return result, lab.overlapped(answer["act"], answer["left"])

        def step_race(self) -> str:
            self.again()
            self.after_leaving = 0
            line, short = self.play("an upload while its sender leaves", self.person, 400, lambda number, offset:
                                    self.race_round_leaving("race", number, offset), search=True)
            line = line.replace("act first", "landed").replace("gate first", "did not")
            return self.finish([line, f"landed with an answer later than the one to leaving: {self.after_leaving}"],
                               [short] if short else [])

    class FriendSettingsScenario(FriendLeaveScenario):
        """Somebody who is in stays in while a person looks for the share in
        the friend's System Settings and, if they can, leaves there. No script
        touches System Settings. Then what the starter sees."""

        name = "friend-settings"
        core = ("settings", "after")
        needed = {"ready", "clean", "in", "settings"}
        person_wait = 14400.0  # Started before the person comes.

        def steps(self):
            return [step for step in super().steps() if step[0] in ("ready", "clean", "in")] + [
                ("settings", "A person looks in System Settings and leaves there if possible / 有人在系统设置里找，能退出就在那里退出",
                 self.step_settings),
                ("after", "What the starter sees, and an upload held since before / 之后篇章主人看到什么，之前留下的上传", self.step_after),
            ]

        seen_file = lab.DEFAULT_ROOT / "settings-seen.txt"
        # The chapter's link as a file a person can double-click in the friend's
        # user (`friend-tap` can't show what a page or panel then offers).
        click_file = Path(lab.DEFAULT_SHARED) / "Click me.webloc"

        def seen(self) -> str | None:
            """What the person says they saw, written down by whoever runs this; ends the wait."""
            try:
                return self.seen_file.read_text().strip() or None
            except OSError:
                return None

        def step_settings(self) -> str:
            self.seen_file.unlink(missing_ok=True)
            self.hold(self.partner, self.person)
            self.before = self.known[self.person]
            try:
                self.click_file.write_bytes(plistlib.dumps({"URL": self.url}))
                self.click_file.chmod(0o644)
            except OSError as error:  # Only the look at the link falls away.
                print(f"No file to click on: {error}", flush=True)
            try:
                return self.wait_for_person()
            finally:
                try:
                    self.click_file.unlink(missing_ok=True)
                except OSError as error:
                    self.report.notes.append(f"{self.click_file.name} is still there: {error.strerror}")

        def wait_for_person(self) -> str:
            print(f"The person can look now. When they are done without leaving: write what they saw into {self.seen_file}", flush=True)
            deadline = self.clock() + self.person_wait
            failed = 0
            while self.clock() < deadline:
                try:
                    access, failed = self.ask(self.partner, "askAccess"), 0
                except (LabError, OSError):
                    # Offline for a moment must not end the wait while somebody still looks.
                    access, failed = {"listed": True}, failed + 1
                    if failed >= 10:
                        raise
                if not access.get("listed") and access.get("readCode", 26) in lab.ASK_REFUSED:
                    self.left = True
                    return "left there: the friend's account no longer reads the chapter"
                words = self.seen()
                if words is not None:
                    self.report.rounds.append({"case": "settings", "seen": words})
                    return f"not left; the person saw: {words}"
                self.sleep(10)
            raise LabError(f"UNCLEAR: nobody left and nothing was written down within {self.person_wait / 60:.0f} min")

        def step_after(self) -> str:
            if not self.left:
                return "nobody left, nothing to look at"
            photo, unclear = self.fresh_name("photo"), []
            try:
                told = self.told_after_leaving("left in System Settings")
            except LabError as error:
                told, unclear = "", [str(error)]
            self.ledger[photo] = False
            request = self.ask(self.partner, "gateSave", gate=self.person, tag="old", value=uuid.uuid4().hex, photo=photo)["request"]
            read = self.owner_read()
            out = judge_out(request, read, gate=self.person, content=photo, before=self.before)
            self.note("upload after leaving in System Settings", 1, out, self.person, photo, request=request, look={"read": read}, before=self.before)
            self.faults += out.faults
            unclear += [out.unclear] if out.unclear else []
            try:
                told = f"{told}; later: {self.step_late()}"
            except LabError as error:
                unclear.append(str(error))
            return self.finish([told], unclear)

    class FriendApproveScenario(Cases):
        """The share and the person's record changed in one step: approving
        and removing, with either half old, and then both current."""

        name = "friend-approve"
        core = ("approve-old", "approve", "remove-old", "remove", "late")
        beside = ("ask-again",)
        needed = {"ready", "clean", "chapter"}

        def steps(self):
            return [
                ("ready", "Both apps signed in, development environment / 两边已登录、开发环境", self.step_ready),
                ("clean", "Leftovers from earlier runs removed / 清掉上次留下的", self.step_clean),
                ("chapter", "Somebody asks to join, their record exists / 有人申请加入，记录已建好", self.step_chapter),
                ("approve-old", "Approving with one half old changes nothing / 其中一半过期时，同意不会生效", self.step_approve_old),
                ("approve", "Approving and the record in one step / 一步完成同意和改记录", self.step_approve),
                ("remove-old", "Removing with one half old changes nothing / 其中一半过期时，移除不会生效", self.step_remove_old),
                ("remove", "Removed in one step; the old link lets nobody in / 一步移除，旧链接进不来", self.step_remove),
                ("ask-again", "Whether a removed person can ask again / 被移除的人能不能再申请", self.step_ask_once_more),
                ("late", "Nothing changes later / 之后没有变化", self.step_late),
            ]

        def step_chapter(self) -> str:
            self.ask_anew()
            if self.waiting is None or len(self.waiting["requesters"]) != 1:
                raise LabError(f"UNCLEAR: not exactly one request reached the owner within {self.request_wait:.0f} s")
            self.asker = self.waiting["requesters"][0]["gate"] or "untold"
            if self.asker not in (self.person, "untold"):
                self.faults.append("the owner is told another person's ID than the one who asked")
            self.record()
            return f"the ID of the person is told before the yes: {self.asker == self.person}"

        def mixed(self, answer: str, value: str) -> dict:
            """Uses the share held by `askHold` and the record held as "old"."""
            who = self.asker if answer == "approve" else self.told_in
            request = self.ask(self.owner, "askMixed", answer=answer, person=who, gate=self.person, tag="old", value=value)["request"]
            if request.get("saved", {}).get(self.person) not in (STALE, REST):
                self.known.pop(self.person, None)  # It may have landed, or land later.
            self.breathe(request)
            return request

        def prepare(self) -> None:
            self.hold(self.owner, self.person)
            self.ask(self.owner, "askHold")

        def old_round(self, case: str, number: int, answer: str, stale: str):
            gate = self.person
            were = len(self.members())
            if were != (0 if answer == "approve" else 1):
                raise LabError(f"UNCLEAR: {were} people in the list before the attempt")
            self.prepare()
            if stale == "share":
                self.ask(self.owner, "askTouch")
            elif lab.gate_verdict(self.save(self.owner, gate=gate, tag="fresh", value=uuid.uuid4().hex), gate, []) != "saved":
                raise LabError("UNCLEAR: the record could not be changed first")
            before = self.known[gate]
            request = self.mixed(answer, uuid.uuid4().hex)
            # Each look counts by itself, and so does what iCloud answered.
            read, members, failed = self.owner_read(), were, ""
            text = lab.gate_text(read, gate) if lab.read_worked(read) else before
            try:
                members = len(self.members())
            except (LabError, OSError) as error:
                failed = str(error)
            failed = failed or str(read.get("failed", ""))
            result = judge_mixed(request, gate=gate, stale=stale, text=text, before=before, members=members, were=were)
            result.unclear = result.unclear or failed
            self.note(case, number, result, gate, None, request=request)
            return result, False

        def old_halves(self, answer: str) -> str:
            return self.repeat_all([(f"{answer}, old {stale}", self.person, lambda case, number, s=stale:
                                     self.old_round(case, number, answer, s)) for stale in ("share", "record")])

        def in_one_step(self, answer: str) -> str:
            """`one_step`; unless it ends with a confirmed outcome, a request
            may still land, so the record's value is then not known."""
            try:
                return self.one_step(answer)
            except (LabError, OSError):
                self.known.pop(self.person, None)
                raise

        def one_step(self, answer: str) -> str:
            """Both halves current: lands whole. The control for the refusals."""
            seen, values, wanted = [], [], 1 if answer == "approve" else 0
            for attempt in range(4):
                if values:
                    text, members = self.halves()
                    if (members == wanted) != (text in values):
                        self.faults.append(f"{answer}: only one half of the step happened")
                        raise LabError("half a step")
                    if members == wanted:
                        self.known[self.person] = text
                        return text
                    if seen[-1] == "saved":
                        self.faults.append(f"{answer}: said to be saved, and nothing changed")
                        raise LabError("nothing changed")
                    self.sleep(self.retry_floor)
                if attempt == 3:
                    break
                if values:
                    self.known.pop(self.person, None)  # An earlier try may have landed.
                self.prepare()
                values.append(uuid.uuid4().hex)
                request = self.mixed(answer, values[-1])
                self.report.rounds.append({"case": f"{answer}, both current", "request": request})
                seen.append(lab.gate_verdict(request, self.person, [SHARE]))
                if seen[-1] == "half":
                    self.faults.append(f"{answer}: only one half of the request was accepted")
            raise LabError(f"UNCLEAR: {answer} in one step with current tags does not go through: {seen} (if a second run says the "
                           "same, take it as: iCloud does not take the share and a record in one step)")

        def halves(self) -> tuple[str | None, int]:
            """The record and how many people are in, once two looks in a row
            agree: a late landing between the two is not half a step."""
            before = None
            for _ in range(8):
                now = lab.gate_text(self.read(self.owner), self.person), len(self.members())
                if now == before:
                    return now
                before = now
                self.sleep(5)
            raise LabError("UNCLEAR: the record and the list keep changing")

        def step_approve_old(self) -> str:
            text = self.old_halves("approve")
            return f"{text}; {self.outside('after the refused approvals')}"

        def step_approve(self) -> str:
            before = self.outside("right before the yes")
            self.in_one_step("approve")
            text = self.enter()
            self.told_in = self.members()[0]["gate"] or "untold"
            if lab.gate_text(self.read(self.partner), self.person) != self.known[self.person]:
                self.faults.append("the new member does not read its record as saved")
            return f"{before}; {text}"

        def step_remove_old(self) -> str:
            if self.outcome.get("approve") != "holds":
                raise LabError("UNCLEAR: nobody is in")
            text = self.old_halves("remove")
            looks = []
            for _ in range(3):
                access = self.ask(self.partner, "askAccess")
                if self.word in access.get("records", []):
                    return text
                looks.append(access.get("readCode", "not listed"))
                self.sleep(5)
            if all(code == "not listed" or code in lab.ASK_REFUSED for code in looks):
                self.faults.append(f"a refused removal shut the person out ({looks})")
            raise LabError(f"UNCLEAR: whether the person is still in: {looks}")

        def step_remove(self) -> str:
            if self.outcome.get("approve") != "holds" or not self.inside():
                raise LabError("UNCLEAR: nobody is in")
            gate = self.person
            self.hold(self.partner, gate, "mine")
            self.in_one_step("remove")
            if self.shut(self.access_wait)["readable"]:
                self.faults.append(f"a removed person still reads {self.access_wait:.0f} s later")
            told = self.outside("removed, with the old link")
            photo = self.fresh_name("photo")
            self.ledger[photo] = False
            request = self.ask(self.partner, "gateSave", gate=gate, tag="mine", value=uuid.uuid4().hex, photo=photo)["request"]
            read = self.owner_read()
            result = judge_out(request, read, gate=gate, content=photo, before=self.known[gate])
            self.note("an upload after the removal", 1, result, gate, photo, request=request, look={"read": read}, before=self.known[gate])
            self.faults += result.faults
            self.sleep(self.settle_wait)
            return self.finish([told, self.outside("later")], [result.unclear] if result.unclear else [])

        def step_ask_once_more(self) -> str:
            if self.outcome.get("remove") != "holds":
                raise LabError("UNCLEAR: nobody was removed")
            taken = self.taken()
            seen = self.arrives(max(60.0, 2 * (self.longest or 0.0))) is not None
            return f"iCloud takes the request: {taken}, the owner sees it: {seen}; {self.outside('while it waits')}"

        def step_late(self) -> str:
            text = super().step_late()
            if self.outcome.get("remove") != "holds":
                raise LabError("UNCLEAR: nobody was removed, so the list has nothing to keep")
            if self.members():
                self.faults.append("the removed person is in the list again")
            return f"{text}, record and list as they were"

    class FriendCaptionScenario(lab.FriendDeleteScenario):
        """A new word under a photo, posted while the photo is taken out."""

        name = "friend-caption"
        core = ("race", "late")

        def steps(self):
            kept = ("ready", "clean", "chapter", "controls")
            return [step for step in super().steps() if step[0] in kept] + [
                ("race", "Written under a photo while it is taken out: the word stays, the photo goes / 照片取出的同时有人在下面写字，字留下、照片没了",
                 self.step_race),
                ("late", "Nothing changes later / 之后没有变化", self.step_late),
            ]

        def caption_round(self, case: str, number: int, writer, offset: int):
            taker = self.other(writer)
            photo, word, value = self.fresh_name("photo"), self.fresh_name("word"), uuid.uuid4().hex
            gate, theirs = self.gates[writer], self.gates[taker]
            self.hold(taker, theirs)
            made = self.save(taker, gate=theirs, tag="old", value=uuid.uuid4().hex, photo=photo)
            if lab.gate_verdict(made, theirs, [photo]) != "saved":
                raise LabError("UNCLEAR: the photo was not saved")
            if any(lab.gate_text(read, photo) is None for read in self.both()):
                raise LabError("UNCLEAR: not both see the photo")
            self.hold(writer, gate)
            start = int(time.time() * 1000) + 1500
            with ThreadPoolExecutor(max_workers=2) as pool:
                posting = pool.submit(writer.send, "gateSave", chapter=self.chapter, gate=gate, tag="old", value=value,
                                      word=word, under=photo, at=str(start + max(-offset, 0)))
                deleting = pool.submit(taker.send, "gateSave", chapter=self.chapter, delete=photo, at=str(start + max(offset, 0)))
                post, delete = self.reply(posting), self.reply(deleting)
            result = judge_caption(post, delete, self.both(), gate=gate, word=word, photo=photo)
            if delete.get("deleted", {}).get(photo) == 0:
                self.ledger[photo] = False
            if result.lands:
                self.known[gate] = value
            self.note(case, number, result, gate, word, offset=offset, post=post, delete=delete)
            self.breathe(post, delete)
            return result, lab.overlapped(post, delete)

        def step_race(self) -> str:
            lines, unclear = [], []
            for writer in (self.partner, self.owner):
                case = f"{writer.name} writes while {self.other(writer).name} takes the photo out"
                line, short = self.play(case, self.gates[writer], 0, lambda number, offset:
                                        self.caption_round(case, number, writer, offset))
                lines.append(line.replace("act first", "word first").replace("gate first", "photo first"))
                unclear += [short] if short else []
            return self.finish(lines, unclear)

    return FriendLeaveScenario, FriendApproveScenario, FriendCaptionScenario, FriendSettingsScenario
