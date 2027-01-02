"""A state file that is there and cannot be read is not an empty one.

Every `load(…, from:)` in SyncStateStore.swift says what happens then:
`// damaged: <what>`, on the line above it. The server versions (`bases/`) and
the record names (`names/`) are read in their own way and not covered.
"""
import re
import unittest
from pathlib import Path

STORE = Path(__file__).resolve().parents[1] / "macos/MomentsCore/Sources/MomentsCore/Sync/SyncStateStore.swift"
LOAD = re.compile(r"(?<![\w.])load\(.*from:")


def silent_loads(text: str) -> tuple[int, list[int]]:
    """(loads that say it, line numbers of the others)."""
    lines = text.split("\n")
    said, silent = 0, []
    for index, line in enumerate(lines):
        if not LOAD.search(line.split("//")[0]) or "isDamaged<" in line:
            continue
        above = index - 1
        while above > 0 and lines[above].strip().startswith("//") and "// damaged:" not in lines[above]:
            above -= 1
        if "// damaged: " in lines[above]:
            said += 1
        else:
            silent.append(index + 1)
    return said, silent


class StateFileTests(unittest.TestCase):
    def test_every_load_says_what_a_damaged_file_means(self):
        said, silent = silent_loads(STORE.read_text(encoding="utf-8"))
        self.assertGreater(said, 10, "hardly any load found; did the check go stale?")
        self.assertEqual(silent, [], "say on the line above what a damaged file means: `// damaged: <what>`")

    def test_a_silent_load_is_found(self):
        line = '        load(Queue.self, from: "queue.json") ?? Queue()'
        self.assertEqual(silent_loads("// A queue.\n" + line), (0, [2]))
        self.assertEqual(silent_loads("// damaged: read again.\n" + line), (1, []))
        self.assertEqual(silent_loads("// damaged: read\n// again.\n" + line), (1, []))


if __name__ == "__main__":
    unittest.main()
