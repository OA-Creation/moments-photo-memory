"""No notification delegate method of the iPhone app uses the `async` form.

Its completion handler then runs on a background thread, and iOS stops the
app there while it updates the snapshot. The methods take the handler and go
through `PhoneNotificationTurn.run`, which calls it on the main thread.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
METHOD = re.compile(r"\bfunc\s+userNotificationCenter\s*\(")


def async_methods(text: str) -> list[int]:
    """Lines of `userNotificationCenter` methods declared `async`."""
    lines = []
    for match in METHOD.finditer(text):
        depth = 0
        for index in range(match.end() - 1, len(text)):
            depth += {"(": 1, ")": -1}.get(text[index], 0)
            if depth == 0:
                break
        if re.match(r"\s*async\b", text[index + 1:]):
            lines.append(text.count("\n", 0, match.start()) + 1)
    return lines


class NotificationDelegateTests(unittest.TestCase):
    def test_no_delegate_method_is_async(self):
        found, methods = [], 0
        for path in sorted((ROOT / "macos/Sources/MomentsPhone").rglob("*.swift")):
            text = path.read_text(encoding="utf-8")
            methods += len(METHOD.findall(text))
            found += [f"{path.relative_to(ROOT)}:{line}" for line in async_methods(text)]
        self.assertGreater(methods, 0, "the check no longer finds the delegates")
        self.assertEqual(found, [], "take the completion handler and use PhoneNotificationTurn.run")

    def test_the_check_sees_the_async_form(self):
        self.assertEqual(async_methods("\nfunc userNotificationCenter(\n  _ c: C, a: (Int) -> Void\n) async -> P {}"), [2])
        self.assertEqual(async_methods("func userNotificationCenter(_ c: C, done: @escaping () -> Void) {}"), [])


if __name__ == "__main__":
    unittest.main()
