#!/usr/bin/env python3
"""Does a picture saved to Apple Photos keep its marks on a second device?
(docs/sharing-lab.md, "Pictures through iCloud Photos")

  photos_probe.py setup --first USER --second USER   build, make the folders
  photos_probe.py status
  photos_probe.py run       saves pictures, waits, compares; can be repeated,
                            for example once the picture has been edited
  photos_probe.py remove    the shared folder

Two macOS users set aside for tests, signed in to ONE test account with
iCloud Photos on, each run Photos Probe.app (scripts/photos_probe.swift). It
stops at the first picture it did not make. Never a user of the owner's own
account: `setup` refuses the lab's owner side.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import pwd
import random
import shutil
import subprocess
import time
import uuid
from pathlib import Path

SHARED = Path("/Users/Shared/MomentsPhotosProbe")
ROOT = Path.home() / "Moments-Builds.noindex" / "photos-probe"
LAB_CONFIG = Path.home() / "Moments-Builds.noindex" / "sharing-lab" / "config.json"
SOURCE = Path(__file__).resolve().with_name("photos_probe.swift")
SIDES = ("first", "second")
ORIGINAL, FULL_SIZE, ADJUSTMENT = 1, 5, 7  # PHAssetResourceType
RIGHTS = ("list,add_file,search,delete_child,delete,readattr,writeattr,readextattr,writeextattr,readsecurity,"
          "file_inherit,directory_inherit")


class ProbeError(Exception):
    pass


# What the answers mean. No files, no waiting: tests/test_photos_probe.py.

def other(side: str) -> str:
    return SIDES[1 - SIDES.index(side)]


def looks(state: dict, picture: dict) -> list[dict]:
    return state.get("seen", {}).get(picture["key"], [])


def edited(look: dict) -> bool:
    return any(one["type"] in (FULL_SIZE, ADJUSTMENT) for one in look["resources"])


def import_name(look: dict) -> str | None:
    """The name Moments' import reads (`PhotoKitAssetSource.originalFilename`)."""
    for wanted in (ORIGINAL, FULL_SIZE):
        for one in look["resources"]:
            if one["type"] == wanted:
                return one["name"]
    return look["resources"][0]["name"] if look["resources"] else None


def named(look: dict, picture: dict) -> bool | None:
    """None while Photos tells no file at all: that is no other name."""
    name = import_name(look)
    return None if not name else name == picture["name"]


def compare(picture: dict, here: list[dict], there: list[dict], *, there_from: float | None) -> dict:
    """One set of looks each at the picture: on the side that saved it
    (`here`) and on the other. Each answer is True, False or None: not known."""
    out: dict = {"picture": picture["label"], "from": picture["side"]}
    if not there:
        return out | {"arrived": False, "name": None, "name at first sight": None, "mark": None, "cloud ID": None}
    first, last, own = there[0], there[-1]["look"], here[-1]["look"] if here else {}
    out["arrived"] = True
    out["name"] = named(last, picture)
    # Seen already in the program's first look: who knows for how long.
    fresh = there_from is not None and first["at"] > there_from
    out["name at first sight"] = named(first["look"], picture) if fresh else None
    out["mark"] = last.get("marked")
    ids = own.get("cloud"), last.get("cloud")
    out["cloud ID"] = ids[0] == ids[1] if all(ids) else None
    known = [one["look"]["cloud"] for one in here if one["look"].get("cloud")]
    # Moments keeps the ID it reads right after saving.
    out["the saver's cloud ID stayed"] = len(set(known)) == 1 if known else None
    out["cloud ID at first sight"] = first["look"]["cloud"] == ids[0] if fresh and ids[0] and first["look"].get("cloud") else None
    if max(own.get("copies", 0), last["copies"]) > 1:
        out["name"] = None
        out["note"] = "more than one picture of this size: nothing can be said"
        out["cloud ID"] = out["mark"] = None
    return out


JUDGED = ("name", "name at first sight", "mark", "cloud ID")


def summary(title: str, rows: list[dict]) -> str:
    """One line per kind of mark. A single loss is a loss; what is not
    known never counts as kept."""
    said = []
    for what in JUDGED:
        values = [row.get(what) for row in rows]
        said.append(f"{what} " + ("LOST" if False in values else "KEPT" if values and None not in values else "UNCLEAR"))
    return f"FACTS {title}: " + ", ".join(said)


def plain_rows(pictures: list[dict], states: dict[str, dict]) -> list[dict]:
    rows = []
    for picture in pictures:
        cut = [[one for one in looks(states[side], picture) if not edited(one["look"])] for side in (picture["side"], other(picture["side"]))]
        rows.append(compare(picture, *cut, there_from=states[other(picture["side"])].get("firstLook")))
    return rows


def edit_rows(pictures: list[dict], states: dict[str, dict]) -> list[dict]:
    """Pictures both sides show as edited; `at first sight` is the first look at the edit."""
    rows = []
    for picture in pictures:
        cut = [[one for one in looks(states[side], picture) if edited(one["look"])] for side in (picture["side"], other(picture["side"]))]
        if not all(cut):
            continue
        for near, far in ((0, 1), (1, 0)):
            side = (picture["side"], other(picture["side"]))[far]
            row = compare(picture, cut[near], cut[far], there_from=states[side].get("firstLook"))
            before = [one["look"]["cloud"] for one in looks(states[side], picture) if not edited(one["look"]) and one["look"].get("cloud")]
            after = cut[far][-1]["look"].get("cloud")
            row["read on"] = side
            row["same cloud ID as before the edit"] = before[-1] == after if before and after else None
            # The ID from before the edit is the one Moments would know.
            if row["same cloud ID as before the edit"] is False:
                row["cloud ID"] = False
            rows.append(row)
    return rows


# The run

class Side:
    def __init__(self, name: str, folder: Path):
        self.name, self.folder = name, folder

    def state(self) -> dict:
        try:
            return json.loads((self.folder / "state.json").read_text())
        except (OSError, json.JSONDecodeError):
            return {}

    def write(self, name: str, value) -> None:
        temp = self.folder / f".{name}.tmp"
        temp.write_text(json.dumps(value))
        temp.replace(self.folder / name)


class Run:
    # `first_wait`: how long a person is kept waiting for the first picture to
    # come across. If none does, there is nothing more for them to do.
    ready_wait, first_wait, arrive_wait, settle, edit_wait = 5400.0, 600.0, 3600.0, 120.0, 3600.0
    person_wait = 900.0  # for the edit, once EDIT ME was made

    def __init__(self, sides: dict[str, Side], book: Path, *, clock=time.time, sleep=time.sleep, say=print, rng=None):
        self.sides, self.book, self.clock, self.sleep, self.say = sides, book, clock, sleep, say
        self.rng = rng or random.SystemRandom()
        self.pictures: list[dict] = json.loads(book.read_text()) if book.exists() else []

    def state(self, name: str) -> dict:
        state = self.sides[name].state()
        if state.get("phase") == "strangers":
            raise ProbeError(f"{name}: STOP. The library holds {state.get('strangers')} picture(s) this test did not make. "
                             "Nothing was read from them. Tell the coordinator; do not go on with this account.")
        if state.get("phase") == "notAllowed":
            raise ProbeError(f"{name}: the program may not see Photos (System Settings, Privacy, Photos, full access)")
        return state

    def is_ready(self, name: str) -> bool:
        state = self.state(name)
        return state.get("phase") == "ready" and self.clock() - state.get("at", 0) < 60

    def until(self, test, limit: float) -> bool:
        deadline = self.clock() + limit
        while not test():
            if self.clock() >= deadline:
                return False
            self.sleep(3)
        return True

    def tell(self, **words: str) -> None:
        """What each program's window says to the person."""
        for name, text in words.items():
            self.sides[name].write("say.json", text)

    def keep(self) -> None:
        self.book.write_text(json.dumps(self.pictures, indent=1))

    def look_after_planned(self) -> None:
        """Pictures an earlier run asked for without hearing the end of it.
        There: saved. Not there after a minute with the program running:
        another is made. If the old one still comes, its size is known."""
        for picture in self.pictures:
            if picture["state"] == "planned":
                there = self.until(lambda: bool(looks(self.state(picture["side"]), picture)), 60)
                picture["state"] = "saved" if there else "dropped"
                self.keep()

    def save(self, side: str, label: str, *, marked: bool = True) -> dict:
        """One picture. Written down on both sides before it exists, so that
        neither takes it for somebody's photo."""
        taken = {picture["key"] for picture in self.pictures}
        while True:
            # Never the size of a photo from a camera or a screen.
            width, height = self.rng.randrange(1001, 1999, 2), self.rng.randrange(701, 1499, 2)
            if f"{width}x{height}" not in taken:
                break
        picture = {"id": uuid.uuid4().hex, "side": side, "label": label, "key": f"{width}x{height}",
                   "marked": marked, "state": "planned", "name": f"MomentsSaved1-{uuid.uuid4().hex}.jpg" if marked else "Plain test picture.jpg"}
        self.pictures.append(picture)
        self.keep()
        for one in self.sides.values():
            one.write("known.json", [each["key"] for each in self.pictures])
        self.sleep(5)  # Both programs look every two seconds.
        self.sides[side].write("command.json", {"id": picture["id"], "width": width, "height": height,
                                                "name": picture["name"], "label": label, "marked": marked})
        if not self.until(lambda: picture["id"] in self.state(side).get("done", {}), 120):
            raise ProbeError(f"{side}: no answer to saving {label}")
        said = self.state(side)["done"][picture["id"]]
        if said == "started before":  # Restarted while saving: the library decides, next time.
            raise ProbeError(f"UNCLEAR: {side}: the program was started again while it saved {label}. `run` again looks whether it is there.")
        picture["state"] = "saved" if said == "saved" else "dropped"
        self.keep()
        if said != "saved":
            raise ProbeError(f"{side}: {label} was not saved: {said}. `run` again makes another.")
        self.say(f"{side}: saved {label}")
        return picture

    def both(self, picture: dict) -> bool:
        return all(looks(state, picture) for state in self.states().values())

    def make(self) -> None:
        """What is not made yet. First one plain picture that must come
        across, or the rest would only cost a person's time."""
        for name in SIDES:
            if not self.until(lambda: self.is_ready(name), self.ready_wait):
                raise ProbeError(f"UNCLEAR: {name}: the program is not running or not ready")
        self.look_after_planned()
        have = {picture["label"]: picture for picture in self.pictures if picture["state"] == "saved"}
        plain = have.get("TEST")
        if plain is None:
            self.tell(second="好了。正在等第一张图过来，最多 10 分钟。")
            plain = self.save("first", "TEST", marked=False)
        if not self.until(lambda: self.both(plain), self.first_wait):
            self.last_words = "图没有过来。到这里就好，剩下的不用做了。"
            raise ProbeError(f"UNCLEAR: iCloud Photos brought nothing across within {self.first_wait / 60:.0f} min. "
                             "The person is done. (`run` again later looks once more.)")
        for side, label in (("first", "EDIT ME"), ("first", "A 1"), ("first", "A 2"), ("second", "B 1"), ("second", "B 2")):
            if label not in have:
                self.save(side, label)
        self.tell(second="通了。等「照片」里出现写着 EDIT ME 的图，\n再做编辑那一步。")

    def states(self) -> dict[str, dict]:
        return {name: self.state(name) for name in SIDES}

    last_words = "测试停下了，请告诉我们。先不要改别的。"

    def run(self) -> tuple[list[str], dict]:
        """However it ends, nobody is left waiting at a window."""
        try:
            out = self.measure()
            self.last_words = "测试跑完了，可以切走。" if out[1]["edited"] else "这一轮跑完了。编辑那一步先不用做，等我们说。"
            return out
        finally:
            self.tell(first=self.last_words, second=self.last_words)

    def measure(self) -> tuple[list[str], dict]:
        self.make()
        pictures = [picture for picture in self.pictures if picture["marked"] and picture["state"] == "saved"]
        told = False

        def all_there() -> bool:
            nonlocal told
            if not told and any(edited(seen["look"]) for one in pictures for seen in looks(self.state("second"), one)):
                self.tell(second="编辑收到了，可以做下一步。别关这个窗口。")
                told = True
            # A person at the picture gets that answer even when all have arrived.
            return all(self.both(one) for one in pictures) and (told or self.clock() >= edit_by)

        edit_by = self.clock() + self.person_wait
        arrived = self.until(all_there, self.arrive_wait)
        self.sleep(self.settle)
        states = self.states()
        rows = plain_rows(pictures, states)
        lines = [summary("synced only", rows)]
        if not arrived:
            missing = [picture["label"] for picture in pictures
                       if not all(looks(state, picture) for state in states.values())]
            lines.append(f"UNCLEAR: not on the other side within {self.arrive_wait / 60:.0f} min: {', '.join(missing)}")
        self.say(lines[0])
        touched = lambda states, name: [one for one in pictures
                                        if any(edited(seen["look"]) for seen in looks(states[name], one))]
        edits: list[dict] = []
        if any(touched(states, name) for name in SIDES):
            self.until(lambda: (lambda now: all(one in touched(now, name) for name in SIDES
                                                for one in touched(now, other(name))))(self.states()), self.edit_wait)
            self.sleep(self.settle)
            states = self.states()
            edits = edit_rows(pictures, states)
            lines.append(summary("edited in Photos", edits) if edits else "UNCLEAR: the edit did not reach the other side")
        else:
            lines.append("No picture was edited yet: edit EDIT ME in Photos, then `run` again.")
        return lines, {"lines": lines, "synced only": rows, "edited": edits, "states": states}


# Setting up

def command(*args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(args, check=check, text=True, capture_output=True)


def refuse_user(user: str, *, me: str, config: dict | None, groups: str) -> str | None:
    """Why this macOS user must not take part, or None."""
    if config is None:
        return "the sharing lab's config is missing, so it is not known which test user holds the owner's own account"
    if not config.get("owner", {}).get("user"):
        return "the sharing lab's config does not say which test user holds the owner's own account"
    if user == me:
        return "it is the user that runs this"
    if user == config.get("owner", {}).get("user"):
        return "it is the lab's owner side, which may be signed in to the owner's own account with real photos"
    if "admin" in groups.split():
        return "it is an administrator"
    return None


def setup(users: dict[str, str], *, later: bool) -> None:
    if len(set(users.values())) != 2:
        raise ProbeError("two different users are needed")
    me = pwd.getpwuid(os.getuid()).pw_name
    config = json.loads(LAB_CONFIG.read_text()) if LAB_CONFIG.exists() else None
    exists = {}
    for name, user in users.items():
        found = command("id", "-Gn", user, check=False)
        exists[name] = found.returncode == 0
        if why := refuse_user(user, me=me, config=config, groups=found.stdout if exists[name] else ""):
            raise ProbeError(f"{user}: refused, {why}")
        if not exists[name] and not later:
            raise ProbeError(f"there is no macOS user {user!r} (with --later the build is made without)")
    ROOT.mkdir(parents=True, exist_ok=True)
    os.chmod(ROOT, 0o700)
    # A book of pictures belongs to the libraries it was written for.
    book, pair = ROOT / "pictures.json", ROOT / "users.json"
    if book.exists() and (not pair.exists() or json.loads(pair.read_text()) != users):
        book.rename(ROOT / f"pictures-until-{time.strftime('%Y%m%d-%H%M%S')}.json")
        for name in SIDES:
            (ROOT / f"ours-{name}.json").unlink(missing_ok=True)
    pair.write_text(json.dumps(users))
    known = [picture["key"] for picture in json.loads(book.read_text())] if book.exists() else []
    app = SHARED / "Photos Probe.app"
    if not app.exists():
        build(app)
    for name, user in users.items():
        folder = SHARED / name
        folder.mkdir(exist_ok=True)
        os.chmod(folder, 0o700)
        command("chmod", "-N", str(folder))
        if exists[name]:
            command("chmod", "+a", f"user:{user} allow {RIGHTS}", str(folder))
        Side(name, folder).write("known.json", known)
        kept = ROOT / f"ours-{name}.json"
        if kept.exists() and not (folder / "ours.json").exists():
            Side(name, folder).write("ours.json", json.loads(kept.read_text()))
        Side(name, folder).write("role.json", {"user": user})
    print(f"Ready: {app}")


def build(app: Path) -> None:
    """Built once: signed without a certificate, another build would be
    another program to macOS and have to ask for Photos again."""
    SHARED.mkdir(parents=True, exist_ok=True)
    if SHARED.stat().st_uid != os.getuid():
        raise ProbeError(f"{SHARED} belongs to another user")
    os.chmod(SHARED, 0o755)
    finished = ROOT / "build" / app.name
    if finished.exists() and finished.stat().st_mtime > SOURCE.stat().st_mtime:
        command("ditto", str(finished), str(app))
        return
    # Under its real name only once it is whole.
    work = ROOT / "build" / "unfinished.app"
    shutil.rmtree(work, ignore_errors=True)
    (work / "Contents" / "MacOS").mkdir(parents=True)
    with open(work / "Contents" / "Info.plist", "wb") as file:
        plistlib.dump({
            "CFBundleIdentifier": "org.example.photos-probe", "CFBundleName": "Photos Probe",
            "CFBundleExecutable": "PhotosProbe", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1",
            "CFBundleVersion": "1", "LSMinimumSystemVersion": "15.0", "NSPrincipalClass": "NSApplication",
            "NSPhotoLibraryUsageDescription": "测试：存几张画出来的图，看它们经过 iCloud 后还认不认得出来。",
        }, file)
    made = command("xcrun", "swiftc", "-swift-version", "5", "-O", "-target", "arm64-apple-macos15.0", str(SOURCE),
                   "-o", str(work / "Contents" / "MacOS" / "PhotosProbe"), check=False)
    if made.returncode:
        raise ProbeError(f"the program does not compile:\n{made.stderr[-4000:]}")
    command("codesign", "--force", "--sign", "-", str(work))
    shutil.rmtree(finished, ignore_errors=True)
    work.rename(finished)
    os.utime(finished)
    command("ditto", str(finished), str(app))


def remove(shared: Path, root: Path) -> None:
    """The shared folder. Which pictures are ours is kept: one that was
    cropped is known by nothing else."""
    if not shared.exists() or shared.stat().st_uid != os.getuid():
        return
    for name in SIDES:
        ours = shared / name / "ours.json"
        if ours.exists():
            shutil.copyfile(ours, root / f"ours-{name}.json")
    shutil.rmtree(shared)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", choices=("setup", "status", "run", "remove"))
    parser.add_argument("--first")
    parser.add_argument("--second")
    parser.add_argument("--later", action="store_true", help="a user may not exist yet; run setup again once it does")
    args = parser.parse_args()
    sides = {name: Side(name, SHARED / name) for name in SIDES}
    try:
        if args.what == "setup":
            if not (args.first and args.second):
                parser.error("setup needs --first and --second")
            setup({"first": args.first, "second": args.second}, later=args.later)
        elif args.what == "status":
            for name, side in sides.items():
                state = side.state()
                age = f"{time.time() - state['at']:.0f} s ago" if state else "never"
                print(f"{name}: {state.get('phase', 'not started')}, {age}, pictures {state.get('total', '?')}, "
                      f"not ours {state.get('strangers', '?')}")
        elif args.what == "run":
            lines, report = Run(sides, ROOT / "pictures.json").run()
            out = ROOT / "results" / time.strftime("%Y%m%d-%H%M%S")
            out.mkdir(parents=True)
            (out / "report.json").write_text(json.dumps(report, indent=1, ensure_ascii=False))
            for row in report["synced only"] + report["edited"]:
                lines.append(json.dumps(row, ensure_ascii=False))
            (out / "summary.md").write_text("\n".join(lines) + "\n")
            print("\n".join(lines), f"\nResults: {out}")
        else:
            remove(SHARED, ROOT)
    except (ProbeError, subprocess.CalledProcessError, OSError) as error:
        print(f"{error}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
