#!/usr/bin/env python3
"""Sharing lab: Moments' whole two-person sharing flow, run by a script.

Two macOS users on the owner's Mac are set aside for the lab, each signed in
to the Apple Account that plays one side (owner or partner) and logged in in
the background. A small helper in each (scripts/sharing_lab_helper.sh) starts
a development-signed debug build of Moments with `-MomentsSharingLab
<folder>`, which takes commands through that folder (see
macos/Sources/Moments/Sharing/SharingLab.swift). This script, run in the
owner's own user, builds the app, has both helpers start it from an empty
library, runs the scenario (invite, accept, share a trip, write memories,
rename, unshare, leave, stop) and writes a report. See docs/sharing-lab.md.

Everything stays on the Mac: synthetic photos, CloudKit's development
environment, results in a local folder. The partner account's sign-in name
lives only in the local config file, never in the repository, and is
replaced by <redacted> in every file the lab writes.

Only the Python standard library is used, so the scenario logic is tested on
Linux (tests/test_sharing_lab.py) with fake apps behind the same mailbox.
"""
from __future__ import annotations

import argparse
import datetime as _dt
import json
import os
import pwd
import re
import shutil
import subprocess
import sys
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Iterable

REPO = Path(__file__).resolve().parents[1]
DEFAULT_ROOT = Path("~/Moments-Builds.noindex/sharing-lab").expanduser()
DEFAULT_SHARED = "/Users/Shared/MomentsLab"
HELPER = REPO / "scripts" / "sharing_lab_helper.sh"

CONFIG_TEMPLATE = {
    # The macOS users set aside for the lab (short names), each signed in to
    # one side's Apple Account.
    "owner": {"user": "momentsowner"},
    "partner": {"user": "momentspartner", "account": "APPLE-ACCOUNT-OF-THE-PARTNER"},
    # The folder both users and this one share: mailboxes, the build, the
    # helper.
    "shared": DEFAULT_SHARED,
    # The Apple developer team that signs the debug build.
    "team": "",
    # Optional: a folder the report is also copied to (for example one a
    # Claude thread can read).
    "results_copy": "",
}

# CloudKit's refusals that pass by themselves (no network, the connection
# lost, the service busy or limiting requests, the zone busy): Apple's advice
# is to try again after the error's retryAfterSeconds, which its text shows
# as "Retry after N seconds". The app answers with the error as CloudKit
# writes it: <CKError 0x…: "Network Failure" (4/NSURLErrorDomain:-1005); …>.
PASSING_CKERROR = re.compile(r'<CKError [^:>]*: ("[^"]*" \((?:3|4|6|7|23)/[^)]*\))')
# CloudKit's words for a link that does not let this account in: no
# permission, no such item or zone, the zone deleted, not a participant.
REFUSED_CKERROR = re.compile(r'<CKError [^:>]*: "[^"]*" \((?:10|11|26|28|33)/')
RETRY_AFTER = re.compile(r"Retry after ([0-9.]+) seconds")
# The longest the app waits between the passes it tries by itself while its
# Sharing page shows a problem such a pass can end (the last of
# `SyncTroubleState.retryWaits`, MomentsCore): when iCloud is free again,
# her next try may be that far off.
APP_RETRY_LONGEST_WAIT = 300.0
# The app reads the shared zone straight from CloudKit at most this often.
DIRECT_READ_INTERVAL = 15.0


# MARK: Mailbox and devices


class LabError(Exception):
    """A step that cannot go on: the app said no, or nothing came in time."""


class OlderHelper(LabError):
    """A helper installed before helpers updated themselves: it runs its old
    code until it restarts, and a run restarts it (`Lab.renew_helper`)."""


class Device:
    """One Moments app, reached through its mailbox folder."""

    def __init__(self, name: str, folder: Path, *, answer_timeout: float = 180.0, poll: float = 0.25,
                 clock: Callable[[], float] = time.monotonic, sleep: Callable[[float], None] = time.sleep):
        self.name = name
        self.folder = Path(folder)
        self.answer_timeout = answer_timeout
        self.poll = poll
        self.clock = clock
        self.sleep = sleep
        self.sequence = 0
        self.transcript: list[dict] = []
        # Says whether the app is no longer running (its helper sees no
        # Moments process); then a command stops waiting at once.
        self.gone: Callable[[], bool] | None = None
        # The app's process IDs, from its answers (a relaunch adds one): its
        # lines in the system log are found by them.
        self.pids: set[int] = set()

    @property
    def inbox(self) -> Path:
        return self.folder / "inbox"

    @property
    def outbox(self) -> Path:
        return self.folder / "outbox"

    @property
    def hello_file(self) -> Path:
        return self.folder / "hello.json"

    def clear(self) -> None:
        """Empties the inbox and outbox; an app already listening goes on.
        The folders stay, with the rights setup gave them. The app may
        remove a command it has just answered meanwhile."""
        for sub in (self.inbox, self.outbox):
            sub.mkdir(parents=True, exist_ok=True)
            for path in sub.iterdir():
                if not path.is_dir() or path.is_symlink():
                    path.unlink(missing_ok=True)
        self.sequence = 0

    def reset(self) -> None:
        """Empties the whole mailbox before the app starts."""
        self.clear()
        self.hello_file.unlink(missing_ok=True)
        (self.folder / "last-step.txt").unlink(missing_ok=True)

    def last_step(self) -> str:
        """What a probe was about to do when its app ended, if it said so."""
        try:
            return "; its last step: " + (self.folder / "last-step.txt").read_text(errors="replace")[:200]
        except OSError:
            return ""

    def read_hello(self) -> dict | None:
        """The app's hello, if it has said one. An app that will not run
        the lab (not in a virtual Mac, or a production build) says why."""
        if not self.hello_file.exists():
            return None
        try:
            hello = json.loads(self.hello_file.read_text())
        except json.JSONDecodeError:
            return None
        if hello.get("refused"):
            raise LabError(f"{self.name}: the app will not run the lab: {hello['refused']}")
        return hello

    def listening(self) -> bool:
        """Whether the app said hello and did not refuse the lab."""
        try:
            return self.read_hello() is not None
        except LabError:
            return False

    def note_pid(self, value) -> None:
        """Keeps the app's process ID from an answer or its hello (a whole
        number; JSON's true is not one)."""
        if type(value) is int and value > 1:
            self.pids.add(value)

    def wait_hello(self, timeout: float) -> dict:
        """The app's hello. Stops at once when the app is gone (two looks,
        10 s apart), and otherwise says where to look."""
        deadline = self.clock() + timeout
        next_look = self.clock() + 10
        gone_twice = 0
        while self.clock() < deadline:
            hello = self.read_hello()
            if hello is not None:
                self.note_pid(hello.get("pid"))
                return hello
            if self.gone is not None and self.clock() >= next_look:
                next_look = self.clock() + 10
                gone_twice = gone_twice + 1 if self.gone() else 0
                if gone_twice >= 2:
                    raise LabError(f"{self.name}: Moments quit before it started listening (see the crash "
                                   f"reports and {self.name}-system.log in the results)")
            self.sleep(self.poll)
        raise LabError(f"{self.name}: Moments did not start listening within {timeout:.0f} s (see "
                       f"{self.name}-system.log, and {self.name}-stuck.log if the results have one). If this "
                       "keeps happening, a prompt may be waiting in that test user: switch to it once and look.")

    def send(self, op: str, *, wait: float | None = None, **args: str) -> dict:
        """Sends one command and waits for its answer (`wait` seconds, or
        the device's usual time). A refused command raises with the app's
        own words."""
        self.sequence += 1
        ident = f"{self.sequence:04d}"
        self.inbox.mkdir(parents=True, exist_ok=True)
        payload = {"id": ident, "op": op, "args": {k: str(v) for k, v in args.items()}}
        temp = self.inbox / f".{ident}.json.tmp"
        temp.write_text(json.dumps(payload))
        (self.folder / "last-step.txt").unlink(missing_ok=True)  # An earlier crash's.
        temp.rename(self.inbox / f"{ident}.json")
        answer_path = self.outbox / f"{ident}.json"
        timeout = self.answer_timeout if wait is None else wait
        deadline = self.clock() + timeout
        next_look = self.clock() + 10
        gone_twice = 0
        while self.clock() < deadline:
            if self.gone is not None and self.clock() >= next_look:
                next_look = self.clock() + 10
                gone_twice = gone_twice + 1 if self.gone() else 0
                if gone_twice >= 2 and not answer_path.exists():
                    self.transcript.append({"op": op, "args": _redact(args), "ok": None, "error": "app not running"})
                    raise LabError(f"{self.name} {op}: Moments is no longer running in that test user "
                                   f"(it quit or crashed; see the crash reports in the results){self.last_step()}")
            if answer_path.exists():
                try:
                    answer = json.loads(answer_path.read_text())
                except json.JSONDecodeError:
                    self.sleep(self.poll)
                    continue
                self.transcript.append({"op": op, "args": _redact(args), "ok": answer.get("ok"),
                                        "error": answer.get("error"), "seconds": answer.get("seconds")})
                if not answer.get("ok"):
                    raise LabError(f"{self.name} {op}: {answer.get('error')}")
                result = answer.get("result", {})
                if isinstance(result, dict):
                    self.note_pid(result.get("pid"))
                return result
            self.sleep(self.poll)
        self.transcript.append({"op": op, "args": _redact(args), "ok": None, "error": "no answer"})
        raise LabError(f"{self.name} {op}: no answer within {timeout:.0f} s{self.last_step()}")


def _redact(args: dict) -> dict:
    """The partner's account name and the links stay out of reports."""
    return {k: ("<redacted>" if k in ("account", "url", "owner") else v) for k, v in args.items()}


SHARE_LINK = re.compile(r"https://(?:www\.)?icloud\.com(?:\.cn)?/share/[^\s\"'<>\\]+")


class Redactor:
    """Takes an account (email address, phone number or record ID) out of text:
    as written, in any letter case, and a phone number's digits with any
    spacing (the full number, and its last ten digits without the country
    code). Apple's error messages and the app's log may quote it. Takes
    out every link to a share too."""

    def __init__(self, *secrets: str):
        self.secrets = secrets
        patterns: set[str] = set()
        for secret in secrets:
            value = (secret or "").strip()
            if len(value) < 3:
                continue
            patterns.add(re.escape(value))
            if value.startswith("userRecordID:"):  # CloudKit quotes the bare ID.
                bare = value.removeprefix("userRecordID:")
                if len(bare) >= 3:
                    patterns.add(re.escape(bare))
                continue
            digits = "".join(ch for ch in value if ch.isdigit())
            if "@" not in value and len(digits) >= 6:
                for run_ in {digits, digits[-10:]}:
                    patterns.add(r"[\s\-().+]*".join(run_))
        ordered = sorted(patterns, key=len, reverse=True)
        self.pattern = re.compile("|".join(ordered), re.IGNORECASE) if ordered else None

    def add(self, secret: str) -> None:
        """One more, learned during the run."""
        self.__init__(*self.secrets, secret)

    def text(self, value: str) -> str:
        value = SHARE_LINK.sub("<link>", value)
        return self.pattern.sub("<redacted>", value) if self.pattern else value

    def folder(self, folder: Path) -> None:
        """Rewrites every file under `folder` without the name."""
        for path in sorted(folder.rglob("*")):
            if path.is_file():
                text = path.read_bytes().decode("utf-8", errors="replace")
                cleaned = self.text(text)
                if cleaned != text:
                    path.write_text(cleaned)


# MARK: Reading a snapshot


def trip(snapshot: dict, trip_id: str) -> dict | None:
    for value in snapshot.get("trips", []):
        if value.get("id") == trip_id:
            return value
    return None


def trip_counts(trips: list[dict]) -> str:
    """Each trip's id and how many photos it has, for a step's error."""
    return ", ".join(f"{t.get('id')} {len(t.get('photos', []))}" for t in trips) or "none"


def unsent_kinds(engines: list[dict]) -> str:
    """What `unsent` says still waits, by zone and kind of record; empty when
    nothing does."""
    return ", ".join(f"{zone['zone']}: {count} {kind}" for engine in engines for zone in engine.get("zones", [])
                     for kind, count in sorted(zone.get("kinds", {}).items()) if count)


def storage_full(snapshot: dict) -> bool:
    """Whether the app shows iCloud as full (its Sharing page says the
    changes wait on this Mac)."""
    return bool((snapshot.get("sync") or {}).get("storageFull"))


def trouble(snapshot: dict) -> str | None:
    """What the app's Sharing page says went wrong with syncing, in its own
    words (`SyncTrouble`: offline, busy, signedOut, notSavedHere, other),
    or None while syncing works."""
    return (snapshot.get("sync") or {}).get("trouble")


def memories(snapshot: dict, *, text: str | None = None) -> list[dict]:
    found = snapshot.get("memories", [])
    return [m for m in found if text is None or m.get("text") == text]


def wrote(snapshot: dict, photo: str, text: str, *, mine: bool) -> bool:
    """Whether the photo has a memory by this Mac's person (`mine`) or the
    other one with `text` as one of its lines: writing on a photo again adds
    a line to that person's memory there."""
    return any(m.get("photo") == photo and m.get("mine") is mine and text in (m.get("text") or "").split("\n")
               for m in memories(snapshot))


def people(snapshot: dict) -> list[dict]:
    return list(snapshot.get("people") or [])


def people_groups(snapshot: dict) -> list[dict]:
    return list(snapshot.get("peopleGroups") or [])


def known_places(snapshot: dict) -> list[dict]:
    return list(snapshot.get("knownPlaces") or [])


def favorites(snapshot: dict) -> set[str]:
    return set(snapshot.get("favorites") or [])


def own_previews_cached(snapshot: dict) -> set[str]:
    return set(snapshot.get("ownPreviewsCached") or [])


def own_zone_active(snapshot: dict) -> bool:
    return bool(snapshot.get("ownZoneActive"))


# MARK: Scenario


@dataclass
class Step:
    name: str
    title: str
    status: str = "pending"  # passed, failed, skipped
    seconds: float = 0.0
    detail: str = ""


@dataclass
class Report:
    run_id: str
    started: str
    steps: list[Step] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)
    # How many times an app was reopened because a change had not come.
    reopens: int = 0
    # How many commands were sent again after a passing CloudKit refusal.
    retries: int = 0
    # A scenario's raw answers round by round (rounds.json).
    rounds: list[dict] = field(default_factory=list)

    @property
    def passed(self) -> bool:
        return all(s.status == "passed" for s in self.steps) and bool(self.steps)

    def to_json(self) -> dict:
        return {
            "run_id": self.run_id,
            "started": self.started,
            "passed": self.passed,
            "reopens": self.reopens,
            "retries": self.retries,
            "steps": [s.__dict__ for s in self.steps],
            "notes": self.notes,
        }

    def to_markdown(self) -> str:
        mark = {"passed": "✅", "failed": "❌", "skipped": "⏭️", "pending": "…"}
        lines = [
            f"# Sharing lab {self.run_id}",
            "",
            f"Result / 结果: {'PASSED 通过' if self.passed else 'FAILED 未通过'}"
            + (f" (Moments reopened {self.reopens} time(s) / 重开过 {self.reopens} 次)" if self.reopens else ""),
            "",
            "| | Step / 步骤 | Seconds | Detail |",
            "|---|---|---:|---|",
        ]
        for s in self.steps:
            detail = s.detail.replace("|", "\\|").replace("\n", " ")
            lines.append(f"| {mark.get(s.status, '?')} | {s.title} | {s.seconds:.1f} | {detail} |")
        if self.notes:
            lines += ["", "## Notes", ""] + [f"- {n}" for n in self.notes]
        return "\n".join(lines) + "\n"


OWNER_TRIPS = [
    {"id": "lab-trip-1", "name": "Lab Trip 1", "photos": 3},
    {"id": "lab-trip-2", "name": "Lab Trip 2", "photos": 2},
    {"id": "lab-private", "name": "Lab Private", "photos": 2},
]
# Index 11: another week, place and colours than the owner's trips (the
# app's hue for photo p of trip index i is (5 i + p) mod 12), so her own
# photos are no copies of his.
PARTNER_TRIPS = [{"id": "lab-partner-own", "name": "Lab Partner Own", "photos": 2, "index": 11}]


class Scenario:
    """The whole flow. Each step waits for the other Mac to show the result,
    syncing both sides while it waits, and records how long that took."""

    def __init__(self, owner: Device, partner: Device, partner_account: str, *, run_id: str | None = None,
                 wait_timeout: float = 300.0, poll: float = 3.0, push_wait: float = 0.0,
                 reopen: Callable[[Device], None] | None = None,
                 start_empty: Callable[[Device], None] | None = None, app_retry_wait: float = APP_RETRY_LONGEST_WAIT,
                 direct_read_wait: float = DIRECT_READ_INTERVAL + 1,
                 clock: Callable[[], float] = time.monotonic, sleep: Callable[[float], None] = time.sleep):
        self.owner = owner
        self.partner = partner
        self.partner_account = partner_account
        self.run_id = run_id or _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        self.wait_timeout = wait_timeout
        # Left to itself the sync engine fetches a change from the other Mac
        # when a push comes, and pushes to the test users took from 3 s to
        # over 15 minutes (12-06); `sync` (Sync now) reads the zone itself,
        # so the lab does not wait for them. With `push_wait` above 0 a
        # step reopens the app that should have the change after that long
        # (see `wait_for`). Off by default: in the third 12-06 run neither
        # reopened app's engine fetched anything at launch (a test user's
        # app never comes to the front).
        self.push_wait = push_wait
        # Starts one side's app again with its library as it is: for
        # `push_wait`, and always in the restore and offline steps.
        self.reopen = reopen
        # Starts one side's app again from an empty library, for the clean step.
        self.start_empty = start_empty
        # What each reopening was for, for the step's detail and the notes.
        self.reopened: list[str] = []
        # How far off the app's next own try may be when what held it back
        # is over (`APP_RETRY_LONGEST_WAIT`): a step that waits for such a
        # try waits that much longer.
        self.app_retry_wait = app_retry_wait
        # The Macs whose own zone was off before sharing ended: only there may
        # no sync engine be left afterwards (`step_all_sent`).
        self.without_own_zone: set[str] = set()
        # How long until a `sync` reads the zone again.
        self.direct_read_wait = direct_read_wait
        # A command CloudKit refused for a passing reason is sent again, as
        # a person would press again: up to `tries` times in all, after the
        # wait the error asks for (at least `retry_floor`, at most
        # `retry_ceiling`).
        self.tries = 3
        self.retry_floor = 5.0
        self.retry_ceiling = 300.0
        self.retried: list[str] = []
        self.poll = poll
        # Past the usual wait syncing every few seconds would only spend
        # CloudKit's request budget.
        self.slow_poll = 30.0
        self.clock = clock
        self.sleep = sleep
        self.report = Report(run_id=self.run_id, started=_dt.datetime.now().isoformat(timespec="seconds"))
        self.url: str | None = None

    # Waiting

    def wait_for(self, device: Device, what: str, check: Callable[[dict], bool], *, sync_both: bool = True,
                 timeout: float | None = None, read_only: bool = False, reopen: bool = False) -> dict:
        """Syncs (both Macs, the other one first) and reads `device` until
        `check` holds. `read_only` only reads: the app's own passes do the
        rest.

        With `reopen` (a change from the other Mac, which the sync engine
        fetches only on a push), when `check` still fails after `push_wait` the app
        on `device` is reopened once, with its library as it is, and the
        wait starts again."""
        limit = self.wait_timeout if timeout is None else timeout
        can_reopen = reopen and self.reopen is not None and not read_only and self.push_wait > 0
        start = self.clock()
        deadline = start + (min(self.push_wait, limit) if can_reopen else limit)
        reopened_at: float | None = None
        other = self.partner if device is self.owner else self.owner
        last: dict = {}
        while True:
            if sync_both and not read_only:
                other.send("sync")
            if not read_only:
                device.send("sync")
            last = device.send("snapshot")
            if check(last):
                return last
            state = (f"(phase {last.get('phase')}, sync {json.dumps(last.get('sync'))}, "
                     f"error {last.get('lastError')})")
            if self.clock() >= deadline:
                if can_reopen and reopened_at is None:
                    waited = self.clock() - start
                    try:
                        self.reopen(device)
                    except (LabError, OSError) as error:
                        raise LabError(f"{device.name}: still not {what} after {waited:.0f} s, and reopening "
                                       f"Moments there failed: {error}") from error
                    reopened_at = self.clock()
                    self.reopened.append(f"{device.name}: not {what} after {waited:.0f} s, so Moments was "
                                         f"reopened there, as its user would open it later")
                    deadline = reopened_at + limit
                    continue
                if reopened_at is not None:
                    raise LabError(f"{device.name}: still not {what} {self.clock() - reopened_at:.0f} s after "
                                   f"Moments was reopened there (it was not after {waited:.0f} s before that) "
                                   f"{state}")
                raise LabError(f"{device.name}: still not {what} after {limit:.0f} s {state}")
            slow = self.clock() - (start if reopened_at is None else reopened_at) >= self.wait_timeout
            self.sleep(min(max(self.poll, self.slow_poll) if slow else self.poll,
                           max(deadline - self.clock(), 0.0)))

    def wait_phase(self, device: Device, phases: set[str], timeout: float | None = None, sync_both: bool = False) -> dict:
        return self.wait_for(device, f"in phase {sorted(phases)}", lambda s: s.get("phase") in phases,
                             sync_both=sync_both, timeout=timeout)

    def send_retrying(self, device: Device, op: str, **args: str) -> dict:
        """`device.send`, sent again when CloudKit refused it for a passing
        reason (PASSING_CKERROR). Only for commands that may run twice:
        inviting someone already invited, accepting a share already
        accepted and wiping what is gone all leave things as they are (a
        wipe that cannot stop or leave a share forgets it on that Mac)."""
        for attempt in range(1, self.tries + 1):
            try:
                return device.send(op, **args)
            except LabError as error:
                passing = PASSING_CKERROR.search(str(error))
                if passing is None:
                    raise
                if attempt == self.tries:
                    raise LabError(f"{error} (CloudKit refused it {self.tries} times in a row)") from error
                asked = RETRY_AFTER.search(str(error))
                wait = min(max(float(asked.group(1)) if asked else 0.0, self.retry_floor), self.retry_ceiling)
                self.retried.append(f"{device.name} {op}: CloudKit said {passing.group(1)}, so it was sent "
                                    f"again after {wait:.0f} s")
                self.sleep(wait)
        raise AssertionError("unreachable")

    # Running

    def steps(self) -> list[tuple[str, str, Callable[[], str]]]:
        return [
            ("ready", "Both apps signed in, development environment / 两边已登录、开发环境", self.step_ready),
            ("clean", "Leftovers from earlier runs removed / 清掉上次留下的", self.step_clean),
            ("seed", "Synthetic trips on both Macs / 两边放入虚拟旅程", self.step_seed),
            ("invite", "Owner invites the partner / 发邀请", self.step_invite),
            ("accept", "Partner accepts the link in code / 对方接受", self.step_accept),
            ("joined", "Owner sees the partner joined / 看到「已加入」", self.step_joined),
            ("arrived", "Shared trip arrives with previews / 共享旅程和预览图到达", self.step_arrived),
            ("partner-memory", "Partner's memory reaches the owner / 她写的回忆到你这边", self.step_partner_memory),
            ("owner-memory", "Owner's memory reaches the partner / 你写的回忆到她那边", self.step_owner_memory),
            ("rename", "Owner renames the trip / 改旅程名", self.step_rename),
            ("unknown-field", "CloudKit keeps an unknown field across a save / 保存记录时 CloudKit 保留本端没写的字段",
             self.step_unknown_field),
            ("share-more", "A second trip is shared / 再共享一个旅程", self.step_share_more),
            ("unshare", "The second trip is unshared / 取消共享这个旅程", self.step_unshare),
            ("private", "Unshared and own trips never cross / 没共享的不会过去", self.step_private),
            ("owner-second-device", "Owner's second device: local share settings cleared, discovers owner role from iCloud and keeps syncing / 发起人的第二台设备：清空本地共享设置后从 iCloud 认出发起人角色并照常同步",
             self.step_owner_second_device),
            ("partner-second-device", "Partner's second device: local share settings cleared, discovers partner role from iCloud and sees shared trips / 参与人的第二台设备：清空本地共享设置后从 iCloud 认出参与人角色并看到共享旅程",
             self.step_partner_second_device),
            ("full-owner", "Owner's iCloud full: his memory waits, then goes by itself / 你的 iCloud 满了：回忆先留着，有空间后自动补传",
             self.step_full_owner),
            ("full-partner", "Full while she writes: her memory waits, then goes by itself / 她写时空间满：回忆先留着，之后自动补传",
             self.step_full_partner),
            ("busy", "iCloud busy while she writes: her page says so, then it clears by itself / 她写时 iCloud 忙：页面说稍后重试，之后自己消失",
             self.step_busy),
            ("restore", "Owner restores a backup; sharing goes on / 你从备份恢复，共享照常", self.step_restore),
            ("account", "Owner signs out of iCloud and back in; sharing reconnects by itself / 你退出 iCloud 再登回来，共享自己接上",
             self.step_account),
            ("offline-leave", "Offline, she writes, then tries to leave: asked first, stays, nothing lost; refused, syncing goes on / 她断网写一条再退出：先提示、退不出、不丢；被拒后照常同步",
             self.step_offline_leave),
            ("leave", "Partner syncs first, then leaves; owner keeps her words / 对方先同步再退出，她写的话留在你这边", self.step_leave),
            ("stop", "Owner stops sharing: not while offline or refused, then for real / 停止共享：断网或被拒时停不了，之后停掉", self.step_stop),
            ("all-sent", "After sharing ended, everything still waiting is sent / 停止共享后，两边排队的改动都发完",
             self.step_all_sent),
        ]

    def run(self) -> Report:
        failed = False
        for name, title, action in self.steps():
            step = Step(name=name, title=title)
            self.report.steps.append(step)
            if failed:
                step.status = "skipped"
                continue
            started = self.clock()
            reopened, retried = len(self.reopened), len(self.retried)
            try:
                detail = action() or ""
                step.detail = "; ".join(part for part in (detail, *self.retried[retried:],
                                                          *self.reopened[reopened:]) if part)
                step.status = "passed"
            except (LabError, OSError) as error:
                step.status = "failed"
                step.detail = "; ".join((*self.retried[retried:], str(error)))
                failed = True
            step.seconds = self.clock() - started
        self.cleanup()
        self.report.reopens = len(self.reopened)
        self.report.retries = len(self.retried)
        if self.retried:
            self.report.notes.append(f"The lab sent a command again {len(self.retried)} time(s) after CloudKit "
                                     "refused it for a reason that passes by itself, the network or the service "
                                     "(see the steps and the cleanup)")
        if self.reopened:
            self.report.notes.append(f"Moments was reopened {len(self.reopened)} time(s) because a change from "
                                     "the other Mac had not come in time (see the steps); pushes.log shows "
                                     "whether a push came")
        return self.report

    def cleanup(self) -> None:
        for device in (self.owner, self.partner):
            retried = len(self.retried)
            failure: str | None = None
            try:
                self.send_retrying(device, "wipeCloud")
            except (LabError, OSError) as error:
                failure = f"cleanup on {device.name}: {error}"
            self.report.notes.extend(f"cleanup: {note}" for note in self.retried[retried:])
            if failure:
                self.report.notes.append(failure)

    # Steps

    def step_ready(self) -> str:
        out = []
        for device in (self.owner, self.partner):
            deadline = self.clock() + 120
            status = device.send("ping")
            while status.get("phase") in {"checking", None} and self.clock() < deadline:
                self.sleep(self.poll)
                status = device.send("ping")
            if status.get("phase") in {"checking", None}:
                raise LabError(f"{device.name}: still checking iCloud after 120 s (error {status.get('lastError')})")
            if status.get("environment") != "development":
                raise LabError(f"{device.name}: the build uses CloudKit environment {status.get('environment')!r}, "
                               "not development; build it with sharing_lab.py build")
            if status.get("phase") in {"unavailable", "signedOut"}:
                raise LabError(f"{device.name}: phase {status.get('phase')}: the account is not signed in to "
                               "iCloud, or the build has no iCloud entitlement")
            out.append(f"{device.name} {status.get('phase')}")
        return ", ".join(out)

    def step_clean(self) -> str:
        for device in (self.owner, self.partner):
            self.send_retrying(device, "wipeCloud")
        for device in (self.owner, self.partner):
            self.wait_phase(device, {"notShared"}, timeout=60)
        # The wipe empties iCloud, not the library: an app that started
        # before it may already have fetched an earlier run's trips, without
        # their originals, and seeding skips a trip that is there. So both
        # apps start again, empty, once iCloud is empty for both.
        if self.start_empty is not None:
            for device in (self.owner, self.partner):
                self.start_empty(device)
            # Listening comes before the account check: until that is over
            # nothing syncs, so an empty library would prove nothing and an
            # invitation would be refused.
            for device in (self.owner, self.partner):
                self.wait_phase(device, {"notShared"}, timeout=120)
        for device in (self.owner, self.partner):
            left = device.send("snapshot").get("trips", [])
            if left:
                raise LabError(f"{device.name}: the library is not empty after the wipe: {trip_counts(left)}")
        return ""

    def step_seed(self) -> str:
        out = []
        for device, specs in ((self.owner, OWNER_TRIPS), (self.partner, PARTNER_TRIPS)):
            seeded = device.send("seed", trips=json.dumps(specs)).get("trips", [])
            if ({t.get("id"): len(t.get("photos", [])) for t in seeded}
                    != {spec["id"]: spec["photos"] for spec in specs}):
                wanted = ", ".join(f"{spec['id']} {spec['photos']}" for spec in specs)
                raise LabError(f"{device.name}: photos per trip after seeding: {trip_counts(seeded)}; "
                               f"expected {wanted}")
            out.append(f"{device.name} {len(seeded)} trips")
        return ", ".join(out)

    def step_invite(self) -> str:
        result = self.send_retrying(self.owner, "invite", account=self.partner_account, trips="lab-trip-1")
        self.url = result.get("url")
        if not self.url:
            raise LabError("owner: the invitation gave no link")
        if result.get("phase") not in {"invited", "sharedOwner"}:
            raise LabError(f"owner: phase {result.get('phase')} after inviting")
        return "link made"

    def step_accept(self) -> str:
        assert self.url
        result = self.send_retrying(self.partner, "accept", url=self.url)
        if result.get("phase") != "sharedPartner":
            raise LabError(f"partner: phase {result.get('phase')} after accepting "
                           f"(joining {result.get('joining')}, error {result.get('lastError')})")
        return ""

    def step_joined(self) -> str:
        # The lab syncs as the Sync now button does and never reopens the app
        # here, so this passes only if the owner's Mac shows her joining by
        # itself: while invited it reads the share after every fetch it asks
        # the engine for, even one that asks iCloud nothing.
        try:
            self.wait_phase(self.owner, {"sharedOwner"}, sync_both=True)
        except LabError as error:
            raise LabError(f"{error}; the owner's Mac did not show her joining without a reopen") from error
        return ""

    def step_arrived(self) -> str:
        def ok(s: dict) -> bool:
            t = trip(s, "lab-trip-1")
            return bool(t) and len(t["photos"]) == 3 and t["fromPartner"] == 3 and t["partnerPreviews"] == 3
        self.wait_for(self.partner, "showing Lab Trip 1 with 3 photos and previews", ok, reopen=True)
        return ""

    def step_partner_memory(self) -> str:
        text = f"Lab memory from the partner {self.run_id}"
        self.partner.send("writeMemory", photo="lab-trip-1-p0", text=text)
        self.wait_for(self.owner, "showing the partner's memory",
                      lambda s: any(m.get("photo") == "lab-trip-1-p0" and m.get("mine") is False
                                    for m in memories(s, text=text)),
                      reopen=True)
        return ""

    def step_owner_memory(self) -> str:
        text = f"Lab memory from the owner {self.run_id}"
        self.owner.send("writeMemory", photo="lab-trip-1-p1", text=text)
        self.wait_for(self.partner, "showing the owner's memory",
                      lambda s: any(m.get("photo") == "lab-trip-1-p1" and m.get("mine") is False
                                    for m in memories(s, text=text)),
                      reopen=True)
        return ""

    def step_rename(self) -> str:
        name = f"Lab Trip 1 {self.run_id}"
        self.owner.send("renameTrip", trip="lab-trip-1", name=name)
        self.wait_for(self.partner, "showing the new trip name",
                      lambda s: (trip(s, "lab-trip-1") or {}).get("name") == name, reopen=True)
        return ""

    def step_unknown_field(self) -> str:
        """CloudKit keeps a field this Mac does not write: an unknown field is
        stamped onto the shared trip in the development zone (as a newer app
        would write), the owner fetches that copy (dropping the unknown field
        on this side) and renames the trip through the normal sync engine, and
        once the partner sees the new name the server copy still holds the
        unknown field unchanged."""
        field = "labUnknownField"
        marker = f"kept-{self.run_id}"
        stamped = self.send_retrying(self.owner, "stampUnknownField",
                                     trip="lab-trip-1", field=field, value=marker)
        before_tag = stamped.get("changeTag")
        # Fetch the stamped version first so the owner's sync engine holds its
        # system fields (without the unknown field) before saving the rename.
        self.owner.send("sync")
        renamed = f"Lab Trip 1 kept field {self.run_id}"
        self.owner.send("renameTrip", trip="lab-trip-1", name=renamed)
        self.wait_for(self.partner, "showing the renamed trip after saving without the unknown field",
                      lambda s: (trip(s, "lab-trip-1") or {}).get("name") == renamed, reopen=True)
        after = self.send_retrying(self.owner, "readUnknownField", trip="lab-trip-1", field=field)
        if after.get("overrideName") != renamed:
            raise LabError(f"owner: server copy of Lab Trip 1 has overrideName {after.get('overrideName')!r}, "
                           f"not {renamed!r}")
        if before_tag is not None and after.get("changeTag") == before_tag:
            raise LabError("owner: Lab Trip 1 kept the same change tag after renaming; the save did not reach CloudKit")
        if after.get("value") != marker:
            raise LabError(f"owner: CloudKit did not keep {field} when saving without it "
                           f"(got {after.get('value')!r}, expected {marker!r})")
        return f"{field} kept across save"

    def step_share_more(self) -> str:
        result = self.owner.send("shareTrip", trip="lab-trip-2")
        if "lab-trip-2" not in result.get("sharedTrips", []):
            raise LabError(f"owner: Lab Trip 2 is not in the shared trips after sharing it (phase {result.get('phase')})")
        self.wait_for(self.partner, "showing Lab Trip 2",
                      lambda s: len((trip(s, "lab-trip-2") or {}).get("photos", [])) == 2, reopen=True)
        # What the partner writes here has to outlive the unsharing below.
        text = self.words_on_second_trip()
        self.partner.send("writeMemory", photo="lab-trip-2-p0", text=text)
        self.wait_for(self.owner, "showing the partner's memory in Lab Trip 2",
                      lambda s: wrote(s, "lab-trip-2-p0", text, mine=False), reopen=True)
        return ""

    def words_on_second_trip(self) -> str:
        return f"Lab memory from the partner in the second trip {self.run_id}"

    def step_unshare(self) -> str:
        result = self.owner.send("unshareTrip", trip="lab-trip-2")
        if "lab-trip-2" in result.get("sharedTrips", []):
            raise LabError("owner: Lab Trip 2 is still in the shared trips after unsharing it")
        self.wait_for(self.partner, "without Lab Trip 2", lambda s: trip(s, "lab-trip-2") is None, reopen=True)
        self.check_own_removals_stay_in_icloud()
        self.check_words_return_with_the_photo()
        return ""

    def check_words_return_with_the_photo(self) -> None:
        """The partner keeps their own words on the owner's photo, unseen, and
        has them again once the trip is shared again (up to 1.2.0 their Mac
        deleted them, there and in iCloud)."""
        text = self.words_on_second_trip()
        self.owner.send("shareTrip", trip="lab-trip-2")
        self.wait_for(self.partner, "showing the partner's own memory in Lab Trip 2, shared again",
                      lambda s: trip(s, "lab-trip-2") is not None and wrote(s, "lab-trip-2-p0", text, mine=True), reopen=True)
        self.owner.send("unshareTrip", trip="lab-trip-2")
        self.wait_for(self.partner, "without Lab Trip 2, unshared again", lambda s: trip(s, "lab-trip-2") is None, reopen=True)

    def check_own_removals_stay_in_icloud(self) -> None:
        """What the owner took out of the share left iCloud only. Real iCloud
        may hand his own deletions back to the next read of the zone, so read
        once more, past the 15 s limit on reading it, before looking.
        What the partner wrote there stays with the owner, too (up to 1.2.0
        it did not)."""
        self.partner.send("sync")
        self.sleep(self.direct_read_wait)
        self.owner.send("sync")
        snapshot = self.owner.send("snapshot")
        kept = trip(snapshot, "lab-trip-2")
        if len((kept or {}).get("photos", [])) != 2:
            raise LabError("owner: Lab Trip 2 or its photos left his own library after unsharing it")
        if not wrote(snapshot, "lab-trip-2-p0", self.words_on_second_trip(), mine=False):
            raise LabError("owner: what the partner wrote in Lab Trip 2 left his library after unsharing it")

    def step_private(self) -> str:
        owner = self.owner.send("snapshot")
        partner = self.partner.send("snapshot")
        problems = []
        if trip(partner, "lab-private"):
            problems.append("the partner sees the owner's unshared trip")
        if trip(owner, "lab-partner-own"):
            problems.append("the owner sees the partner's own trip")
        if problems:
            raise LabError("; ".join(problems))
        return ""

    def step_owner_second_device(self) -> str:
        """S2: owner's second device (or Mac after local sharing settings are
        cleared). Without touching iCloud or re-inviting, clears local share
        settings and sync state, runs a fresh account check, verifies the app
        infers owner role and shared trips from iCloud, keeps the zone intact,
        and exchanges memories both ways."""
        self.owner.send("sync")
        self.partner.send("sync")
        result = self.owner.send("resetLocalShareSettings")
        account = result.get("account") or {}
        if result.get("phase") != "sharedOwner":
            raise LabError(f"owner: did not rediscover owner role after clearing local settings "
                           f"(phase {result.get('phase')}, error {result.get('lastError')})")
        if account.get("engineRunning") is False:
            raise LabError(f"owner: sync engine is not running after rediscovering owner role "
                           f"(account {json.dumps(account)})")
        shared_trips = result.get("sharedTrips", [])
        if "lab-trip-1" not in shared_trips:
            raise LabError(f"owner: lost Lab Trip 1 from sharedTrips after rediscovering owner role "
                           f"(got {shared_trips})")
        unexpected = [tid for tid in ("lab-trip-2", "lab-private") if tid in shared_trips]
        if unexpected:
            raise LabError(f"owner: unexpected trips {unexpected} in sharedTrips after rediscovering owner role")

        hers = f"Lab memory from the partner after owner second device {self.run_id}"
        self.partner.send("writeMemory", photo="lab-trip-1-p2", text=hers)
        self.wait_for(self.owner, "showing the partner's memory on the owner's second device",
                      lambda s: wrote(s, "lab-trip-1-p2", hers, mine=False), reopen=True)
        his = f"Lab memory from the owner second device {self.run_id}"
        self.owner.send("writeMemory", photo="lab-trip-1-p1", text=his)
        partner_snap = self.wait_for(self.partner, "showing the owner's memory from the owner's second device",
                                     lambda s: wrote(s, "lab-trip-1-p1", his, mine=False), reopen=True)
        shared = trip(partner_snap, "lab-trip-1")
        if not shared or len(shared.get("photos", [])) != 3:
            raise LabError("partner: Lab Trip 1 did not stay intact after owner rediscovered role")
        return "rediscovered sharedOwner with Lab Trip 1 and exchanged memories both ways"

    def step_partner_second_device(self) -> str:
        """S2: partner's second device (for example her iPhone or a new Mac).
        Clears local share settings, sync state and previously received shared
        trips without touching iCloud or re-accepting an invitation, runs a
        fresh account check, verifies the app infers participant role from
        iCloud, downloads the shared trip with previews and earlier memories,
        and exchanges new memories both ways."""
        self.owner.send("sync")
        self.partner.send("sync")
        result = self.partner.send("resetLocalShareSettings", removeReceived="true")
        account = result.get("account") or {}
        if result.get("phase") != "sharedPartner":
            raise LabError(f"partner: did not rediscover partner role after clearing local settings "
                           f"(phase {result.get('phase')}, error {result.get('lastError')})")
        if account.get("engineRunning") is False:
            raise LabError(f"partner: sync engine is not running after rediscovering partner role "
                           f"(account {json.dumps(account)})")

        earlier_owner_memory = f"Lab memory from the owner {self.run_id}"

        def arrived_again(s: dict) -> bool:
            t = trip(s, "lab-trip-1")
            return (bool(t) and len(t["photos"]) == 3 and t["fromPartner"] == 3 and t["partnerPreviews"] == 3
                    and wrote(s, "lab-trip-1-p1", earlier_owner_memory, mine=False))
        self.wait_for(self.partner, "showing Lab Trip 1 and earlier memories on the partner's second device",
                      arrived_again, reopen=True)

        hers = f"Lab memory from the partner second device {self.run_id}"
        self.partner.send("writeMemory", photo="lab-trip-1-p2", text=hers)
        self.wait_for(self.owner, "showing the partner's memory from the partner's second device",
                      lambda s: wrote(s, "lab-trip-1-p2", hers, mine=False), reopen=True)
        his = f"Lab memory from the owner after partner second device {self.run_id}"
        self.owner.send("writeMemory", photo="lab-trip-1-p1", text=his)
        partner_snap = self.wait_for(self.partner, "showing the owner's memory on the partner's second device",
                                     lambda s: wrote(s, "lab-trip-1-p1", his, mine=False), reopen=True)
        if trip(partner_snap, "lab-partner-own") is None:
            raise LabError("partner: own trip disappeared on the partner's second device")
        if trip(self.owner.send("snapshot"), "lab-partner-own") is not None:
            raise LabError("owner: partner's own trip crossed after partner rediscovered role")
        return "rediscovered sharedPartner, downloaded Lab Trip 1 with previews, and exchanged memories both ways"

    def held_while_full(self, writer: Device, reader: Device, photo: str, text: str) -> str:
        """`writer` writes a memory while its iCloud is pretended full (no
        real account is ever filled) and shows the storage as full. Space
        comes back, but the app only finds out at its next try: until then
        its own passes send nothing and `reader` does not get the memory.
        Then the wait is over (the lab skips it) and the memory reaches
        `reader` with nobody pressing Sync now: `writer` gets only `pass`,
        never `sync`."""
        writer.send("pretendStorageFull", full="true")
        switched = False
        try:
            writer.send("writeMemory", photo=photo, text=text)
            # The pass the app runs a moment after a save: refused.
            writer.send("pass")
            self.wait_for(writer, "showing iCloud as full", storage_full, read_only=True,
                          timeout=min(60.0, self.wait_timeout))
            switched = True
        finally:
            try:
                writer.send("pretendStorageFull", full="false")
            except (LabError, OSError) as error:
                self.report.notes.append(f"{writer.name}: could not end the pretended full iCloud: {error}")
                if switched:
                    raise LabError(f"{writer.name}: could not end the pretended full iCloud: {error}") from error
        writer.send("pass")
        for _ in range(2):
            reader.send("sync")
        if memories(reader.send("snapshot"), text=text):
            raise LabError(f"{reader.name}: the memory arrived before {writer.name}'s next try, "
                           "while iCloud showed as full")
        held = writer.send("snapshot")
        pending = (held.get("sync") or {}).get("pending") or 0
        if not storage_full(held) or pending < 1:
            raise LabError(f"{writer.name}: before its next try it shows full {storage_full(held)} "
                           f"with {pending} change(s) waiting")
        writer.send("retryStorage")
        self.wait_for(reader, "showing the memory written while iCloud was full",
                      lambda s: any(m.get("photo") == photo and m.get("mine") is False
                                    for m in memories(s, text=text)), sync_both=False, reopen=True)
        after = self.wait_for(writer, "no longer showing iCloud as full", lambda s: not storage_full(s),
                              read_only=True, timeout=min(60.0, self.wait_timeout))
        return f"{pending} change(s) held, then sent; page says after: {trouble(after) or 'nothing wrong'}"

    def step_full_owner(self) -> str:
        return self.held_while_full(self.owner, self.partner, "lab-trip-1-p2",
                                    f"Lab memory while the owner's iCloud was full {self.run_id}")

    def step_full_partner(self) -> str:
        # The shared trip counts against the owner's storage, so what she
        # writes into it waits when that is full.
        return self.held_while_full(self.partner, self.owner, "lab-trip-1-p1",
                                    f"Lab memory from the partner while iCloud was full {self.run_id}")

    def step_busy(self) -> str:
        """Review item 11: she writes while iCloud is pretended busy (each
        save and delete refused the way CloudKit refuses them when it is
        busy; no real service is made busy). Her page says iCloud is busy,
        with nothing to press, the memory waits on her Mac while he syncs,
        and the line stays while iCloud still refuses. Then iCloud is free
        again, and nobody does anything on her Mac: her app tries again by
        itself (the lab only reads her page), the memory reaches him, and
        her page stops saying anything is wrong."""
        writer, reader, photo = self.partner, self.owner, "lab-trip-1-p1"
        text = f"Lab memory from the partner while iCloud was busy {self.run_id}"
        writer.send("pretendBusy", busy="true")
        switched = False
        try:
            writer.send("writeMemory", photo=photo, text=text)
            # The pass the app runs a moment after a save: refused.
            writer.send("pass")
            busy = self.wait_for(writer, "saying iCloud is busy", lambda s: trouble(s) == "busy", read_only=True,
                                 timeout=min(60.0, self.wait_timeout))
            pending = (busy.get("sync") or {}).get("pending") or 0
            if pending < 1:
                raise LabError(f"{writer.name}: says iCloud is busy with no change waiting")
            # Checked while iCloud is still busy: once it is free, any pass
            # of hers may send the memory, which is what should happen.
            for _ in range(2):
                reader.send("sync")
            if wrote(reader.send("snapshot"), photo, text, mine=False):
                raise LabError(f"{reader.name}: the memory arrived while {writer.name}'s iCloud was busy")
            if trouble(writer.send("snapshot")) != "busy":
                raise LabError(f"{writer.name}: stopped saying iCloud is busy while it still refused every change")
            switched = True
        finally:
            try:
                writer.send("pretendBusy", busy="false")
            except (LabError, OSError) as error:
                self.report.notes.append(f"{writer.name}: could not end the pretended busy iCloud: {error}")
                if switched:
                    raise LabError(f"{writer.name}: could not end the pretended busy iCloud: {error}") from error
        # Her app's own tries: after 30 s, then longer each time, up to every
        # 5 minutes. The next may be that far off; then the usual wait for
        # the send and his fetch.
        started = self.clock()
        self.wait_for(reader, "showing the memory written while iCloud was busy",
                      lambda s: wrote(s, photo, text, mine=False), sync_both=False, reopen=True,
                      timeout=self.wait_timeout + self.app_retry_wait)
        took = self.clock() - started
        self.wait_for(writer, "back to saying nothing is wrong", lambda s: trouble(s) is None, read_only=True,
                      timeout=min(60.0, self.wait_timeout))
        return (f"{pending} change(s) held while iCloud was busy; {took:.0f} s after it was free her app "
                "had sent them by itself, and her page said nothing was wrong")

    def step_restore(self) -> str:
        """He restores a backup of his library while they share. The app is
        started again for this step only: a restore runs at the next launch,
        before the library opens, as after Restore… in Settings. Sharing
        goes on by itself. What reached her after the backup stays with her
        and comes back to him: a memory he wrote, and the shared trip's new
        name (the newer copy in the zone wins over the backup's). A trip he
        stopped sharing after the backup stays unshared. With `moments-own`
        active, a private trip renamed online after the backup also comes
        back from his own zone (newer iCloud copy wins over the backup),
        while an offline unsent rename is undone by the restore (proving
        the library itself was restored). Without `moments-own`, the private
        trip's rename is undone directly. Then each writes once more and
        the other gets it."""
        if self.reopen is None:
            raise LabError("owner: this run cannot start the app again, which a restore needs")
        # Shared while the backup is made, unshared after it.
        if "lab-trip-2" not in self.owner.send("shareTrip", trip="lab-trip-2").get("sharedTrips", []):
            raise LabError("owner: Lab Trip 2 could not be shared again before the backup")
        self.wait_for(self.partner, "with Lab Trip 2 before the backup",
                      lambda s: len((trip(s, "lab-trip-2") or {}).get("photos", [])) == 2, reopen=True)
        name = self.owner.send("backup").get("backup")
        if not name:
            raise LabError("owner: the backup gave no folder name")
        after = f"Lab memory from the owner after the backup {self.run_id}"
        self.owner.send("writeMemory", photo="lab-trip-1-p0", text=after)
        shared_name = f"Lab Trip 1 after the backup {self.run_id}"
        self.owner.send("renameTrip", trip="lab-trip-1", name=shared_name)
        if "lab-trip-2" in self.owner.send("unshareTrip", trip="lab-trip-2").get("sharedTrips", []):
            raise LabError("owner: Lab Trip 2 still shared after unsharing it")
        self.wait_for(self.partner, "with the owner's changes made after the backup",
                      lambda s: wrote(s, "lab-trip-1-p0", after, mine=False)
                      and (trip(s, "lab-trip-1") or {}).get("name") == shared_name
                      and trip(s, "lab-trip-2") is None, reopen=True)
        owner_before = self.owner.send("snapshot")
        has_own_zone = own_zone_active(owner_before)
        private_backup = (trip(owner_before, "lab-private") or {}).get("name")
        trip2_backup = (trip(owner_before, "lab-trip-2") or {}).get("name")
        private_synced = f"Lab Private synced after the backup {self.run_id}"
        unsent_name = f"Lab Trip 2 unsent offline {self.run_id}"

        reopened = False
        went_offline = False
        try:
            if has_own_zone:
                # 1) Online private rename synced to moments-own: must survive
                # the restore via own-zone catch-up (newer iCloud copy wins).
                self.owner.send("renameTrip", trip="lab-private", name=private_synced)
                self.wait_for(self.owner, "syncing the private trip's rename to his own zone",
                              lambda s: ((s.get("ownSync") or {}).get("pending") or 0) == 0,
                              sync_both=False, timeout=min(120.0, self.wait_timeout))
                # 2) Offline unsent rename on unshared Lab Trip 2: never leaves
                # this Mac, so the restore must undo it back to the backup's name.
                self.pretend_offline(self.owner, True)
                went_offline = True
                self.owner.send("renameTrip", trip="lab-trip-2", name=unsent_name)
            else:
                self.owner.send("renameTrip", trip="lab-private", name=f"Lab Private after the backup {self.run_id}")
            if not self.owner.send("restoreBackup", backup=name).get("restorePending"):
                raise LabError("owner: the restore was not scheduled")

            # Reopened with its library as it is, as when he opens it again: the
            # restore runs first (and reopening ends pretendOffline). The new
            # app's hello says what it did.
            reopened = True
            self.reopen(self.owner)
        finally:
            if went_offline and not reopened:
                try:
                    self.pretend_offline(self.owner, False)
                except (LabError, OSError) as error:
                    self.report.notes.append(f"owner: could not end the pretended offline before restore: {error}")

        hello = self.owner.read_hello() or {}
        restore = hello.get("restore")
        if not restore:
            raise LabError("owner: no restore ran when the app started again")
        if restore.get("failure"):
            raise LabError(f"owner: the restore failed: {restore['failure']}")

        def catching_up_any(status: dict) -> bool:
            return (bool((status.get("sync") or {}).get("catchingUp"))
                    or bool((status.get("ownSync") or {}).get("catchingUp")))

        # The page says it is going over everything again until the first
        # whole fetch of both shared and own zones is done; a quick fetch may
        # end before the first look.
        seen = any(catching_up_any(status) for status in (hello, self.owner.send("ping")))

        def sharing_again(s: dict) -> bool:
            nonlocal seen
            if s.get("phase") == "notShared":
                raise LabError("owner: sharing is off after the restore (phase notShared)")
            catching_up = catching_up_any(s)
            seen = seen or catching_up
            return s.get("phase") == "sharedOwner" and not catching_up
        self.wait_for(self.owner, "sharing again after the restore", sharing_again, sync_both=False)
        for _ in range(2):
            self.owner.send("sync")
            self.partner.send("sync")
        partner = self.partner.send("snapshot")
        if not wrote(partner, "lab-trip-1-p0", after, mine=False):
            raise LabError("partner: the owner's memory written after the backup is gone after he restored")
        if (trip(partner, "lab-trip-1") or {}).get("name") != shared_name:
            raise LabError("partner: the shared trip's name went back to the one in his backup")
        if trip(partner, "lab-trip-2") is not None:
            raise LabError("partner: Lab Trip 2, unshared after the backup, came back after he restored")
        if trip(partner, "lab-private") is not None:
            raise LabError("partner: the owner's private trip crossed after he restored")
        owner = self.wait_for(self.owner, "showing his memory and the trip's name from after the backup again",
                              lambda s: wrote(s, "lab-trip-1-p0", after, mine=True)
                              and (trip(s, "lab-trip-1") or {}).get("name") == shared_name
                              and (not has_own_zone or (trip(s, "lab-private") or {}).get("name") == private_synced),
                              sync_both=False)
        if "lab-trip-2" in owner.get("sharedTrips", []):
            raise LabError("owner: Lab Trip 2 is shared again after the restore")
        if has_own_zone:
            trip2_after = (trip(owner, "lab-trip-2") or {}).get("name")
            if trip2_after != trip2_backup:
                raise LabError(f"owner: the unsent offline rename on Lab Trip 2 is still {trip2_after!r} after "
                               f"the restore, not {trip2_backup!r} as in the backup: the library was not restored")
        else:
            renamed = (trip(owner, "lab-private") or {}).get("name")
            if renamed != private_backup:
                raise LabError(f"owner: the private trip is called {renamed!r} after the restore, not "
                               f"{private_backup!r} as in the backup: the library was not restored")

        hers = f"Lab memory from the partner after the restore {self.run_id}"
        self.partner.send("writeMemory", photo="lab-trip-1-p2", text=hers)
        self.wait_for(self.owner, "showing the partner's memory written after the restore",
                      lambda s: wrote(s, "lab-trip-1-p2", hers, mine=False), reopen=True)
        his = f"Lab memory from the owner after the restore {self.run_id}"
        self.owner.send("writeMemory", photo="lab-trip-1-p0", text=his)
        self.wait_for(self.partner, "showing the owner's memory written after the restore",
                      lambda s: wrote(s, "lab-trip-1-p0", his, mine=False), reopen=True)
        return f"catching up shown: {'yes' if seen else 'no (done before the first look)'}"

    def step_account(self) -> str:
        """Review item 10: his Mac pretends to sign out of iCloud (the sync
        engine takes its real `.accountChange(.signOut)` path and every
        account check answers signedOut) and then back in (the switch ends
        and a full check runs as on `CKAccountChanged`). Without pressing
        Sync now, his page comes back to sharing with no trouble, and a new
        engine fetches the zone from scratch and exchanges memories both ways."""
        self.owner.send("sync")
        self.partner.send("sync")
        switched = False
        try:
            signed_out = self.owner.send("pretendAccount", state="signedOut")
            switched = True
            account = signed_out.get("account") or {}
            if signed_out.get("phase") != "signedOut" or account.get("phase") != "signedOut":
                raise LabError(f"owner: signing out went to phase {signed_out.get('phase')} "
                               f"(account {json.dumps(account)}), not signedOut")
            if account.get("engineRunning") is not False:
                raise LabError(f"owner: sync engine is still running while signed out (account {json.dumps(account)})")
        finally:
            if switched:
                try:
                    self.owner.send("pretendAccount", state="real")
                except (LabError, OSError) as error:
                    self.report.notes.append(f"owner: could not end the pretended sign-out: {error}")
                    raise LabError(f"owner: could not end the pretended sign-out: {error}") from error

        # Nobody presses Sync now on his Mac: the account check reconnects on
        # its own, builds a fresh engine, and returns to sharedOwner with no trouble.
        def reconnected(s: dict) -> bool:
            account = s.get("account") or {}
            return (s.get("phase") == "sharedOwner"
                    and trouble(s) is None
                    and account.get("accountProblem") is None
                    and account.get("engineRunning") is not False)
        self.wait_for(self.owner, "back to sharing with no trouble after signing in again",
                      reconnected, read_only=True, timeout=min(120.0, self.wait_timeout))

        hers = f"Lab memory from the partner after owner signed back in {self.run_id}"
        self.partner.send("writeMemory", photo="lab-trip-1-p1", text=hers)
        self.wait_for(self.owner, "showing the partner's memory after signing back in",
                      lambda s: wrote(s, "lab-trip-1-p1", hers, mine=False), reopen=True)
        his = f"Lab memory from the owner after signing back in {self.run_id}"
        self.owner.send("writeMemory", photo="lab-trip-1-p1", text=his)
        self.wait_for(self.partner, "showing the owner's memory after he signed back in",
                      lambda s: wrote(s, "lab-trip-1-p1", his, mine=False), reopen=True)
        return "signed out, reconnected without Sync now, and exchanged memories both ways"

    def pretend_offline(self, device: Device, offline: bool) -> None:
        """The lab's "no connection" switch on one Mac (both lab users share
        one network, so it is pretended: that Mac's sync stops with its
        queue kept, and each iCloud step of leaving or ending the share fails
        as CloudKit fails offline)."""
        device.send("pretendOffline", offline="true" if offline else "false")

    def step_offline_leave(self) -> str:
        """She writes with no connection, then tries to leave both ways.
        Pressing Leave first names the change not sent yet. "Sync first,
        then leave" and "Leave anyway" both keep her in the share while
        offline, and say she needs a connection; the memory still waits on
        her Mac. Then her app starts again, which ends the pretended
        offline: she is still in the share, and the memory reaches him from
        what her Mac kept on disk. Last, iCloud refuses "Leave anyway" once
        while she is online: she stays, and her syncing goes on by itself,
        so what she writes next reaches him with nobody pressing Sync now.

        She writes the line into her memory on a photo that is already in
        the zone (the restore step put it there): an app that lost its sync
        state would fetch the zone's copy over it after starting again, so
        the line reaches him only if that state was kept."""
        if self.reopen is None:
            raise LabError("partner: this run cannot start the app again, which this step needs")
        if not any(m.get("photo") == "lab-trip-1-p2" and m.get("mine") is False
                   for m in memories(self.owner.send("snapshot"))):
            raise LabError("owner: has no memory of hers on Lab Trip 1's third photo yet, which this step writes into")
        text = f"Lab memory from the partner while offline {self.run_id}"
        self.pretend_offline(self.partner, True)
        started_again = False
        try:
            self.partner.send("writeMemory", photo="lab-trip-1-p2", text=text)
            unsent = self.partner.send("leavePrompt").get("unsent") or 0
            if unsent < 1:
                raise LabError(f"partner: Leave would not ask about the memory written offline ({unsent} unsent)")
            for send_first in ("true", "false"):
                way = "Sync first, then leave" if send_first == "true" else "Leave anyway"
                result = self.partner.send("leave", sendFirst=send_first)
                if result.get("phase") != "sharedPartner":
                    raise LabError(f"partner: \"{way}\" left the share while offline (phase {result.get('phase')})")
                if result.get("exitProblem") != "offline":
                    raise LabError(f"partner: \"{way}\" offline did not say she needs a connection "
                                   f"(exitProblem {result.get('exitProblem')}, error {result.get('lastError')})")
                pending = (result.get("sync") or {}).get("pending") or 0
                if pending < 1:
                    raise LabError(f"partner: after \"{way}\" offline the memory is no longer waiting to be sent")
            for _ in range(2):
                self.owner.send("sync")
            if wrote(self.owner.send("snapshot"), "lab-trip-1-p2", text, mine=False):
                raise LabError("owner: got the memory while she was offline; the lab's offline switch let it out")
            # The switch ends with the app: only what her Mac kept on disk
            # can still send the memory.
            started_again = True
            self.reopen(self.partner)
        finally:
            if not started_again:
                try:
                    self.pretend_offline(self.partner, False)
                except (LabError, OSError) as error:
                    self.report.notes.append(f"partner: could not end the pretended offline: {error}")

        def still_in(s: dict) -> bool:
            if s.get("phase") == "notShared":
                raise LabError("partner: out of the share after her app started again; "
                               "a try to leave offline forgot it")
            return s.get("phase") == "sharedPartner"
        self.wait_for(self.partner, "in the share after her app started again", still_in, read_only=True,
                      timeout=min(120.0, self.wait_timeout))
        self.wait_for(self.owner, "showing the memory she wrote offline, once her app started again",
                      lambda s: wrote(s, "lab-trip-1-p2", text, mine=False), reopen=True)

        self.partner.send("refuseExit")
        refused = self.partner.send("leave", sendFirst="false")
        if refused.get("phase") != "sharedPartner" or refused.get("exitProblem") != "refused":
            raise LabError(f"partner: \"Leave anyway\" that iCloud refused went to phase {refused.get('phase')} "
                           f"(exitProblem {refused.get('exitProblem')}); she should stay in the share")
        after = f"Lab memory from the partner after iCloud refused her leaving {self.run_id}"
        self.partner.send("writeMemory", photo="lab-trip-1-p2", text=after)
        # The pass any edit starts; nobody presses Sync now on her Mac.
        self.partner.send("pass")
        self.wait_for(self.owner, "showing the memory she wrote after iCloud refused her leaving",
                      lambda s: wrote(s, "lab-trip-1-p2", after, mine=False), sync_both=False, reopen=True)
        return (f"Leave asked about {unsent} change(s); stayed both ways offline; the memory arrived after her app "
                "started again; syncing went on after a refusal")

    def step_leave(self) -> str:
        """She writes once more and at once chooses "Sync first, then
        leave": the memory goes out before she leaves, and stays with him."""
        self.note_own_zone(self.partner, self.partner.send("ping"))
        last = f"Lab memory from the partner just before leaving {self.run_id}"
        self.partner.send("writeMemory", photo="lab-trip-1-p1", text=last)
        result = self.partner.send("leave", sendFirst="true")
        if result.get("exitProblem"):
            raise LabError(f"partner: \"Sync first, then leave\" did not leave "
                           f"(exitProblem {result.get('exitProblem')}, error {result.get('lastError')})")
        self.wait_for(self.partner, "without the shared trip after leaving",
                      lambda s: s.get("phase") == "notShared" and trip(s, "lab-trip-1") is None, sync_both=False,
                      timeout=120)
        text = f"Lab memory from the partner {self.run_id}"
        owner = self.wait_for(self.owner, "back to waiting for a partner, with what she wrote last",
                              lambda s: s.get("phase") in {"invited", "notShared"}
                              and wrote(s, "lab-trip-1-p1", last, mine=False), reopen=True)
        if not memories(owner, text=text):
            raise LabError("owner: the partner's memory is gone after she left")
        return f"owner phase {owner.get('phase')}"

    def step_stop(self) -> str:
        """Offline, stopping changes nothing: still sharing, and it says he
        needs a connection. Refused by iCloud it changes nothing either, and
        his syncing goes on by itself: a memory he writes next is sent with
        nobody pressing Sync now. Then he stops sharing."""
        snapshot = self.owner.send("snapshot")
        self.note_own_zone(self.owner, snapshot)
        before = snapshot.get("phase")
        self.pretend_offline(self.owner, True)
        try:
            offline = self.owner.send("stopSharing")
        finally:
            self.pretend_offline(self.owner, False)
        if offline.get("phase") != before or offline.get("exitProblem") != "offline":
            raise LabError(f"owner: stopping offline went from phase {before} to {offline.get('phase')} "
                           f"(exitProblem {offline.get('exitProblem')}); nothing should change")
        self.owner.send("refuseExit")
        refused = self.owner.send("stopSharing")
        if refused.get("phase") != before or refused.get("exitProblem") != "refused":
            raise LabError(f"owner: stopping, refused by iCloud, went from phase {before} to {refused.get('phase')} "
                           f"(exitProblem {refused.get('exitProblem')}); nothing should change")
        text = f"Lab memory from the owner after iCloud refused the stop {self.run_id}"
        self.owner.send("writeMemory", photo="lab-trip-1-p0", text=text)
        deadline = self.clock() + min(120.0, self.wait_timeout)
        while True:
            # The pass any edit starts, then the count Leave would ask about.
            self.owner.send("pass")
            unsent = self.owner.send("leavePrompt").get("unsent")
            if unsent == 0:
                break
            if self.clock() >= deadline:
                raise LabError(f"owner: {unsent} change(s) still not sent after iCloud refused the stop; "
                               "syncing did not go on")
            self.sleep(self.poll)
        result = self.owner.send("stopSharing")
        if result.get("phase") != "notShared":
            raise LabError(f"owner: phase {result.get('phase')} after stopping "
                           f"(exitProblem {result.get('exitProblem')}, error {result.get('lastError')})")
        return f"offline and refused: stayed {before}, then sent his next memory"

    def note_own_zone(self, device: Device, status: dict) -> None:
        if not own_zone_active(status):
            self.without_own_zone.add(device.name)

    def step_all_sent(self) -> str:
        """Before the cleanup deletes the zones: each app's own passes (no
        Sync now) send all that waits, in its own zone too, which leaving or
        stopping can fill again. The wait covers the app's longest own retry."""
        out = []
        for device in (self.owner, self.partner):
            start = self.clock()
            deadline = start + max(self.wait_timeout, self.app_retry_wait)
            first: str | None = None
            while True:
                device.send("pass")
                answer = device.send("unsent")
                engines = answer.get("engines") or []
                waiting = unsent_kinds(engines)
                # An empty queue proves nothing while no engine runs, or
                # before a restored library has been compared with the zone.
                if not engines and device.name not in self.without_own_zone:
                    waiting = "no sync engine runs"
                elif not waiting and (answer.get("ownSync") or {}).get("catchingUp"):
                    waiting = "own: still catching up"
                first = waiting if first is None else first
                if not waiting:
                    break
                if self.clock() >= deadline:
                    failures = ", ".join(e["lastFailure"] for e in engines if e.get("lastFailure")) or "none"
                    raise LabError(f"{device.name}: still not sent {self.clock() - start:.0f} s after sharing ended: "
                                   f"{waiting}; last sync error: {failures}")
                self.sleep(self.poll)
            out.append(f"{device.name} {'had ' + first + ', all sent' if first else 'had nothing waiting'}")
        return "; ".join(out)


OWN_ZONE_MAC_TRIPS = [
    {"id": "lab-own-private", "name": "Lab Own Private", "photos": 3, "index": 0},
    {"id": "lab-own-shared", "name": "Lab Own Shared", "photos": 2, "index": 1},
]


class InviteLinkScenario(Scenario):
    """The link the Invite button hands to any app (`invite-link`): it works
    for an account the owner never named, only once, and not after sharing
    ended; the plain link that 1.2.0 handed out does not work."""

    name = "invite-link"

    def steps(self) -> list[tuple[str, str, Callable[[], str]]]:
        return [
            ("ready", "Both apps signed in, development environment / 两边已登录、开发环境", self.step_ready),
            ("clean", "Leftovers from earlier runs removed / 清掉上次留下的", self.step_clean),
            ("seed", "Synthetic trips on both Macs / 两边放入虚拟旅程", self.step_seed),
            ("plain-link", "The plain link, nobody added, is refused / 没加收件人的旧链接打不开", self.step_plain_link),
            ("one-time-link", "Owner makes a link, which ends an invitation by address; sending again gives the same one / 生成链接，按账号发过的旧邀请随之失效；再发一次还是同一个",
             self.step_one_time_link),
            ("own-link", "Owner opens it first: nothing changes / 自己先点开，什么都不变", self.step_own_link),
            ("accept", "Partner opens it, never named by the owner / 没填过账号的对方打开并加入", self.step_accept),
            ("joined", "Owner sees the partner joined / 看到「已加入」", self.step_joined),
            ("arrived", "Shared trip arrives with previews / 共享旅程和预览图到达", self.step_arrived),
            ("left", "She leaves: the link she used is dead, a new one works / 对方退出后：旧链接失效，新链接能用",
             self.step_left),
            ("removed", "Owner stops sharing: she is out and the link is dead / 停止共享后，对方被移出，链接失效",
             self.step_removed),
            ("new-link", "Sharing again gives a new link that works / 重新共享得到能用的新链接", self.step_new_link),
        ]

    def send_retrying(self, device: Device, op: str, **args: str) -> dict:
        """Also opens a link again when iCloud says 33, "may need
        verification": for a while after inviting it says so of a good link
        too, so only a 33 that stays is a refusal."""
        for _ in range(4):
            try:
                return super().send_retrying(device, op, **args)
            except LabError as error:
                if op != "accept" or not re.search(r'<CKError [^:>]*: "[^"]*" \(33/', str(error)):
                    raise
                self.sleep(5)
        return super().send_retrying(device, op, **args)

    def refused(self, link: str, what: str) -> str:
        """Opens `link` on the partner's Mac, which iCloud must refuse. Any
        other error (the network, the account) proves nothing and fails."""
        try:
            self.send_retrying(self.partner, "accept", url=link)
        except LabError as error:
            if REFUSED_CKERROR.search(str(error)) is None:
                raise
            phase = self.partner.send("ping").get("phase")
            if phase != "notShared":
                raise LabError(f"partner: phase {phase} after {what} was refused") from error
            return str(error)
        raise LabError(f"partner: {what} let her in")

    def make_link(self) -> str:
        result = self.send_retrying(self.owner, "inviteByLink", trips="lab-trip-1")
        if not result.get("url"):
            raise LabError("owner: the invitation gave no link")
        return result["url"]

    def step_plain_link(self) -> str:
        plain = self.send_retrying(self.owner, "plainLink", trips="lab-trip-1").get("url")
        if not plain:
            raise LabError("owner: the share has no link")
        return f"refused: {self.refused(plain, 'the plain link')}"

    def step_one_time_link(self) -> str:
        # Invited by address first, as 1.2.0 did: that invitation must end,
        # or two people could join, one with each.
        by_address = self.send_retrying(self.owner, "invite", account=self.partner_account, trips="lab-trip-1").get("url")
        if not by_address:
            raise LabError("owner: the invitation by address gave no link")
        self.url = self.make_link()
        if self.make_link() != self.url:
            raise LabError("owner: sending the invitation again gave another link")
        return f"same link twice; by address refused: {self.refused(by_address, 'the ended invitation by address')}"

    def step_own_link(self) -> str:
        assert self.url
        before = self.owner.send("ping").get("phase")
        result = self.send_retrying(self.owner, "accept", url=self.url)
        if result.get("phase") != before or result.get("sharedTrips") != ["lab-trip-1"]:
            raise LabError(f"owner: opening his own link went from phase {before} to {result.get('phase')} "
                           f"(shared trips {result.get('sharedTrips')})")
        return f"stayed {before}"

    def step_left(self) -> str:
        old = self.url
        assert old
        self.send_retrying(self.partner, "leave")
        self.wait_phase(self.partner, {"notShared"})
        self.wait_phase(self.owner, {"invited"}, sync_both=True)
        # His app ends her place by itself, before anyone presses Invite.
        detail = self.refused(old, "the link she had used before leaving")
        self.url = self.make_link()
        if self.url == old:
            raise LabError("owner: the link she had used was handed out again")
        self.refused(old, "the link she had used, after a new one was made,")
        self.step_accept()
        self.step_joined()
        return f"old link refused: {detail}"

    def step_removed(self) -> str:
        assert self.url
        result = self.send_retrying(self.owner, "stopSharing")
        if result.get("phase") != "notShared":
            raise LabError(f"owner: phase {result.get('phase')} after stopping (error {result.get('lastError')})")
        self.wait_phase(self.partner, {"notShared"}, sync_both=True)
        return f"refused: {self.refused(self.url, 'the link of a share that ended')}"

    def step_new_link(self) -> str:
        link = self.make_link()
        if link == self.url:
            raise LabError("owner: sharing again gave the old link")
        self.url = link
        self.step_accept()
        return self.step_joined()


# MARK: What iCloud does with an old tag (friend-gate)

SHARE = "cloudkit.zoneshare"
STALE_TAG, IN_FAILED_BATCH = 14, 22  # CKError.serverRecordChanged, .batchRequestFailed


def gate_verdict(request: dict, gate: str, content: Iterable[str]) -> str:
    """What iCloud said to one atomic request that carried `gate`: `saved`,
    `refused` (only for an old tag: any other error proves nothing), `half`
    (part of it saved: not atomic) or `unclear: <codes>`."""
    said = request.get("saved", {})
    items = [said.get(name) for name in content]
    if said.get(gate) == 0 and all(code == 0 for code in items) and request.get("whole") == 0:
        return "saved"
    if said.get(gate) == STALE_TAG and all(code != 0 for code in items):
        return "refused"
    # Only a refusal beside a save is half a batch; a cancel or a lost
    # connection may cut off the answers of one that landed whole.
    codes = [said.get(gate), *items]
    if 0 in codes and set(codes) & (ASK_REFUSED | {STALE_TAG, IN_FAILED_BATCH}):
        return "half"
    return f"unclear: request {request.get('whole')}, records {sorted(str(code) for code in said.values())}"


def taken(request: dict) -> bool:
    """Whether iCloud says it took any of it. The records' own answers count:
    to somebody who is out, a request ended with 0 although each record in it
    was refused (12-30). Only without them the request's own code does."""
    said = request.get("saved") or {}
    return 0 in said.values() if said else 0 in (request.get("whole"), request.get("code"))


def not_refused(request: dict, names: Iterable[str]) -> str:
    """Why a request that was not `taken` was not plainly refused either, ""
    if it was. A plain no says so for every record in `names`, or, without any
    record's answer, for the request. An old tag is another kind of no."""
    said, wanted = request.get("saved") or {}, set(names)
    text = f"request {request.get('whole', request.get('code'))}, records {sorted(str(code) for code in said.values())}"
    if said and not wanted <= set(said):
        return f"{text}, {len(wanted - set(said))} without an answer"
    codes = {code for code in (request.get("whole"), request.get("code"), *said.values()) if code is not None}
    codes -= {2, IN_FAILED_BATCH} | ({0} if said else set())
    return "" if codes and codes <= ASK_REFUSED else text


def gate_text(read: dict | None, name: str) -> str | None:
    """The text a read shows for a record, None when it is not there."""
    return next((r.get("text") or "" for r in (read or {}).get("records", []) if r["name"] == name), None)


def read_worked(read: dict | None) -> bool:
    return bool(read) and "failed" not in read and "records" in read


@dataclass
class GateRound:
    """One round's result: `faults` (iCloud did not do what the case asks about),
    or which request came `first`, or why it proves nothing (`unclear`).
    `lands` is whether the content must be there in every later read, None
    when that is not known."""
    faults: list[str] = field(default_factory=list)
    first: str = ""
    unclear: str = ""
    lands: bool | None = None
    # The act was sent before the request that beat it.
    overtaken: bool = False


def judge_stale(request: dict, reads: list[dict], *, gate: str, content: str | None, current: str) -> GateRound:
    """A request with a tag from before the gate became `current`."""
    said = gate_verdict(request, gate, [content] if content else [])
    # Whatever was answered, a request sent after the change must never land.
    out = GateRound(first="change", lands=said == "saved")
    if said in ("saved", "half"):
        out.faults.append(f"an old tag was accepted ({said})")
    elif said != "refused":
        out.unclear = said
    if not all(read_worked(read) for read in reads):
        out.unclear = out.unclear or "a read failed"
    reads = [read for read in reads if read_worked(read)]  # What the others show still counts.
    if content and any(gate_text(read, content) is not None for read in reads):
        out.faults.append("the content of the late request is there")
    if any(gate_text(read, gate) != current for read in reads):
        out.faults.append("the gate is not what was saved last")
    return out


def judge_race(result: dict, *, gate: str, content: str, value: str, settle_value: str) -> GateRound:
    """The act and the settle request with ONE tag, and the read begun after
    the settle request was answered. Nobody else changes this gate, so its
    text in the read says which of the two landed. The answers alone do not:
    CloudKit may send a request again by itself, and the second sending is
    refused because of the first."""
    out = GateRound()
    act = gate_verdict(result["act"], gate, [content])
    settle = gate_verdict(result["settle"], gate, [])
    read = result.get("read")
    if act == "half":
        out.faults.append("a part of the act was saved")
    if act == "saved" and settle == "saved":
        out.faults.append("two requests with one tag were both accepted")
    if settle not in ("saved", "refused"):
        out.unclear = f"settle {settle}"
        return out
    if not read_worked(read):
        out.unclear = "the read failed"
        return out
    there, text = gate_text(read, content) is not None, gate_text(read, gate)
    out.first = "act" if text == value else "settle"
    out.lands = text == value
    if text not in (value, settle_value) or (settle == "saved" and text != settle_value) or (act == "saved" and text != value):
        out.faults.append("the read does not show the gate that was saved")
    if there and text != value:
        out.faults.append("the act's content is there although its gate is not")
    if not there and text == value:
        out.faults.append("the act landed and the read does not show its content")
    return out


def judge_tries(tries: list[dict], gate: str) -> list[str]:
    """A tag iCloud has refused as old must not be read again as current."""
    return ["a read after a refusal still showed the refused tag" for one, two in zip(tries, tries[1:])
            if one.get("saved", {}).get(gate) == STALE_TAG and one.get("readTag") and one.get("readTag") == two.get("readTag")]


def judge_cross(request: dict, change: dict, *, gate: str, content: str, known: str, value: str,
                change_value: str) -> GateRound:
    """One account acts with the tag it holds while the other changes that
    gate with a fresh tag and then reads. The act landed before the change
    exactly when a read of the change shows the act's gate. `known` is the
    gate both started from; a read of the change that shows any other is
    behind (its own value it may see: CloudKit may send a save again)."""
    out = GateRound(faults=judge_tries(change["tries"], gate))
    if any(one.get("readText") not in (known, value, change_value) for one in change["tries"]):
        out.faults.append("a read of the change shows an older gate")
    act = gate_verdict(request, gate, [content])
    changed = gate_verdict(change["request"], gate, [])
    read = change.get("read")
    if act == "half":
        out.faults.append("a part of the act was saved")
    if changed != "saved":
        out.unclear = f"change {changed}"
        return out
    landed = any(one.get("readText") == value for one in change["tries"])
    # The gate has changed: an act that had not landed may never do so.
    out.first, out.lands = ("act" if landed else "change"), landed
    if act == "saved" and not landed:
        out.faults.append("the act was accepted, but the change never read its gate: an old tag was accepted or a read was behind")
    if not read_worked(read):
        out.unclear = "the read failed"
        return out
    there = gate_text(read, content) is not None
    if there != landed:
        out.faults.append("the act's content is there although it had not landed before the change" if there
                          else "the read after the change does not show what had landed")
    if gate_text(read, gate) != change_value:
        out.faults.append("the read does not show the gate that was saved")
    if act not in ("saved", "refused") and not landed:
        out.unclear = act
    return out


def overlapped(a: dict, b: dict) -> bool:
    """Whether both requests were under way at the same moment."""
    return a.get("started", 0) < b.get("ended", 0) and b.get("started", 0) < a.get("ended", 0)


class FriendGateScenario(Scenario):
    """What iCloud does with an old tag (`friend-gate`): facts any design
    in which several people write in one zone can use. Made-up records in
    a zone of its own; none of the app's sharing code. The partner's account
    plays the friend."""

    name = "friend-gate"
    # For each race: at least this many clear rounds, and this many in which
    # each request came first, within the limit.
    clear_rounds, each_first, most_rounds = 10, 4, 36
    # At least this many given-up acts that landed all the same.
    unanswered = 2
    stale_rounds, stale_limit = 3, 8
    late_wait = 120.0
    # How the friend gets in: `invite` (by address) or `ask` (by request,
    # approved by the owner); and which copy of a share is told that people
    # may ask (`askChapter`).
    joins, requests_order = "invite", "fetched"
    owner_id = ""  # As the owner's app said it; kept out of every report.

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.chapter = self.url = ""
        self.gates: dict[Device, str] = {}
        self.ledger: dict[str, bool] = {}
        self.outcome: dict[str, str] = {}  # step → holds, does not hold, unclear
        self.number = 0
        self.faults: list[str] = []  # whatever iCloud did against the rules
        self.known: dict[str, str] = {}  # gate → what was saved in it last
        self.size = 5

    def steps(self) -> list[tuple[str, str, Callable[[], str]]]:
        return [
            ("ready", "Both apps signed in, development environment / 两边已登录、开发环境", self.step_ready),
            ("clean", "Leftovers from earlier runs removed / 清掉上次留下的", self.step_clean),
            ("chapter", "A made-up chapter, the friend joins / 建一个测试篇章，朋友加入", self.step_chapter),
            ("controls", "The check sees a good save, and goes red when tags are ignored / 检查本身有效：正常能存，旧凭据被放行时会报红",
             self.step_controls),
            ("same-id", "Both sides find a person's gate under the same name / 两边用同一个名字找到同一个人的记录", self.step_same_id),
            ("stale", "A request with an old tag is refused / 带旧凭据的请求被拒绝", self.step_stale),
            ("race", "Of two requests with one tag only one lands, and the next read tells which / 同一凭据的两个请求只有一个成功，随后读得到结果",
             self.step_race),
            ("lost", "The same when the act is given up without an answer / 没等到回音就放弃时也一样", self.step_lost),
            ("cross", "One account acts while the other changes the gate and reads / 一方写入时另一方改记录并读取", self.step_cross),
            ("late", "Nothing appears or disappears later / 之后没有东西晚到或消失", self.step_late),
            ("gone", "Deleting a batch with a name already gone / 批量删除里有已经不在的名字", self.step_gone),
            ("rejoin", "Left and invited again: the same gate / 退出再加入后还是同一个记录", self.step_rejoin),
        ]

    # The run

    needed = {"ready", "clean", "chapter", "controls"}
    core = ("stale", "race", "lost", "cross", "late")
    beside = ("controls", "same-id", "gone", "rejoin")

    def run(self) -> Report:
        stopped = False
        for name, title, action in self.steps():
            step = Step(name=name, title=title)
            self.report.steps.append(step)
            if stopped:
                step.status, self.outcome[name] = "skipped", "unclear"
                continue
            started, retried, found = self.clock(), len(self.retried), len(self.faults)
            try:
                step.detail, step.status, self.outcome[name] = action() or "", "passed", "holds"
            except (LabError, OSError) as error:
                step.status, step.detail = "failed", str(error)
                self.outcome[name] = "does not hold" if step.detail.startswith("DOES NOT HOLD") else "unclear"
                stopped = name in self.needed
            except (KeyError, TypeError, ValueError) as error:
                step.status, step.detail = "failed", f"UNCLEAR: an answer the lab does not understand: {error!r}"
                self.outcome[name], stopped = "unclear", name in self.needed
            if len(self.faults) > found:
                # Whatever stopped the step later, a broken rule stays one.
                step.status, self.outcome[name] = "failed", "does not hold"
                step.detail = f"DOES NOT HOLD: {'; '.join(self.faults[found:found + 6])} ({len(self.faults) - found} in all). {step.detail}"
            step.detail = "; ".join((*self.retried[retried:], step.detail))
            step.seconds = self.clock() - started
        self.cleanup()
        self.report.retries = len(self.retried)
        self.report.notes.insert(0, self.verdict())
        return self.report

    def verdict(self) -> str:
        """Facts about iCloud, for whatever design wants to use them."""
        said = [self.outcome.get(name, "unclear") for name in self.core]
        overall = ("NOT ALL HOLD" if self.faults
                   else "ALL HOLD" if set(said) == {"holds"} and self.outcome.get("controls", "holds") == "holds" else "NOT ALL CLEAR")
        rest = ", ".join(f"{name} {self.outcome.get(name)}" for name in self.beside)
        return (f"FACTS {overall}: " + ", ".join(f"{name} {result}" for name, result in zip(self.core, said))
                + f". Beside them: {rest}")

    # Helpers

    def fresh_name(self, kind: str) -> str:
        self.number += 1
        return f"{kind}-{self.number:03d}-{uuid.uuid4().hex}"

    def ask(self, device: Device, op: str, **args: str) -> dict:
        return self.send_retrying(device, op, chapter=self.chapter, **args)

    def read(self, device: Device, **args: str) -> dict:
        return self.ask(device, "gateRead", **args)

    def both(self) -> list[dict]:
        """A read by each. One that fails is said, not raised: what was
        answered before it, and what the other read shows, still count."""
        out = []
        for device in (self.owner, self.partner):
            try:
                out.append(self.read(device))
            except (LabError, OSError) as error:
                out.append({"failed": str(error)})
        return out

    def hold(self, device: Device, gate: str, label: str = "old") -> None:
        """Reads the zone and holds the gate's tag. This too is a read begun
        after a save, so it must show what was saved last."""
        read = self.read(device, gate=gate, hold=label)
        self.size = max(5, len(read["records"]) // 4)
        self.shown(device, gate, gate_text(read, gate))

    def shown(self, device: Device, gate: str, text: str | None) -> None:
        known = self.known.get(gate)
        if known is not None and text != known:
            self.faults.append(f"{device.name}: a later read shows an older gate")
        if text is not None:
            self.known[gate] = text

    def save(self, device: Device, **args: str) -> dict:
        """One `gateSave` while nobody else writes."""
        gate = args.get("gate")
        answer = self.ask(device, "gateSave", **args)
        if gate:
            if args["tag"] == "fresh":
                self.shown(device, gate, answer["tries"][0].get("readText"))
                self.faults += judge_tries(answer["tries"], gate)
            said = gate_verdict(answer["request"], gate, [args[k] for k in ("word", "photo") if k in args])
            if said == "saved":
                self.known[gate] = args["value"]
            elif said != "refused":
                self.known.pop(gate, None)
        self.breathe(answer["request"])
        return answer["request"]

    def breathe(self, *requests: dict) -> None:
        """Waits as long as iCloud asks after it said it is busy."""
        asked = max((request.get("retryAfter") or 0 for request in requests), default=0)
        if asked:
            self.sleep(min(asked + 1, self.retry_ceiling))

    def note(self, case: str, number: int, result: GateRound, gate: str, content: str | None, **raw) -> None:
        """Keeps the raw answers (rounds.json) and what must be there later."""
        if content is not None and result.lands is not None:
            self.ledger[content] = result.lands
        for value in raw.values():
            # The whole read is long: what counted of it is kept.
            if isinstance(value, dict) and isinstance(value.get("read"), dict):
                read = value["read"]
                value["read"] = {k: read.get(k) for k in ("pages", "started", "ended", "failed")} | {
                    "records": len(read.get("records", [])), "gate": gate_text(read, gate),
                    "contentThere": content is not None and gate_text(read, content) is not None}
        self.report.rounds.append({"case": case, "round": number, "content": content, **result.__dict__, **raw})

    def finish(self, lines: list[str], unclear: list[str]) -> str:
        text = "; ".join(lines)
        if unclear:
            raise LabError(f"UNCLEAR: {'; '.join(unclear)}. {text}")
        return text

    def other(self, device: Device) -> Device:
        return self.partner if device is self.owner else self.owner

    # Setup

    def join(self, url: str, chapter: str) -> None:
        # A new invitation answers 33, "may need verification", for a while.
        for attempt in range(6):
            try:
                self.chapter = self.send_retrying(self.partner, "gateJoin", url=url, chapter=chapter)["chapter"]
                return
            except LabError as error:
                if attempt == 5 or REFUSED_CKERROR.search(str(error)) is None:
                    raise
                self.sleep(5)

    def join_by_request(self, url: str) -> None:
        """Asks to join, is approved and accepts. `FriendLinkScenario`
        measures this way; here it only lets the friend in."""
        deadline, sent = self.clock() + 300, False
        while not (waiting := self.ask(self.owner, "askList")["requesters"]):
            if self.clock() >= deadline:
                raise LabError(f"UNCLEAR: the owner sees no request to join (iCloud took it: {sent})")
            if not sent:
                answer = self.ask(self.partner, "askRequest", url=url)
                sent = (answer.get("whole"), answer.get("share")) == (0, 0)
            self.sleep(5)
        for attempt in range(3):
            try:
                self.ask(self.owner, "askAnswer", answer="approve", gate=waiting[0]["gate"] or "untold")
                break
            except LabError as error:  # The share changed in between.
                if attempt == 2 or not re.search(r'" \(14/', str(error)):
                    raise
                self.sleep(self.retry_floor)
        deadline = self.clock() + 180
        while (opened := self.ask(self.partner, "askOpen", url=url, accept="invited")).get("accepted") != 0:
            if self.clock() >= deadline:
                raise LabError(f"UNCLEAR: the approved friend does not get in: {opened.get('lookedAt')}/{opened.get('accepted')}")
            self.sleep(5)
        if opened.get("zoneFound") is False:
            raise LabError("UNCLEAR: the approved friend accepted, but the chapter is not among the shared ones "
                           f"(listing them: {opened.get('listCode', 0)})")

    def step_chapter(self) -> str:
        if self.joins == "ask":
            made = self.send_retrying(self.owner, "askChapter", requests="true", order=self.requests_order, word=self.fresh_name("word"))
            self.chapter, self.url, self.owner_id = made["chapter"], made["url"], made.get("ownerID", "")
            self.join_by_request(self.url)
        else:
            made = self.send_retrying(self.owner, "gateChapter", account=self.partner_account)
            try:
                self.join(made["url"], made["chapter"])
            except LabError as error:
                raise LabError(f"{error}; the invited address: iCloud's lookup found an account: {made.get('known')}, "
                               f"the saved share names one: {made.get('matched')}") from error
        if self.chapter != made["chapter"]:
            raise LabError("the friend joined another chapter")
        for device in (self.owner, self.partner):
            gate = self.ask(device, "gateMe")["gate"]
            self.gates[device] = gate
            if gate_text(self.read(device), gate) is not None:
                raise LabError(f"{device.name}: a new chapter already has this gate")
            made = self.save(device, gate=gate, tag="new", value=uuid.uuid4().hex)
            if gate_verdict(made, gate, []) != "saved":
                raise LabError(f"{device.name}: the gate could not be made: {gate_verdict(made, gate, [])}")
        if self.gates[self.owner] == self.gates[self.partner]:
            raise LabError("both accounts have the same gate: are the test users signed in to one account?")
        return "each made its own gate"

    def step_controls(self) -> str:
        """Without these no refusal means anything: the same request with a
        current tag goes through and both sides see it, twice in a row with
        the tag iCloud answered with; and when iCloud is told to ignore the
        tags, `judge_stale` says so."""
        for device in (self.owner, self.partner):
            gate = self.gates[device]
            for kind in ("word", "photo"):
                self.hold(device, gate)
                for tag in ("old", "kept"):
                    content, value = self.fresh_name(kind), uuid.uuid4().hex
                    request = self.save(device, gate=gate, tag=tag, value=value, keep="kept", **{kind: content})
                    said = gate_verdict(request, gate, [content])
                    if said != "saved":
                        raise LabError(f"{device.name}: a {kind} with a current tag ({tag}) was not saved: {said}")
                    self.ledger[content] = True
                    for reader in (self.owner, self.partner):
                        read = self.read(reader)
                        if gate_text(read, content) is None or gate_text(read, gate) != value:
                            raise LabError(f"{reader.name}: does not see the {kind} {device.name} just saved")
            result = self.stale_round("control", 0, device, self.other(device), "word", force=True)
            # The forced save is the gate's last one now.
            self.known.pop(gate, None)
            if len(result.faults) < 3 or result.lands is not True:
                raise LabError(f"{device.name}: tags were ignored on purpose and the check did not see it: {result}")
        return "current tags are accepted; ignored tags are noticed"

    # The questions

    def stale_round(self, case: str, number: int, writer: Device, changer: Device, kind: str, *,
                    force: bool = False) -> GateRound:
        gate, current = self.gates[writer], uuid.uuid4().hex
        content = None if kind == "alone" else self.fresh_name(kind)
        self.hold(writer, gate)
        change = self.save(changer, gate=gate, tag="fresh", value=current)
        if gate_verdict(change, gate, []) != "saved":
            result = GateRound(unclear="the gate could not be changed")
            self.note(case, number, result, gate, None, change=change)
            return result
        extra = {} if content is None else {kind: content}
        if force:
            extra["force"] = "true"
        request = self.save(writer, gate=gate, tag="old", value=uuid.uuid4().hex, **extra)
        result = judge_stale(request, self.both(), gate=gate, content=content, current=current)
        self.note(case, number, result, gate, content, change=change, request=request)
        return result

    def attempt(self, case: str, number: int, gate: str, play: Callable[[], tuple[GateRound, bool]]) -> tuple[GateRound, bool]:
        """One round. A command that failed makes it unclear, no more: its
        requests may or may not have landed. Three in a row end the step."""
        try:
            result, special = play()
            self.failures = 0
        except (KeyError, TypeError, ValueError):
            self.known.pop(gate, None)
            raise
        except LabError as error:
            # What the failed round did to the gate is not known.
            self.known.pop(gate, None)
            self.failures = getattr(self, "failures", 0) + 1
            if self.failures >= 3:
                raise
            asked = RETRY_AFTER.search(str(error))
            self.sleep(min(max(float(asked.group(1)) if asked else 0.0, self.retry_floor), self.retry_ceiling))
            result, special = GateRound(unclear=str(error)), False
            self.report.rounds.append({"case": case, "round": number, **result.__dict__})
        # First, for settling may fail and end the step.
        self.faults += [f"{case} {number}: {fault}" for fault in result.faults]
        if result.unclear:
            self.settle(gate)
        return result, special

    def settle(self, gate: str) -> None:
        """After an unclear round one of its requests may still be on its way
        with the current tag, and would spoil the next round. A confirmed
        change of the gate ends it."""
        for _ in range(3):
            self.known.pop(gate, None)
            if gate_verdict(self.save(self.owner, gate=gate, tag="fresh", value=uuid.uuid4().hex), gate, []) == "saved":
                return
            self.sleep(self.retry_floor)
        raise LabError("UNCLEAR: the gate could not be changed after an unclear round")

    def step_stale(self) -> str:
        lines, unclear = [], []
        for device in (self.owner, self.partner):
            # Two devices making the first gate: the second must be refused.
            gate = self.gates[device]
            self.hold(device, gate)
            current = self.known[gate]
            request = self.save(device, gate=gate, tag="new", value=uuid.uuid4().hex)
            result = judge_stale(request, [self.read(device)], gate=gate, content=None, current=current)
            case = f"{device.name} makes its gate again"
            self.note(case, 1, result, gate, None, request=request)
            self.faults += [f"{case}: {fault}" for fault in result.faults]
            unclear += [f"{case}: {result.unclear}"] if result.unclear else []
        for writer in (self.partner, self.owner):
            for changer in (writer, self.other(writer)):
                for kind in ("alone", "word", "photo"):
                    case = f"{writer.name} after {'itself' if changer is writer else changer.name}, {kind}"
                    clear = number = 0
                    while clear < self.stale_rounds and number < self.stale_limit:
                        number += 1
                        result, _ = self.attempt(case, number, self.gates[writer], lambda: (
                            self.stale_round(case, number, writer, changer, kind), False))
                        clear += not result.unclear
                    lines.append(f"{case}: {clear} clear of {number}")
                    if clear < self.stale_rounds:
                        unclear.append(f"{case}: only {clear} clear rounds")
        return self.finish(lines, unclear)

    def play(self, case: str, gate: str, start: int, round_: Callable[[int, int], tuple[GateRound, bool]], *,
             give_up: bool = False, search: bool = False) -> tuple[str, str]:
        """Plays rounds with the second request moved towards the moment at
        which the order turns: later while it comes first, earlier while the
        act does. So most rounds are close calls. `round_` also says whether
        the round was the kind that counts: both requests under way at once,
        or, when the act is given up, landed all the same. `search`: the
        steps double until the order turns, when nobody knows where it does."""
        offset, step, before, turned = start, 320, "", False
        first = {"act": 0, "other": 0}
        clear = special = number = overtaken = 0

        def short() -> bool:
            return (clear < self.clear_rounds or min(first.values()) < self.each_first
                    or (give_up and special < self.unanswered))
        while number < self.most_rounds and short():
            number += 1
            result, counts = self.attempt(case, number, gate, lambda: round_(number, offset))
            if result.unclear:
                continue
            clear += 1
            special += counts
            overtaken += result.overtaken
            who = "act" if result.first == "act" else "other"
            # A round in which the two never met says nothing about order.
            first[who] += give_up or counts
            if before and who != before:
                turned = True
                step = max(step // 2, 20)
            elif before and search and not turned:
                step = min(step * 2, 4000)
            before = who
            offset += -step if who == "act" else step
        line = (f"{case}: {clear} clear of {number}, act first {first['act']}, gate first {first['other']}, "
                + (f"landed without an answer {special}" if give_up else f"under way together {special}")
                + f", act sent earlier but beaten {overtaken}")
        return line, f"{case}: too few clear or close rounds" if short() else ""

    def race_round(self, case: str, number: int, device: Device, kind: str, offset: int, give_up: bool) -> tuple[GateRound, bool]:
        gate, content = self.gates[device], self.fresh_name(kind)
        value, settle_value = uuid.uuid4().hex, uuid.uuid4().hex
        self.hold(device, gate)
        if give_up:
            # Given up at `offset`, settled right after, as the app would.
            offset = max(offset, 0)
            times = {"actAfter": 0, "cancelAfter": offset, "settleAfter": offset + 10}
        else:
            times = {"actAfter": max(-offset, 0), "settleAfter": max(offset, 0)}
        # Every other round reads in small pages, as a full chapter would.
        pages = {"pageSize": self.size} if number % 2 else {}
        answer = self.ask(device, "gateRace", gate=gate, tag="old", value=value, settleValue=settle_value,
                          **{kind: content}, **times, **pages)
        act, settle = answer["act"], answer["settle"]
        result = judge_race(answer, gate=gate, content=content, value=value, settle_value=settle_value)
        result.overtaken = result.first == "settle" and act["started"] < settle["started"]
        if not result.unclear:
            self.known[gate] = value if result.first == "act" else settle_value
        special = (result.first == "act" and gate_verdict(act, gate, [content]) != "saved" if give_up
                   else overlapped(act, settle))
        self.note(case, number, result, gate, content, offset=offset, answer=answer)
        self.breathe(act, settle)
        return result, special

    def races(self, give_up: bool) -> str:
        lines, unclear = [], []
        for device, kind in ((self.partner, "word"), (self.partner, "photo"), (self.owner, "word")):
            case = f"{device.name} {kind}" + (", given up" if give_up else "")
            line, short = self.play(case, self.gates[device], 400 if give_up else 0, lambda number, offset: self.race_round(
                case, number, device, kind, offset, give_up), give_up=give_up)
            lines.append(line)
            unclear += [short] if short else []
        return self.finish(lines, unclear)

    def step_race(self) -> str:
        return self.races(give_up=False)

    def step_lost(self) -> str:
        return self.races(give_up=True)

    def cross_round(self, case: str, number: int, actor: Device, kind: str, offset: int) -> tuple[GateRound, bool]:
        gate, content = self.gates[actor], self.fresh_name(kind)
        value, change_value = uuid.uuid4().hex, uuid.uuid4().hex
        changer = self.other(actor)
        self.hold(actor, gate)
        known = self.known[gate]
        # One Mac, one clock: both apps start at a moment both can meet.
        start = int(time.time() * 1000) + 1500
        pages = {"pageSize": self.size} if number % 2 else {}
        with ThreadPoolExecutor(max_workers=2) as pool:
            acting = pool.submit(actor.send, "gateSave", chapter=self.chapter, gate=gate, tag="old",
                                 value=value, at=start + max(-offset, 0), **{kind: content})
            changing = pool.submit(changer.send, "gateSave", chapter=self.chapter, gate=gate, tag="fresh",
                                   value=change_value, at=start + max(offset, 0), thenRead="true", **pages)
            act, change = acting.result(), changing.result()
        request = act["request"]
        result = judge_cross(request, change, gate=gate, content=content, known=known, value=value,
                             change_value=change_value)
        result.overtaken = result.first == "change" and request["started"] < change["request"]["started"]
        if not result.unclear:
            self.known[gate] = change_value
        # A change that lost the race was sent again: any of its tries counts.
        both = any(overlapped(request, one) for one in change["tries"])
        self.note(case, number, result, gate, content, offset=offset, act=act, change=change)
        self.breathe(request, change["request"])
        return result, both

    def step_cross(self) -> str:
        lines, unclear = [], []
        for actor, kind in ((self.partner, "word"), (self.partner, "photo"), (self.owner, "word")):
            case = f"{actor.name} acts, {self.other(actor).name} changes, {kind}"
            line, short = self.play(case, self.gates[actor], 0, lambda number, offset: self.cross_round(
                case, number, actor, kind, offset))
            lines.append(line)
            unclear += [short] if short else []
        return self.finish(lines, unclear)

    def step_late(self) -> str:
        """Everything the run knows to be there or not, read by both once any
        late request has had time to land."""
        self.sleep(self.late_wait)
        lines = []
        for device in (self.owner, self.partner):
            for size in ({}, {"pageSize": self.size}):
                read = self.read(device, **size)
                names = {record["name"] for record in read["records"]}
                late = sorted(name for name, lands in self.ledger.items() if not lands and name in names)
                missing = sorted(name for name, lands in self.ledger.items() if lands and name not in names)
                self.faults += [f"{device.name}: {name} appeared later" for name in late]
                self.faults += [f"{device.name}: {name} is missing" for name in missing]
                lines.append(f"{device.name}: {len(names)} records in {read['pages']} page(s)")
        lines.append(f"{sum(self.ledger.values())} there, {len(self.ledger) - sum(self.ledger.values())} not")
        unclear = [] if self.ledger and not all(self.ledger.values()) else ["no refused request to look for"]
        if lines and not any(int(line.split(" in ")[1].split()[0]) > 1 for line in lines[:-1]):
            unclear.append("no read had more than one page")
        return self.finish(lines, unclear)

    def step_same_id(self) -> str:
        """Each person's own record, read by both: maker and last changer must
        lead to the gate name that person works out for itself."""
        lines, wrong = [], []
        for writer in (self.owner, self.partner):
            gate, word = self.gates[writer], self.fresh_name("word")
            self.hold(writer, gate)
            request = self.save(writer, gate=gate, tag="old", value=uuid.uuid4().hex, word=word)
            if gate_verdict(request, gate, [word]) != "saved":
                raise LabError(f"UNCLEAR: {writer.name}: the word was not saved")
            self.ledger[word] = True
            for reader in (self.owner, self.partner):
                read = self.read(reader)
                record = next((r for r in read["records"] if r["name"] == word), None)
                for what in ("by", "changedBy"):
                    person = (record or {}).get(what) or {}
                    if person.get("gate") != gate:
                        wrong.append(f"{reader.name} reads another name in '{what}' of {writer.name}'s word")
                    elif person.get("saidAsMe") != (reader is writer):
                        lines.append(f"{reader.name} is told 'me: {person.get('saidAsMe')}' about {writer.name} in '{what}'")
                members = {(member or {}).get("gate") for member in read.get("members", [])}
                lines.append(f"{reader.name} finds {writer.name} in the share's members: {gate in members}")
        if wrong:
            raise LabError("DOES NOT HOLD: " + "; ".join(wrong + lines))
        return "; ".join(lines)

    def step_gone(self) -> str:
        """How a batch of deletions behaves. In one batch: a name
        already gone, one the other person changed meanwhile, one untouched
        and one that never was."""
        lines = []
        for device in (self.owner, self.partner):
            for atomic in ("true", "false"):
                names = [self.fresh_name("word") for _ in range(3)]
                for name in names:
                    self.hold(device, self.gates[device])
                    request = self.save(device, gate=self.gates[device], tag="old", value=uuid.uuid4().hex, word=name)
                    if gate_verdict(request, self.gates[device], [name]) != "saved":
                        raise LabError("UNCLEAR: a word to delete was not saved")
                other = self.other(device)
                gone = self.save(other, delete=names[0])
                changed = self.save(other, word=names[1], force="true")
                if gone["deleted"].get(names[0]) != 0 or changed["saved"].get(names[1]) != 0:
                    raise LabError("UNCLEAR: the other person could not delete or change a word first")
                request = self.save(device, delete=",".join([*names, self.fresh_name("never")]), atomic=atomic)
                left = [sum(gate_text(self.read(reader), name) is not None for name in names)
                        for reader in (self.owner, self.partner)]
                lines.append(f"{device.name}, atomic {atomic}: request {request.get('whole')}, records "
                             f"{[request.get('deleted', {}).get(n) for n in names]}, left {left}")
                self.report.rounds.append({"case": "gone", "atomic": atomic, "request": request, "left": left})
                if any(left):
                    raise LabError("DOES NOT HOLD: the batch left something: " + "; ".join(lines))
        return "; ".join(lines)

    def step_rejoin(self) -> str:
        gate = self.gates[self.partner]
        self.ask(self.partner, "gateLeave")
        if self.joins == "ask":
            # Whoever left may still be on the owner's list, and then needs no new yes.
            if self.ask(self.partner, "askOpen", url=self.url, accept="invited").get("accepted") != 0:
                self.join_by_request(self.url)
        else:
            self.join(self.ask(self.owner, "gateInvite", account=self.partner_account)["url"], self.chapter)
        if self.ask(self.partner, "gateMe")["gate"] != gate:
            raise LabError("DOES NOT HOLD: the friend has another name after coming back")
        found = next((r for r in self.read(self.partner)["records"] if r["name"] == gate), None)
        if found is None or (found.get("by") or {}).get("gate") != gate:
            raise LabError("DOES NOT HOLD: the friend does not find the old gate as its own")
        return self.joined_change(gate)

    def joined_change(self, gate: str) -> str:
        request = self.save(self.partner, gate=gate, tag="fresh", value=uuid.uuid4().hex)
        said = gate_verdict(request, gate, [])
        if said != "saved":
            raise LabError(f"UNCLEAR: the friend could not change the gate after coming back: {said}")
        return "found and changed"


# MARK: An old edit against a deleted word (friend-delete)

UNKNOWN_ITEM = 11  # CKError.unknownItem


def judge_revived(request: dict, reads: list[dict], *, deleted: str, refuser: str, extra: Iterable[str] = (),
                  gate: str = "", before: str | None = None) -> GateRound:
    """A request that would bring `deleted` back, and reads begun after its
    answer. `refuser` is the record whose old tag must be the reason: any
    other error proves nothing. `extra` came in the same request and may not
    land either; `gate`, when it is there, must still say `before`."""
    out = GateRound(first="change", lands=False)
    said = dict(request.get("saved", {}))
    if not said and request.get("whole") in (STALE_TAG, UNKNOWN_ITEM):
        said[refuser] = request["whole"]
    landed = sorted(name for name, code in said.items() if code == 0)
    if landed:
        out.faults.append(f"accepted: {', '.join(landed)}")
    elif said.get(refuser) not in (STALE_TAG, UNKNOWN_ITEM):
        out.unclear = f"request {request.get('whole')}, records {sorted(str(code) for code in said.values())}"
    elif any(code in (STALE_TAG, UNKNOWN_ITEM) for name, code in said.items() if name != refuser):
        out.unclear = "refused for another record too"
    if not all(read_worked(read) for read in reads):
        out.unclear = out.unclear or "a read failed"
    for read in filter(read_worked, reads):
        out.faults += [f"{name} is there" for name in (deleted, *extra) if gate_text(read, name) is not None]
        if gate and gate_text(read, gate) != before:
            out.faults.append("the gate is not what it was")
    return out


def judge_edit_and_delete(edit: dict, delete: dict, reads: list[dict], word: str) -> GateRound:
    """An edit and the deletion of the same word under way at once. In either
    order the word is gone afterwards."""
    out = GateRound(lands=False)
    said = edit.get("saved", {}).get(word)
    if delete.get("deleted", {}).get(word) != 0:
        out.unclear, out.lands = f"delete {delete.get('whole')}", None
        return out
    if said == 0:
        out.first = "act"
    elif said in (STALE_TAG, UNKNOWN_ITEM):
        out.first = "change"
    else:
        out.unclear = f"edit {edit.get('whole')}, {said}"
    if not all(read_worked(read) for read in reads):
        out.unclear = out.unclear or "a read failed"
    if any(gate_text(read, word) is not None for read in filter(read_worked, reads)):
        out.faults.append("the deleted word is there")
    return out


class FriendDeleteScenario(FriendGateScenario):
    """Whether an edit sent with an old tag can bring a deleted word back
    (`friend-delete`), also beside a current gate, for a deleted gate, and
    for a creation sent twice. Same made-up zone and accounts as friend-gate."""

    name = "friend-delete"
    core = ("old-edit", "race", "old-gate", "replay", "late")
    beside = ("controls",)
    rounds_each = 3

    def steps(self) -> list[tuple[str, str, Callable[[], str]]]:
        return [
            ("ready", "Both apps signed in, development environment / 两边已登录、开发环境", self.step_ready),
            ("clean", "Leftovers from earlier runs removed / 清掉上次留下的", self.step_clean),
            ("chapter", "A made-up chapter, the friend joins / 建一个测试篇章，朋友加入", self.step_chapter),
            ("controls", "The check sees a good edit, and goes red when a word comes back / 检查本身有效：正常编辑能存，删掉的字回来时会报红",
             self.step_controls),
            ("old-edit", "An old edit does not bring a deleted word back / 旧编辑不会把删掉的字带回来", self.step_old_edit),
            ("race", "Edited and deleted at the same moment: gone / 同时编辑和删除，结果是没了", self.step_race),
            ("old-gate", "The same for a deleted gate, also once there is a new one / 删掉的记录凭据也一样", self.step_old_gate),
            ("replay", "A creation sent twice does not bring it back / 同一条新建发两次也不会带回来", self.step_replay),
            ("late", "Nothing comes back later / 之后也没有回来", self.step_late),
        ]

    def settle(self, gate: str) -> None:
        # A round that broke off may have left the gate deleted.
        if gate_text(self.read(self.owner), gate) is None:
            self.known.pop(gate, None)
            self.save(self.owner, gate=gate, tag="new", value=uuid.uuid4().hex)
        super().settle(gate)

    def make_word(self, device: Device) -> str:
        """A new word, its tag held by `device` as "word", and the tag its
        gate had before as "old"."""
        gate, word = self.gates[device], self.fresh_name("word")
        self.hold(device, gate)
        said = gate_verdict(self.save(device, gate=gate, tag="old", value=uuid.uuid4().hex, word=word), gate, [word])
        if said != "saved":
            raise LabError(f"UNCLEAR: {device.name}: a new word was not saved: {said}")
        self.read(device, gate=word, hold="word")
        return word

    def remove(self, device: Device, name: str) -> None:
        said = self.save(device, delete=name)
        if said.get("deleted", {}).get(name) != 0 or said.get("whole") != 0:
            raise LabError(f"UNCLEAR: {device.name} could not delete: {said.get('whole')}")
        if not all(read_worked(read) and gate_text(read, name) is None for read in self.both()):
            raise LabError("UNCLEAR: what was deleted can still be read, or not both could look, before anything else was sent")
        # Whatever is sent from here on, also if its answer gets lost.
        if name not in self.gates.values():
            self.ledger[name] = False

    def edit(self, device: Device, text: str, marker: bool) -> tuple[dict, str | None]:
        """The word held as "word" with other text, alone or together with the
        device's gate and its current tag."""
        if not marker:
            return self.save(device, edit="word", editText=text), None
        gate = self.gates[device]
        self.hold(device, gate, "now")
        before, value = self.known.get(gate), uuid.uuid4().hex
        request = self.ask(device, "gateSave", edit="word", editText=text, gate=gate, tag="now", value=value)["request"]
        if request.get("saved", {}).get(gate) == 0:
            self.known[gate] = value
        self.breathe(request)
        return request, before

    def step_controls(self) -> str:
        for device in (self.owner, self.partner):
            for marker in (False, True):
                word = self.make_word(device)
                request, _ = self.edit(device, "edited", marker)
                if request.get("saved", {}).get(word) != 0 or request.get("whole") != 0:
                    raise LabError(f"{device.name}: an edit with a current tag was not saved: {request}")
                self.ledger[word] = True
                if any(gate_text(read, word) != "edited" for read in self.both()):
                    raise LabError(f"{device.name}: the edit just saved cannot be read by both")
            # What a word that comes back looks like: the same name made anew.
            word = self.make_word(device)
            self.remove(self.other(device), word)
            request = self.save(device, word=word)
            result = judge_revived(request, self.both(), deleted=word, refuser=word)
            if len(result.faults) < 3:
                raise LabError(f"{device.name}: a word was brought back on purpose and the check did not see it: {result}")
            self.remove(device, word)
        return "current edits are accepted; a word that comes back is noticed"

    def old_edit_round(self, case: str, number: int, editor: Device, deleter: Device, marker: bool) -> tuple[GateRound, bool]:
        word = self.make_word(editor)
        self.remove(deleter, word)
        request, before = self.edit(editor, "an old edit", marker)
        result = judge_revived(request, self.both(), deleted=word, refuser=word,
                               gate=self.gates[editor] if marker else "", before=before)
        self.note(case, number, result, self.gates[editor], word, request=request)
        return result, False

    def repeat(self, case: str, gate: str, round_: Callable[[int], tuple[GateRound, bool]]) -> tuple[str, str]:
        """`rounds_each` clear rounds, or why not; the codes seen are in rounds.json."""
        clear = number = 0
        while clear < self.rounds_each and number < self.stale_limit:
            number += 1
            result, _ = self.attempt(case, number, gate, lambda: round_(number))
            clear += not result.unclear
        return f"{case}: {clear} clear of {number}", "" if clear >= self.rounds_each else f"{case}: only {clear} clear rounds"

    def repeat_all(self, cases: list[tuple[str, str, Callable[[str, int], tuple[GateRound, bool]]]]) -> str:
        lines, unclear = [], []
        for case, gate, round_ in cases:
            line, short = self.repeat(case, gate, lambda number: round_(case, number))
            lines.append(line)
            unclear += [short] if short else []
        return self.finish(lines, unclear)

    def pairs(self) -> list[tuple[Device, Device]]:
        return [(one, two) for one in (self.partner, self.owner) for two in (one, self.other(one))]

    def step_old_edit(self) -> str:
        return self.repeat_all([
            (f"{editor.name} edits what {'itself' if deleter is editor else deleter.name} deleted, "
             + ("with a current gate" if marker else "alone"), self.gates[editor],
             lambda case, number, e=editor, d=deleter, m=marker: self.old_edit_round(case, number, e, d, m))
            for editor, deleter in self.pairs() for marker in (True, False)])

    def reply(self, future) -> dict:
        """An app's answer, or that there is none; the other's still counts."""
        try:
            return future.result()["request"]
        except (LabError, OSError) as error:
            return {"failed": str(error)}

    def race_both(self, case: str, number: int, editor: Device, offset: int) -> tuple[GateRound, bool]:
        word, deleter = self.make_word(editor), self.other(editor)
        start = int(time.time() * 1000) + 1500
        with ThreadPoolExecutor(max_workers=2) as pool:
            editing = pool.submit(editor.send, "gateSave", chapter=self.chapter, edit="word", editText="edited meanwhile",
                                  at=str(start + max(-offset, 0)))
            deleting = pool.submit(deleter.send, "gateSave", chapter=self.chapter, delete=word, at=str(start + max(offset, 0)))
            edit, delete = self.reply(editing), self.reply(deleting)
        result = judge_edit_and_delete(edit, delete, self.both(), word)
        self.note(case, number, result, self.gates[editor], word, offset=offset, edit=edit, delete=delete)
        self.breathe(edit, delete)
        return result, overlapped(edit, delete)

    def step_race(self) -> str:
        lines, unclear = [], []
        for editor in (self.partner, self.owner):
            case = f"{editor.name} edits while {self.other(editor).name} deletes"
            line, short = self.play(case, self.gates[editor], 0, lambda number, offset: self.race_both(case, number, editor, offset))
            lines.append(line.replace("act first", "edit first").replace("gate first", "delete first"))
            unclear += [short] if short else []
        return self.finish(lines, unclear)

    def old_gate_round(self, case: str, number: int, writer: Device, deleter: Device) -> tuple[GateRound, bool]:
        """The tag of a gate that was deleted: alone, with a new word, and
        again once a new gate has the same name."""
        gate, out = self.gates[writer], GateRound(first="change")
        self.hold(writer, gate)
        self.remove(deleter, gate)
        self.known.pop(gate, None)
        words = [None, self.fresh_name("word")]
        for word in words:
            extra = {} if word is None else {"word": word}
            self.ledger.update({name: False for name in extra.values()})
            request = self.ask(writer, "gateSave", gate=gate, tag="old", value=uuid.uuid4().hex, **extra)["request"]
            one = judge_revived(request, self.both(), deleted=gate, refuser=gate, extra=extra.values())
            self.note(case, number, one, gate, word, request=request)
            out.faults += one.faults
            out.unclear = out.unclear or one.unclear
            if one.faults:
                return out, False
        current, late = uuid.uuid4().hex, self.fresh_name("word")
        made = gate_verdict(self.save(writer, gate=gate, tag="new", value=current), gate, [])
        if made != "saved":
            raise LabError(f"UNCLEAR: the gate could not be made again: {made}")
        request = self.save(writer, gate=gate, tag="old", value=uuid.uuid4().hex, word=late)
        one = judge_stale(request, self.both(), gate=gate, content=late, current=current)
        self.note(case + ", new gate", number, one, gate, late, request=request)
        out.faults += one.faults
        out.unclear = out.unclear or one.unclear
        return out, False

    def step_old_gate(self) -> str:
        return self.repeat_all([
            (f"{writer.name}'s gate deleted by {'itself' if deleter is writer else deleter.name}", self.gates[writer],
             lambda case, number, w=writer, d=deleter: self.old_gate_round(case, number, w, d))
            for writer, deleter in self.pairs()])

    def replay_round(self, case: str, number: int, writer: Device, deleter: Device) -> tuple[GateRound, bool]:
        gate, word = self.gates[writer], self.make_word(writer)
        self.remove(deleter, word)
        before = self.known.get(gate)
        # The very request that made the word, with the gate's tag from then.
        request = self.ask(writer, "gateSave", gate=gate, tag="old", value=uuid.uuid4().hex, word=word)["request"]
        result = judge_revived(request, self.both(), deleted=word, refuser=gate, gate=gate, before=before)
        self.note(case, number, result, gate, word, request=request)
        return result, False

    def step_replay(self) -> str:
        text = self.repeat_all([
            (f"{writer.name} sends again what {'itself' if deleter is writer else deleter.name} deleted", self.gates[writer],
             lambda case, number, w=writer, d=deleter: self.replay_round(case, number, w, d))
            for writer, deleter in self.pairs()])
        # Not a rule, a warning for a design: nothing but the gate's tag stops it.
        word = self.make_word(self.partner)
        self.remove(self.owner, word)
        self.ledger.pop(word)  # Brought back on purpose: no fault if it stays.
        code = self.save(self.partner, word=word).get("saved", {}).get(word)
        back = gate_text(self.read(self.owner), word) is not None
        self.remove(self.owner, word)
        return f"{text}; to know: made again WITHOUT an old tag beside it, a deleted word comes back: {back} (code {code})"


# MARK: A link for somebody nobody invited (friend-link)

ASK_REFUSED = {10, 11, 26, 28, 33}  # As REFUSED_CKERROR: iCloud says no, or that there is nothing.
ASK_DEFINITE = ASK_REFUSED | {15}  # And that the server rejects the request.


def nothing_to_accept(opened: dict) -> bool:
    """The link names no zone and no owner, and accepting is an invalid
    argument (12): CloudKit stops before it asks iCloud (12-30)."""
    return (opened.get("lookedAt"), opened.get("accepted")) == (0, 12) and bool(opened.get("toldZoneEmpty") and opened.get("toldOwnerEmpty"))


def judge_outside(opened: dict, access: dict) -> GateRound:
    """What somebody who may not read the chapter got: opening the link with
    `accept`, then a read. Only a plain no counts as a no, or a link so empty
    that CloudKit itself has nothing to accept (`nothing_to_accept`)."""
    out = GateRound()
    if opened.get("accepted") == 0:
        out.faults.append("the link let in somebody who may not")
    elif opened.get("lookedAt") == 0 and "accepted" not in opened and "status" in opened:
        out.unclear = "accepting was not tried"
    elif nothing_to_accept(opened):
        pass  # No answer of the server's: what can be read has to say it.
    elif opened.get("lookedAt") not in ASK_REFUSED and not (opened.get("lookedAt") == 0 and opened.get("accepted") in ASK_REFUSED):
        out.unclear = f"opening the link: {opened.get('lookedAt')}, {opened.get('accepted')}"
    if access.get("listed"):
        out.faults.append("the chapter is among the shared ones")
    if access.get("toldCode") == 0:
        out.faults.append("the zone the link names can be read")
    if access.get("readCode") == 0:
        out.faults.append(f"the chapter can be read ({len(access.get('records', []))} records)")
    elif "listed" not in access or access.get("readCode", 26) not in ASK_REFUSED:
        out.unclear = out.unclear or f"reading: {access.get('readCode')}"
    # 12: iCloud takes the told name for no zone at all.
    if access.get("toldCode", 26) not in {0, 12} | ASK_DEFINITE:
        out.unclear = out.unclear or f"reading the zone the link names: {access['toldCode']}"
    return out


class FriendLinkScenario(FriendGateScenario):
    """A link that lets somebody nobody invited ask to join (`friend-link`,
    macOS 26): what that person is told and can read before the owner's
    answer, after a refusal, after a yes, after leaving and after the end.
    The partner's account plays the person with the link."""

    name = "friend-link"
    core = ("uninvited", "ask", "refuse", "approve", "closed", "stop")
    beside = ("ask-again", "leave")
    request_wait, settle_wait, access_wait = 300.0, 30.0, 180.0
    outsider_accept = "true"  # "invited": somebody who is not in does not try to accept.

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.url = self.word = self.person = self.owner_id = ""
        self.waiting: dict | None = None  # the request the owner sees
        self.arrival = 0.0
        self.longest: float | None = None  # None: no request ever arrived

    def steps(self) -> list[tuple[str, str, Callable[[], str]]]:
        return [
            ("ready", "Both apps signed in, development environment / 两边已登录、开发环境", self.step_ready),
            ("clean", "Leftovers from earlier runs removed / 清掉上次留下的", self.step_clean),
            ("chapter", "A made-up chapter shared with nobody, whose link lets people ask / 建一个没邀请任何人、可申请加入的测试篇章",
             self.step_chapter),
            ("uninvited", "The link alone lets nobody in / 只有链接进不来", self.step_uninvited),
            ("ask", "The request reaches the owner, still nothing to read / 申请到达篇章主人，仍读不到", self.step_ask),
            ("refuse", "Refused: nothing to read / 拒绝后读不到", self.step_refuse),
            ("ask-again", "A refused person asks again / 被拒后再申请", self.step_ask_again),
            ("approve", "Approved: reads and writes / 同意后能读能写", self.step_approve),
            ("stop", "Sharing ends: a member has nothing to read any more / 停止共享后，成员也读不到", self.step_stop),
            ("closed", "A link that does not let people ask / 不允许申请的链接", self.step_closed),
            ("leave", "Another one leaves, then opens the link again / 退出后再点链接", self.step_leave),
        ]

    needed = {"ready", "clean", "chapter"}

    # Helpers

    def make(self, requests: bool) -> dict:
        word = self.fresh_name("word")
        made = self.send_retrying(self.owner, "askChapter", requests="true" if requests else "false",
                                  order=self.requests_order, word=word)
        self.chapter, self.url, self.word, self.waiting = made["chapter"], made["url"], word, None
        self.owner_id = made.pop("ownerID", "")  # An older build doesn't say it.
        if made["requestsAllowed"] != requests or not made["isPrivate"] or made["members"] or made["requesters"]:
            raise LabError(f"the new share is not what was asked for: {made}")
        if gate_text(self.read(self.owner), word) is None:
            raise LabError("the owner cannot read the word just made")
        self.person = self.ask(self.partner, "gateMe")["gate"]
        return made

    def outside(self, when: str) -> str:
        """The person with the link tries everything; must get nothing."""
        for attempt in range(3):
            opened = self.ask(self.partner, "askOpen", url=self.url, accept=self.outsider_accept)
            try:
                access = self.ask(self.partner, "askAccess", **({"owner": self.owner_id} if self.owner_id else {}))
            except (LabError, OSError) as error:
                access = {"failed": str(error)}  # What opening said still counts.
            result = judge_outside(opened, access)
            untried = self.outsider_accept != "true" and result.unclear == "accepting was not tried"
            if untried:
                result.unclear = ""
            self.report.rounds.append({"case": when, "round": attempt + 1, "opened": opened, "access": access, **result.__dict__})
            self.faults += [f"{when}: {fault}" for fault in result.faults]
            if result.faults or not result.unclear:
                break
            self.sleep(self.retry_floor)
        if result.unclear and not result.faults:
            raise LabError(f"UNCLEAR: {when}: {result.unclear}")
        told = [name for name, key in (("title", "titleShown"), ("owner's name", "ownerNameShown"),
                                       ("owner's ID", "ownerIDShown")) if opened.get(key)]
        named = "".join(f"{text}: {'yes' if opened[key] else 'no'}, " for text, key in (
            ("zone name was the real one", "zoneNamed"), ("zone name empty", "toldZoneEmpty"),
            ("owner name empty", "toldOwnerEmpty")) if key in opened)
        accepted = ("the link gives an outsider nothing to accept (12, CloudKit's own, no answer of the server)"
                    if nothing_to_accept(opened) else "NOT TRIED" if untried else opened.get("accepted"))
        return (f"{when}: opening says {opened.get('lookedAt')}/{accepted}, "
                f"told: {', '.join(told) or 'nothing'}, {named}reading says {access.get('readCode', 'no such chapter')}"
                + ("" if "guessedWithOwner" not in access else " (tried with the real zone and owner name)"
                   if access["guessedWithOwner"] else " (tried with the real zone name, the owner's unknown)")
                + (f", by the link's own zone name: {access['toldCode']}" if "toldCode" in access else ""))

    def request(self) -> dict:
        answer = self.ask(self.partner, "askRequest", url=self.url)
        self.report.rounds.append({"case": "request", "answer": answer})
        return answer

    def taken(self) -> bool:
        """Sends the request; False when iCloud plainly refuses it every time,
        as long as `join` waits for a new invitation. After any other error an
        earlier sending may have landed, so a refusal then proves nothing."""
        seen = []
        for attempt in range(6):
            if attempt:
                self.sleep(max(5.0, self.retry_floor))
            answer = self.request()
            codes = {code for code in (answer.get("whole"), answer.get("share")) if code is not None}
            if codes == {0}:
                return True
            seen.append(sorted(codes))
        # 2 is the whole request's word for "see the share's own code".
        if all(set(codes) - {2} and set(codes) - {2} <= ASK_DEFINITE for codes in seen):
            return False
        raise LabError(f"UNCLEAR: the request to join got no plain answer: {seen}")

    def let_in(self) -> str:
        """The person who asks is approved and reads the word."""
        # Closed until the very yes, or what follows proves nothing.
        before = self.outside("right before the yes")
        self.answer("approve")
        return f"{before}; {self.enter()}"

    def enter(self) -> str:
        """Somebody approved opens the link, accepts and reads the word."""
        early = self.ask(self.partner, "askAccess")
        deadline, opened, opens = self.clock() + self.access_wait, {}, 0
        while opened.get("accepted") != 0 and (self.clock() < deadline or not opens):
            if opens:
                self.sleep(5)
            opens += 1
            opened = self.ask(self.partner, "askOpen", url=self.url, accept="invited")
        self.first_status = opened.get("status")  # What the link said before accepting.
        inside = self.inside()
        while not inside and self.clock() < deadline:
            self.sleep(5)
            inside = self.inside()
        self.report.rounds.append({"case": "approved", "early": early, "opened": opened, "opens": opens, "inside": inside})
        if not inside:
            raise LabError(f"UNCLEAR: the approved person cannot read after {self.access_wait:.0f} s: opening says "
                           f"{opened.get('lookedAt')}/{opened.get('accepted')} (if a second run says the same, take it as: "
                           "an approved person does not get in)")
        return (f"could read before opening the link again: {self.word in early.get('records', [])}; "
                f"opened {opens} time(s)")

    def inside(self) -> bool:
        return self.word in self.ask(self.partner, "askAccess").get("records", [])

    def ask_anew(self) -> None:
        """A new chapter that somebody asks to join."""
        self.make(requests=True)
        self.taken()  # Whatever the answer, the owner's list decides.
        self.waiting = self.arrives(self.request_wait)

    def arrives(self, limit: float) -> dict | None:
        """The share once somebody asks; None when nobody did within `limit`."""
        started, wait = self.clock(), 2.0
        while True:
            share = self.ask(self.owner, "askList")
            if share["requesters"]:
                self.arrival = self.clock() - started
                self.longest = max(self.longest or 0.0, self.arrival)
                self.report.rounds.append({"case": "requesters", "seconds": self.arrival, "share": share})
                return share
            if self.clock() - started >= limit:
                return None
            self.sleep(wait)
            wait = min(wait * 1.6, 30.0)

    def answer(self, answer: str) -> dict:
        if self.waiting is None:
            raise LabError("UNCLEAR: there is no request to answer")
        gate = self.waiting["requesters"][0]["gate"] or "untold"
        for attempt in range(3):
            try:
                share = self.ask(self.owner, "askAnswer", answer=answer, gate=gate)
                break
            except LabError as error:
                # The share changed in between: read again and answer again.
                if attempt == 2 or not re.search(r'" \(14/', str(error)):
                    raise
                self.sleep(self.retry_floor)
        self.waiting = None
        self.report.rounds.append({"case": answer, "share": share})
        return share

    # Steps

    def step_chapter(self) -> str:
        self.tag = self.make(requests=True)["tag"]
        return "one word in it, no members"

    def step_uninvited(self) -> str:
        text = self.outside("never invited")
        if self.outsider_accept != "true":
            raise LabError(f"UNCLEAR: accepting with the link alone was left out (--outsider-accept no); {text}")
        return text

    def step_ask(self) -> str:
        taken = self.taken()
        share = self.arrives(self.request_wait)
        if share is None and not taken:
            self.faults.append("iCloud refuses the request to join, every time")
            raise LabError("no request")
        if share is None:
            raise LabError(f"UNCLEAR: iCloud took the request, but the owner's share shows nobody after {self.request_wait:.0f} s "
                           "(if a second run says the same, take it as: requests do not arrive)")
        if len(share["requesters"]) != 1:
            raise LabError("UNCLEAR: more than one person asks")
        self.waiting, person = share, share["requesters"][0]
        if person["gate"] not in (self.person, None):
            self.faults.append("the owner is told another person's ID than the one who asked")
        seen = [name for name, key in (("name", "hasName"), ("e-mail", "hasEmail"), ("phone", "hasPhone")) if person[key]]
        return (f"after {self.arrival:.0f} s; the owner is told: {', '.join(seen) or 'no name or address'}, "
                f"the person's ID: {person['gate'] == self.person}; the share's tag changed: {share['tag'] != self.tag}; "
                + self.outside("while it waits"))

    def step_refuse(self) -> str:
        left = self.answer("deny")["requesters"]
        first = self.outside("right after the refusal")
        self.sleep(self.settle_wait)
        if self.ask(self.owner, "askList")["requesters"]:
            raise LabError("UNCLEAR: the refused person still stands among those who ask")
        return f"requests left in the answer: {len(left)}; {first}; {self.outside('later')}"

    def step_ask_again(self) -> str:
        if self.outcome.get("refuse") == "unclear":
            raise LabError("UNCLEAR: nobody was refused")
        taken = self.taken()
        self.waiting = self.arrives(self.request_wait)
        return f"iCloud takes it: {taken}, the owner sees it: {self.waiting is not None}"

    def step_approve(self) -> str:
        if self.waiting is None:
            self.ask_anew()
        how = self.let_in()
        word = self.fresh_name("word")
        said = self.save(self.partner, word=word)
        if said.get("saved", {}).get(word) != 0:
            raise LabError(f"UNCLEAR: the approved person reads but could not write: {said}")
        if gate_text(self.read(self.owner), word) is None:
            self.faults.append("the owner cannot read what the approved person wrote")
        share = self.ask(self.owner, "askList")
        member = next((m for m in share["members"] if m["gate"] == self.person), None)
        return f"{how}; in the owner's list: {member}, requests left: {len(share['requesters'])}"

    def step_leave(self) -> str:
        self.ask_anew()
        self.let_in()
        self.ask(self.partner, "gateLeave")
        if self.shut(self.access_wait)["readable"]:
            raise LabError(f"UNCLEAR: still reads {self.access_wait:.0f} s after leaving")
        share = self.ask(self.owner, "askList")
        member = next((m for m in share["members"] if m["gate"] == self.person), None)
        opened = self.ask(self.partner, "askOpen", url=self.url, accept=self.outsider_accept)
        access = self.ask(self.partner, "askAccess")
        self.report.rounds.append({"case": "left", "share": share, "opened": opened, "access": access})
        return (f"in the owner's list after leaving: {member}; the link then says {opened.get('lookedAt')}/{opened.get('accepted')} "
                f"and lets the person in without a new yes: {self.word in access.get('records', [])}")

    def shut(self, limit: float) -> dict:
        """Waits until the partner cannot read the chapter, and gives the last
        look at it: `readable` when it was listed or read to the end."""
        deadline = self.clock() + limit
        while True:
            access = self.ask(self.partner, "askAccess")
            readable = bool(access.get("listed")) or access.get("readCode") == 0
            if (not readable and access.get("readCode", 26) in ASK_REFUSED) or self.clock() >= deadline:
                return {**access, "readable": readable}
            self.sleep(5)

    def step_closed(self) -> str:
        if self.longest is None:
            raise LabError("UNCLEAR: no request ever arrived, so none missing here means nothing")
        self.make(requests=False)
        told, taken = self.outside("a link without requests"), self.taken()
        # Longer than any request that did arrive needed.
        if self.arrives(max(60.0, 2 * self.longest)) is not None:
            self.faults.append("a request arrived although the share does not take any")
        return f"{told}; iCloud takes the request: {taken}, the owner sees none; {self.outside('after asking')}"

    def step_stop(self) -> str:
        if not self.inside():
            raise LabError("UNCLEAR: nobody was in when sharing should end")
        self.ask(self.owner, "askStop")
        if self.shut(self.access_wait)["readable"]:
            self.faults.append(f"the chapter can still be read or is listed {self.access_wait:.0f} s after its end")
        told, answer = self.outside("after the end"), self.request()
        return f"{told}; asking says {answer.get('whole')}/{answer.get('share')}"


class FriendTapScenario(FriendLinkScenario):
    """What macOS does with a share link opened in the friend's session
    (`friend-tap`), as a click on it would: does Moments get it, for somebody
    invited and for somebody who may only ask. No chat app is in it."""

    name = "friend-tap"
    core = ("invited", "asking")
    beside = ("closed",)
    needed = {"ready", "clean", "invited"}
    tap_wait = 100.0

    def steps(self) -> list[tuple[str, str, Callable[[], str]]]:
        return [
            ("ready", "Both apps signed in, development environment / 两边已登录、开发环境", self.step_ready),
            ("clean", "Leftovers from earlier runs removed / 清掉上次留下的", self.step_clean),
            ("invited", "Somebody invited opens the link: macOS hands it to Moments / 被邀请的人点链接，系统交给 Moments", self.step_invited),
            ("asking", "Somebody not invited, who may ask to join: Moments gets it too / 没被邀请、可申请的人点链接，也交给 Moments",
             self.step_asking),
            ("closed", "The same with a link that takes no requests / 不允许申请的链接", self.step_tap_closed),
        ]

    # Set by run_scenario: asks a role's helper (`openlink`, `checklink`, `closelinks`).
    helper: Callable[[str, str, str], str] | None = None

    def tap(self, what: str) -> tuple[bool, str]:
        """Whether Moments was handed the link, and what showed up. Moments
        refuses the probe's chapters, which its status then says; it starts
        again before, so that an earlier refusal is not taken for this one."""
        if self.helper is None or self.reopen is None:
            raise LabError("UNCLEAR: this run cannot open links (use `run`)")
        self.reopen(self.partner)
        self.wait_phase(self.partner, {"notShared"}, timeout=120)
        if self.partner.send("ping").get("joining") is not None:
            raise LabError("UNCLEAR: Moments was already joining something")
        said = self.helper("partner", "openlink", self.url)
        if "open: 0" not in said.splitlines():
            raise LabError(f"UNCLEAR: macOS did not take the link: {said}")
        deadline = self.clock() + self.tap_wait
        while (got := self.partner.send("ping").get("joining") is not None) is False and self.clock() < deadline:
            self.sleep(self.poll)
        # Raises when another copy of Moments got it instead.
        said = self.helper("partner", "checklink", "").splitlines()
        self.report.rounds.append({"case": what, "handedToMoments": got, "said": said})
        shown = ", ".join(line.removeprefix("new window: ") for line in said if line.startswith("new window: "))
        return got, f"{what}: Moments got it: {got}, new windows of: {shown or 'nobody'}"

    def cleanup(self) -> None:
        super().cleanup()
        if self.helper is not None:
            try:
                said = self.helper("partner", "closelinks", "").splitlines()
                self.report.notes.append("The test user's list of apps is as it was: "
                                         + ("; ".join(said[:-1]) or "nothing had been taken off it"))
            except (LabError, OSError) as error:
                self.report.notes.append("THE TEST USER'S LIST OF APPS WAS NOT PUT BACK, or nobody knows: "
                                         + "; ".join(str(error).splitlines()))

    def step_invited(self) -> str:
        self.invitation = self.send_retrying(self.owner, "gateChapter", account=self.partner_account)
        return self.control()

    def control(self) -> str:
        """Without it, a link that does not arrive says nothing."""
        self.chapter, self.url = self.invitation["chapter"], self.invitation["url"]
        for attempt in range(3):  # A new invitation may need a moment (33).
            got, text = self.tap("invited")
            if got:
                return text
            self.sleep(self.retry_floor)
        raise LabError(f"UNCLEAR: even the link of somebody invited does not reach Moments this way; {text}")

    def step_asking(self) -> str:
        self.make(requests=True)
        asking = (self.chapter, self.url, self.word)
        texts = []
        for attempt in range(2):
            got, text = self.tap("may ask")
            texts.append(text)
            if got:
                break
        else:
            texts.append(self.control())
            self.chapter, self.url, self.word = asking
            self.faults.append("macOS does not hand the link to Moments when nobody invited this person, twice")
        return f"{'; '.join(texts)}; {self.outside('after the click')}"

    def step_tap_closed(self) -> str:
        self.make(requests=False)
        return self.tap("no requests")[1]


sys.path.insert(0, str(Path(__file__).resolve().parent))
from sharing_lab_friend_cases import friend_cases  # noqa: E402
from sharing_lab_friend_ends import friend_ends  # noqa: E402
from sharing_lab_friend_next import friend_next  # noqa: E402

FRIEND_CASES = friend_cases(sys.modules[__name__])
FRIEND_ENDS = friend_ends(sys.modules[__name__])
FRIEND_NEXT = friend_next(sys.modules[__name__])


class OwnZoneMacIPhoneScenario:
    """Same-account Mac + iPhone own-zone scenario (`own-zone-mac-iphone`):
    verifies encrypted `moments-own` + on-demand `moments-own-previews`,
    people/avatars/groups/known-places sync, iPhone write-back and delete
    protection, and zero leakage into `moments-shared` when a partner joins."""

    name = "own-zone-mac-iphone"

    def __init__(self, mac: Device, iphone: Device, *, partner: Device | None = None,
                 partner_account: str | None = None, run_id: str | None = None,
                 wait_timeout: float = 300.0, poll: float = 3.0,
                 clock: Callable[[], float] = time.monotonic,
                 sleep: Callable[[float], None] = time.sleep):
        self.mac = mac
        self.iphone = iphone
        self.partner = partner
        self.partner_account = partner_account
        self.run_id = run_id or _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        self.wait_timeout = wait_timeout
        self.poll = poll
        self.clock = clock
        self.sleep = sleep
        self.report = Report(run_id=self.run_id, started=_dt.datetime.now().isoformat(timespec="seconds"))

    def wait_for(self, device: Device, what: str, check: Callable[[dict], bool], *,
                 sync_devices: Iterable[Device] = (), timeout: float | None = None) -> dict:
        limit = self.wait_timeout if timeout is None else timeout
        deadline = self.clock() + limit
        last: dict = {}
        while True:
            for other in sync_devices:
                other.send("sync")
            device.send("sync")
            last = device.send("snapshot")
            if check(last):
                return last
            if self.clock() >= deadline:
                raise LabError(f"{device.name}: still not {what} after {limit:.0f} s "
                               f"(phase {last.get('phase')}, ownSync {json.dumps(last.get('ownSync'))}, "
                               f"error {last.get('lastError')})")
            self.sleep(min(self.poll, max(deadline - self.clock(), 0.0)))

    def run(self) -> Report:
        steps: list[tuple[str, str, Callable[[], str]]] = [
            ("ready", "Mac and iPhone signed in on same account with own-zone active / 同账号双设备已登录且我的区已启用",
             self.step_ready),
            ("clean", "Leftovers removed on all devices / 清掉上次留下的云端数据",
             self.step_clean),
            ("seed-own", "Mac seeds private trip, people, avatar, group and known place / Mac 写入未共享个人篇章、人物、头像、分组与私人地点",
             self.step_seed_own),
            ("own-push-pull", "Mac pushes encrypted own-zone and iPhone pulls full personal library / Mac 加密推送我的区，iPhone 拉取个人全库",
             self.step_own_push_pull),
            ("own-preview-on-demand", "iPhone fetches one own preview on demand without bulk download / iPhone 按需单张拉取个人预览图，无全量预下载",
             self.step_own_preview_on_demand),
            ("iphone-writeback", "iPhone writes memory and toggles favorite back to Mac / iPhone 写回忆和改收藏安全写回 Mac",
             self.step_iphone_writeback),
            ("iphone-delete-guard", "iPhone local photo delete never deletes Mac photo or trip / 手机端删图严格拦截，Mac 原图与篇章完好",
             self.step_iphone_delete_guard),
            ("shared-isolation", "Partner shared zone has zero leakage of people, faces, known places or private photos / 伴侣共享区 0 条人物、人脸、私人地点或未共享照片泄露",
             self.step_shared_isolation),
        ]
        failed = False
        for name, title, action in steps:
            step = Step(name=name, title=title)
            self.report.steps.append(step)
            if failed:
                step.status = "skipped"
                continue
            started = self.clock()
            try:
                step.detail = action() or ""
                step.status = "passed"
            except (LabError, OSError) as error:
                step.status = "failed"
                step.detail = str(error)
                failed = True
            step.seconds = self.clock() - started
        self.cleanup()
        return self.report

    def cleanup(self) -> None:
        devices = [self.mac, self.iphone] + ([self.partner] if self.partner else [])
        for device in devices:
            try:
                device.send("wipeCloud")
            except (LabError, OSError) as error:
                self.report.notes.append(f"cleanup on {device.name}: {error}")

    def step_ready(self) -> str:
        devices = [self.mac, self.iphone] + ([self.partner] if self.partner else [])
        out = []
        for device in devices:
            deadline = self.clock() + min(120.0, self.wait_timeout)
            status = device.send("ping")
            while status.get("phase") in {"checking", None} and self.clock() < deadline:
                self.sleep(self.poll)
                status = device.send("ping")
            if status.get("environment") != "development":
                raise LabError(f"{device.name}: environment is {status.get('environment')!r}, not development")
            if status.get("phase") in {"unavailable", "signedOut", "checking", None}:
                raise LabError(f"{device.name}: not signed in (phase {status.get('phase')})")
            if device in (self.mac, self.iphone) and not own_zone_active(status):
                raise LabError(f"{device.name}: ownZoneActive is false")
            out.append(f"{device.name} {status.get('phase')}")
        return ", ".join(out)

    def step_clean(self) -> str:
        devices = [self.mac, self.iphone] + ([self.partner] if self.partner else [])
        for device in devices:
            device.send("wipeCloud")
        return "cleaned"

    def step_seed_own(self) -> str:
        self.mac.send("seed", trips=json.dumps(OWN_ZONE_MAC_TRIPS))
        snap = self.mac.send(
            "seedOwnZone",
            photo="lab-own-private-p0",
            person="lab-person-1",
            personName="Lab Person 1",
            group="lab-group-1",
            groupName="Lab Family",
            knownPlace="lab-home",
            knownPlaceName="Lab Home",
        )
        if not people(snap) or not people_groups(snap) or not known_places(snap):
            raise LabError("mac: seedOwnZone did not persist person, group and known place")
        return "2 trips (private + shared), 1 person with avatar, 1 group, 1 known place"

    def step_own_push_pull(self) -> str:
        snap = self.wait_for(
            self.iphone,
            "receiving Mac's unshared private trip, person with avatar, group and known place",
            lambda s: (
                trip(s, "lab-own-private") is not None
                and len(trip(s, "lab-own-private")["photos"]) == 3
                and not trip(s, "lab-own-private").get("shared")
                and any(p.get("id") == "lab-person-1" and p.get("hasAvatar") and p.get("faceCount", 0) >= 1
                        for p in people(s))
                and any(g.get("id") == "lab-group-1" and "lab-person-1" in (g.get("members") or [])
                        for g in people_groups(s))
                and any(kp.get("id") == "lab-home" for kp in known_places(s))
            ),
            sync_devices=(self.mac,),
        )
        # If the device/lab backend exposes wire inspection metadata, verify
        # every own-zone record used encrypted values and keyed HMAC names.
        wire = snap.get("ownZoneWire")
        if isinstance(wire, dict):
            if wire.get("plaintextFields"):
                raise LabError(f"moments-own leaked plaintext fields: {wire['plaintextFields']}")
            if wire.get("nonKeyedRecordNames"):
                raise LabError(f"moments-own used non-HMAC record names: {wire['nonKeyedRecordNames']}")
        return "private trip (3 photos), person + avatar + face, group, known place arrived on iPhone"

    def step_own_preview_on_demand(self) -> str:
        before = self.iphone.send("snapshot")
        pre_cached = own_previews_cached(before)
        if pre_cached:
            raise LabError(f"iphone: bulk-downloaded own previews before demand: {sorted(pre_cached)}")
        fetched = self.iphone.send("fetchOwnPreview", photo="lab-own-private-p0")
        if not fetched.get("fetched"):
            raise LabError("iphone: on-demand fetchOwnPreview returned fetched=false for lab-own-private-p0")
        cached = own_previews_cached(fetched)
        if cached != {"lab-own-private-p0"}:
            raise LabError(f"iphone: expected only lab-own-private-p0 cached after single fetch, got {sorted(cached)}")
        return "0 bulk-downloaded; fetched and cached lab-own-private-p0 on demand"

    def step_iphone_writeback(self) -> str:
        note = f"Own-zone memory from iPhone {self.run_id}"
        self.iphone.send("writeMemory", photo="lab-own-private-p0", text=note)
        self.iphone.send("setFavorite", photo="lab-own-private-p1", favorite="true")
        self.wait_for(
            self.mac,
            "receiving iPhone's personal memory and favorite via moments-own",
            lambda s: wrote(s, "lab-own-private-p0", note, mine=True) and "lab-own-private-p1" in favorites(s),
            sync_devices=(self.iphone,),
        )
        return "memory and favorite written back to Mac"

    def step_iphone_delete_guard(self) -> str:
        self.iphone.send("deletePhoto", photo="lab-own-private-p2")
        self.iphone.send("sync")
        self.mac.send("sync")
        mac_snap = self.mac.send("snapshot")
        private_trip = trip(mac_snap, "lab-own-private")
        if private_trip is None or "lab-own-private-p2" not in (private_trip.get("photos") or []):
            raise LabError("mac: iPhone local photo deletion propagated to moments-own and deleted Mac photo")
        return "Mac still keeps lab-own-private-p2 and trip intact"

    def step_shared_isolation(self) -> str:
        if self.partner is None or not self.partner_account:
            return "skipped partner leg (no partner device attached)"
        invited = self.mac.send("invite", account=self.partner_account, trips="lab-own-shared")
        url = invited.get("url")
        if not url:
            raise LabError("mac: invite returned no share url")
        self.partner.send("accept", url=url)
        partner_snap = self.wait_for(
            self.partner,
            "receiving shared trip lab-own-shared without any own-zone leakage",
            lambda s: trip(s, "lab-own-shared") is not None,
            sync_devices=(self.mac, self.iphone),
        )
        leaks = []
        if trip(partner_snap, "lab-own-private") is not None:
            leaks.append("unshared private trip")
        if people(partner_snap):
            leaks.append(f"people ({len(people(partner_snap))})")
        if people_groups(partner_snap):
            leaks.append(f"peopleGroups ({len(people_groups(partner_snap))})")
        if known_places(partner_snap):
            leaks.append(f"knownPlaces ({len(known_places(partner_snap))})")
        wire = partner_snap.get("sharedZoneWire")
        if isinstance(wire, dict) and wire.get("forbiddenTypes"):
            leaks.append(f"shared wire types {wire['forbiddenTypes']}")
        if leaks:
            raise LabError(f"moments-shared privacy leak to partner: {', '.join(leaks)}")
        return "partner received lab-own-shared with 0 people, 0 faces, 0 groups, 0 known places, 0 private photos"


class CoupleRitualsScenario:
    """Two-account CloudKit Development scenario (`couple-rituals`) for V13-5:
    verifies CoupleRitualsFlag OFF blocks all 4 ritual tables, flag ON syncs
    shared rituals while isolating private-photo TimeCapsules, and leaving
    sharing cleans received partner rituals while keeping own rituals."""

    name = "couple-rituals"

    def __init__(self, owner: Device, partner: Device, partner_account: str, *,
                 run_id: str | None = None,
                 wait_timeout: float = 300.0, poll: float = 3.0,
                 clock: Callable[[], float] = time.monotonic,
                 sleep: Callable[[float], None] = time.sleep):
        self.owner = owner
        self.partner = partner
        self.partner_account = partner_account
        self.run_id = run_id or _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        self.wait_timeout = wait_timeout
        self.poll = poll
        self.clock = clock
        self.sleep = sleep
        self.report = Report(run_id=self.run_id, started=_dt.datetime.now().isoformat(timespec="seconds"))
        self.owner_memory_id = ""

    def _ids(self, snap: dict, key: str) -> set[str]:
        return {row["id"] for row in snap.get(key, []) if isinstance(row, dict) and "id" in row}

    def _wait_for(self, device: Device, want: str, predicate: Callable[[dict], bool],
                  sync_peer: Device | None = None) -> dict:
        deadline = self.clock() + self.wait_timeout
        while True:
            if sync_peer is not None:
                sync_peer.send("sync")
            device.send("sync")
            last = device.send("snapshot")
            if predicate(last):
                return last
            if self.clock() >= deadline:
                raise LabError(f"{device.name}: timed out waiting for {want}")
            self.sleep(self.poll)

    def run(self) -> Report:
        steps = [
            ("ready", "Both accounts ready", self.step_ready),
            ("clean", "Clean cloud state", self.step_clean),
            ("seed_share", "Seed trips, invite, and share lab-trip-1", self.step_seed_and_share),
            ("flag_off_gate", "CoupleRitualsFlag OFF blocks all 4 ritual tables", self.step_flag_off_gate),
            ("flag_on_sync", "CoupleRitualsFlag ON syncs shared rituals and isolates private-photo capsule", self.step_flag_on_sync),
            ("leave_cleanup", "Leaving sharing removes partner rituals and preserves own rituals", self.step_leave_cleanup),
            ("cleanup", "Stop sharing and wipe cloud", self.step_cleanup),
        ]
        failed = False
        for name, title, fn in steps:
            step = Step(name=name, title=title)
            self.report.steps.append(step)
            if failed and name != "cleanup":
                step.status = "skipped"
                continue
            started = self.clock()
            try:
                step.detail = fn() or ""
                step.status = "passed"
            except (LabError, OSError) as error:
                step.status = "failed"
                step.detail = str(error)
                failed = True
            step.seconds = self.clock() - started
        return self.report

    def step_ready(self) -> str:
        out = []
        for dev in (self.owner, self.partner):
            deadline = self.clock() + 120
            snap = dev.send("ping")
            while snap.get("phase") in {"checking", None} and self.clock() < deadline:
                self.sleep(self.poll)
                snap = dev.send("ping")
            if snap.get("environment") != "development":
                raise LabError(f"{dev.name}: expected development, got {snap.get('environment')!r}")
            if snap.get("phase") in {"checking", "unavailable", "signedOut", None}:
                raise LabError(f"{dev.name}: not ready (phase {snap.get('phase')}, error {snap.get('lastError')})")
            out.append(f"{dev.name} {snap.get('phase')}")
        return ", ".join(out)

    def step_clean(self) -> str:
        for dev in (self.owner, self.partner):
            dev.send("setCoupleRituals", enabled="false")
            dev.send("wipeCloud")
        for dev in (self.owner, self.partner):
            deadline = self.clock() + 60
            while dev.send("ping").get("phase") != "notShared" and self.clock() < deadline:
                self.sleep(self.poll)
        return "clean"

    def step_seed_and_share(self) -> str:
        self.owner.send("seed", trips=json.dumps(OWNER_TRIPS))
        self.partner.send("seed", trips=json.dumps(PARTNER_TRIPS))
        invited = self.owner.send("invite", account=self.partner_account, trips="lab-trip-1")
        url = invited.get("url")
        if not url:
            raise LabError("owner: invite returned no share url")
        for attempt in range(4):
            try:
                self.partner.send("accept", url=url)
                break
            except LabError as error:
                if attempt == 3 or ("33/8013" not in str(error) and not PASSING_CKERROR.search(str(error))):
                    raise
                self.sleep(5)
        self._wait_for(self.partner, "receiving lab-trip-1",
                       lambda s: trip(s, "lab-trip-1") is not None, sync_peer=self.owner)
        self.owner.send("writeMemory", photo="lab-trip-1-p1", text="Owner shared memory for rituals")
        self._wait_for(self.partner, "receiving owner memory",
                       lambda s: any(m.get("photo") == "lab-trip-1-p1" for m in s.get("memories", [])),
                       sync_peer=self.owner)
        return "lab-trip-1 and memory synced"

    def step_flag_off_gate(self) -> str:
        mems = [m["id"] for m in self.owner.send("snapshot").get("memories", []) if m.get("photo") == "lab-trip-1-p1"]
        if not mems:
            raise LabError("owner: missing memory on lab-trip-1-p1")
        self.owner_memory_id = mems[0]
        self.owner.send("seedCoupleRituals", prefix="owner-v13", memory=self.owner_memory_id,
                        sharedPhoto="lab-trip-1-p1", privatePhoto="lab-private-p1", sharedTrip="lab-trip-1")
        self.owner.send("sync")
        self.partner.send("sync")
        p_snap = self.partner.send("snapshot")
        for key in ("memoryStamps", "timeCapsules", "milestoneDates", "wishlistPlaces"):
            if p_snap.get(key):
                raise LabError(f"partner received {key} while CoupleRitualsFlag was OFF: {p_snap[key]}")
        return "0 ritual records crossed while flag OFF"

    def step_flag_on_sync(self) -> str:
        self.owner.send("setCoupleRituals", enabled="true")
        self.partner.send("setCoupleRituals", enabled="true")
        want_caps = {"owner-v13-cap-standalone", "owner-v13-cap-shared"}
        p_snap = self._wait_for(
            self.partner, "receiving owner couple rituals with flag ON",
            lambda s: (any(st.get("memoryID") == self.owner_memory_id for st in s.get("memoryStamps", []))
                       and want_caps.issubset(self._ids(s, "timeCapsules"))
                       and "couple:together-start" in self._ids(s, "milestoneDates")
                       and "owner-v13-wish" in self._ids(s, "wishlistPlaces")),
            sync_peer=self.owner,
        )
        if "owner-v13-cap-private" in self._ids(p_snap, "timeCapsules"):
            raise LabError("privacy leak: owner's private-photo TimeCapsule reached partner")
        return "all 4 ritual tables synced; private-photo capsule isolated"

    def step_leave_cleanup(self) -> str:
        self.partner.send("seedCoupleRituals", prefix="partner-own",
                          milestoneID="partner-own-ms", sharedTrip="lab-trip-1")
        self.partner.send("leave", sendFirst="false")
        p_snap = self.partner.send("snapshot")
        if [st for st in p_snap.get("memoryStamps", []) if not st.get("mine")]:
            raise LabError("partner still holds received MemoryStamps after leave")
        left_caps, left_ms, left_wishes = (
            self._ids(p_snap, "timeCapsules"), self._ids(p_snap, "milestoneDates"), self._ids(p_snap, "wishlistPlaces")
        )
        if left_caps & {"owner-v13-cap-standalone", "owner-v13-cap-shared"} or "couple:together-start" in left_ms or "owner-v13-wish" in left_wishes:
            raise LabError("partner still holds received couple rituals after leave")
        for kept_set, expected in ((left_caps, "partner-own-cap-standalone"), (left_ms, "partner-own-ms"), (left_wishes, "partner-own-wish")):
            if expected not in kept_set:
                raise LabError(f"partner lost own ritual {expected} during leave cleanup")
        if any(r["id"] == "partner-own-ms" and r.get("linkedTripID") is not None for r in p_snap.get("milestoneDates", [])):
            raise LabError("dangling linkedTripID not cleared")
        if any(r["id"] == "partner-own-wish" and r.get("visitedTripID") is not None for r in p_snap.get("wishlistPlaces", [])):
            raise LabError("dangling visitedTripID not cleared")
        return "received rituals deleted; own rituals preserved with dangling trip links cleared"

    def step_cleanup(self) -> str:
        for dev in (self.owner, self.partner):
            dev.send("setCoupleRituals", enabled="false")
            dev.send("wipeCloud")
        return "cleaned"


class VoiceMemoriesScenario:
    """Two-account CloudKit Development scenario (`voice-memories`) for V14-5a:
    verifies VoiceMemoriesFlag OFF blocks voice sync (0 sent / 0 received),
    flag ON syncs shared-photo voice + audio while isolating private-photo voice,
    transcript edits sync without losing audio, evicted cache audio re-fetches on
    demand with SHA-256 verification, and leaving sharing removes partner voice
    rows and cache files while keeping 100% of own voice."""

    name = "voice-memories"

    def __init__(self, owner: Device, partner: Device, partner_account: str, *,
                 run_id: str | None = None,
                 wait_timeout: float = 300.0, poll: float = 3.0,
                 clock: Callable[[], float] = time.monotonic,
                 sleep: Callable[[float], None] = time.sleep):
        self.owner = owner
        self.partner = partner
        self.partner_account = partner_account
        self.run_id = run_id or _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        self.wait_timeout = wait_timeout
        self.poll = poll
        self.clock = clock
        self.sleep = sleep
        self.report = Report(run_id=self.run_id, started=_dt.datetime.now().isoformat(timespec="seconds"))

    def _voice_by_id(self, snap: dict) -> dict[str, dict]:
        return {row["id"]: row for row in snap.get("voiceMemories", []) if isinstance(row, dict) and "id" in row}

    def _wait_for(self, device: Device, want: str, predicate: Callable[[dict], bool],
                  sync_peer: Device | None = None) -> dict:
        deadline = self.clock() + self.wait_timeout
        while True:
            if sync_peer is not None:
                sync_peer.send("sync")
            device.send("sync")
            last = device.send("snapshot")
            if predicate(last):
                return last
            if self.clock() >= deadline:
                raise LabError(f"{device.name}: timed out waiting for {want}")
            self.sleep(self.poll)

    def run(self) -> Report:
        steps = [
            ("ready", "Both accounts ready", self.step_ready),
            ("clean", "Clean cloud state", self.step_clean),
            ("seed_share", "Seed trips, invite, and share lab-trip-1", self.step_seed_and_share),
            ("flag_off_gate", "VoiceMemoriesFlag OFF sends 0 and receives 0 voice memories", self.step_flag_off_gate),
            ("flag_on_sync", "VoiceMemoriesFlag ON syncs shared voice + audio and isolates private voice", self.step_flag_on_sync),
            ("transcript_and_refetch", "Transcript edit syncs and evicted voice audio re-fetches on demand", self.step_transcript_and_refetch),
            ("leave_cleanup", "Leaving sharing removes partner voice rows/cache and preserves own voice", self.step_leave_cleanup),
            ("cleanup", "Stop sharing and wipe cloud", self.step_cleanup),
        ]
        failed = False
        for name, title, fn in steps:
            step = Step(name=name, title=title)
            self.report.steps.append(step)
            if failed and name != "cleanup":
                step.status = "skipped"
                continue
            started = self.clock()
            try:
                step.detail = fn() or ""
                step.status = "passed"
            except (LabError, OSError) as error:
                step.status = "failed"
                step.detail = str(error)
                failed = True
            step.seconds = self.clock() - started
        return self.report

    def step_ready(self) -> str:
        out = []
        for dev in (self.owner, self.partner):
            deadline = self.clock() + 120
            snap = dev.send("ping")
            while snap.get("phase") in {"checking", None} and self.clock() < deadline:
                self.sleep(self.poll)
                snap = dev.send("ping")
            if snap.get("environment") != "development":
                raise LabError(f"{dev.name}: expected development, got {snap.get('environment')!r}")
            if snap.get("phase") in {"checking", "unavailable", "signedOut", None}:
                raise LabError(f"{dev.name}: not ready (phase {snap.get('phase')}, error {snap.get('lastError')})")
            out.append(f"{dev.name} {snap.get('phase')}")
        return ", ".join(out)

    def step_clean(self) -> str:
        for dev in (self.owner, self.partner):
            dev.send("setVoiceMemories", enabled="false")
            dev.send("wipeCloud")
        for dev in (self.owner, self.partner):
            deadline = self.clock() + 60
            while dev.send("ping").get("phase") != "notShared" and self.clock() < deadline:
                self.sleep(self.poll)
        return "clean"

    def step_seed_and_share(self) -> str:
        self.owner.send("seed", trips=json.dumps(OWNER_TRIPS))
        self.partner.send("seed", trips=json.dumps(PARTNER_TRIPS))
        invited = self.owner.send("invite", account=self.partner_account, trips="lab-trip-1")
        url = invited.get("url")
        if not url:
            raise LabError("owner: invite returned no share url")
        for attempt in range(4):
            try:
                self.partner.send("accept", url=url)
                break
            except LabError as error:
                if attempt == 3 or ("33/8013" not in str(error) and not PASSING_CKERROR.search(str(error))):
                    raise
                self.sleep(5)
        self._wait_for(self.partner, "receiving lab-trip-1",
                       lambda s: trip(s, "lab-trip-1") is not None, sync_peer=self.owner)
        return "lab-trip-1 synced"

    def step_flag_off_gate(self) -> str:
        self.owner.send("seedVoiceMemory", id="owner-v14-shared", photo="lab-trip-1-p1",
                        transcript="Synthetic harbor wind")
        self.owner.send("seedVoiceMemory", id="owner-v14-private", photo="lab-private-p1",
                        transcript="Synthetic private note")
        self.owner.send("sync")
        self.partner.send("sync")
        p_voices = self.partner.send("snapshot").get("voiceMemories", [])
        if p_voices:
            raise LabError(f"partner received voiceMemories while VoiceMemoriesFlag was OFF: {p_voices}")
        return "0 voice memories crossed while flag OFF"

    def step_flag_on_sync(self) -> str:
        self.owner.send("setVoiceMemories", enabled="true")
        self.partner.send("setVoiceMemories", enabled="true")
        p_snap = self._wait_for(
            self.partner, "receiving owner shared voice memory with audio",
            lambda s: (
                (row := self._voice_by_id(s).get("owner-v14-shared")) is not None
                and row.get("hasAudio") is True
                and row.get("transcript") == "Synthetic harbor wind"
            ),
            sync_peer=self.owner,
        )
        if "owner-v14-private" in self._voice_by_id(p_snap):
            raise LabError("privacy leak: owner's private-photo VoiceMemory reached partner")
        return "shared voice + audio synced; private-photo voice isolated"

    def step_transcript_and_refetch(self) -> str:
        self.owner.send("editVoiceTranscript", id="owner-v14-shared",
                        transcript="Synthetic harbor wind edited")
        self._wait_for(
            self.partner, "receiving edited voice transcript",
            lambda s: self._voice_by_id(s).get("owner-v14-shared", {}).get("transcript") == "Synthetic harbor wind edited",
            sync_peer=self.owner,
        )
        evicted = self.partner.send("evictVoiceCache", id="owner-v14-shared")
        if self._voice_by_id(evicted).get("owner-v14-shared", {}).get("hasAudio"):
            raise LabError("partner audio still present after evictVoiceCache")
        fetched = self.partner.send("fetchVoiceAudio", id="owner-v14-shared")
        if not fetched.get("fetched") or not self._voice_by_id(fetched).get("owner-v14-shared", {}).get("hasAudio"):
            raise LabError(f"partner on-demand fetchVoiceAudio failed: {fetched.get('voiceMemories')}")
        return "transcript edit synced and evicted audio re-fetched on demand"

    def step_leave_cleanup(self) -> str:
        self.partner.send("seedVoiceMemory", id="partner-own-voice", photo="lab-partner-own-p0",
                          transcript="Partner own voice")
        self.partner.send("leave", sendFirst="false")
        p_snap = self.partner.send("snapshot")
        voices = self._voice_by_id(p_snap)
        if "owner-v14-shared" in voices:
            raise LabError("partner still holds received VoiceMemory after leave")
        own = voices.get("partner-own-voice")
        if own is None or not own.get("hasAudio"):
            raise LabError(f"partner lost own voice memory or audio during leave cleanup: {own}")
        return "partner voice removed; own voice and audio 100% preserved"

    def step_cleanup(self) -> str:
        for dev in (self.owner, self.partner):
            dev.send("setVoiceMemories", enabled="false")
            dev.send("wipeCloud")
        return "cleaned"


class DailyCircleScenario:
    """Two-account CloudKit Development scenario (`daily-circle`) for S7:
    verifies 5-second undo sends 0 records, circle creation/invite never
    overwrites partner share, friend circle member gets 0 Trip/MediaItem/
    Memory/Comment/Person/FaceObservation records, leaving a circle cleans its
    records, promoting a circle photo stays local without sharing back, and
    PersonRecipientBinding syncs only via the encrypted own zone."""

    name = "daily-circle"
    _FORBIDDEN_SNAPSHOT_KEYS = {
        "dailyCircles": {"name", "memberNamesJSON", "ownerAccountID"},
        "dailyMoments": {"remarkText", "aiPlaceNote", "text", "photosLocalIdentifier", "originalContentHash",
                         "authorAccountID", "authorDisplayName", "placeName", "aiPlaceName"},
        "dailyReplies": {"text", "authorAccountID", "authorDisplayName"},
        "dailyReactions": {"accountID"},
        "timeCapsules": {"text", "title"},
        "personBindings": {"name", "embedding", "face"},
        "people": {"embedding", "cropData", "prototype", "vector"},
    }

    def __init__(self, owner: Device, partner: Device, partner_account: str, *,
                 run_id: str | None = None, wait_timeout: float = 300.0, poll: float = 3.0,
                 undo_settle_wait: float = 5.5, direct_read_gap: float = 16.0,
                 clock: Callable[[], float] = time.monotonic, sleep: Callable[[float], None] = time.sleep):
        self.owner, self.partner, self.partner_account = owner, partner, partner_account
        self.run_id = run_id or _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        self.wait_timeout, self.poll = wait_timeout, poll
        self.undo_settle_wait, self.direct_read_gap = undo_settle_wait, direct_read_gap
        self.clock, self.sleep = clock, sleep
        self.report = Report(run_id=self.run_id, started=_dt.datetime.now().isoformat(timespec="seconds"))
        self.promoted_trip_id, self.promoted_media_id = "", ""

    def _ids(self, snap: dict, key: str) -> set[str]:
        return {row["id"] for row in snap.get(key, []) if isinstance(row, dict) and "id" in row}

    def _assert_snapshot_redacted(self, snap: dict, who: str) -> None:
        for section, forbidden in self._FORBIDDEN_SNAPSHOT_KEYS.items():
            for row in snap.get(section, []):
                if not isinstance(row, dict):
                    continue
                leaked = sorted(forbidden.intersection(row.keys()))
                if leaked:
                    raise LabError(f"{who}: snapshot {section} exposed private/sealed field(s): {leaked}")

    def _accept_retrying(self, device: Device, url: str) -> dict:
        for attempt in range(4):
            try:
                return device.send("accept", url=url)
            except LabError as error:
                if attempt == 3 or ("33/8013" not in str(error) and not PASSING_CKERROR.search(str(error))):
                    raise
                self.sleep(5)
        raise AssertionError("unreachable")

    def _wait_for(self, device: Device, want: str, predicate: Callable[[dict], bool],
                  sync_peer: Device | None = None) -> dict:
        deadline = self.clock() + self.wait_timeout
        while True:
            if sync_peer is not None:
                sync_peer.send("sync")
            device.send("sync")
            last = device.send("snapshot")
            if predicate(last):
                return last
            if self.clock() >= deadline:
                raise LabError(f"{device.name}: timed out waiting for {want}")
            self.sleep(self.poll)

    def run(self) -> Report:
        steps = [
            ("ready", "Both accounts ready, DailyCirclesFlag on by default / 两端就绪、开关默认开启", self.step_ready),
            ("clean", "Clean cloud state / 清理上次残留", self.step_clean),
            ("enable_and_seed", "Enable DailyCirclesFlag on lab accounts and seed owner library / 开启开关并写入虚拟库",
             self.step_enable_and_seed),
            ("create_and_invite_circle", "Create friend circle and invite partner without creating partner share / 建小群并邀请好友",
             self.step_create_and_invite_circle),
            ("undo_5s_zero_records", "5-second undo sends 0 records to the other account / 5 秒撤回对端 0 到达",
             self.step_undo_5s_zero_records),
            ("circle_sync_and_isolation", "Circle daily/reply/reaction sync with 0 library/people leak / 圈子同步且好友端 0 泄漏",
             self.step_circle_sync_and_isolation),
            ("promote_no_reshare", "Promoting a circle photo stays in promoter library and never shares back / 收进篇章不反向共享",
             self.step_promote_no_reshare),
            ("leave_circle_cleanup", "Leaving a circle cleans its records while keeping promoted chapter / 退群清理记录且保留已收篇章",
             self.step_leave_circle_cleanup),
            ("circle_keeps_partner_share", "Creating/inviting/accepting a circle never overwrites partner share / 建群邀请不覆盖恋人共享",
             self.step_circle_keeps_partner_share),
            ("person_binding_own_zone", "PersonRecipientBinding syncs only via encrypted moments-own / 人物绑定仅经加密自有区同步",
             self.step_person_binding_own_zone),
            ("cleanup", "Dissolve circles, disable flag, and wipe cloud / 解散小群、关开关并清云端", self.step_cleanup),
        ]
        failed = False
        for name, title, fn in steps:
            step = Step(name=name, title=title)
            self.report.steps.append(step)
            if failed and name != "cleanup":
                step.status = "skipped"
                continue
            started = self.clock()
            try:
                step.detail = fn() or ""
                step.status = "passed"
            except (LabError, OSError) as error:
                step.status = "failed"
                step.detail = str(error)
                failed = True
            step.seconds = self.clock() - started
        return self.report

    def step_ready(self) -> str:
        out = []
        for dev in (self.owner, self.partner):
            deadline = self.clock() + 120
            snap = dev.send("ping")
            while snap.get("phase") in {"checking", None} and self.clock() < deadline:
                self.sleep(self.poll)
                snap = dev.send("ping")
            if snap.get("environment") != "development":
                raise LabError(f"{dev.name}: expected development, got {snap.get('environment')!r}")
            if snap.get("phase") in {"checking", "unavailable", "signedOut", None}:
                raise LabError(f"{dev.name}: not ready (phase {snap.get('phase')}, error {snap.get('lastError')})")
            if not snap.get("dailyCirclesEnabled"):
                raise LabError(f"{dev.name}: DailyCirclesFlag must be on by default")
            out.append(f"{dev.name} {snap.get('phase')}")
        return ", ".join(out)

    def step_clean(self) -> str:
        for dev in (self.owner, self.partner):
            dev.send("setDailyCircles", enabled="false")
            dev.send("wipeCloud")
        for dev in (self.owner, self.partner):
            deadline = self.clock() + 60
            while dev.send("ping").get("phase") != "notShared" and self.clock() < deadline:
                self.sleep(self.poll)
        return "clean"

    def step_enable_and_seed(self) -> str:
        for dev in (self.owner, self.partner):
            res = dev.send("setDailyCircles", enabled="true")
            if not res.get("dailyCirclesEnabled"):
                raise LabError(f"{dev.name}: failed to enable DailyCirclesFlag")
        self.owner.send("seed", trips=json.dumps(OWNER_TRIPS))
        mem_snap = self.owner.send("writeMemory", photo="lab-trip-1-p0", text="Owner memory before circle")
        mem_ids = [m["id"] for m in mem_snap.get("memories", []) if m.get("photo") == "lab-trip-1-p0"]
        if not mem_ids:
            raise LabError("owner: failed to seed memory on lab-trip-1-p0")
        self.owner.send("writeComment", memory=mem_ids[0], id="lab-comment-1", text="Owner private comment")
        self.owner.send(
            "seedOwnZone", photo="lab-private-p0", person="lab-person-1", personName="Lab Person 1",
            group="lab-group-1", groupName="Lab Family", knownPlace="lab-home", knownPlaceName="Lab Home",
        )
        owner_snap = self.owner.send("setPersonBinding", person="lab-person-1", target="partner", autoSend="false")
        self._assert_snapshot_redacted(owner_snap, "owner")
        if not any(b.get("personID") == "lab-person-1" for b in owner_snap.get("personBindings", [])):
            raise LabError("owner: person binding not persisted in snapshot")
        return "flag on for lab accounts; seeded trips, memory, comment, person/face, binding"

    def step_create_and_invite_circle(self) -> str:
        created = self.owner.send("createCircle", id="lab-circle-1", name="Lab Circle", kind="group")
        if "lab-circle-1" not in self._ids(created, "dailyCircles"):
            raise LabError("owner: lab-circle-1 missing after createCircle")
        invited = self.owner.send("inviteCircle", circle="lab-circle-1", account=self.partner_account)
        url = invited.get("url")
        if not url:
            raise LabError("owner: inviteCircle returned no url")
        self._accept_retrying(self.partner, url)
        p_snap = self.partner.send("snapshot")
        if p_snap.get("phase") != "notShared":
            raise LabError(f"partner: accepting circle invite altered partner share phase to {p_snap.get('phase')!r}")
        if "lab-circle-1" not in self._ids(p_snap, "dailyCircles"):
            raise LabError("partner: lab-circle-1 missing after accepting circle invite")
        return "lab-circle-1 created and accepted while partner phase stayed notShared"

    def step_undo_5s_zero_records(self) -> str:
        res = self.owner.send(
            "sendDailyMoment", id="lab-undo-1", target="circle:lab-circle-1",
            remark="Undo within 5 seconds", undoAfterMs="500",
        )
        if not res.get("undone") or res.get("sent"):
            raise LabError(f"owner: expected 5s undo to cancel draft (undone={res.get('undone')}, sent={res.get('sent')})")
        # Wait past the 5.0 s undo deadline before syncing, and clear the 15 s
        # ZoneDirectReadGate before partner direct-reads CloudKit.
        self.sleep(self.undo_settle_wait)
        self.owner.send("sync")
        self.sleep(self.direct_read_gap)
        self.partner.send("sync")
        o_snap = self.owner.send("snapshot")
        p_snap = self.partner.send("snapshot")
        if "lab-undo-1" in self._ids(o_snap, "dailyMoments"):
            raise LabError("owner: undone daily moment lab-undo-1 persisted locally")
        if "lab-undo-1" in self._ids(p_snap, "dailyMoments"):
            raise LabError("partner: received undone daily moment lab-undo-1 (expected 0 records)")
        return "0 records persisted or received after 5-second undo window expired"

    def step_circle_sync_and_isolation(self) -> str:
        sent = self.owner.send(
            "sendDailyMoment", id="lab-daily-1", target="circle:lab-circle-1",
            remark="Circle synthetic daily", place="Synthetic Harbor", commitNow="true",
        )
        if not sent.get("sent"):
            raise LabError("owner: sendDailyMoment did not commit lab-daily-1")
        self.owner.send("seedDailyReply", moment="lab-daily-1", id="lab-reply-owner-1", text="Owner circle reply")
        self.owner.send("seedDailyReaction", moment="lab-daily-1", liked="true")
        self._wait_for(
            self.partner, "receiving lab-daily-1 with preview, reply, and reaction",
            lambda s: (
                any(m.get("id") == "lab-daily-1" and m.get("circleID") == "lab-circle-1" and m.get("hasPreview")
                    for m in s.get("dailyMoments", []))
                and "lab-reply-owner-1" in self._ids(s, "dailyReplies")
                and any(r.get("dailyMomentID") == "lab-daily-1" and r.get("isLiked") and not r.get("mine")
                        for r in s.get("dailyReactions", []))
            ),
            sync_peer=self.owner,
        )
        self.partner.send("seedDailyReply", moment="lab-daily-1", id="lab-reply-partner-1", text="Friend circle reply")
        self.partner.send("seedDailyReaction", moment="lab-daily-1", liked="true")
        o_snap = self._wait_for(
            self.owner, "receiving friend reply and reaction on lab-daily-1",
            lambda s: (
                "lab-reply-partner-1" in self._ids(s, "dailyReplies")
                and any(r.get("dailyMomentID") == "lab-daily-1" and r.get("isLiked") and not r.get("mine")
                        for r in s.get("dailyReactions", []))
            ),
            sync_peer=self.partner,
        )
        p_snap = self.partner.send("snapshot")
        if "lab-undo-1" in self._ids(p_snap, "dailyMoments"):
            raise LabError("partner: undone daily moment lab-undo-1 arrived late once circle sync ran")
        self._assert_snapshot_redacted(o_snap, "owner")
        self._assert_snapshot_redacted(p_snap, "partner")
        leak_checks = (
            ("Trip", len(p_snap.get("trips") or [])), ("MediaItem", p_snap.get("mediaItemCount", 0)),
            ("Memory", len(p_snap.get("memories") or [])), ("Comment", p_snap.get("commentCount", 0)),
            ("Person", len(people(p_snap))), ("FaceObservation", p_snap.get("faceObservationCount", 0)),
            ("PeopleGroup", len(people_groups(p_snap))), ("KnownPlace", len(known_places(p_snap))),
            ("PersonBinding", len(p_snap.get("personBindings") or [])),
        )
        leaks = [f"{label}({count})" for label, count in leak_checks if count > 0]
        if leaks:
            raise LabError(f"friend circle member privacy leak: {', '.join(leaks)}")
        return "daily/reply/reaction synced both ways; 0 Trip/MediaItem/Memory/Comment/Person/FaceObservation leaked"

    def step_promote_no_reshare(self) -> str:
        before_owner = self.owner.send("snapshot")
        base_media = before_owner.get("mediaItemCount", 0)
        base_memories = len(before_owner.get("memories") or [])
        res = self.partner.send(
            "promoteDailyMoment", moment="lab-daily-1", chapterName="Lab Promoted Chapter", allowOthers="true",
        )
        self._assert_snapshot_redacted(res, "partner")
        self.promoted_trip_id = res.get("promotedTripID") or ""
        self.promoted_media_id = res.get("promotedMediaID") or ""
        if not self.promoted_trip_id or not self.promoted_media_id:
            raise LabError("partner: promoteDailyMoment returned empty trip or media ID")
        promoted_trip = trip(res, self.promoted_trip_id)
        if not promoted_trip or promoted_trip.get("shared") or self.promoted_media_id not in (promoted_trip.get("photos") or []):
            raise LabError("partner: promoted chapter missing or unexpectedly marked shared")
        self.partner.send("sync")
        # Clear owner's 15 s ZoneDirectReadGate so owner performs a real direct CloudKit read.
        self.sleep(self.direct_read_gap)
        self.owner.send("sync")
        o_snap = self.owner.send("snapshot")
        if trip(o_snap, self.promoted_trip_id) is not None or any(
            t.get("name") == "Lab Promoted Chapter" or self.promoted_media_id in (t.get("photos") or [])
            for t in o_snap.get("trips", [])
        ):
            raise LabError("privacy leak: promoted chapter or media shared back to circle owner")
        if o_snap.get("mediaItemCount", 0) > base_media:
            raise LabError(f"privacy leak: owner mediaItemCount grew from {base_media} to {o_snap.get('mediaItemCount')} after promote")
        if len(o_snap.get("memories") or []) > base_memories:
            raise LabError("privacy leak: promoted memory shared back to circle owner")
        return f"promoted into private chapter {self.promoted_trip_id}; 0 records shared back"

    def _assert_circle_cleaned(self, snap: dict, phase_note: str) -> None:
        if "lab-circle-1" in self._ids(snap, "dailyCircles"): raise LabError(f"partner: lab-circle-1 still present {phase_note}")
        if any(m.get("circleID") == "lab-circle-1" for m in snap.get("dailyMoments", [])): raise LabError(f"partner: DailyMoments for lab-circle-1 still present {phase_note}")
        if any(r.get("dailyMomentID") == "lab-daily-1" for r in snap.get("dailyReplies", [])): raise LabError(f"partner: DailyReplies for lab-circle-1 still present {phase_note}")
        if any(r.get("dailyMomentID") == "lab-daily-1" for r in snap.get("dailyReactions", [])): raise LabError(f"partner: DailyReactions for lab-circle-1 still present {phase_note}")
        if trip(snap, self.promoted_trip_id) is None: raise LabError(f"partner: leaving circle deleted promoter's own promoted chapter ({phase_note})")

    def step_leave_circle_cleanup(self) -> str:
        p_snap = self.partner.send("leaveCircle", circle="lab-circle-1")
        self._assert_circle_cleaned(p_snap, "after leaveCircle")
        self.sleep(self.direct_read_gap)
        self.partner.send("sync")
        self._assert_circle_cleaned(self.partner.send("snapshot"), "after post-leave sync")
        return "left lab-circle-1; circle records cleaned and stayed gone after sync, promoted chapter kept"

    def step_circle_keeps_partner_share(self) -> str:
        invited = self.owner.send("invite", account=self.partner_account, trips="lab-trip-1")
        partner_url = invited.get("url")
        if not partner_url:
            raise LabError("owner: partner invite returned no url")
        self._accept_retrying(self.partner, partner_url)
        self._wait_for(self.owner, "owner reaching sharedOwner",
                       lambda s: s.get("phase") == "sharedOwner", sync_peer=self.partner)
        self._wait_for(self.partner, "partner receiving lab-trip-1",
                       lambda s: s.get("phase") == "sharedPartner" and trip(s, "lab-trip-1") is not None,
                       sync_peer=self.owner)
        self.owner.send("createCircle", id="lab-circle-2", name="Lab Circle Two", kind="group")
        circle_invite = self.owner.send("inviteCircle", circle="lab-circle-2", account=self.partner_account)
        circle_url = circle_invite.get("url")
        if not circle_url:
            raise LabError("owner: inviteCircle for lab-circle-2 returned no url")
        self._accept_retrying(self.partner, circle_url)
        o_snap = self.owner.send("snapshot")
        p_snap = self.partner.send("snapshot")
        self._assert_snapshot_redacted(o_snap, "owner")
        self._assert_snapshot_redacted(p_snap, "partner")
        if o_snap.get("phase") != "sharedOwner" or "lab-trip-1" not in (o_snap.get("sharedTrips") or []):
            raise LabError(f"owner: circle creation/invite overwrote partner share (phase {o_snap.get('phase')})")
        if p_snap.get("phase") != "sharedPartner" or trip(p_snap, "lab-trip-1") is None:
            raise LabError(f"partner: accepting circle invite overwrote partner share (phase {p_snap.get('phase')})")
        if "lab-circle-2" not in self._ids(p_snap, "dailyCircles"):
            raise LabError("partner: lab-circle-2 missing after accept")
        note = f"Partner share intact {self.run_id}"
        self.owner.send("writeMemory", photo="lab-trip-1-p1", text=note)
        self.owner.send("sendDailyMoment", id="lab-daily-2", target="circle:lab-circle-2",
                        remark="Second circle daily", commitNow="true")
        self._wait_for(
            self.partner, "both partner memory and lab-circle-2 daily arriving concurrently",
            lambda s: (wrote(s, "lab-trip-1-p1", note, mine=False)
                       and any(m.get("id") == "lab-daily-2" and m.get("circleID") == "lab-circle-2"
                               for m in s.get("dailyMoments", []))),
            sync_peer=self.owner,
        )
        after_leave = self.partner.send("leaveCircle", circle="lab-circle-2")
        if after_leave.get("phase") != "sharedPartner" or trip(after_leave, "lab-trip-1") is None:
            raise LabError("partner: leaving lab-circle-2 disturbed partner share")
        return "partner share stayed intact through circle create, invite, accept, concurrent sync, and leave"

    def step_person_binding_own_zone(self) -> str:
        owner_status = self.owner.send("ping")
        if not own_zone_active(owner_status):
            raise LabError("owner: ownZoneActive is false; cannot verify encrypted moments-own binding sync")
        self.owner.send("setPersonBinding", person="lab-person-1", target="partner", autoSend="false")
        deadline = self.clock() + self.wait_timeout
        wire: dict = {}
        while True:
            self.owner.send("sync")
            res = self.owner.send("inspectOwnZoneBinding")
            wire = res.get("ownZoneBinding") or {}
            if wire.get("presentInOwnZone"):
                break
            if self.clock() >= deadline:
                raise LabError(f"owner: PersonRecipientBinding never appeared in moments-own ({wire})")
            self.sleep(self.poll)
        problems = []
        if not wire.get("isKeyedRecordName"): problems.append("non-HMAC record name")
        if wire.get("recordType") != "OwnPeopleGroup": problems.append(f"unexpected recordType {wire.get('recordType')!r}")
        if wire.get("plaintextFields"): problems.append(f"plaintext fields {wire.get('plaintextFields')}")
        if (wire.get("encryptedFieldCount") or 0) <= 0: problems.append("0 encrypted fields")
        if wire.get("presentInSharedOrCircle"): problems.append("binding record present in moments-shared or moments-circle-*")
        # Clear partner's 15 s ZoneDirectReadGate so partner performs a real direct read of moments-shared.
        self.sleep(self.direct_read_gap)
        self.partner.send("sync")
        p_snap = self.partner.send("snapshot")
        if p_snap.get("personBindings"): problems.append(f"partner received personBindings ({len(p_snap['personBindings'])})")
        if people(p_snap) or p_snap.get("faceObservationCount", 0) > 0: problems.append("partner received Person or FaceObservation")
        if problems: raise LabError(f"PersonRecipientBinding own-zone invariant failed: {'; '.join(problems)}")
        return "encrypted OwnPeopleGroup (ok-* keyed, 0 plaintext) in moments-own only; 0 leaked to partner"

    def step_cleanup(self) -> str:
        for cid in ("lab-circle-1", "lab-circle-2"):
            try:
                self.owner.send("dissolveCircle", circle=cid)
            except LabError:
                pass
        for dev in (self.owner, self.partner):
            dev.send("setDailyCircles", enabled="false")
            dev.send("wipeCloud")
        return "cleaned"


class PhoneShareScenario:
    """Two-account CloudKit Dev scenario (`phone-share`) for PS-3: Owner-iPhone
    (`-MomentsPhonePushOnly`), Owner-Mac (`phonePushOnly=false`), Partner-iPhone."""

    name = "phone-share"

    def __init__(self, owner_phone: Device, partner_phone: Device, partner_account: str, *,
                 owner_mac: Device | None = None, switch_owner: Callable[[str], Device] | None = None,
                 run_id: str | None = None, wait_timeout: float = 300.0, poll: float = 3.0,
                 direct_read_gap: float = 16.0,
                 clock: Callable[[], float] = time.monotonic, sleep: Callable[[float], None] = time.sleep):
        self.owner_phone, self.partner_phone, self.partner_account = owner_phone, partner_phone, partner_account
        self.owner_mac, self.switch_owner, self._owner_profile = owner_mac, switch_owner, "phone"
        self.run_id = run_id or _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        self.wait_timeout, self.poll, self.direct_read_gap = wait_timeout, poll, direct_read_gap
        self.clock, self.sleep = clock, sleep
        self.report = Report(run_id=self.run_id, started=_dt.datetime.now().isoformat(timespec="seconds"))
        self.url: str | None = None
        self.owner_memory = f"Owner phone memory {self.run_id}"
        self.renamed_title = f"Lab Phone Shared Renamed {self.run_id}"

    @staticmethod
    def _req(ok: bool, msg: str) -> None:
        if not ok:
            raise LabError(msg)

    @staticmethod
    def _photos(snap: dict, trip_id: str) -> list[str]:
        return list((trip(snap, trip_id) or {}).get("photos") or [])

    def _wait_ready(self, device: Device, *, expect_phone_push_only: bool, expect_own_zone: bool = False) -> dict:
        deadline, snap = self.clock() + min(120.0, self.wait_timeout), device.send("ping")
        while (snap.get("phase") in {"checking", None} or (expect_own_zone and not own_zone_active(snap))) and self.clock() < deadline:
            if snap.get("phase") in {"unavailable", "signedOut"}:
                break
            self.sleep(self.poll)
            snap = device.send("ping")
        self._req(snap.get("environment") == "development", f"{device.name}: expected development, got {snap.get('environment')!r}")
        self._req(snap.get("phase") not in {"checking", "unavailable", "signedOut", None}, f"{device.name}: not ready (phase {snap.get('phase')}, error {snap.get('lastError')})")
        self._req(snap.get("phonePushOnly") is expect_phone_push_only,
                  f"{device.name}: expected phonePushOnly={str(expect_phone_push_only).lower()}, got {snap.get('phonePushOnly')!r}")
        if expect_own_zone:
            self._req(own_zone_active(snap), f"{device.name}: ownZoneActive is false")
        return snap

    def _owner(self, profile: str) -> Device:
        if profile == "mac" and self.owner_mac is not None:
            return self.owner_mac
        if profile == "phone" and self.switch_owner is None:
            return self.owner_phone
        self._req(self.switch_owner is not None, "owner-mac: no owner-mac device or profile switcher available")
        if self._owner_profile != profile:
            self._owner_profile = profile
            dev = self.switch_owner(profile)
            self._wait_ready(dev, expect_phone_push_only=(profile == "phone"), expect_own_zone=True)
            return dev
        return self.owner_phone

    def _send_retrying(self, device: Device, op: str, **args: str) -> dict:
        for attempt in range(4):
            try:
                return device.send(op, **args)
            except LabError as error:
                if attempt == 3 or ("33/8013" not in str(error) and not PASSING_CKERROR.search(str(error))):
                    raise
                self.sleep(5)
        raise AssertionError("unreachable")

    def _stop_sharing_retrying(self, device: Device) -> dict:
        for attempt in range(4):
            stopped = self._send_retrying(device, "stopSharing")
            if stopped.get("phase") == "notShared" and not stopped.get("exitProblem"):
                return stopped
            if attempt == 3 or stopped.get("exitProblem") not in {"offline", "refused"}:
                return stopped
            self.sleep(5)
        raise AssertionError("unreachable")

    def _wait_for(self, device: Device, want: str, predicate: Callable[[dict], bool],
                  sync_peer: Device | None = None, timeout: float | None = None) -> dict:
        deadline = self.clock() + (self.wait_timeout if timeout is None else timeout)
        while True:
            if sync_peer is not None: sync_peer.send("sync")
            device.send("sync")
            last = device.send("snapshot")
            if predicate(last): return last
            if self.clock() >= deadline:
                raise LabError(f"{device.name}: timed out waiting for {want} (phase {last.get('phase')}, error {last.get('lastError')})")
            self.sleep(min(self.poll, max(deadline - self.clock(), 0.0)))

    def run(self) -> Report:
        steps = [
            ("ready", "Owner-iPhone and Partner-iPhone ready in phonePushOnly mode", self.step_ready),
            ("clean", "Clean cloud state", self.step_clean),
            ("phone_create_and_share", "Owner-iPhone creates shared + private chapters and invites partner", self.step_phone_create_and_share),
            ("partner_receive", "Partner-iPhone receives shared chapter + previews + memory and 0 private chapter", self.step_partner_receive),
            ("owner_edit_and_q3_guard", "Partner rename of real title refused (Q3); owner renames and adds photo", self.step_owner_edit_and_q3_guard),
            ("owner_mac_reconcile", "Owner-Mac syncs private + preview + shared and reconcile keeps shared chapter", self.step_owner_mac_reconcile),
            ("phone_unshare_mac_keeps", "Owner-iPhone unshares; partner loses it; Owner-Mac keeps data and does not re-push", self.step_phone_unshare_mac_keeps),
            ("phone_delete_guard", "Owner-iPhone local photo delete never deletes Owner-Mac or moments-own photo", self.step_phone_delete_guard),
            ("reshare_offline_leave", "Re-share, Partner-iPhone offline memory + leave guard, then sync-first leave", self.step_reshare_offline_leave),
            ("rejoin_and_stop", "Partner rejoins; Owner-iPhone stops sharing; partner cleared, owner data intact", self.step_rejoin_and_stop),
            ("cleanup", "Wipe cloud zones", self.step_cleanup),
        ]
        failed = False
        for name, title, fn in steps:
            step = Step(name=name, title=title); self.report.steps.append(step)
            if failed and name != "cleanup": step.status = "skipped"; continue
            started = self.clock()
            try: step.detail, step.status = fn() or "", "passed"
            except (LabError, OSError) as error: step.status, step.detail, failed = "failed", str(error), True
            step.seconds = self.clock() - started
        return self.report

    def step_ready(self) -> str:
        owner_snap = self._wait_ready(self.owner_phone, expect_phone_push_only=True, expect_own_zone=True)
        partner_snap = self._wait_ready(self.partner_phone, expect_phone_push_only=True, expect_own_zone=False)
        return (f"{self.owner_phone.name} {owner_snap.get('phase')} (phonePushOnly=true), "
                f"{self.partner_phone.name} {partner_snap.get('phase')} (phonePushOnly=true)")

    def step_clean(self) -> str:
        for dev in (self.owner_phone, self.partner_phone): self._send_retrying(dev, "wipeCloud")
        for dev in (self.owner_phone, self.partner_phone):
            self._wait_for(dev, "notShared after wipe", lambda s: s.get("phase") == "notShared", timeout=min(60.0, self.wait_timeout))
        return "cleaned"

    def step_phone_create_and_share(self) -> str:
        owner = self._owner("phone")
        owner.send("phoneCreatePrivateChapter", trip="lab-phone-shared", name="Lab Phone Shared", photos="2", index="0", memory=self.owner_memory)
        snap = owner.send("phoneCreatePrivateChapter", trip="lab-phone-private", name="Lab Phone Private", photos="2", index="1")
        want_prev = {"lab-phone-shared-p0", "lab-phone-shared-p1", "lab-phone-private-p0", "lab-phone-private-p1"}
        self._req(want_prev.issubset(own_previews_cached(snap)), f"owner-phone: missing local previews after create: {sorted(want_prev - own_previews_cached(snap))}")
        invited = self._send_retrying(owner, "invite", account=self.partner_account, trips="lab-phone-shared")
        self.url = invited.get("url")
        self._req(bool(self.url), "owner-phone: invite returned no share url")
        self._req(invited.get("phase") in {"invited", "sharedOwner"}, f"owner-phone: unexpected phase {invited.get('phase')!r} after invite")
        shared_ids = invited.get("sharedTrips") or []
        self._req("lab-phone-shared" in shared_ids and "lab-phone-private" not in shared_ids, f"owner-phone: unexpected sharedTrips {shared_ids}")
        owner.send("sync")
        return "created 2 chapters with previews and invited partner to lab-phone-shared"

    def step_partner_receive(self) -> str:
        assert self.url
        owner = self._owner("phone")
        accepted = self._send_retrying(self.partner_phone, "accept", url=self.url)
        self._req(accepted.get("phase") == "sharedPartner", f"partner-phone: phase {accepted.get('phase')!r} after accept")
        self._wait_for(owner, "sharedOwner", lambda s: s.get("phase") == "sharedOwner", sync_peer=self.partner_phone)
        p_snap = self._wait_for(
            self.partner_phone, "receiving lab-phone-shared with 2 photos, previews, and memory",
            lambda s: ((t := trip(s, "lab-phone-shared")) is not None and len(t.get("photos") or []) == 2
                       and t.get("fromPartner") == 2 and t.get("partnerPreviews") == 2 and wrote(s, "lab-phone-shared-p0", self.owner_memory, mine=False)),
            sync_peer=owner,
        )
        self._req(trip(p_snap, "lab-phone-private") is None, "privacy leak: partner-phone received unshared lab-phone-private")
        return "partner received lab-phone-shared (2 photos + 2 previews + memory) and 0 private chapters"

    def step_owner_edit_and_q3_guard(self) -> str:
        owner = self._owner("phone")
        # Q3 (12-18): owner alone renames a shared chapter's real title; once PS-6 lands
        # partner private aliases in moments-own, extend to assert the alias never crosses.
        try:
            self.partner_phone.send("phoneRenameTrip", trip="lab-phone-shared", name=f"Partner Forbidden Rename {self.run_id}")
        except LabError:
            pass
        else:
            raise LabError("Q3 violation: partner-phone was allowed to rename shared chapter real title")
        self._req((trip(self.partner_phone.send("snapshot"), "lab-phone-shared") or {}).get("name") == "Lab Phone Shared",
                  "Q3 violation: partner-phone local real title mutated despite refusal")
        owner.send("phoneRenameTrip", trip="lab-phone-shared", name=self.renamed_title)
        owner.send("phoneAddMediaToTrip", trip="lab-phone-shared", photo="lab-phone-shared-p2")
        self._wait_for(
            self.partner_phone, "receiving renamed shared chapter and 3rd photo with preview",
            lambda s: ((t := trip(s, "lab-phone-shared")) is not None and t.get("name") == self.renamed_title
                       and "lab-phone-shared-p2" in (t.get("photos") or []) and len(t.get("photos") or []) == 3 and t.get("partnerPreviews") == 3),
            sync_peer=owner,
        )
        owner.send("sync")
        return "partner rename refused (Q3); owner rename + 3rd photo + preview reached partner"

    def step_owner_mac_reconcile(self) -> str:
        mac = self._owner("mac")
        self._wait_ready(mac, expect_phone_push_only=False, expect_own_zone=True)
        self._wait_for(
            mac, "syncing lab-phone-private and lab-phone-shared from moments-own + moments-shared",
            lambda s: (s.get("phase") == "sharedOwner" and "lab-phone-shared" in (s.get("sharedTrips") or [])
                       and "lab-phone-private" not in (s.get("sharedTrips") or []) and len(self._photos(s, "lab-phone-private")) == 2
                       and (trip(s, "lab-phone-shared") or {}).get("name") == self.renamed_title and len(self._photos(s, "lab-phone-shared")) == 3),
        )
        fetched = mac.send("fetchOwnPreview", photo="lab-phone-private-p0")
        self._req(bool(fetched.get("fetched")) and "lab-phone-private-p0" in own_previews_cached(fetched),
                  "owner-mac: failed to fetch phone-uploaded own preview lab-phone-private-p0")
        mac.send("sync"); self.sleep(self.direct_read_gap); self.partner_phone.send("sync")
        p_snap, m_snap = self.partner_phone.send("snapshot"), mac.send("snapshot")
        self._req("lab-phone-shared" in (m_snap.get("sharedTrips") or []), "owner-mac: reconcile dropped lab-phone-shared from owner sharedTrips")
        self._req(len(self._photos(p_snap, "lab-phone-shared")) == 3, "owner-mac: reconcile deleted lab-phone-shared from moments-shared")
        return "Owner-Mac pulled private + preview + shared and reconcile preserved lab-phone-shared"

    def step_phone_unshare_mac_keeps(self) -> str:
        owner = self._owner("phone")
        self._req("lab-phone-shared" not in (owner.send("unshareTrip", trip="lab-phone-shared").get("sharedTrips") or []),
                  "owner-phone: lab-phone-shared still in sharedTrips after unshare")
        self._wait_for(self.partner_phone, "removing unshared lab-phone-shared", lambda s: trip(s, "lab-phone-shared") is None, sync_peer=owner)
        o_snap = owner.send("snapshot")
        self._req(len(self._photos(o_snap, "lab-phone-shared")) == 3 and trip(o_snap, "lab-phone-private") is not None, "owner-phone: unshare deleted local chapter data")
        mac = self._owner("mac")
        self._wait_for(mac, "adopting unshared scope from moments-own", lambda s: "lab-phone-shared" not in (s.get("sharedTrips") or []))
        mac.send("sync"); self.sleep(self.direct_read_gap); self.partner_phone.send("sync")
        m_snap = mac.send("snapshot")
        self._req(len(self._photos(m_snap, "lab-phone-shared")) == 3 and trip(m_snap, "lab-phone-private") is not None, "owner-mac: unshare deleted local chapter data on Mac")
        self._req(trip(self.partner_phone.send("snapshot"), "lab-phone-shared") is None, "owner-mac: reconcile re-pushed unshared lab-phone-shared back to partner")
        return "unshared from partner; both owner devices kept data; Owner-Mac did not re-push"

    def step_phone_delete_guard(self) -> str:
        owner = self._owner("phone")
        after_del = owner.send("phoneLocalDeleteMedia", photo="lab-phone-private-p1")
        self._req("lab-phone-private-p1" not in self._photos(after_del, "lab-phone-private"), "owner-phone: phoneLocalDeleteMedia did not delete photo locally")
        owner.send("sync")
        mac = self._owner("mac")
        self.sleep(self.direct_read_gap); mac.send("sync")
        self._req("lab-phone-private-p1" in self._photos(mac.send("snapshot"), "lab-phone-private"),
                  "delete guard broken: phone local photo deletion propagated to Owner-Mac / moments-own")
        return "Owner-Mac and moments-own kept lab-phone-private-p1 intact"

    def step_reshare_offline_leave(self) -> str:
        owner = self._owner("phone")
        self._req("lab-phone-shared" in (owner.send("shareTrip", trip="lab-phone-shared").get("sharedTrips") or []), "owner-phone: failed to re-share lab-phone-shared")
        self._wait_for(self.partner_phone, "receiving re-shared lab-phone-shared", lambda s: len(self._photos(s, "lab-phone-shared")) == 3, sync_peer=owner)
        offline_note = f"Partner phone offline memory {self.run_id}"
        self.partner_phone.send("pretendOffline", offline="true")
        try:
            self.partner_phone.send("writeMemory", photo="lab-phone-shared-p0", text=offline_note)
            unsent = self.partner_phone.send("leavePrompt").get("unsent") or 0
            self._req(unsent >= 1, f"partner-phone: expected unsentChanges >= 1 while offline, got {unsent}")
            for sf in ("true", "false"):
                tried = self.partner_phone.send("leave", sendFirst=sf)
                self._req(tried.get("phase") == "sharedPartner" and tried.get("exitProblem") == "offline",
                          f"partner-phone: offline leave(sendFirst={sf}) was not refused (phase={tried.get('phase')}, exitProblem={tried.get('exitProblem')})")
        finally:
            self.partner_phone.send("pretendOffline", offline="false")
        left = self.partner_phone.send("leave", sendFirst="true")
        self._req(not left.get("exitProblem"), f"partner-phone: online leave(sendFirst=true) failed: {left.get('exitProblem')}")
        self._wait_for(self.partner_phone, "notShared with received data cleared after leave",
                       lambda s: s.get("phase") == "notShared" and trip(s, "lab-phone-shared") is None, timeout=min(120.0, self.wait_timeout))
        self._wait_for(owner, "receiving partner offline memory and seeing partner left",
                       lambda s: s.get("phase") in {"invited", "notShared"} and wrote(s, "lab-phone-shared-p0", offline_note, mine=False))
        return f"offline leave refused ({unsent} unsent); online sync-first leave delivered memory and cleared partner"

    def step_rejoin_and_stop(self) -> str:
        owner = self._owner("phone")
        url = self._send_retrying(owner, "invite", account=self.partner_account, trips="lab-phone-shared").get("url")
        self._req(bool(url), "owner-phone: re-invite returned no url")
        self._send_retrying(self.partner_phone, "accept", url=url)
        self._wait_for(owner, "sharedOwner after rejoin", lambda s: s.get("phase") == "sharedOwner", sync_peer=self.partner_phone)
        self._wait_for(self.partner_phone, "receiving lab-phone-shared after rejoin", lambda s: trip(s, "lab-phone-shared") is not None, sync_peer=owner)
        stopped = self._stop_sharing_retrying(owner)
        self._req(stopped.get("phase") == "notShared" and not stopped.get("exitProblem"),
                  f"owner-phone: stopSharing failed (phase={stopped.get('phase')}, exitProblem={stopped.get('exitProblem')})")
        self._wait_for(self.partner_phone, "clearing received data after owner stopSharing", lambda s: s.get("phase") == "notShared" and trip(s, "lab-phone-shared") is None)
        o_snap = owner.send("snapshot")
        self._req(own_zone_active(o_snap) and len(self._photos(o_snap, "lab-phone-shared")) == 3 and trip(o_snap, "lab-phone-private") is not None,
                  "owner-phone: stopSharing disturbed local chapters or own zone")
        mac = self._owner("mac")
        m_snap = self._wait_for(mac, "notShared after owner-phone stopSharing", lambda s: s.get("phase") == "notShared")
        self._req(own_zone_active(m_snap) and len(self._photos(m_snap, "lab-phone-shared")) == 3 and len(self._photos(m_snap, "lab-phone-private")) == 2,
                  "owner-mac: stopSharing disturbed Mac chapters or own zone")
        return "stopSharing destroyed moments-shared, cleared partner, kept both owner devices and moments-own intact"

    def step_cleanup(self) -> str:
        for dev in ([self.partner_phone, self.owner_phone] + ([self.owner_mac] if self.owner_mac is not None else [])):
            try:
                self._send_retrying(dev, "wipeCloud")
            except (LabError, OSError) as error:
                self.report.notes.append(f"cleanup on {dev.name}: {error}")
        return "cleaned"


# MARK: The test users


def run(cmd: list[str], *, check: bool = True, capture: bool = False, timeout: float | None = None,
        input_text: str | None = None, env: dict | None = None,
        errors: str | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, check=check, text=True, capture_output=capture, timeout=timeout,
                          input=input_text, env=env, errors=errors)


# What each test user may do in its own folder (and what it creates there):
# read, add and remove files and folders. Nobody else but the owner's own
# user may write there.
ACL_RIGHTS = ("list,add_file,search,add_subdirectory,delete_child,delete,readattr,writeattr,readextattr,"
              "writeextattr,readsecurity,file_inherit,directory_inherit")


@dataclass
class Lab:
    """The shared folder and the helper in each test user."""

    root: Path
    config: dict
    clock: Callable[[], float] = time.time
    sleep: Callable[[float], None] = time.sleep

    @classmethod
    def load(cls, root: Path, *, needs_account: bool = True) -> "Lab":
        """The config. Setting up the shared folder needs only the users;
        a run also needs the partner's sign-in name, which the owner side
        invites."""
        path = root / "config.json"
        if not path.exists():
            raise SystemExit(f"No config at {path}. Run: sharing_lab.py init")
        config = json.loads(path.read_text())
        # The partner's sign-in name and every report stay this user's.
        os.chmod(root, 0o700)
        os.chmod(path, 0o600)
        missing = []
        if needs_account and (config.get("partner", {}).get("account") or "APPLE-ACCOUNT").startswith("APPLE-ACCOUNT"):
            missing.append("partner.account")
        for role in ROLES:
            if not config.get(role, {}).get("user"):
                missing.append(f"{role}.user")
        if missing:
            raise SystemExit(f"Fill in {', '.join(missing)} in {path}")
        return cls(root=root, config=config)

    @property
    def shared(self) -> Path:
        return Path(self.config.get("shared") or DEFAULT_SHARED)

    def user(self, role: str) -> str:
        return self.config[role]["user"]

    def mailbox(self, role: str) -> Path:
        return self.shared / role

    def control(self, role: str) -> Path:
        return self.mailbox(role) / "control"

    @property
    def app(self) -> Path:
        return self.root / "build" / "Build" / "Products" / "Debug" / "Moments.app"

    # The shared folder

    def setup_shared(self, *, strict: bool = True) -> list[str]:
        """Makes the shared folder, owned by this user: the build and the
        helper readable by everyone and writable by this user only, each
        role's folder open to its test user only. A test user that does not
        exist yet is skipped (and named) unless `strict`: the folder can be
        made first, and the next run lets the user in. Refused in a test
        user, and when the folder belongs to someone else."""
        me = pwd.getpwuid(os.getuid()).pw_name
        if me in {self.user(role) for role in ROLES}:
            raise LabError(f"{me} is one of the lab's test users; run the lab from your own user")
        self.shared.mkdir(parents=True, exist_ok=True)
        owner = self.shared.stat().st_uid
        if owner != os.getuid():
            raise LabError(f"{self.shared} belongs to another user ({_user_name(owner)}); the lab needs it to be "
                           f"{me}'s. Remove it, then run setup again.")
        os.chmod(self.shared, 0o755)
        run(["chmod", "-N", str(self.shared)], check=False, capture=True)
        self.install_helper_script()
        skipped = []
        for role in ROLES:
            folder = self.mailbox(role)
            user = self.user(role)
            exists = run(["id", "-u", user], check=False, capture=True).returncode == 0
            if not exists:
                if strict:
                    raise LabError(f"{role}: there is no macOS user {user!r} on this Mac")
                skipped.append(user)
            for sub in (folder, folder / "inbox", folder / "outbox", folder / "control", folder / "logs"):
                sub.mkdir(parents=True, exist_ok=True)
                os.chmod(sub, 0o700)
                # Left alone when it is already right: between taking the
                # entries away and adding the test user's back, an app or
                # helper writing there (a run going on) would fail.
                if exists and self.only_grant(sub, user):
                    continue
                run(["chmod", "-N", str(sub)], check=False, capture=True)
                if not exists:
                    continue
                result = run(["chmod", "+a", f"user:{user} allow {ACL_RIGHTS}", str(sub)], check=False, capture=True)
                if result.returncode != 0:
                    raise LabError(f"{role}: could not let the macOS user {user!r} write to {sub}: "
                                   f"{(result.stderr or '').strip()}")
        return skipped

    @staticmethod
    def only_grant(folder: Path, user: str) -> bool:
        """Whether the folder's access list is exactly the test user's
        entry that setup gives it."""
        listing = run(["ls", "-led", str(folder)], check=False, capture=True).stdout or ""
        entries = [m.group(1).strip() for m in re.finditer(r"^\s*\d+: (.*)$", listing, re.MULTILINE)]
        if len(entries) != 1 or not entries[0].startswith(f"user:{user} allow "):
            return False
        return set(entries[0].split(" allow ", 1)[1].split(",")) == set(ACL_RIGHTS.split(","))

    def install_helper_script(self) -> None:
        """The helper beside the mailboxes, replaced in one step and only
        when it changed (a running helper restarts when it does)."""
        target = self.shared / "helper.sh"
        content = HELPER.read_bytes()
        if not target.exists() or target.read_bytes() != content:
            temp = self.shared / ".helper.sh.tmp"
            temp.write_bytes(content)
            os.chmod(temp, 0o644)
            temp.replace(target)
        os.chmod(target, 0o644)
        run(["chmod", "-N", str(target)], check=False, capture=True)

    def deploy(self) -> None:
        """Puts the build where both helpers copy it from."""
        if not self.app.exists():
            raise LabError(f"No build at {self.app}. Run: sharing_lab.py build")
        target = self.shared / "build.noindex" / "Moments.app"
        target.parent.mkdir(parents=True, exist_ok=True)
        os.chmod(target.parent, 0o755)
        if target.exists():
            shutil.rmtree(target)
        run(["ditto", str(self.app), str(target)])

    # The helpers

    def helper(self, role: str) -> dict | None:
        path = self.mailbox(role) / "helper.json"
        try:
            return json.loads(path.read_text())
        except (OSError, json.JSONDecodeError):
            return None

    def check_helper(self, role: str, *, fresh: float = 90.0, wait: float = 0.0) -> dict:
        """The helper's heartbeat: the test user is logged in and listening,
        and set aside for the lab. `wait` gives a helper just let in to its
        folder time for a beat."""
        deadline = self.clock() + wait
        beat = self.helper(role)
        while (not beat or self.clock() - float(beat.get("time", 0)) > fresh) and self.clock() < deadline:
            self.sleep(1)
            beat = self.helper(role)
        if not beat or self.clock() - float(beat.get("time", 0)) > fresh:
            raise LabError(f"{role}: the test user {self.user(role)!r} is not logged in, or its helper is not "
                           "installed (log in to that user once, then switch back)")
        if beat.get("user") != self.user(role):
            raise LabError(f"{role}: the helper runs as {beat.get('user')!r}, not {self.user(role)!r}")
        if "problem" not in beat:
            raise OlderHelper(f"{role}: the helper in {self.user(role)!r} is an older version; the next run "
                              "restarts it with the new one")
        if beat.get("problem"):
            raise LabError(f"{role}: the helper in {self.user(role)!r} will not run the lab: {beat['problem']}")
        return beat

    def app_pids(self, role: str) -> set[int]:
        """The Moments process IDs the helper's last beat saw in that test
        user (also when the app never answered)."""
        beat = self.helper(role) or {}
        return {int(part) for part in str(beat.get("pid") or "").split() if part.isdigit() and int(part) > 1}

    def app_gone(self, role: str) -> bool:
        """Whether the helper's last beat (at most 30 s old) saw no Moments
        running in that test user."""
        beat = self.helper(role)
        if not beat or self.clock() - float(beat.get("time", 0)) > 30:
            return False
        return not beat.get("pid")

    def collect_crashes(self, role: str, folder: Path, minutes: int) -> list[str]:
        """Moments' crash, hang and spin reports of the last minutes in that
        test user (only its helper can read them), into `folder` as
        `<role>-crash-<name>`. Returns the names."""
        logs = self.mailbox(role) / "logs"
        self.ask(role, "crashes", str(minutes), timeout=120)
        names = []
        for report in sorted(logs.glob("crash-*")):
            try:
                target = folder / f"{role}-{report.name}"
                shutil.copyfile(report, target)
                names.append(target.name)
            finally:
                report.unlink()
        return names

    def ask(self, role: str, request: str, argument: str = "", *, timeout: float = 120.0) -> str:
        """Leaves a request for the helper and waits for its answer. Each
        request has its own id, so a late answer to an earlier one is never
        taken for this one's."""
        control = self.control(role)
        name = f"{request}.{uuid.uuid4().hex[:12]}"
        done = control / f"{name}.done"
        temp = control / f".{name}.request.tmp"
        temp.write_text(argument)
        temp.rename(control / f"{name}.request")
        deadline = self.clock() + timeout
        while self.clock() < deadline:
            if done.exists():
                answer = done.read_text().strip()
                done.unlink()
                if not answer.splitlines() or answer.splitlines()[-1] != "ok":
                    raise LabError(f"{role} helper, {request}: {answer}")
                return answer
            self.sleep(1)
        raise LabError(f"{role} helper, {request}: no answer within {timeout:.0f} s")

    def renew_helper(self, role: str, *, timeout: float = 420.0) -> dict:
        """Restarts a helper installed before helpers updated themselves,
        with nobody in its user: it is asked, the way it understands, to
        start the build from the shared folder, and the build restarts it
        (SharingLab.restartHelperIfAsked) because the mailbox asks for that.
        launchd then starts the helper that is in the shared folder now."""
        marker = self.mailbox(role) / "restart-helper"
        control = self.control(role)
        marker.write_text("")
        temp = control / ".launch.request.tmp"
        temp.write_text("")
        temp.rename(control / "launch.request")
        deadline = self.clock() + timeout
        try:
            while self.clock() < deadline:
                beat = self.helper(role)
                if beat and "problem" in beat and self.clock() - float(beat.get("time", 0)) < 30:
                    return beat
                self.sleep(2)
        finally:
            for leftover in (marker, control / "launch.request", control / "launch.done"):
                if leftover.exists():
                    leftover.unlink()
        raise LabError(f"{role}: the older helper in {self.user(role)!r} did not restart within {timeout:.0f} s; "
                       "in that user, paste the install line again")

    def launch(self, role: str, *, phone_push_only: bool = False) -> None:
        """Moments from the build, from an empty library, listening."""
        self.ask(role, "launch", "phone" if phone_push_only else "", timeout=180)

    def reopen(self, role: str) -> None:
        """Quits Moments in that test user and starts it again with its
        library and sync state as they are."""
        self.ask(role, "reopen", timeout=180)

    def switch_profile(self, role: str, profile: str) -> None:
        """Switches a test user between saved 'phone' (-MomentsPhonePushOnly)
        and 'mac' lab profiles on the same Apple Account."""
        self.ask(role, "switch", profile, timeout=180)

    def keep_before_reopen(self, role: str, device: Device, number: int, minutes: int) -> None:
        """Before the app that missed a change is quit: its own log (it
        holds the diagnostics journal, which a new process starts empty)
        and its stall log, renamed so the reopened app writes new ones.
        `collect_before_reopen` takes them into the results."""
        logs = self.mailbox(role) / "logs"
        raw = logs / "app.log"
        raw.unlink(missing_ok=True)
        if device.listening():
            try:
                device.send("saveLog", wait=60, minutes=str(minutes))
            except LabError as error:
                (logs / f"app-before-reopen-{number}.log").write_text(f"log not saved before the reopen: {error}\n")
        for name in ("app", "stuck"):
            if (logs / f"{name}.log").exists():
                (logs / f"{name}.log").rename(logs / f"{name}-before-reopen-{number}.log")

    def collect_before_reopen(self, role: str, folder: Path) -> list[str]:
        """What `keep_before_reopen` kept, into `folder` as
        `<role>-app-before-reopen-<n>.log` and
        `<role>-stuck-before-reopen-<n>.log`; the shared folder's copies go."""
        names = []
        logs = self.mailbox(role) / "logs"
        for raw in sorted(logs.glob("*-before-reopen-*.log")) if logs.is_dir() else []:
            target = folder / f"{role}-{raw.name}"
            shutil.copyfile(raw, target)
            raw.unlink()
            names.append(target.name)
        return names

    def collect_logs(self, role: str, folder: Path, minutes: int, device: Device | None = None) -> None:
        """The app's own log: the app saves it if it still listens (macOS
        lets a process read its own log), otherwise the helper tries. The
        raw copy in the shared folder is removed once it is in `folder`."""
        raw = self.mailbox(role) / "logs" / "app.log"
        if raw.exists():
            raw.unlink()
        saved = False
        if device is not None and device.listening():
            try:
                device.send("saveLog", wait=60, minutes=str(minutes))
                saved = raw.exists()
            except LabError:
                saved = False
        if not saved:
            self.ask(role, "logs", str(minutes), timeout=600)
        try:
            shutil.copyfile(raw, folder / f"{role}-app.log")
        finally:
            if raw.exists():
                raw.unlink()

    def collect_system_log(self, role: str, folder: Path, since: str, pids: Iterable[int] = (),
                           other_pids: Iterable[int] = ()) -> None:
        """What macOS logged for the lab's app in that test user since
        `since` (local time, "YYYY-MM-DD HH:MM:SS"), read by this user: the
        test user may not read the system log, and an app that never started
        listening cannot save its own. Into `folder` as `<role>-system.log`.
        Reading it needs an administrator; otherwise the file says why.

        The log names a program by the first path it saw that build at, so
        both test users' copies show under one of their paths: this app's
        lines are picked by its process IDs (`pids`, from its answers and its
        helper's beats). An app with none known is looked for under both lab
        paths, leaving out the other app's (`other_pids`), and the file says
        the other app's lines may still be in it."""
        target = folder / f"{role}-system.log"
        homes = []
        for each in ROLES:
            user = self.user(each)
            if not re.fullmatch(r"[A-Za-z0-9._-]+", user):
                target.write_text(f"not read: unexpected user name {user!r}\n")
                return
            try:
                homes.append(pwd.getpwnam(user).pw_dir)
            except KeyError:
                homes.append(f"/Users/{user}")
        def listed(values: Iterable[int]) -> str:
            return "{" + ", ".join(str(value) for value in sorted({int(v) for v in values if int(v) > 1})) + "}"
        if any(int(pid) > 1 for pid in pids):
            header = ""
            # By name too: a process ID of a Moments that quit can be reused.
            predicate = f'process == "Moments" AND processIdentifier IN {listed(pids)}'
        else:
            header = ("# This app's process ID is not known, so these are the lines of both lab apps (macOS "
                      "shows one build under one path), less the other app's known ones; the other app's may "
                      "still be in here.\n")
            predicate = "(" + " OR ".join(f'processImagePath BEGINSWITH "{home}/MomentsLab.noindex/Moments.app/"'
                                          for home in homes) + ")"
            if any(int(pid) > 1 for pid in other_pids):
                predicate += f" AND NOT processIdentifier IN {listed(other_pids)}"
        command = ["/usr/bin/log", "show", "--start", since, "--info", "--style", "compact",
                   "--predicate", predicate]
        try:
            result = run(command, check=False, capture=True, timeout=300, errors="replace")
            target.write_text(header + result.stdout + result.stderr)
        except subprocess.TimeoutExpired as error:
            partial = error.stdout or ""
            if isinstance(partial, bytes):
                partial = partial.decode(errors="replace")
            target.write_text(header + partial + f"\nlog show stopped after {error.timeout:.0f} s\n")
        except (OSError, subprocess.SubprocessError) as error:
            target.write_text(f"log show failed: {error}\n")

    def collect_pushes(self, folder: Path, since: str) -> dict[str, int | None]:
        """The pushes for Moments that reached each test user since `since`,
        as each user's usernoted logged them, into `folder` as `pushes.log`.
        The sync engine fetches the other Mac's changes when a push comes
        (and once when it first starts), so this says why one did not
        fetch. Returns
        how many came per role, None where that could not be read."""
        roles_by_uid: dict[int, str] = {}
        for role in ROLES:
            try:
                roles_by_uid[pwd.getpwnam(self.user(role)).pw_uid] = role
            except KeyError:
                continue
        # usernoted runs once per logged-in user and keeps running.
        # Wide, so a long path is never cut; "(usernoted)" when ps may not
        # read its arguments.
        listing = run(["/bin/ps", "-axww", "-o", "pid=,uid=,comm="], check=False, capture=True, timeout=30,
                      errors="replace")
        roles_by_pid: dict[int, str] = {}
        for line in listing.stdout.splitlines():
            parts = line.split(None, 2)
            if (len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit()
                    and os.path.basename(parts[2].strip().strip("()")) == "usernoted"
                    and int(parts[1]) in roles_by_uid):
                roles_by_pid[int(parts[0])] = roles_by_uid[int(parts[1])]
        command = ["/usr/bin/log", "show", "--start", since, "--style", "compact", "--predicate",
                   'process == "usernoted" AND eventMessage CONTAINS "momentsphotomemory"']
        result = run(command, check=False, capture=True, timeout=300, errors="replace")
        # A role whose usernoted is not found, or a log that could not be
        # read, is unknown rather than pushless.
        found = set(roles_by_pid.values()) if result.returncode == 0 else set()
        counts: dict[str, int | None] = {role: (0 if role in found else None) for role in ROLES}
        kept = []
        for line in result.stdout.splitlines():
            # Only the one-line events of the lab users (not a push's payload).
            match = re.match(r"\S+ \S+ \S+\s+usernoted\[(\d+):", line)
            role = roles_by_pid.get(int(match.group(1))) if match else None
            if role is None:
                continue
            kept.append(f"{role}: {line}\n")
            if "Received push from topic" in line and counts[role] is not None:
                counts[role] += 1
        (folder / "pushes.log").write_text("".join(kept) + result.stderr)
        return counts

    def collect_stuck(self, role: str, folder: Path) -> str | None:
        """Where the app's main thread was when it stopped answering for 3 s
        (the app writes it, see StuckWatchdog), into `folder` as
        `<role>-stuck.log`. Returns the name, or None when it never stuck.
        The shared folder's copy goes once it is in `folder`."""
        raw = self.mailbox(role) / "logs" / "stuck.log"
        if not raw.exists():
            return None
        target = folder / f"{role}-stuck.log"
        shutil.copyfile(raw, target)
        raw.unlink()
        return target.name

    def stop(self, role: str) -> None:
        self.ask(role, "quit", timeout=60)


def build_command(repo: Path, derived: Path, team: str | None) -> list[str]:
    """A development-signed debug build with the iCloud entitlement, so the
    app talks to CloudKit's development environment."""
    cmd = [
        "xcodebuild", "-project", str(repo / "macos" / "Moments.xcodeproj"), "-scheme", "Moments",
        "-configuration", "Debug", "-destination", "platform=macOS", "-derivedDataPath", str(derived),
        "-allowProvisioningUpdates",
        "MOMENTS_ENTITLEMENTS=Config/Moments.entitlements", "MOMENTS_HARDENED_RUNTIME=YES",
        "MOMENTS_APS_ENVIRONMENT=development",
        "CODE_SIGNING_ALLOWED=YES", "CODE_SIGNING_REQUIRED=YES", "CODE_SIGN_IDENTITY=Apple Development",
        "CODE_SIGN_STYLE=Automatic",
    ]
    if team:
        cmd.append(f"DEVELOPMENT_TEAM={team}")
    cmd.append("build")
    return cmd


# MARK: Commands


def _user_name(uid: int) -> str:
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return str(uid)


def cmd_init(args) -> None:
    root = args.root
    root.mkdir(parents=True, exist_ok=True)
    os.chmod(root, 0o700)
    path = root / "config.json"
    if path.exists():
        print(f"{path} exists; left as it is")
        return
    path.touch(mode=0o600)
    path.write_text(json.dumps(CONFIG_TEMPLATE, indent=2) + "\n")
    print(f"Wrote {path}. Fill in owner.user and partner.user (the macOS users set aside for the lab), "
          "partner.account (the email or phone number the partner's Apple Account signs in with) and team. "
          "Then run: sharing_lab.py setup")


def cmd_setup(args) -> int:
    lab = Lab.load(args.root, needs_account=False)
    try:
        skipped = lab.setup_shared(strict=False)
    except (LabError, OSError, subprocess.SubprocessError) as error:
        print(f"Setup failed: {error}", file=sys.stderr)
        return 1
    print(f"Lab folder ready at {lab.shared}. In each test user, open Terminal and paste:")
    for role in ROLES:
        print(f"  {lab.user(role)}:  bash {lab.shared}/helper.sh install {role}")
    if skipped:
        print(f"Not on this Mac yet: {', '.join(skipped)}. Run setup again once they exist "
              "(each run also does it).")
    return 0


def cmd_status(args) -> int:
    lab = Lab.load(args.root, needs_account=False)
    try:
        lab.setup_shared(strict=False)
    except (LabError, OSError, subprocess.SubprocessError) as error:
        print(f"Setup failed: {error}", file=sys.stderr)
        return 1
    ready = True
    for role in ROLES:
        try:
            beat = lab.check_helper(role)
            print(f"{role}: {lab.user(role)} logged in, helper listening"
                  + (f", Moments running (pid {beat['pid']})" if beat.get("pid") else ""))
        except LabError as error:
            ready = False
            print(error)
    return 0 if ready else 1


def cmd_crashes(args) -> int:
    """Fetches Moments' crash reports of the last minutes from both test
    users, for a run whose apps went away (runs from now on collect them
    by themselves)."""
    lab = Lab.load(args.root, needs_account=False)
    lab.install_helper_script()
    redactor = Redactor((lab.config.get("partner") or {}).get("account") or "")
    out = lab.root / "results" / f"crashes-{_dt.datetime.now().strftime('%Y%m%d-%H%M%S')}"
    out.mkdir(parents=True, exist_ok=True)
    failed = False
    for role in ROLES:
        names: list[str] = []
        for attempt in range(3):
            try:
                names = lab.collect_crashes(role, out, args.minutes)
                break
            except LabError as error:
                # A helper still on the version before this request
                # restarts itself with the new one within seconds.
                if "unknown request" in str(error) and attempt < 2:
                    lab.sleep(10)
                    continue
                print(redactor.text(str(error)), file=sys.stderr)
                failed = True
                break
        print(f"{role}: {len(names)} report(s)" + (f": {', '.join(names)}" if names else ""))
    redactor.folder(out)
    copy_to = lab.config.get("results_copy")
    if copy_to:
        shutil.copytree(out, Path(copy_to).expanduser() / out.name, dirs_exist_ok=True)
    print(f"Saved in {out}")
    return 1 if failed else 0


def cmd_build(args) -> None:
    lab = Lab.load(args.root)
    run(["xcodegen", "generate", "--spec", str(args.repo / "macos" / "project.yml")])
    derived = lab.root / "build"
    run(build_command(args.repo, derived, args.team or lab.config.get("team")))
    entitlements = run(["codesign", "-d", "--entitlements", ":-", str(lab.app)], capture=True, check=False).stdout
    if "icloud-container-identifiers" not in entitlements:
        raise SystemExit("The build has no iCloud entitlement; check signing (Local.xcconfig / Xcode account).")
    print(f"Built {lab.app}")


def cmd_stop(args) -> None:
    lab = Lab.load(args.root)
    for role in ROLES:
        try:
            lab.stop(role)
        except LabError as error:
            print(error)


def cmd_scenario(args) -> int:
    lab = Lab.load(args.root)
    return run_scenario(lab, args, launch=False)


def cmd_run(args) -> int:
    lab = Lab.load(args.root)
    if not args.no_build:
        cmd_build(args)
    return run_scenario(lab, args, launch=True)


ROLES = ("owner", "partner")
SETUP_TITLE = "Test users logged in, app started and listening / 测试用户在线、App 启动并开始听命令"


def prepare(lab, devices: dict[str, Device], *, launch: bool, phone_push_only: bool = False) -> str:
    """Gets both apps listening. With `launch`, the build goes to the shared
    folder and each test user's helper starts it from an empty library with
    an empty mailbox; without it, the apps already running are asked for a
    ping (their hello stays)."""
    hellos = {}
    if launch:
        lab.setup_shared()
        older = []
        for role in ROLES:
            try:
                lab.check_helper(role, wait=15)
            except OlderHelper:
                older.append(role)
        lab.deploy()
        for role in older:
            lab.renew_helper(role)
            lab.check_helper(role)
        for role in ROLES:
            devices[role].reset()
            if phone_push_only:
                lab.launch(role, phone_push_only=True)
            else:
                lab.launch(role)
        for role in ROLES:
            hellos[role] = devices[role].wait_hello(timeout=180)
            if phone_push_only and hellos[role].get("phonePushOnly") is not True:
                # A helper that just replaced itself may have answered the first
                # launch before restarting; retry once so -MomentsPhonePushOnly applies.
                lab.sleep(4)
                devices[role].reset()
                lab.launch(role, phone_push_only=True)
                hellos[role] = devices[role].wait_hello(timeout=180)
    else:
        for role in ROLES:
            devices[role].read_hello()  # raises if the app refused the lab
            devices[role].clear()
            hellos[role] = devices[role].send("ping")
    return ", ".join(f"{role} {hellos[role].get('phase')}" for role in ROLES)


def write_results(lab, report: Report, devices: dict[str, Device], redactor: Redactor, *,
                  log_minutes: int | None) -> Path:
    """The report, the transcript and (after a launch) each app's log, with
    the partner's sign-in name taken out of all of them, also copied to
    `results_copy` when set."""
    out = lab.root / "results" / report.run_id
    out.mkdir(parents=True, exist_ok=True)
    # The system log from a minute before the run, so the launch is in it
    # however long the other collections take.
    since = (_dt.datetime.fromisoformat(report.started) - _dt.timedelta(minutes=1)).strftime("%Y-%m-%d %H:%M:%S")
    if log_minutes is not None:
        for role in ROLES:
            try:
                names = lab.collect_crashes(role, out, log_minutes)
            except (LabError, subprocess.SubprocessError, OSError, SystemExit) as error:
                report.notes.append(f"{role}: crash reports could not be collected: {error}")
                names = []
            if names:
                report.notes.append(f"{role}: Moments crashed or hung during the run: {', '.join(names)}")
            try:
                stuck = lab.collect_stuck(role, out)
            except OSError as error:
                report.notes.append(f"{role}: the main thread's stall log could not be collected: {error}")
                stuck = None
            if stuck:
                report.notes.append(f"{role}: the app's main thread stopped answering for over 3 s; where it "
                                    f"was is in {stuck}")
        try:
            counts = lab.collect_pushes(out, since)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            report.notes.append(f"The pushes could not be read: {error}")
        else:
            report.notes.append("Pushes that reached each test user during the run (pushes.log): "
                                + ", ".join(f"{role} {'unknown' if counts[role] is None else counts[role]}"
                                            for role in ROLES))
            for role in ROLES:
                if counts[role] is None:
                    report.notes.append(f"{role}: the pushes could not be read (no usernoted found for that "
                                        "test user, or the system log could not be read; see pushes.log)")
                elif counts[role] == 0 and report.steps and report.steps[0].status == "passed":
                    report.notes.append(f"{role}: no push came, so that Mac's sync engine fetched the other "
                                        "Mac's changes only when it first started (sending or accepting the "
                                        "invitation). Pushes to the test users took from 3 s to over 15 "
                                        "minutes (12-06).")
    # Kept by any run that reopened an app, with or without a launch, so
    # none stays in the shared folder or is taken for a later run's.
    for role in ROLES:
        try:
            kept = lab.collect_before_reopen(role, out)
        except OSError as error:
            report.notes.append(f"{role}: the logs kept before a reopen could not be collected: {error}")
            kept = []
        stalls = [name for name in kept if "-stuck-" in name]
        if stalls:
            report.notes.append(f"{role}: before a reopen, the app's main thread had stopped answering for "
                                f"over 3 s; see {', '.join(stalls)}")
    (out / "report.json").write_text(json.dumps(report.to_json(), indent=2, ensure_ascii=False) + "\n")
    (out / "summary.md").write_text(report.to_markdown())
    if report.rounds:
        (out / "rounds.json").write_text(json.dumps(report.rounds, indent=1, ensure_ascii=False) + "\n")
    (out / "transcript.json").write_text(json.dumps({role: devices[role].transcript for role in ROLES},
                                                    indent=2, ensure_ascii=False) + "\n")
    if log_minutes is not None:
        for role in ROLES:
            try:
                lab.collect_logs(role, out, log_minutes, devices[role])
            except (LabError, subprocess.SubprocessError, OSError, SystemExit) as error:
                (out / f"{role}-app.log").write_text(f"log collection failed: {error}\n")
            try:
                other = "partner" if role == "owner" else "owner"
                lab.collect_system_log(role, out, since, devices[role].pids | lab.app_pids(role),
                                       devices[other].pids | lab.app_pids(other))
            except (OSError, ValueError) as error:
                (out / f"{role}-system.log").write_text(f"log collection failed: {error}\n")
    redactor.folder(out)
    copy_to = lab.config.get("results_copy")
    if copy_to:
        shutil.copytree(out, Path(copy_to).expanduser() / report.run_id, dirs_exist_ok=True)
    return out


def run_scenario(lab, args, *, launch: bool, poll: float = 0.25, step_poll: float = 3.0) -> int:
    """Gets the apps listening, runs the scenario and writes the report.
    Whatever fails, a report is written and (after a launch) both apps are
    quit, so nothing runs on all night."""
    started = time.monotonic()
    account = lab.config["partner"]["account"]
    redactor = Redactor(account)
    devices = {role: Device(role, lab.mailbox(role), poll=poll) for role in ROLES}
    for role, device in devices.items():
        device.gone = lambda role=role: lab.app_gone(role)
    reopens = [0]

    def reopen(device: Device) -> None:
        start_again(device, "reopen", lab.reopen)

    def start_empty(device: Device) -> None:
        start_again(device, "launch", lab.launch)

    def start_again(device: Device, op: str, start: Callable[[str], None]) -> None:
        reopens[0] += 1
        minutes = int((time.monotonic() - started) / 60) + 5
        try:
            lab.keep_before_reopen(device.name, device, reopens[0], minutes)
        except OSError as error:
            scenario.report.notes.append(f"{device.name}: its log before reopen {reopens[0]} was not kept: {error}")
        device.reset()
        # In the transcript as a command of its own: the restore and
        # offline steps reopen an app on purpose, which the notes leave out.
        began = time.monotonic()
        try:
            start(device.name)
            device.wait_hello(timeout=180)
        except (LabError, OSError) as error:
            device.transcript.append({"op": op, "args": {}, "ok": False, "error": str(error),
                                      "seconds": round(time.monotonic() - began, 1)})
            raise
        device.transcript.append({"op": op, "args": {}, "ok": True, "error": None,
                                  "seconds": round(time.monotonic() - began, 1)})

    def switch_owner(profile: str) -> Device:
        reopens[0] += 1
        owner_dev, began = devices["owner"], time.monotonic()
        try: lab.keep_before_reopen("owner", owner_dev, reopens[0], int((began - started) / 60) + 5)
        except OSError as error: scenario.report.notes.append(f"owner: its log before switch to {profile} was not kept: {error}")
        owner_dev.reset()
        try:
            lab.switch_profile("owner", profile)
            owner_dev.wait_hello(timeout=180)
        except (LabError, OSError) as error:
            owner_dev.transcript.append({"op": "switch", "args": {"profile": profile}, "ok": False, "error": str(error), "seconds": round(time.monotonic() - began, 1)})
            raise
        owner_dev.transcript.append({"op": "switch", "args": {"profile": profile}, "ok": True, "error": None, "seconds": round(time.monotonic() - began, 1)})
        return owner_dev

    selected_scenario = getattr(args, "scenario", "two-person")
    phone_push_only = selected_scenario == PhoneShareScenario.name
    if selected_scenario == OwnZoneMacIPhoneScenario.name:
        iphone_mailbox = Path(getattr(args, "iphone_mailbox", None) or (Path(lab.config["shared"]) / "iphone"))
        iphone = Device("iphone", iphone_mailbox, poll=poll)
        scenario = OwnZoneMacIPhoneScenario(
            devices["owner"],
            iphone,
            partner=devices["partner"],
            partner_account=account,
            wait_timeout=args.wait,
            poll=step_poll,
        )
    elif selected_scenario == CoupleRitualsScenario.name:
        scenario = CoupleRitualsScenario(
            devices["owner"],
            devices["partner"],
            account,
            wait_timeout=args.wait,
            poll=step_poll,
        )
    elif selected_scenario == DailyCircleScenario.name:
        scenario = DailyCircleScenario(
            devices["owner"],
            devices["partner"],
            account,
            wait_timeout=args.wait,
            poll=step_poll,
        )
    elif selected_scenario == VoiceMemoriesScenario.name:
        scenario = VoiceMemoriesScenario(
            devices["owner"],
            devices["partner"],
            account,
            wait_timeout=args.wait,
            poll=step_poll,
        )
    elif selected_scenario == PhoneShareScenario.name:
        mac_mailbox = getattr(args, "owner_mac_mailbox", None)
        owner_mac = Device("owner-mac", Path(mac_mailbox), poll=poll) if mac_mailbox else None
        scenario = PhoneShareScenario(devices["owner"], devices["partner"], account, owner_mac=owner_mac,
                                      switch_owner=None if owner_mac is not None else switch_owner,
                                      wait_timeout=args.wait, poll=step_poll)
    else:
        kind = {one.name: one for one in (InviteLinkScenario, FriendGateScenario, FriendDeleteScenario,
                                          FriendLinkScenario, FriendTapScenario, *FRIEND_CASES, *FRIEND_ENDS, *FRIEND_NEXT)}.get(selected_scenario, Scenario)
        scenario = kind(devices["owner"], devices["partner"], account, wait_timeout=args.wait, poll=step_poll,
                        push_wait=args.push_wait, reopen=reopen,
                        # `scenario` runs against the apps already listening.
                        start_empty=start_empty if launch else None)
        if isinstance(scenario, FriendGateScenario):
            scenario.joins, scenario.requests_order = args.friend_joins, args.requests_order
            scenario.outsider_accept = "true" if args.outsider_accept == "yes" else "invited"
        if isinstance(scenario, FriendTapScenario) and launch:
            scenario.helper = lambda role, request, argument: lab.ask(role, request, argument, timeout=180)
    report = scenario.report
    setup = Step(name="setup", title=SETUP_TITLE)
    report.steps.append(setup)
    out = None
    try:
        try:
            setup.detail = prepare(lab, devices, launch=launch, phone_push_only=phone_push_only)
            setup.status = "passed"
        except (LabError, subprocess.SubprocessError, OSError, SystemExit) as error:
            setup.status = "failed"
            setup.detail = str(error)
        setup.seconds = time.monotonic() - started
        if setup.status == "passed":
            scenario.run()
    finally:
        minutes = int((time.monotonic() - started) / 60) + 5
        try:
            redactor.add(getattr(scenario, "owner_id", ""))
            out = write_results(lab, report, devices, redactor, log_minutes=minutes if launch else None)
        finally:
            if launch and not getattr(args, "keep_running", False):
                for role in ROLES:
                    try:
                        lab.stop(role)
                    except (LabError, subprocess.SubprocessError, OSError, SystemExit) as error:
                        print(redactor.text(f"stopping {role}: {error}"), file=sys.stderr)
            # The commands (the invite names the partner's account) do not
            # stay in the shared folder.
            for role in ROLES:
                try:
                    devices[role].clear()
                except OSError:
                    pass
    print(redactor.text(report.to_markdown()))
    print(f"Report: {out}")
    return 0 if report.passed else 1


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT, help="lab folder (config, builds, results)")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("init", help="write a config template").set_defaults(func=cmd_init)
    sub.add_parser("setup", help="make the shared folder and print the helper install lines").set_defaults(func=cmd_setup)
    sub.add_parser("status", help="are both test users logged in with their helper?").set_defaults(func=cmd_status)
    for name, func, help_text in (("build", cmd_build, "development-signed debug build"),
                                  ("run", cmd_run, "build, start both apps and run the scenario"),
                                  ("scenario", cmd_scenario, "run the scenario against apps already listening")):
        p = sub.add_parser(name, help=help_text)
        p.add_argument("--repo", type=Path, default=REPO)
        p.add_argument("--team", default=None)
        p.add_argument("--wait", type=float, default=300.0, help="seconds each step waits for the other side")
        p.add_argument("--push-wait", type=float, default=0.0,
                       help="seconds a step waits before it reopens the app that should have the change (it then "
                            "waits --wait again); 0, the default, never reopens: a reopened test user's app did not "
                            "fetch at launch (12-06)")
        p.add_argument("--no-build", action="store_true")
        p.add_argument("--keep-running", action="store_true", help="leave both apps running afterwards")
        p.add_argument("--scenario",
                       choices=("two-person", OwnZoneMacIPhoneScenario.name, CoupleRitualsScenario.name,
                                DailyCircleScenario.name, VoiceMemoriesScenario.name, PhoneShareScenario.name,
                                InviteLinkScenario.name, FriendGateScenario.name, FriendDeleteScenario.name,
                                FriendLinkScenario.name, FriendTapScenario.name, *(one.name for one in (*FRIEND_CASES, *FRIEND_ENDS, *FRIEND_NEXT))),
                       default="two-person",
                       help="which lab scenario to run (default: two-person)")
        p.add_argument("--friend-joins", choices=("invite", "ask"), default="invite",
                       help="friend-gate, -delete, -caption, -many: the friend gets in by an invitation to an "
                            "address, or by asking and being approved")
        p.add_argument("--requests-order", choices=("fetched", "saved", "unsaved"), default="fetched",
                       help="which copy of the share is told that people may ask to join")
        p.add_argument("--outsider-accept", choices=("yes", "no"), default="yes",
                       help="friend-link, -tap: whether somebody who is not in also tries to accept; no if that ends the app")
        p.add_argument("--iphone-mailbox", default=None,
                       help="mailbox folder for the same-account iPhone device in own-zone-mac-iphone")
        p.add_argument("--owner-mac-mailbox", default=None,
                       help="optional separate mailbox folder for Owner-Mac in phone-share")
        p.set_defaults(func=func)
    sub.add_parser("stop", help="quit Moments in both test users").set_defaults(func=cmd_stop)
    p = sub.add_parser("crashes", help="fetch Moments' crash reports from both test users")
    p.add_argument("--minutes", type=int, default=60, help="reports of the last this many minutes")
    p.set_defaults(func=cmd_crashes)
    args = parser.parse_args(argv)
    if args.command in {"build", "run", "scenario"}:
        stay_awake(sys.argv if argv is None else [sys.argv[0], *argv])
    result = args.func(args)
    return result if isinstance(result, int) else 0


def stay_awake(argv: list[str], *, execv: Callable = os.execvp, which: Callable = shutil.which) -> None:
    """Runs the rest under `caffeinate`, so the Mac does not sleep during a
    night run (on power, with the lid open; a closed MacBook still sleeps).
    Once only: the inner run sees MOMENTS_LAB_AWAKE."""
    if os.environ.get("MOMENTS_LAB_AWAKE") or sys.platform != "darwin" or not which("caffeinate"):
        return
    os.environ["MOMENTS_LAB_AWAKE"] = "1"
    execv("caffeinate", ["caffeinate", "-ims", sys.executable, str(Path(argv[0]).resolve()), *argv[1:]])


if __name__ == "__main__":
    sys.exit(main())
