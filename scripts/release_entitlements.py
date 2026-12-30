#!/usr/bin/env python3
"""Fails when a release would lose the right to make one-time invitation links.

The app may only make a link that lets one person in, without knowing their
Apple account, when it is signed with
`com.apple.developer.icloud-extended-share-access` = InProcessOneTimeLinks and
its provisioning profile allows that. Without it the app still builds, and the
partner cannot join: nobody would notice before the invitation fails. The same
key's InProcessShareAccessRequests lets a chapter for friends take requests to
join; without it CloudKit ends the app there.

The app's own entitlements file decides. When it asks for the key, the profile
must allow it (checked before the build) and the signed app must carry it
(checked before anything is published). When it does not ask, there is nothing
to check. No value from a profile is printed.

Usage: scripts/release_entitlements.py profile <the app's .entitlements> <profile>
       scripts/release_entitlements.py signed <the app's .entitlements> <the signed app's entitlements, as a plist>
"""
import plistlib
import subprocess
import sys
from pathlib import Path

KEY = 'com.apple.developer.icloud-extended-share-access'


def values(entitlements):
    value = entitlements.get(KEY, [])
    return set(value) if isinstance(value, list) else {value}


def read_profile(path):
    """The entitlements a provisioning profile allows: on the Mac, and on the Linux job that runs first."""
    if sys.platform == 'darwin':
        command = ['security', 'cms', '-D', '-i', str(path)]
    else:
        command = ['openssl', 'smime', '-verify', '-noverify', '-inform', 'DER', '-in', str(path)]
    return plistlib.loads(subprocess.run(command, check=True, capture_output=True).stdout)['Entitlements']


def main(arguments):
    if len(arguments) != 3 or arguments[0] not in ('profile', 'signed'):
        print(__doc__, file=sys.stderr)
        return 2
    mode, wanted_path, actual_path = arguments[0], *map(Path, arguments[1:])
    wanted = values(plistlib.loads(wanted_path.read_bytes()))
    if not wanted:
        print(f'{wanted_path.name} does not ask for {KEY}: nothing to check')
        return 0
    if mode == 'profile':
        actual = values(read_profile(actual_path))
        # Apple writes "*" where a profile allows every value of a key.
        good = wanted <= actual or '*' in actual
        problem = ('The provisioning profile does not allow it. Make the profile again '
                   'at developer.apple.com and replace its GitHub secret.')
    else:
        good = wanted <= values(plistlib.loads(actual_path.read_bytes()))
        problem = 'The signed app does not carry it, so its invitation links would let nobody in.'
    if not good:
        print(f'::error::{wanted_path.name} asks for {KEY} ({", ".join(sorted(wanted))}). {problem}')
        return 1
    print(f'{KEY}: OK ({mode})')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
