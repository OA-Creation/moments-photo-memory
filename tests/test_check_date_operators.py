import importlib.util
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("check_date_operators", ROOT / "scripts" / "check_date_operators.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class DateOperatorSourceScanTests(unittest.TestCase):
    def test_catches_calendar_browse_model_updated_at_comparison(self):
        bad = (
            "for memory in memories {\n"
            "    if let existing = ownByMediaID[mediaID], existing.updatedAt >= memory.updatedAt { continue }\n"
            "}\n"
        )
        self.assertEqual(
            MODULE.scan_swift_source("CalendarBrowseModel.swift", bad),
            [("CalendarBrowseModel.swift:2", ">=")],
        )

    def test_allows_is_on_or_after_and_strict_less_than(self):
        good = (
            "for memory in memories {\n"
            "    if let existing = ownByMediaID[mediaID], existing.updatedAt.isOnOrAfter(memory.updatedAt) { continue }\n"
            "    if existing.updatedAt < memory.updatedAt { continue }\n"
            "}\n"
        )
        self.assertEqual(MODULE.scan_swift_source("CalendarBrowseModel.swift", good), [])

    def test_catches_typed_date_vars_literals_multiline_and_sorted_operator(self):
        source = (
            "import Foundation\n"
            "func check(from start: Date, to end: Date, extra: Date?) {\n"
            "    _ = start <= end\n"
            "    let cutoff = Date()\n"
            "    _ = end >= cutoff\n"
            "    if let d = item.captureDate,\n"
            "       d\n"
            "       >= Date.distantPast {}\n"
            "    _ = [start, end].sorted(by: >=)\n"
            "}\n"
        )
        found = MODULE.scan_swift_source("Sample.swift", source)
        self.assertEqual(
            found,
            [
                ("Sample.swift:3", "<="),
                ("Sample.swift:5", ">="),
                ("Sample.swift:8", ">="),
                ("Sample.swift:9", ">="),
            ],
        )

    def test_ignores_strings_comments_intervals_and_non_date_fields(self):
        source = (
            "import Foundation\n"
            "struct Ranked { let createdAt: TimeInterval }\n"
            "func ok(_ a: Ranked, _ b: Ranked, last: Date, now: CFTimeInterval, prev: CFTimeInterval) {\n"
            '    let p = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@", last as NSDate, last as NSDate)\n'
            "    // existing.updatedAt >= memory.updatedAt\n"
            "    _ = Date().timeIntervalSince(last) >= 1.0\n"
            "    _ = now - prev >= 0.5\n"
            "    _ = a.createdAt >= b.createdAt\n"
            "    _ = custom.date >= other.date // date-op-allow: custom integer day index\n"
            "    _ = p\n"
            "}\n"
        )
        self.assertEqual(MODULE.scan_swift_source("Safe.swift", source), [])

    def test_repository_sources_have_no_forbidden_date_operators(self):
        found, count = MODULE.scan_sources(list(MODULE.DEFAULT_SOURCE_ROOTS))
        self.assertGreater(count, 400)
        self.assertEqual(found, [], f"Forbidden Date >=/<= comparisons found: {found}")

    def test_linux_workflow_runs_source_scan(self):
        linux_yml = (ROOT / ".github" / "workflows" / "linux.yml").read_text(encoding="utf-8")
        self.assertIn("scripts/check_date_operators.py --scan-sources", linux_yml)


if __name__ == "__main__":
    unittest.main()
