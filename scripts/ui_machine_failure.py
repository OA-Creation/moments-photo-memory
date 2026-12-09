#!/usr/bin/env python3
"""Classify whether a failed UI xcodebuild run was a machine/runner startup
or daemon connection failure (no test verdict, safe to retry once) rather than
a real code or test assertion failure.

Usage:
  ui_machine_failure.py <log file> <exit code>
      Exit 0 when the failure is a retryable machine/runner failure (prints why);
      exit 1 when the build or tests gave a real verdict (prints why).
  ui_machine_failure.py --can-reuse-build <log file>
      Exit 0 when the log shows the build finished before testing failed, so a
      retry can pass `test-without-building`.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

# Known xcodebuild / testmanagerd / runner bootstrap failure signatures where
# the test host failed to start or lost its control channel rather than a test
# assertion failing.
MACHINE_PATTERNS = (
    ("test runner hung before establishing connection",
     re.compile(r"hung before establishing connection", re.I)),
    ("timed out initiating control session with test daemon",
     re.compile(r"initiating control session with daemon", re.I)),
    ("lost connection to testmanagerd",
     re.compile(r"Lost connection to testmanagerd|Unable to connect to testmanagerd", re.I)),
    ("test runner exited before bootstrapping",
     re.compile(r"Early unexpected exit, operation never finished bootstrapping"
                r"|Test runner exited before starting test execution"
                r"|Test runner never began executing tests", re.I)),
    ("failed to establish DTX communication channel",
     re.compile(r"Connection peer refused channel request"
                r"|Failed to establish communication channel"
                r"|DTXConnection.*(?:interrupted|invalidated)", re.I)),
)

BUILD_FAILED = re.compile(r"\*\* (?:TEST )?BUILD FAILED \*\*")
TEST_STARTED = re.compile(r"Test Case '-\[")
TEST_FAILED = re.compile(r"Test Case '-\[[^\]]+\]' failed \(")
REUSE_BUILD_MARKS = (
    "Testing started",
    "** TEST BUILD SUCCEEDED **",
    "Test Suite 'All tests' started",
)


def classify(log_text: str, exit_code: int) -> tuple[bool, str]:
    """Return (is_machine_failure, reason)."""
    if exit_code == 0:
        return False, "xcodebuild exited 0"

    if BUILD_FAILED.search(log_text):
        return False, "xcodebuild reported a build failure"

    for label, pattern in MACHINE_PATTERNS:
        if pattern.search(log_text):
            return True, label

    any_test_started = bool(TEST_STARTED.search(log_text))
    any_test_failed = bool(TEST_FAILED.search(log_text))

    if any_test_failed:
        return False, "one or more UI test cases ran and failed"

    if exit_code == 64 and not any_test_started:
        return True, "xcodebuild exited 64 before any UI test started"

    if not any_test_started:
        return True, f"xcodebuild exited {exit_code} before any UI test started (no build failure)"

    return False, f"UI tests executed before xcodebuild exited {exit_code}"


def can_reuse_build(log_text: str) -> bool:
    """True when the log shows xcodebuild finished building before failing."""
    if BUILD_FAILED.search(log_text):
        return False
    return any(mark in log_text for mark in REUSE_BUILD_MARKS) or bool(TEST_STARTED.search(log_text))


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if len(args) == 2 and args[0] == "--can-reuse-build":
        text = Path(args[1]).read_text(encoding="utf-8", errors="replace") if Path(args[1]).exists() else ""
        return 0 if can_reuse_build(text) else 1
    if len(args) != 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    log_path = Path(args[0])
    try:
        exit_code = int(args[1])
    except ValueError:
        print(f"invalid exit code: {args[1]}", file=sys.stderr)
        return 2
    text = log_path.read_text(encoding="utf-8", errors="replace") if log_path.exists() else ""
    is_machine, reason = classify(text, exit_code)
    print(f"{'MACHINE_FAILURE' if is_machine else 'VERDICT'}: {reason}")
    return 0 if is_machine else 1


if __name__ == "__main__":
    raise SystemExit(main())
