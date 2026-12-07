#!/usr/bin/env python3
"""Stop a UI test run early when the owner's Mac does not answer UI tests.

When the runner account's own login session does not answer (it sits in
the background, apart from the owner's session and screen), every UI query
times out and each test fails only after about two minutes; on 12-05 the
first half of the suite used up its 90 minutes that way. This watches the test
output: once two queries have timed out before any test passed, it stops
xcodebuild and leaves a marker file. The workflow's next step then fails,
and scripts/mac_pick.py sends UI tests to GitHub's Macs for two hours.

Usage: ui_screen_watch.py <output log> <xcodebuild pid> <marker file>
"""
import os, signal, subprocess, sys, time

TIMEOUT = 'Timed out while evaluating UI query'
PASSED = "' passed ("
FAILED = "' failed ("
# What a test that failed because the screen or session did not answer says
# (12-06: a run on #371 lost the app's focus in its first ten tests).
NO_SCREEN = (TIMEOUT, 'Timed out while synthesizing event', 'Timed out while setting keyboard modifier',
             'lost focus', 'Running Background', 'not foreground')


def silent(text):
    """True when the screen looks dead: before any test passed, two query
    timeouts, or two failed tests that each show the screen not answering.
    One failed first test is not enough: on the owner's Mac the first
    keystroke of a run often times out once."""
    first_pass = text.find(PASSED)
    head = text if first_pass < 0 else text[:first_pass]
    if head.count(TIMEOUT) >= 2:
        return True
    tests = head.split(FAILED)[:-1]  # the output of each failed test
    # Distinct tests: Xcode's retry on the owner's Mac runs a failed test
    # again, and one test failing twice is not a silent session (12-06).
    names = {t[t.rfind("Test Case '"):] for t in tests if any(sign in t for sign in NO_SCREEN)}
    return len(names) >= 2


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def main(log, pid, marker, poll=10, sleep=time.sleep):
    while alive(pid):
        try:
            text = open(log, errors='replace').read()
        except OSError:
            text = ''
        if PASSED in text and not silent(text):
            return 0  # tests pass: the screen answers
        if silent(text):
            open(marker, 'w').write('the screen did not answer UI tests\n')
            print("::error::The runner account's session on the Mac does not answer UI tests "
                  "(its own session, not the owner's screen). "
                  "Stopping the run; UI tests go to GitHub's Macs for two hours.", flush=True)
            # Its children first (the test runner, the app), then xcodebuild.
            subprocess.run(['pkill', '-TERM', '-P', str(pid)], check=False)
            os.kill(pid, signal.SIGTERM)
            for _ in range(6):
                sleep(5)
                if not alive(pid):
                    break
            else:
                os.kill(pid, signal.SIGKILL)
            return 0
        sleep(poll)
    return 0


if __name__ == '__main__':
    if len(sys.argv) != 4:
        print(__doc__)
        sys.exit(2)
    sys.exit(main(sys.argv[1], int(sys.argv[2]), sys.argv[3]))
