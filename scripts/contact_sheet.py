"""Lay out the release tour's screenshots on one overview image per language.

The Mac tour (macos/Tests/MomentsUITests/MomentsVisualTourUITests.swift)
and the iPhone tour (macos/Tests/MomentsPhoneUITests/, one file per page,
see PhoneTourCase.swift) leave, per group, a JSON list of their shots with
their Chinese names, and one PNG per shot. The Mac files its shots by
language (`zh-Hans`, `en`), the iPhone by language and appearance
(`iphone-zh-Hans-light`, `iphone-en-dark`, ...): one overview each. `xcrun xcresulttool export attachments` writes them into a folder with
a manifest.json. This script reads one or more such folders and writes:

  overview-<language>.jpg  every shot of that language, grouped by page, each
                           with its number and Chinese name; a stop the tour
                           could not reach shows as a red-edged card saying why
  shots/<language>/<id>.jpg  each shot on its own, at most 1100 px wide
  summary.json             per language: how many shots, which are missing

Pillow draws the image (scripts/tour-requirements.txt). The layout, the
reading of the folders and the summary need nothing but the standard library,
so tests/test_preflight.py checks them on Linux.

  python3 scripts/contact_sheet.py --out OUT EXPORTED_FOLDER [EXPORTED_FOLDER ...]
  python3 scripts/contact_sheet.py --print OUT

--print writes the summary and every image of OUT into the job log as
base64 between TOUR-FILE-BEGIN and TOUR-FILE-END lines, where
scripts/preflight.py reads them back (`read_printed`): a cloud thread cannot
download artifacts, but it can read the log.
"""
from __future__ import annotations

import argparse
import base64
import binascii
import glob
import json
import os
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

COLUMNS = 3
TILE_WIDTH = 640
GAP = 28
MARGIN = 48
CAPTION = 30
HEADER = 74
TITLE = 128
MISSING_HEIGHT = 300
SHOT_WIDTH = 1100
LANGUAGE_NAMES = {"zh-Hans": "中文界面", "en": "English 界面", "de": "Deutsch 界面"}
APPEARANCE_NAMES = {"light": "浅色", "dark": "深色"}
# iPhone shots are tall and narrow: more of them to a row.
PHONE_COLUMNS = 6
PHONE_TILE_WIDTH = 300


def is_phone(language: str) -> bool:
    return language.startswith("iphone-")


def variant_name(language: str) -> str:
    """How an overview names what it shows: `中文界面`, or for the iPhone
    `iPhone · 中文界面 · 深色`."""
    if not is_phone(language):
        return LANGUAGE_NAMES.get(language, language)
    rest = language[len("iphone-"):]
    code, _, appearance = rest.rpartition("-")
    if appearance not in APPEARANCE_NAMES:
        code, appearance = rest, ""
    parts = ["iPhone", LANGUAGE_NAMES.get(code, code)]
    if appearance:
        parts.append(APPEARANCE_NAMES[appearance])
    return " · ".join(parts)


def geometry(language: str) -> tuple[int, int]:
    """(columns, tile width) of an overview."""
    return (PHONE_COLUMNS, PHONE_TILE_WIDTH) if is_phone(language) else (COLUMNS, TILE_WIDTH)

# Fonts that can write Chinese, first match wins: macOS, then Linux.
FONT_CANDIDATES = [
    "/System/Library/Fonts/PingFang.ttc",
    "/System/Library/Fonts/Hiragino Sans GB.ttc",
    "/System/Library/Fonts/STHeiti Medium.ttc",
    "/System/Library/Fonts/STHeiti Light.ttc",
    "/System/Library/AssetsV2/com_apple_MobileAsset_Font*/*/AssetData/PingFang.ttc",
    "/Library/Fonts/Arial Unicode.ttf",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
]


@dataclass
class Shot:
    id: str
    group: str
    title: str
    status: str
    note: str = ""
    name: str = ""
    path: Path | None = None

    @property
    def ok(self) -> bool:
        return self.status == "ok" and self.path is not None


@dataclass
class Tour:
    language: str
    shots: list[Shot] = field(default_factory=list)

    @property
    def missing(self) -> list[Shot]:
        return [shot for shot in self.shots if not shot.ok]

    def groups(self) -> list[tuple[str, list[Shot]]]:
        """Shots by group, in the order of their numbers."""
        ordered: dict[str, list[Shot]] = {}
        for shot in sorted(self.shots, key=lambda s: s.id):
            ordered.setdefault(shot.group, []).append(shot)
        return list(ordered.items())


def attachment_base(name: str) -> str:
    """The name the test gave an attachment, without what xcresulttool adds
    to it when exporting. It inserts `_<index>_<UUID>` before the last dot,
    so `tour.en.10-01` comes out as `tour.en_0_<UUID>.10-01`, and a name
    with a file extension as `tour.en.10-01_0_<UUID>.png`."""
    match = re.match(
        r"^(?P<stem>.*)_\d+_[0-9A-Fa-f]{8}-[0-9A-Fa-f-]{27}(?P<rest>\.[^.]*)?$", name
    )
    if not match:
        return re.sub(r"\.(png|jpe?g|json|txt|heic)$", "", name, flags=re.IGNORECASE)
    rest = match.group("rest") or ""
    if re.fullmatch(r"\.(png|jpe?g|json|txt|heic)", rest, flags=re.IGNORECASE):
        rest = ""
    return match.group("stem") + rest


def read_exports(folders: list[Path]) -> dict[str, Tour]:
    """Every tour language found in the exported attachment folders."""
    files: dict[str, Path] = {}
    for folder in folders:
        manifest = folder / "manifest.json"
        if not manifest.exists():
            print(f"contact_sheet: no manifest.json in {folder}", file=sys.stderr)
            continue
        for test in json.loads(manifest.read_text(encoding="utf-8")):
            for item in test.get("attachments", []):
                base = attachment_base(item.get("suggestedHumanReadableName", ""))
                exported = folder / item.get("exportedFileName", "")
                if base.startswith("tour.") and exported.is_file():
                    files[base] = exported
    tours: dict[str, Tour] = {}
    for base, path in sorted(files.items()):
        match = re.fullmatch(r"tour\.(?P<language>[A-Za-z-]+)\.manifest\.(?P<group>\w+)", base)
        if not match:
            continue
        group = json.loads(path.read_text(encoding="utf-8"))
        language = group.get("language") or match["language"]
        tour = tours.setdefault(language, Tour(language))
        for entry in group.get("shots", []):
            shot = Shot(
                id=entry.get("id", "?"),
                group=entry.get("group") or group.get("groupTitle", ""),
                title=entry.get("title", ""),
                status=entry.get("status", "missing"),
                note=entry.get("note", ""),
                name=entry.get("name", ""),
            )
            if shot.status == "ok":
                shot.path = files.get(shot.name)
                if shot.path is None:
                    shot.note = "截图文件没有导出"
            tour.shots.append(shot)
    return tours


def summary(tours: dict[str, Tour]) -> dict:
    return {
        language: {
            "shots": len(tour.shots),
            "captured": len(tour.shots) - len(tour.missing),
            "missing": [{"id": s.id, "group": s.group, "title": s.title, "note": s.note} for s in tour.missing],
            "list": [{"id": s.id, "group": s.group, "title": s.title, "ok": s.ok} for s in sorted(tour.shots, key=lambda s: s.id)],
        }
        for language, tour in sorted(tours.items())
    }


LINE = 4000


def print_folder(folder: Path, out=sys.stdout) -> int:
    """The summary, the overviews, then each shot, as text blocks."""
    summary_file = folder / "summary.json"
    if summary_file.exists():
        print("TOUR-SUMMARY-BEGIN", file=out)
        print(summary_file.read_text(encoding="utf-8").strip(), file=out)
        print("TOUR-SUMMARY-END", file=out)
    files = sorted(folder.glob("overview-*.jpg")) + sorted(folder.glob("shots/*/*.jpg"))
    for path in files:
        name = path.relative_to(folder).as_posix()
        data = base64.b64encode(path.read_bytes()).decode()
        print(f"TOUR-FILE-BEGIN {name}", file=out)
        for start in range(0, len(data), LINE):
            print(data[start:start + LINE], file=out)
        print(f"TOUR-FILE-END {name}", file=out)
    if not files:
        print("contact_sheet: nothing to print", file=sys.stderr)
        return 1
    return 0


TIMESTAMP = re.compile(r"^\ufeff?\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z ?")


# The only names print_folder writes: an overview, or one shot of a language.
PRINTED_NAME = re.compile(r"overview-[A-Za-z-]+\.jpg|shots/[A-Za-z-]+/[0-9]{2}[a-z]?-[0-9]{2}\.jpg")


def read_printed(log: str) -> tuple[dict, dict[str, bytes]]:
    """What `print_folder` wrote, read back from a job log (GitHub puts a
    time in front of every line): (summary, {relative name: bytes})."""
    summary_lines: list[str] | None = None
    summary_text = ""
    files: dict[str, bytes] = {}
    name, chunks = None, []
    for raw in log.splitlines():
        line = TIMESTAMP.sub("", raw).rstrip("\r")
        if line == "TOUR-SUMMARY-BEGIN":
            summary_lines = []
        elif line == "TOUR-SUMMARY-END" and summary_lines is not None:
            summary_text, summary_lines = "\n".join(summary_lines), None
        elif summary_lines is not None:
            summary_lines.append(line)
        elif line.startswith("TOUR-FILE-BEGIN "):
            name, chunks = line[len("TOUR-FILE-BEGIN "):].strip(), []
        elif line.startswith("TOUR-FILE-END ") and name:
            if PRINTED_NAME.fullmatch(name):
                try:
                    files[name] = base64.b64decode("".join(chunks), validate=True)
                except (binascii.Error, ValueError):
                    # A block cut off by a cancelled job or a short log.
                    print(f"contact_sheet: {name} is not whole in the log, left out", file=sys.stderr)
            name = None
        elif name is not None:
            chunks.append(line.strip())
    return (json.loads(summary_text) if summary_text else {}), files


def layout(tour: Tour, sizes: dict[str, tuple[int, int]]) -> tuple[int, int, list[tuple[str, object, int, int, int, int]]]:
    """Where everything goes: (width, height, items). Each item is
    ("header", group title, x, y, w, h) or ("shot", Shot, x, y, w, h), with
    w and h the picture's box (the caption goes under it). `sizes` holds each
    captured shot's pixel size, keyed by shot id."""
    columns, tile_width = geometry(tour.language)
    width = MARGIN * 2 + columns * tile_width + (columns - 1) * GAP
    y = MARGIN + TITLE
    items: list[tuple[str, object, int, int, int, int]] = []
    for group, shots in tour.groups():
        items.append(("header", group, MARGIN, y, width - 2 * MARGIN, HEADER))
        y += HEADER
        for start in range(0, len(shots), columns):
            row = shots[start:start + columns]
            heights = []
            for shot in row:
                if shot.ok and shot.id in sizes:
                    w, h = sizes[shot.id]
                    heights.append(h if w <= tile_width else round(h * tile_width / w))
                else:
                    heights.append(MISSING_HEIGHT)
            row_height = max(heights)
            for column, (shot, height) in enumerate(zip(row, heights)):
                x = MARGIN + column * (tile_width + GAP)
                items.append(("shot", shot, x, y, tile_width, height))
            y += row_height + CAPTION + GAP
        y += GAP // 2
    return width, y + MARGIN, items


def find_font() -> str | None:
    for pattern in FONT_CANDIDATES:
        for path in sorted(glob.glob(pattern)):
            if os.path.isfile(path):
                return path
    return None


def draw(tour: Tour, out: Path, heading: str) -> Path:
    from PIL import Image, ImageDraw, ImageFont

    font_path = find_font()

    def font(size: int):
        if font_path:
            return ImageFont.truetype(font_path, size)
        return ImageFont.load_default(size)

    if not font_path:
        print("contact_sheet: no font that writes Chinese was found; names may show as boxes", file=sys.stderr)
    images = {}
    for shot in tour.shots:
        if shot.ok:
            images[shot.id] = Image.open(shot.path).convert("RGB")
    width, height, items = layout(tour, {key: image.size for key, image in images.items()})
    paper, ink, muted, line = (247, 244, 237), (43, 38, 33), (128, 118, 106), (222, 214, 200)
    canvas = Image.new("RGB", (width, height), paper)
    pen = ImageDraw.Draw(canvas)
    pen.text((MARGIN, MARGIN), heading, font=font(40), fill=ink)
    counts = f"截到 {len(tour.shots) - len(tour.missing)} 张，没截到 {len(tour.missing)} 张"
    pen.text((MARGIN, MARGIN + 58), counts, font=font(26), fill=(178, 60, 40) if tour.missing else muted)
    for kind, thing, x, y, w, h in items:
        if kind == "header":
            pen.line((x, y + 8, x + w, y + 8), fill=line, width=2)
            pen.text((x, y + 20), str(thing), font=font(32), fill=ink)
            continue
        shot: Shot = thing  # type: ignore[assignment]
        if shot.ok and shot.id in images:
            image = images[shot.id]
            if image.width > w:
                image = image.resize((w, round(image.height * w / image.width)), Image.LANCZOS)
            canvas.paste(image, (x, y))
            pen.rectangle((x - 1, y - 1, x + image.width, y + image.height), outline=line)
            caption_y = y + image.height + 6
            colour = ink
        else:
            pen.rectangle((x, y, x + w, y + MISSING_HEIGHT), fill=(232, 228, 220), outline=(178, 60, 40), width=3)
            pen.text((x + 24, y + 24), "没截到", font=font(30), fill=(178, 60, 40))
            note = shot.note or "原因不明"
            for index, part in enumerate(wrap(note, max(8, (w - 48) // 22))[:6]):
                pen.text((x + 24, y + 74 + index * 32), part, font=font(22), fill=ink)
            caption_y = y + MISSING_HEIGHT + 6
            colour = (178, 60, 40)
        pen.text((x, caption_y), f"{shot.id}  {shot.title}", font=font(22), fill=colour)
    out.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(out, "JPEG", quality=82, optimize=True)
    shots_folder = out.parent / "shots" / tour.language
    shots_folder.mkdir(parents=True, exist_ok=True)
    for key, image in images.items():
        if image.width > SHOT_WIDTH:
            image = image.resize((SHOT_WIDTH, round(image.height * SHOT_WIDTH / image.width)), Image.LANCZOS)
        image.save(shots_folder / f"{key}.jpg", "JPEG", quality=72, optimize=True)
    return out


def wrap(text: str, width: int) -> list[str]:
    """Breaks text into lines of about `width` characters (a Chinese
    character counts as two)."""
    lines, current, size = [], "", 0
    for char in text:
        step = 2 if ord(char) > 0x2E80 else 1
        if size + step > width * 2 and current:
            lines.append(current)
            current, size = "", 0
        current += char
        size += step
    if current:
        lines.append(current)
    return lines


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("folders", nargs="*", type=Path, help="folders written by xcresulttool export attachments")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--label", default="", help="added to each heading, e.g. the commit")
    parser.add_argument("--print", dest="print_folder", type=Path, help="print a finished --out folder into the log")
    args = parser.parse_args(argv)
    if args.print_folder:
        return print_folder(args.print_folder)
    if not args.out or not args.folders:
        parser.error("give --out and at least one exported folder, or --print")
    tours = read_exports(args.folders)
    args.out.mkdir(parents=True, exist_ok=True)
    result = summary(tours)
    (args.out / "summary.json").write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
    if not tours:
        print("contact_sheet: the tour left no shots", file=sys.stderr)
        return 1
    for language, tour in sorted(tours.items()):
        heading = f"Moments 发版前巡检 · {variant_name(language)}"
        if args.label:
            heading += f" · {args.label}"
        path = draw(tour, args.out / f"overview-{language}.jpg", heading)
        info = result[language]
        print(f"{path}: {info['captured']} of {info['shots']} shots")
        for shot in info["missing"]:
            print(f"  missing {shot['id']} {shot['title']}: {shot['note']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
