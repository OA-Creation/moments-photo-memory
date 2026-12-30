"""Two more scenarios for chapters with friends (docs/sharing-lab.md): how
iCloud spells the zone's owner when somebody is let in again (`friend-again`),
and what a sync engine that is told its zones does with one that is deleted,
named later or missing (`friend-engine`). `sharing_lab.py` calls `friend_next`
with itself.
"""
from __future__ import annotations

import uuid

ZONE = "moments-chapter-gate-"  # SharingLabGateProbe.zonePrefix
INVALID = 12  # CKError.invalidArguments
GONE = {26, 28}  # CKError.zoneNotFound, .userDeletedZone


def friend_next(lab) -> tuple[type, ...]:
    LabError, SHARE = lab.LabError, lab.SHARE
    Leave, Approve = lab.FRIEND_CASES[:2]

    def judge_sent(answer: dict, *, gate: str, stale: str) -> tuple[list[str], str]:
        """The share and a person's record in one request. With one half old
        nothing may change; the other half alone means iCloud made two of it."""
        request, faults = answer.get("request", {}), []
        said = request.get("saved") or {}
        if "shareChanged" not in answer:
            return faults, f"the read afterwards failed ({answer.get('readCode')})"
        share, record = answer["shareChanged"], answer["recordChanged"]
        if share != record:
            faults.append(f"only the {'share' if share else 'record'} of the request was taken (old: {stale})")
        elif stale != "none" and share:
            faults.append(f"a request with an old {stale} was taken")
        if faults or share and record:
            return faults, ""
        if stale == "none":
            codes = {request.get("whole"), *said.values()} - {0, 2, lab.IN_FAILED_BATCH}
            if not answer.get("same", True) and codes and codes <= lab.ASK_DEFINITE | {INVALID}:
                return faults, ""  # Two spellings refused as a whole: an answer.
            return faults, f"nothing changed: request {request.get('whole')}, {sorted(map(str, said.values()))}"
        refused = said.get(SHARE if stale == "share" else gate)
        return faults, "" if refused == lab.STALE_TAG else f"request {request.get('whole')}, the old {stale} {refused}"

    class FriendAgainScenario(Approve, Leave):
        """The two spellings of the zone's owner, in the share and in the
        person's record, after each way in. A difference is an answer and no
        fault; a request in two spellings of which half lands is one."""

        name = "friend-again"
        core = ("first", "left", "removed", "one-request")
        beside = ()
        needed = {"ready", "clean", "chapter", "first"}

        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            self.looks: dict[str, dict] = {}

        def steps(self):
            return [
                ("ready", "Both apps signed in, development environment / 两边已登录、开发环境", self.step_ready),
                ("clean", "Leftovers from earlier runs removed / 清掉上次留下的", self.step_clean),
                ("chapter", "Somebody asks to join, their record exists / 有人申请加入，记录已建好", self.step_chapter),
                ("first", "The spellings after the first yes / 第一次同意后，两处的写法", self.step_first),
                ("left", "After leaving, and back with the old link / 自己退出后，和用旧链接回来后", self.step_left),
                ("removed", "After a removal, and a new request and yes / 被移除后，和重新申请、同意后", self.step_removed),
                ("one-request", "Share and record in one request, as the app would send them / 按 App 的发法，一次发两处", self.step_one_request),
            ]

        def spelled(self, case: str) -> str:
            look = self.ask(self.owner, "spellLook", gate=self.person)
            self.looks[case] = look
            self.report.rounds.append({"case": f"spelling, {case}", **look})
            app = look["app"]
            rows = "; ".join(f"{row['way']}: share {row['share']}, record {row['record']}, kept {row['kept']}" for row in look["rows"])
            return (f"{case}: same spelling: {'yes' if app['same'] else 'no'} (as the app reads: share {app['share']}, record {app['record']}; "
                    f"every way: {'yes' if all(row['same'] for row in look['rows']) else 'no'}; {rows}; listed {look['listed']})")

        def in_now(self) -> None:
            people = self.members()
            if len(people) != 1:
                raise LabError(f"UNCLEAR: {len(people)} people in the list")
            self.told_in = people[0]["gate"] or "untold"

        def step_first(self) -> str:
            before = self.spelled("before the yes")
            self.in_one_step("approve")
            self.enter()
            self.in_now()
            return f"{before}. {self.spelled('after the first yes')}"

        def step_left(self) -> str:
            self.leave()
            out = self.spelled("after leaving")
            self.enter()
            self.in_now()
            return f"{out}. {self.spelled('back with the old link')}"

        def step_removed(self) -> str:
            if not self.inside():
                raise LabError("UNCLEAR: nobody is in")
            self.in_now()
            self.in_one_step("remove")
            if self.shut(self.access_wait)["readable"]:
                raise LabError(f"UNCLEAR: a removed person still reads {self.access_wait:.0f} s later")
            out = self.spelled("after the removal")
            if not self.taken():
                raise LabError(f"UNCLEAR: iCloud refuses the new request of somebody who was removed; {out}")
            self.waiting = self.arrives(self.request_wait)
            if self.waiting is None or len(self.waiting["requesters"]) != 1:
                raise LabError(f"UNCLEAR: not exactly one new request reached the owner within {self.request_wait:.0f} s; {out}")
            self.asker = self.waiting["requesters"][0]["gate"] or "untold"
            self.in_one_step("approve")
            self.enter()
            return f"{out}. {self.spelled('after the new yes')}"

        def pairs(self) -> list[tuple[str, str]]:
            """The app's pair, and for each way in which share and record can
            differ in spelling one such pair, from the newest look."""
            rows = list(self.looks.values())[-1]["rows"]
            out = {("record account", "changes account"): None}
            seen = set()
            for one in rows:
                for two in rows:
                    spelled = one["share"], two["kept"]
                    if spelled[0] != spelled[1] and spelled not in seen:
                        seen.add(spelled)
                        out[(one["way"], two["way"])] = None
            return list(out)

        def step_one_request(self) -> str:
            lines, unclear = [], []
            for share_way, record_way in self.pairs():
                for stale in ("none", "share", "record"):
                    self.known.pop(self.person, None)
                    # Not repeated: a second sending would meet the first.
                    answer = self.owner.send("spellSend", wait=300, chapter=self.chapter, gate=self.person, value=uuid.uuid4().hex,
                                             shareWay=share_way, recordWay=record_way, stale=stale)
                    faults, why = judge_sent(answer, gate=self.person, stale=stale)
                    sent = answer.get("sent", {})
                    case = f"share {sent.get('share')} with record {sent.get('record')}, old: {stale}"
                    self.report.rounds.append({"case": f"one request, {case}", "answer": answer, "faults": faults, "unclear": why})
                    self.faults += [f"{case}: {fault}" for fault in faults]
                    unclear += [f"{case}: {why}"] if why else []
                    answered = answer.get("answered", {})
                    lines.append(f"{case}: {'taken whole' if answer.get('shareChanged') and answer.get('recordChanged') else 'nothing changed'}"
                                 + f" (request {answer.get('request', {}).get('whole')})"
                                 + (f", answered as share {answered.get('share')}, record {answered.get('record')}" if answered else ""))
                    self.breathe(answer.get("request", {}))
                    if stale == "none" and not answer.get("shareChanged"):
                        break  # Not even both current go through: an old half shows nothing.
            return self.finish(lines, unclear)

        def verdict(self) -> str:
            whole = len(self.looks) == 6
            app = [look["app"]["same"] for look in self.looks.values()]
            every = [row["same"] for look in self.looks.values() for row in look["rows"]]
            say = lambda values: "NO" if False in values else "yes" if whole else "not known"  # noqa: E731
            return (f"{super().verdict()}. SAME SPELLING as the app reads: {say(app)}; in every way to read: {say(every)} "
                    f"({len(self.looks)} of 6 looks)")

    class FriendEngineScenario(lab.FriendLinkScenario):
        """`CKSyncEngine` with a list of zones, in the owner's own database
        and in the friend's shared one. The probe's engine, not the app's:
        it runs only when told and never sends."""

        name = "friend-engine"
        core = ("deleted-shared", "deleted-own", "later-own", "later-shared", "missing")
        beside = ()
        needed = {"ready", "clean"}
        tries = 3  # fetches before "it never came"

        def steps(self):
            return [
                ("ready", "Both apps signed in, development environment / 两边已登录、开发环境", self.step_ready),
                ("clean", "Leftovers from earlier runs removed / 清掉上次留下的", self.step_clean),
                ("deleted-shared", "A chapter of the other person is deleted: does the engine say so? / 对方的篇章删掉后，同步会不会告诉我们",
                 lambda: self.deleted("shared")),
                ("deleted-own", "The same in the own database / 自己空间里的也一样吗", lambda: self.deleted("private")),
                ("later-own", "Left out first, named later: does all of it come? / 先不列、后来才列的，会不会读全", lambda: self.later("private")),
                ("later-shared", "The same with a chapter of the other person / 对方的篇章也一样吗", lambda: self.later("shared")),
                ("missing", "A named chapter that does not exist yet / 列了一个还不存在的", self.step_missing),
            ]

        def new(self, database: str) -> tuple[str, str]:
            """A chapter with one word that the engine's account can read."""
            if database == "private":
                self.chapter, word = ZONE + str(uuid.uuid4()), self.fresh_name("word")
                self.ask(self.owner, "engineZone", word=word)
                return self.chapter, word
            self.make(requests=True)
            self.join_by_request(self.url)
            if not self.inside():
                raise LabError("UNCLEAR: the friend is in and cannot read")
            return self.chapter, self.word

        def another_word(self, chapter: str) -> str:
            self.chapter, word = chapter, self.fresh_name("word")
            said = self.save(self.owner, word=word)
            if said.get("saved", {}).get(word) != 0:
                raise LabError(f"UNCLEAR: a word could not be saved: {said}")
            return word

        def fetch(self, database: str, label: str, zones: list[str] | str, start: str = "on", until=None, tries: int | None = None, **args) -> dict:
            """Fetches until `until` is content, at most `tries` times, and
            adds up what the engine said. `codes`: one per fetch, with what
            was inside a partial failure."""
            device = self.owner if database == "private" else self.partner
            out = {"deleted": {}, "records": {}, "zoneCodes": {}, "codes": [], "others": 0}
            for number in range(tries or self.tries):
                if number:
                    self.sleep(10)
                answer = device.send("engineFetch", wait=150, label=label, database=database, start=start if not number else "on",
                                     zones=zones if isinstance(zones, str) else ",".join(zones), **args)
                self.report.rounds.append({"case": f"fetch, {database}, {label}", "start": start, "zones": zones, "answer": answer})
                out["codes"].append((answer["code"], tuple(answer["inner"])))
                out["others"] = max(out["others"], answer["others"])
                out["deleted"] |= answer["deleted"]
                out["zoneCodes"] |= {name: code for name, code in answer["zoneCodes"].items() if code or name not in out["zoneCodes"]}
                for name, records in answer["records"].items():
                    out["records"].setdefault(name, set()).update(records)
                if until is None and answer["code"] == 0 or until is not None and until(out):
                    break
            return out

        @staticmethod
        def passing(out: dict) -> list[int]:
            """Codes that only say that iCloud could not be asked."""
            seen = {code for whole, inner in out["codes"] for code in (inner or (whole,))} | set(out["zoneCodes"].values())
            return sorted(seen - {0} - lab.ASK_DEFINITE)

        def first_read(self, database: str, label: str, words: dict[str, str], **args) -> None:
            out = self.fetch(database, label, list(words), "new", lambda now: self.has(now, words), **args)
            if not self.has(out, words):
                raise LabError(f"UNCLEAR: the first fetch of named chapters does not bring their words ({out['codes']})")

        @staticmethod
        def has(out: dict, words: dict[str, str]) -> bool:
            return all(word in out["records"].get(chapter, ()) for chapter, word in words.items())

        def deleted(self, database: str) -> str:
            label = f"deleted-{database}"
            (kept, one), (gone, two) = self.new(database), self.new(database)
            self.first_read(database, label, {kept: one, gone: two}, keep=label)
            self.chapter = gone
            self.ask(self.owner, "askStop")
            if database == "shared" and self.shut(self.access_wait)["readable"]:
                raise LabError(f"UNCLEAR: the friend still reads it {self.access_wait:.0f} s after the end")

            def told(out: dict) -> str:
                return ("a deletion" if gone in out["deleted"] else
                        f"only an error for that chapter ({out['zoneCodes'][gone]})" if out["zoneCodes"].get(gone) in GONE else "")
            lines, unclear, silent = [], [], []
            # As the running app, and as one started again with its saved state.
            for case, name, start in (("running", label, "on"), ("started again", label + "-again", "saved")):
                out = self.fetch(database, name, [kept, gone], start, told, state=label)
                lines.append(f"{case}: {told(out) or 'NOTHING'} in {len(out['codes'])} fetch(es), codes {out['codes']}")
                if not told(out):
                    silent.append(case)
                    unclear += [f"{case}: {self.passing(out)}"] if self.passing(out) else []
            if silent:
                every = self.fetch(database, label + "-all", "all", "saved", told, state=label)
                lines.append(f"told to fetch everything: {told(every) or 'NOTHING'}, codes {every['codes']}")
                if not told(every):
                    unclear.append(f"an engine told to fetch everything does not hear of it either {self.passing(every)}")
                elif not unclear:
                    self.faults.append(f"the engine does not say that a named chapter was deleted ({', '.join(silent)})")
            else:
                still = self.fetch(database, label, [kept, gone], tries=1)
                lines.append(f"still named afterwards: codes {still['codes']}, for the chapter {still['zoneCodes'].get(gone, 'nothing')}")
            word = self.another_word(kept)
            after = self.fetch(database, label, [kept, gone], until=lambda now: self.has(now, {kept: word}))
            lines.append(f"the other chapter still comes: {self.has(after, {kept: word})}")
            if not self.has(after, {kept: word}):
                if self.passing(after):
                    unclear.append(f"the other chapter: {self.passing(after)}")
                else:
                    self.faults.append("a deleted chapter in the list keeps the others from coming")
            return self.finish(lines, unclear)

        def later(self, database: str) -> str:
            lines, unclear = [], []
            (kept, one), (late, two), (last, three) = (self.new(database) for _ in range(3))
            label, words = f"later-{database}", {late: {two}, last: {three}}
            self.first_read(database, label, {kept: one})
            for chapter in words:  # Changes the engine passes by while they are not named.
                words[chapter].add(self.another_word(chapter))
            beside = self.another_word(kept)
            out = self.fetch(database, label, [kept], until=lambda now: self.has(now, {kept: beside}), keep=label)
            if not self.has(out, {kept: beside}):
                raise LabError(f"UNCLEAR: the named chapter's new word does not come ({out['codes']})")
            if out["records"].keys() - {kept}:
                self.faults.append("the engine fetched a chapter that was not named")
            # Once more, so that the kept state surely is one from after passing them by.
            self.sleep(5)
            self.fetch(database, label, [kept], tries=1, keep=label)
            for case, chapter, name, start in (("named by the running engine", late, label, "on"),
                                               ("named after a new start", last, label + "-again", "saved")):
                wanted = words[chapter]
                out = self.fetch(database, name, [kept, chapter], start, lambda now: wanted <= now["records"].get(chapter, set()), state=label)
                got = wanted & out["records"].get(chapter, set())
                lines.append(f"{case}: {len(got)} of {len(wanted)} old words in {len(out['codes'])} fetch(es), codes {out['codes']}")
                if got == wanted:
                    continue
                if self.passing(out):
                    unclear.append(f"{case}: {self.passing(out)}")
                    continue
                self.faults.append(f"{case}: a chapter that was left out before does not come completely")
                # What a change there would bring.
                newest = self.another_word(chapter)
                out = self.fetch(database, name, [kept, chapter], until=lambda now: newest in now["records"].get(chapter, ()))
                got = (wanted | {newest}) & out["records"].get(chapter, set())
                lines.append(f"after one more change there: {len(got)} of {len(wanted) + 1}")
            return self.finish(lines, unclear)

        def step_missing(self) -> str:
            lines, unclear = [], []
            for case, known in (("from the first fetch on", False), ("beside one the engine knows", True)):
                label = f"missing-{'known' if known else 'new'}"
                kept, one = self.new("private")
                missing = ZONE + str(uuid.uuid4())
                self.chapter = missing
                self.ask(self.owner, "engineZone")
                if known:
                    self.first_read("private", label, {kept: one})
                    one = self.another_word(kept)
                out = self.fetch("private", label, [kept, missing], "on" if known else "new", lambda now: self.has(now, {kept: one}))
                lines.append(f"{case}: the fetch says {out['codes']}, for the missing chapter {out['zoneCodes'].get(missing, 'nothing')}, "
                             f"deleted: {out['deleted'].get(missing, 'no')}, the other one comes: {self.has(out, {kept: one})}")
                if self.passing(out):
                    unclear.append(f"{case}: {self.passing(out)}")
                else:
                    if any(code for code, _ in out["codes"]):
                        self.faults.append(f"{case}: a missing chapter in the list makes the whole fetch fail")
                    if not self.has(out, {kept: one}):
                        self.faults.append(f"{case}: a missing chapter in the list keeps the others from coming")
                self.chapter, word = missing, self.fresh_name("word")
                self.ask(self.owner, "engineZone", word=word)
                out = self.fetch("private", label, [kept, missing], until=lambda now: self.has(now, {missing: word}))
                lines.append(f"once it exists, its word comes: {self.has(out, {missing: word})}, codes {out['codes']}")
                if not self.has(out, {missing: word}):
                    if self.passing(out):
                        unclear.append(f"{case}, once it exists: {self.passing(out)}")
                    else:
                        self.faults.append(f"{case}: a chapter named before it existed does not come later")
            return self.finish(lines, unclear)

        def cleanup(self) -> None:
            for device in (self.owner, self.partner):
                try:
                    device.send("engineDrop")
                except (LabError, OSError):
                    pass  # Quitting the app ends them too.
            super().cleanup()

    return FriendAgainScenario, FriendEngineScenario
