#!/usr/bin/env python3
"""Keeps a test build and the real app apart by name.

Every build is a test build unless the release path says otherwise
(MOMENTS_APP_NAME=Moments, MOMENTS_PHONE_DISPLAY_NAME=Moments), so a build
someone forgot to name can never pass for the real app.

  build_name.py stamp           # a build phase of both apps (project.yml)
  build_name.py check-release APP   # the release scripts and workflows

`stamp` writes the commit count into the built app's Info.plist as
MomentsTestBuildNumber, for the version line in Settings, and on the Mac gives
the app the shown name "Moments 测试版 1.3.0 (1071)" in every language. The file
stays Moments.app, which scripts and UI tests look for, and so must
CFBundleDisplayName in Info.plist: Finder and Spotlight show the translated name
only while those two match (measured on macOS 27.3). CFBundleVersion stays 1: that is
what keeps the updater off in a test build (AppUpdates.startsUpdater). It
changes only names; identifiers, containers and folders are never read or
written here.

`check-release` fails when the app, or anything embedded in it, is not called
exactly what a release is called.
"""
from __future__ import annotations

import os
import plistlib
import subprocess
import sys
from pathlib import Path

RELEASE_NAME = 'Moments'
MARK = '测试'
NAME_KEY = 'CFBundleDisplayName'
BUILD_KEY = 'MomentsTestBuildNumber'
ROOT = Path(__file__).resolve().parents[1]


def read_plist(path: Path) -> dict:
    """A plist or .strings file; Xcode writes the Mac's .strings as UTF-16 text."""
    data = path.read_bytes()
    try:
        return plistlib.loads(data)
    except Exception:  # noqa: BLE001 - whatever plistlib can't read, plutil can
        done = subprocess.run(['plutil', '-convert', 'xml1', '-o', '-', str(path)], check=True, capture_output=True)
        return plistlib.loads(done.stdout)


def write_plist(path: Path, values: dict) -> None:
    path.write_bytes(plistlib.dumps(values, fmt=plistlib.FMT_BINARY))


def commit_count(root: Path = ROOT) -> str | None:
    """The number a release of this commit would carry; None without the whole history."""
    def git(*args: str) -> str:
        done = subprocess.run(['git', *args], cwd=root, capture_output=True, text=True)
        return done.stdout.strip() if done.returncode == 0 else ''
    if git('rev-parse', '--is-shallow-repository') != 'false':
        return None
    return git('rev-list', '--count', 'HEAD') or None


def localized_names(resources: Path) -> list[Path]:
    return sorted(resources.glob('*.lproj/InfoPlist.strings'))


def stamp(env: dict[str, str], build: str | None) -> str | None:
    """Names the built app; returns the full name, or None for a release build."""
    name = env['MOMENTS_BUILD_NAME']
    if name == RELEASE_NAME:
        return None
    if MARK not in name:
        raise SystemExit(f'error: the test build is called "{name}", without "{MARK}"')
    products = Path(env['TARGET_BUILD_DIR'])
    info_path = products / env['INFOPLIST_PATH']
    info = read_plist(info_path)
    full = f"{name} {info['CFBundleShortVersionString']} ({build or '?'})"
    if build:
        info[BUILD_KEY] = build
    if env.get('PLATFORM_NAME') == 'macosx':
        info['LSHasLocalizedDisplayName'] = True
        translated = localized_names(products / env['UNLOCALIZED_RESOURCES_FOLDER_PATH'])
        if not translated:
            raise SystemExit('error: the app has no InfoPlist.strings to put the test name in')
        for path in translated:
            write_plist(path, {**read_plist(path), NAME_KEY: full})
    write_plist(info_path, info)
    return full


def release_problems(app: Path) -> list[str]:
    problems = []
    if MARK in app.name:
        problems.append(f'the file is called {app.name}')
    bundles = [app, *(p for p in sorted(app.rglob('*.appex')) if p.is_dir())]
    for bundle in bundles:
        contents = bundle / 'Contents' if (bundle / 'Contents').is_dir() else bundle
        info = read_plist(contents / 'Info.plist')
        where = bundle.name
        if bundle == app and info.get(NAME_KEY) != RELEASE_NAME:
            problems.append(f'{where}: {NAME_KEY} is "{info.get(NAME_KEY)}", expected "{RELEASE_NAME}"')
        if BUILD_KEY in info:
            problems.append(f'{where}: Info.plist has {BUILD_KEY}, which only test builds carry')
        resources = contents / 'Resources' if (contents / 'Resources').is_dir() else contents
        named = [(contents / 'Info.plist', info), *((p, read_plist(p)) for p in localized_names(resources))]
        for path, values in named:
            for key in (NAME_KEY, 'CFBundleName'):
                if MARK in str(values.get(key, '')):
                    problems.append(f'{where}: {path.relative_to(bundle)} calls it "{values[key]}" ({key})')
            if bundle == app and path.suffix == '.strings' and values.get(NAME_KEY, RELEASE_NAME) != RELEASE_NAME:
                problems.append(f'{where}: {path.relative_to(bundle)} calls it "{values[NAME_KEY]}"')
    return list(dict.fromkeys(problems))


def main(argv: list[str]) -> int:
    for stream in (sys.stdout, sys.stderr):  # Xcode may run a build phase in an ASCII locale
        if hasattr(stream, 'reconfigure'):
            stream.reconfigure(errors='backslashreplace')
    if argv == ['stamp']:
        full = stamp(dict(os.environ), commit_count())
        print(f'test build: {full}' if full else f'release name: {RELEASE_NAME}')
        return 0
    if len(argv) == 2 and argv[0] == 'check-release':
        problems = release_problems(Path(argv[1]))
        for problem in problems:
            print(f'error: a release must carry the plain name: {problem}', file=sys.stderr)
        return 1 if problems else 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == '__main__':
    raise SystemExit(main(sys.argv[1:]))
