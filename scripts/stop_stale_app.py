#!/usr/bin/env python3
"""Stop copies of Moments and its UI test runner left running in the runner
account on the owner's Mac.

A test run that was killed or hung can leave the app behind (12-07: one
had been running for hours), and xcodebuild's next test host or UI test
then may never connect ("The test runner hung before establishing
connection") and throw a pull request out of the merge queue. Both
parallel-lane runners and the window lane run as the same account, so only
copies older than any job (STALE_MINUTES) are stopped, never one a running
job just started. Prints process ids and ages only, no paths.

Exit code 0 always.
"""
import os, re, signal, subprocess, sys, time

STALE_MINUTES = 100  # longer than any job on the Mac (the window lane's limit is 90)
NAMES = ('/Moments.app/Contents/MacOS/Moments', '/MomentsUITests-Runner.app/Contents/MacOS/MomentsUITests-Runner')


def minutes(etime):
    """ps's elapsed time, [[dd-]hh:]mm:ss, in minutes."""
    match = re.fullmatch(r'(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+)', etime.strip())
    if not match:
        return 0
    days, hours, mins, secs = (int(part or 0) for part in match.groups())
    return days * 1440 + hours * 60 + mins + secs / 60


def stale(ps_output, limit=STALE_MINUTES):
    """(pid, minutes) of each copy of the app or its UI test runner older than limit."""
    found = []
    for line in ps_output.splitlines():
        parts = line.split(None, 2)
        if len(parts) < 3 or not parts[0].isdigit():
            continue
        pid, etime, command = parts
        if any(command.split(' -')[0].endswith(name) for name in NAMES) and minutes(etime) >= limit:
            found.append((int(pid), minutes(etime)))
    return found


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def main(sleep=time.sleep):
    try:
        out = subprocess.run(['ps', '-U', str(os.getuid()), '-o', 'pid=,etime=,command='],
                             capture_output=True, text=True, timeout=30).stdout
    except Exception as error:
        print(f'could not list processes ({type(error).__name__})')
        return 0
    found = stale(out)
    for pid, age in found:
        print(f'stopping a copy of Moments or its UI test runner left running for {age:.0f} minutes (pid {pid})')
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            continue
    if found:
        sleep(5)
    for pid, _ in found:
        if alive(pid):
            try:
                os.kill(pid, signal.SIGKILL)
                print(f'pid {pid} did not stop; killed it')
            except OSError:
                pass
    if not found:
        print('no copy of Moments was left running')
    return 0


if __name__ == '__main__':
    sys.exit(main())
