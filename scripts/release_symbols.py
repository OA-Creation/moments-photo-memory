#!/usr/bin/env python3
"""Fails when a release archive lacks the debug symbols of the app it made.

Without the dSYM of exactly that build, a crash report shows addresses instead
of function names, and no later build can replace it. The release workflows run
this before anything is published, then keep the archive's dSYMs folder.

What a dSYM shows is in this public repository already: names of functions,
types and files, and the build machine's paths. The values the workflows take
from secrets go into Info.plist, never into the code.

Usage: scripts/release_symbols.py <path-to-.xcarchive> <path-to-.app>
"""
import plistlib
import re
import subprocess
import sys
from pathlib import Path


def uuids(path):
    out = subprocess.run(['xcrun', 'dwarfdump', '--uuid', str(path)], check=True, capture_output=True, text=True).stdout
    return set(re.findall(r'^UUID: ([0-9A-F-]+) ', out, re.MULTILINE))


def executables(app):
    """The app's own program and that of each extension in it."""
    for bundle in [app, *sorted(app.rglob('*.appex'))]:
        mac = bundle / 'Contents'
        root, programs = (mac, mac / 'MacOS') if mac.is_dir() else (bundle, bundle)
        with open(root / 'Info.plist', 'rb') as handle:
            yield programs / plistlib.load(handle)['CFBundleExecutable']


def missing(archive, app):
    kept = set()
    for dsym in sorted((archive / 'dSYMs').glob('*.dSYM')):
        kept |= uuids(dsym)
    for program in executables(app):
        built = uuids(program)
        if not built or not built <= kept:
            yield program.name


def main(arguments):
    if len(arguments) != 2:
        print(__doc__.splitlines()[-1], file=sys.stderr)
        return 2
    archive, app = map(Path, arguments)
    names = list(missing(archive, app))
    for name in names:
        print(f'::error::The archive holds no debug symbols for {name}; its crash reports could not be read.')
    if not names:
        print(f'debug symbols: OK ({", ".join(p.name for p in executables(app))})')
    return 1 if names else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
