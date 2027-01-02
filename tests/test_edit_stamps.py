"""A synced record's change time is set only through `Date.edited(after:)`
(a person's edit) or `Date.touched(after:)` (the app by itself), both in
macos/MomentsCore/Sources/MomentsCore/Sync/EditStamp.swift.

A line that only copies a time says so: `// stamp: <why>`, on it or above it.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "macos" / "Sources"
# Schemas of earlier versions are never changed, and the sharing lab plays
# both people on one Mac.
SKIPPED = re.compile(r"(Frozen|/SharingLab)\.swift$")
OLD_SCHEMA = re.compile(r"^public enum SchemaV\d+: VersionedSchema \{$.*?^\}$", re.M | re.S)
WRITE = re.compile(r"(?<![\w.$?\])])((?:[\w$]+(?:\[[^\]]*\])?\??\.)*)(updatedAt|changedAt)\s*=(?!=)\s*([^;}\n]*)")
CLOCK = re.compile(r"(?:\w+\.)?now\b|\.now\b|Date\(\)|Date\.now\b")


def bare_writes(text: str) -> tuple[int, list[int]]:
    """(writes through the helper, line numbers of the others)."""
    text = OLD_SCHEMA.sub(lambda block: "\n" * block.group().count("\n"), text)
    lines = text.split("\n")
    helped, bare = 0, []
    for index, line in enumerate(lines):
        if "// stamp:" in line or (index and lines[index - 1].strip().startswith("// stamp:")):
            continue
        code = line.split("//")[0]
        for match in WRITE.finditer(code):
            receiver, field, value = match.group(1), match.group(2), match.group(3).strip()
            if re.search(r"\b(let|var|case)\s*$", code[:match.start()]):
                continue
            # A memberwise copy, as in an initializer.
            if receiver in ("", "self.") and not CLOCK.match(value) and not value.startswith((".edited", ".touched")):
                continue
            if value.startswith("r.date("):  # The version another device sent.
                continue
            if re.match(r"\.(edited|touched)\(after: " + re.escape(receiver + field) + r"[,)]", value):
                helped += 1
            else:
                bare.append(index + 1)
    return helped, bare


class EditStampTests(unittest.TestCase):
    def test_every_change_time_goes_through_the_helper(self):
        helped, bare = 0, []
        for path in sorted(SOURCES.rglob("*.swift")):
            if SKIPPED.search(str(path)):
                continue
            count, lines = bare_writes(path.read_text(encoding="utf-8"))
            helped += count
            bare += [f"{path.relative_to(ROOT)}:{line}" for line in lines]
        self.assertGreater(helped, 100, "hardly any edit found; did the check go stale?")
        self.assertEqual(bare, [], "set it with .edited(after:) or .touched(after:), see EditStamp.swift")

    def test_plain_writes_are_found(self):
        for line in (
            "memory.updatedAt = .now", "item.updatedAt = now", "trip.updatedAt = session.now",
            "items[i].updatedAt = now; save(items)", "override.place?.updatedAt = now",
            "if changed { row.updatedAt = .now }", "updatedAt = .now", "self.updatedAt = Date()",
            "favorite.changedAt = Date.now", "existing.updatedAt = saved.updatedAt",
            "a.updatedAt = .edited(after: b.updatedAt)",
        ):
            self.assertEqual(bare_writes(line), (0, [1]), line)

    def test_helper_copies_and_old_schemas_pass(self):
        self.assertEqual(bare_writes("items[i].updatedAt = .edited(after: items[i].updatedAt, now: now); go()"), (1, []))
        self.assertEqual(bare_writes("updatedAt = .edited(after: updatedAt)"), (1, []))
        for text in (
            "self.updatedAt = updatedAt", "updatedAt = memory.updatedAt", "let updatedAt = now",
            'memory.updatedAt = r.date("updatedAt") ?? .now', "if a.updatedAt == now { }",
            "// stamp: demo\nmemory.updatedAt = now", "memory.updatedAt = now // stamp: demo",
            "public enum SchemaV2: VersionedSchema {\n    x.updatedAt = .now\n}",
        ):
            self.assertEqual(bare_writes(text), (0, []), text)


if __name__ == "__main__":
    unittest.main()
