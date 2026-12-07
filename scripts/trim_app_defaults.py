#!/usr/bin/env python3
"""Drop the window-size keys that app launches pile up in the app's
defaults on the owner's Mac (account macci, CI only).

macOS stores a window's frame and its split view's column widths under
keys like "NSWindow Frame ..." and "NSSplitView Subview Frames
SwiftUI.WindowGroup<...>". Thousands of test launches left 4,601 of them,
the domain passed 4 MB, and from 12-06 09:37 macOS refused every write to
it, so every test that writes UserDefaults.standard failed with
"Attempting to store >= 4194304 bytes".

Every other key stays (the daily check sets MomentsPhotoReplica here). It
prints only counts and sizes, never key names or values.

  trim_app_defaults.py [domain]    default com.momentsphotomemory.Moments
"""
import os, plistlib, subprocess, sys, tempfile

DOMAIN = 'com.momentsphotomemory.Moments'
WINDOW_KEYS = ('NSWindow Frame ', 'NSSplitView Subview Frames ')


def window_key(key):
    return key.startswith(WINDOW_KEYS)


def trimmed(values):
    """(the values to keep, how many keys go)."""
    keep = {k: v for k, v in values.items() if not window_key(k)}
    return keep, len(values) - len(keep)


def defaults(*args, stdin=None):
    """Runs defaults, never for longer than a minute (12-06: a first version
    sat in this step for 23 minutes)."""
    return subprocess.run(['defaults', *args], capture_output=True, timeout=60, input=stdin)


def export(domain):
    done = defaults('export', domain, '-')
    if done.returncode != 0 or not done.stdout:
        return None
    return done.stdout


def window_keys_left(domain):
    raw = export(domain)
    return sum(1 for k in plistlib.loads(raw) if window_key(k)) if raw else 0


def say(step, done):
    """One line on how a defaults call went; its error text names no keys."""
    err = done.stderr.decode(errors='replace').strip().splitlines()
    print(f'  {step}: exit {done.returncode}' + (f' ({err[-1][:200]})' if err else ''), flush=True)


def rewrite_file(domain, keep):
    """Writes the kept keys straight to the domain's file and restarts this
    account's preferences daemon so it reads the file again. Used when
    macOS refuses to change an oversized domain through defaults (12-06:
    deleting a 9 MB domain changed nothing). Only this account's cfprefsd
    can be stopped from here; it starts again on the next request."""
    path = os.path.expanduser(f'~/Library/Preferences/{domain}.plist')
    tmp = path + '.trim'
    with open(tmp, 'wb') as f:
        plistlib.dump(keep, f, fmt=plistlib.FMT_BINARY)
    os.replace(tmp, path)
    done = subprocess.run(['killall', '-u', os.environ.get('USER', ''), 'cfprefsd'], capture_output=True, timeout=30)
    print(f'  rewrote the file and restarted cfprefsd: exit {done.returncode}', flush=True)


def main(argv):
    domain = argv[1] if len(argv) > 1 else DOMAIN
    raw = export(domain)
    if raw is None:
        print(f'{domain}: no saved settings', flush=True)
        return 0
    values = plistlib.loads(raw)
    keep, gone = trimmed(values)
    print(f'{domain}: {len(values)} keys, {len(raw) / 1e6:.2f} MB; {gone} window-size keys to drop', flush=True)
    if not gone:
        return 0
    # Delete the whole domain in one call, then put the other keys back:
    # one key at a time rewrites the whole oversized file each time.
    say('delete the domain', defaults('delete', domain))
    if window_keys_left(domain):
        rewrite_file(domain, keep)
    elif keep:
        with tempfile.NamedTemporaryFile(suffix='.plist') as f:
            f.write(plistlib.dumps(keep, fmt=plistlib.FMT_BINARY))
            f.flush()
            say('put the other keys back', defaults('import', domain, f.name))
    after = export(domain) or b''
    values = plistlib.loads(after) if after else {}
    left = sum(1 for k in values if window_key(k))
    print(f'{domain}: now {len(values)} keys, {len(after) / 1e6:.2f} MB, {left} window-size keys', flush=True)
    if left:
        print(f'::warning::{left} window-size keys are still in {domain}', flush=True)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
