#!/usr/bin/env python3
"""Helpers for the iPhone checks (.github/workflows/ios.yml).

  ios_ci.py changed BASE [HEAD]
      Prints true when the commits between BASE and HEAD touch anything the
      iPhone app is built from: its own sources and tests, a file it shares
      with the Mac app (macos/ios-shared-sources.txt), MomentsCore, the
      project, its configuration and resources, or the iPhone checks
      themselves. Otherwise false, and the Mac is left free.

  ios_ci.py simulator create NAME     (macOS) creates an iPhone simulator of
      its own for this job, on the newest iOS 26-or-later runtime the
      selected Xcode can run; removes a leftover of the same name first.
      Prints its id.
  ios_ci.py simulator delete NAME     (macOS) removes it again.

  ios_ci.py smoke UDID APP BUNDLE_ID [SHOTS_DIR]
      (macOS) installs the app on the simulator and launches it in English,
      German and Chinese, in light and dark appearance; fails when it does
      not stay running. With SHOTS_DIR, saves a screenshot of each launch
      (only on GitHub's Macs: nothing captured on the owner's Mac goes into
      public logs or artifacts).

  ios_ci.py tour-tests
      Prints the iPhone release tour's test classes, one
      `MomentsPhoneUITests/<class>` per line: every class in a file of
      macos/Tests/MomentsPhoneUITests/ with "Tour" in its name that
      subclasses PhoneTourCase (one per page). ios.yml runs only these in
      its tour job.

  ios_ci.py status-bar UDID
      (macOS) fixes the simulator's status bar (9:41, full battery and
      signal) so the tour's shots do not change from run to run.
"""
import json
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SHARED_LIST = 'macos/ios-shared-sources.txt'
APP = 'macos/Sources/Moments/'
MIN_IOS = (26, 0)

# Paths (prefixes) the iPhone app is built from, beside the shared sources.
IPHONE_PATHS = (
    'macos/Sources/MomentsPhone/',
    'macos/Sources/MomentsShareExtension/',
    'macos/Sources/MomentsWidgets/',
    'macos/Tests/MomentsPhone',
    'macos/MomentsCore/',
    'macos/project.yml',
    'macos/MomentsPhone-shared.yml',
    SHARED_LIST,
    'macos/Config/MomentsPhone',
    'macos/Config/MomentsShareExtension',
    'macos/Config/Signing.xcconfig',
    'macos/Sources/Moments/Resources/',
    'macos/Sources/Moments/Assets.xcassets/',
    'macos/Sources/Moments/AppIcon.icon/',
    # The synthetic seed Debug builds carry for the demo states and tests.
    'demo/sample-data.json',
    '.github/workflows/ios.yml',
    '.github/actions/',
    'scripts/ios_ci.py',
    'scripts/ios_shared_sources.py',
    'scripts/mac_pick.py',
    # The Mac half of the test app's self-check, type-checked in ios.yml.
    'scripts/iphone_selfcheck_mac.swift',
)


def shared_sources(text):
    names = []
    for line in text.splitlines():
        line = line.split('#', 1)[0].strip()
        if line:
            names.append(APP + line)
    return names


def touches_iphone(changed_files, shared_list_text):
    shared = set(shared_sources(shared_list_text))
    for name in changed_files:
        if name in shared or name.startswith(IPHONE_PATHS):
            return True
    return False


def git(*args):
    return subprocess.run(['git', '-c', 'core.quotePath=false', *args], cwd=ROOT,
                          capture_output=True, text=True, check=True).stdout


def changed(base, head='HEAD'):
    files = git('diff', '--name-only', f'{base}...{head}').splitlines()
    # Both sides of a change to the list count: a file taken off the list
    # changes what the iPhone app builds just as much as one added.
    text = (ROOT / SHARED_LIST).read_text()
    try:
        text += '\n' + git('show', f'{base}:{SHARED_LIST}')
    except subprocess.CalledProcessError:
        pass
    return touches_iphone(files, text)


def pick_device(devices_json, sdk_version):
    """The newest iOS runtime >= MIN_IOS and <= the SDK, and its first
    iPhone: (runtime identifier, device type identifier, name)."""
    sdk = tuple(int(part) for part in sdk_version.split('.')[:2])
    found = []
    for runtime, devices in devices_json['devices'].items():
        match = re.search(r'iOS-(\d+)-(\d+)', runtime)
        if not match:
            continue
        version = (int(match.group(1)), int(match.group(2)))
        if version < MIN_IOS or version > sdk:
            continue
        iphones = [d for d in devices if d.get('isAvailable', True) and d['name'].startswith('iPhone')]
        if iphones:
            found.append((version, runtime, iphones[0]['deviceTypeIdentifier'], iphones[0]['name']))
    if not found:
        return None
    found.sort(key=lambda entry: entry[0], reverse=True)
    _, runtime, device_type, name = found[0]
    return runtime, device_type, name


def xcrun(*args, check=True):
    return subprocess.run(['xcrun', *args], capture_output=True, text=True, check=check).stdout


def delete_named(name):
    listing = json.loads(xcrun('simctl', 'list', 'devices', '-j'))
    for devices in listing['devices'].values():
        for device in devices:
            if device['name'] == name:
                xcrun('simctl', 'shutdown', device['udid'], check=False)
                xcrun('simctl', 'delete', device['udid'], check=False)
                print(f'removed simulator {name} ({device["udid"]})', file=sys.stderr)


def create(name):
    delete_named(name)
    sdk = xcrun('--sdk', 'iphonesimulator', '--show-sdk-version').strip()
    picked = pick_device(json.loads(xcrun('simctl', 'list', 'devices', 'available', '-j')), sdk)
    if not picked:
        sys.exit(f'no iPhone simulator with iOS {MIN_IOS[0]} or later for SDK {sdk}')
    runtime, device_type, model = picked
    udid = xcrun('simctl', 'create', name, device_type, runtime).strip()
    print(f'created {name}: {model} on {runtime} ({udid})', file=sys.stderr)
    print(udid)


LAUNCHES = [
    ('en', 'en_US', 'light'), ('de', 'de_DE', 'light'), ('zh-Hans', 'zh_CN', 'light'),
    ('en', 'en_US', 'dark'), ('de', 'de_DE', 'dark'), ('zh-Hans', 'zh_CN', 'dark'),
]


def running_in(listing, bundle_id):
    """Whether `launchctl list` (PID, status, label per line) shows the app
    with a process; an earlier launch may still be listed without one."""
    for line in listing.splitlines():
        parts = line.split('\t')
        if len(parts) == 3 and f'UIKitApplication:{bundle_id}[' in parts[2] and parts[0] not in ('-', ''):
            return True
    return False


def running(udid, bundle_id):
    return running_in(xcrun('simctl', 'spawn', udid, 'launchctl', 'list', check=False), bundle_id)


def smoke(udid, app, bundle_id, shots=None):
    xcrun('simctl', 'boot', udid, check=False)
    xcrun('simctl', 'bootstatus', udid, '-b')
    xcrun('simctl', 'install', udid, app)
    if shots:
        Path(shots).mkdir(parents=True, exist_ok=True)
    failures = []
    for language, locale, appearance in LAUNCHES:
        xcrun('simctl', 'ui', udid, 'appearance', appearance)
        xcrun('simctl', 'launch', '--terminate-running-process', udid, bundle_id,
              '-AppleLanguages', f'({language})', '-AppleLocale', locale)
        time.sleep(5)
        alive = running(udid, bundle_id)
        print(f'{language} {appearance}: {"running" if alive else "NOT RUNNING"}')
        if not alive:
            failures.append(f'{language} {appearance}')
        elif shots:
            xcrun('simctl', 'io', udid, 'screenshot', str(Path(shots) / f'{language}-{appearance}.png'))
    xcrun('simctl', 'terminate', udid, bundle_id, check=False)
    if failures:
        sys.exit('the app did not stay running: ' + ', '.join(failures))


TOUR_FOLDER = 'macos/Tests/MomentsPhoneUITests'
TOUR_CLASS = re.compile(r'^\s*(?:final\s+)?class\s+(\w+)\s*:\s*PhoneTourCase\b', re.MULTILINE)


def tour_tests(root=ROOT):
    found = []
    for path in sorted((root / TOUR_FOLDER).glob('*.swift')):
        if 'Tour' not in path.name:
            continue
        found += [f'MomentsPhoneUITests/{name}' for name in TOUR_CLASS.findall(path.read_text(encoding='utf-8'))]
    return found


def status_bar(udid):
    xcrun('simctl', 'status_bar', udid, 'override', '--time', '9:41', '--dataNetwork', 'wifi',
          '--wifiMode', 'active', '--wifiBars', '3', '--cellularMode', 'active', '--cellularBars', '4',
          '--batteryState', 'charged', '--batteryLevel', '100')


def main(argv):
    if len(argv) in (2, 3) and argv[0] == 'changed':
        print('true' if changed(*argv[1:]) else 'false')
    elif len(argv) == 3 and argv[:2] == ['simulator', 'create']:
        create(argv[2])
    elif len(argv) == 3 and argv[:2] == ['simulator', 'delete']:
        delete_named(argv[2])
    elif len(argv) in (4, 5) and argv[0] == 'smoke':
        smoke(*argv[1:])
    elif argv == ['tour-tests']:
        tests = tour_tests()
        if not tests:
            print(f'no tour classes in {TOUR_FOLDER}', file=sys.stderr)
            return 1
        print('\n'.join(tests))
    elif len(argv) == 2 and argv[0] == 'status-bar':
        status_bar(argv[1])
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
