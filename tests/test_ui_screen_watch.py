"""Tests for scripts/ui_screen_watch.py: when a silent screen stops the run."""
import importlib.util, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('ui_screen_watch', ROOT / 'scripts' / 'ui_screen_watch.py')
watch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(watch)

T = "error: -[X testA] : Failed to get matching snapshots: Timed out while evaluating UI query.\\n"
P = "Test Case '-[X testB]' passed (3.1 seconds).\\n"


class Silent(unittest.TestCase):
    def test_two_timeouts_before_any_pass(self):
        self.assertTrue(watch.silent(T + T))

    def test_one_timeout_is_a_test_failure_not_a_silent_screen(self):
        self.assertFalse(watch.silent(T))
        self.assertFalse(watch.silent(T + P + T))

    def test_timeouts_after_a_pass_do_not_count(self):
        self.assertFalse(watch.silent(P + T + T + T))


    def failed(self, name, says):
        return f"    t =    32.83s         Failed: {says}.\nTest Case '-[X {name}]' failed (76.6 seconds).\n"

    def test_one_first_keystroke_timeout_is_not_a_silent_screen(self):
        # 12-06, #371: the first keystroke of a run timed out, every later test passed.
        self.assertFalse(watch.silent(self.failed('testA', 'Timed out while synthesizing event') + P))
        self.assertFalse(watch.silent(self.failed('testA', 'Timed out while setting keyboard modifier flags')))

    def test_two_failed_tests_that_lost_the_screen_before_any_pass(self):
        lost = self.failed('testA', 'Moments lost focus') + self.failed('testB', 'App state is Running Background')
        self.assertTrue(watch.silent(lost))
        self.assertFalse(watch.silent(P + lost))

    def test_one_test_failing_again_on_retry_is_not_a_silent_screen(self):
        # 12-06, #390: Xcode's retry ran the first test twice; both timed out typing Command-comma.
        again = self.failed('testA', 'Timed out while synthesizing event') * 2
        self.assertFalse(watch.silent(again))
        self.assertTrue(watch.silent(again + self.failed('testB', 'Moments lost focus')))

    def test_ordinary_failures_are_not_a_silent_screen(self):
        self.assertFalse(watch.silent(self.failed('testA', 'XCTAssertEqual failed') + self.failed('testB', 'XCTAssertTrue failed')))


if __name__ == '__main__':
    unittest.main()
