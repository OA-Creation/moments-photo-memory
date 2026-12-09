import importlib.util
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location(
    "ui_machine_failure", ROOT / "scripts" / "ui_machine_failure.py"
)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class UIMachineFailureTests(unittest.TestCase):
    def test_exit_zero_is_not_machine_failure(self):
        is_machine, _ = MODULE.classify("Test Suite 'All tests' passed", 0)
        self.assertFalse(is_machine)

    def test_daemon_and_test_runner_connection_failures_are_retryable(self):
        samples = [
            "Testing started\nTest runner hung before establishing connection.\n** TEST FAILED **\n",
            "xcodebuild: error: Timed out while initiating control session with daemon.\n",
            "Testing started\nLost connection to testmanagerd.\n** TEST FAILED **\n",
            "Early unexpected exit, operation never finished bootstrapping - no restart will be attempted.\n",
            "Underlying Error: Connection peer refused channel request for channel.\n",
            "Test runner never began executing tests after launching.\n",
        ]
        for log in samples:
            with self.subTest(log=log.splitlines()[0]):
                is_machine, reason = MODULE.classify(log, 65)
                self.assertTrue(is_machine, reason)

    def test_exit_64_or_crash_before_any_test_starts_is_retryable(self):
        is_machine, reason = MODULE.classify("xcodebuild: error: Existing file at -resultBundlePath\n", 64)
        self.assertTrue(is_machine, reason)
        is_machine, reason = MODULE.classify("Command line invocation:\n    xcodebuild test\n", 1)
        self.assertTrue(is_machine, reason)

    def test_real_test_assertion_failure_is_never_classified_as_machine_failure(self):
        log = (
            "Testing started\n"
            "Test Suite 'All tests' started at 2026-12-09 10:00:00.000.\n"
            "Test Case '-[MomentsUITests.MomentsUITests testSmallWindowHasNoOverlaps]' started.\n"
            "XCTAssertTrue failed - overlap detected\n"
            "Test Case '-[MomentsUITests.MomentsUITests testSmallWindowHasNoOverlaps]' failed (14.201 seconds).\n"
            "** TEST FAILED **\n"
        )
        is_machine, reason = MODULE.classify(log, 65)
        self.assertFalse(is_machine, reason)

    def test_real_build_failure_is_never_classified_as_machine_failure(self):
        log = (
            "/repo/macos/Sources/Moments/Foo.swift:12:5: error: cannot find 'bar' in scope\n"
            "** TEST BUILD FAILED **\n"
        )
        is_machine, reason = MODULE.classify(log, 65)
        self.assertFalse(is_machine, reason)
        self.assertFalse(MODULE.can_reuse_build(log))

    def test_can_reuse_build_only_after_build_succeeded(self):
        self.assertTrue(MODULE.can_reuse_build("Testing started\nLost connection to testmanagerd.\n"))
        self.assertTrue(MODULE.can_reuse_build("** TEST BUILD SUCCEEDED **\nhung before establishing connection\n"))
        self.assertFalse(MODULE.can_reuse_build("xcodebuild: error: Existing file at -resultBundlePath\n"))

    def test_cli_exit_codes(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "ui.log"
            log.write_text("Testing started\nLost connection to testmanagerd.\n", encoding="utf-8")
            self.assertEqual(MODULE.main([str(log), "65"]), 0)
            self.assertEqual(MODULE.main(["--can-reuse-build", str(log)]), 0)

            log.write_text(
                "Test Case '-[MomentsUITests.MomentsUITests testA]' failed (2.0 seconds).\n",
                encoding="utf-8",
            )
            self.assertEqual(MODULE.main([str(log), "65"]), 1)


if __name__ == "__main__":
    unittest.main()
