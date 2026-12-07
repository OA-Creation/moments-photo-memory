#!/usr/bin/env python3
"""Say what state the runner account's login session is in, on the owner's Mac.

The runner account (`macci`) is not the account the owner works in. It
has its own login session in the background, and macOS only lets UI tests
drive a session that is logged in and not locked (Apple DTS, developer
forums thread 840965). When that session did not answer UI tests on 12-06,
the owner's own screen was unlocked the whole time, so this prints the
runner session's own state from `ioreg` (IOConsoleUsers), which needs no
permission and names no account:

    runner session: logged in yes, on the screen no, locked yes;
    another account is on the screen

Exit code 0 always: this only reports.
"""
import os, plistlib, subprocess, sys


def console_users(plist):
    """The IOConsoleUsers list found anywhere in ioreg's plist output."""
    if isinstance(plist, dict):
        if 'IOConsoleUsers' in plist:
            return plist['IOConsoleUsers']
        for value in plist.values():
            found = console_users(value)
            if found is not None:
                return found
    elif isinstance(plist, list):
        for value in plist:
            found = console_users(value)
            if found is not None:
                return found
    return None


def yes(flag):
    return 'yes' if flag else 'no'


def describe(users, uid):
    if users is None:
        return 'runner session: unknown (no IOConsoleUsers in ioreg)'
    mine = [u for u in users if u.get('kCGSSessionUserIDKey') == uid]
    others_on_screen = any(u.get('kCGSSessionOnConsoleKey') for u in users if u.get('kCGSSessionUserIDKey') != uid)
    if not mine:
        line = 'runner session: none (the runner account is not logged in to the screen at all)'
    else:
        s = mine[0]
        line = (f"runner session: logged in {yes(s.get('kCGSessionLoginDoneKey', True))}, "
                f"on the screen {yes(s.get('kCGSSessionOnConsoleKey'))}, "
                f"locked {yes(s.get('CGSSessionScreenIsLocked'))}")
    if others_on_screen:
        line += '; another account is on the screen'
    return line


def main():
    try:
        out = subprocess.run(['ioreg', '-n', 'Root', '-d1', '-a'], capture_output=True, timeout=30).stdout
        users = console_users(plistlib.loads(out))
    except Exception as error:  # ioreg missing, not a plist, too slow
        print(f'runner session: unknown ({type(error).__name__})')
        return 0
    print(describe(users, os.getuid()))
    return 0


if __name__ == '__main__':
    sys.exit(main())
