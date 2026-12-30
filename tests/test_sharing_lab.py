"""The sharing lab's script: mailbox, scenario and report, against two fake
apps that answer through the same folders as the real one and share a fake
cloud. No Mac, no iCloud: this checks the script's own logic on Linux."""
from pathlib import Path
from types import SimpleNamespace
import contextlib
import copy
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock

ROOT = Path(__file__).resolve().parents[1]


def module(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / 'scripts' / f'{name}.py')
    value = importlib.util.module_from_spec(spec)
    # Dataclasses look their module up while the class is made.
    sys.modules[name] = value
    spec.loader.exec_module(value)
    return value


lab = module('sharing_lab')


class FakeCloud:
    """One shared zone: the owner's shared trips and the memories on their
    photos, plus who has accepted."""

    def __init__(self):
        self.lock = threading.Lock()
        self.trips = {}       # id -> {"name", "photos"}
        self.own_trips = {}   # owner's moments-own trips: id -> {"name", "photos"}
        self.trip_extra = {}  # id -> {unknown_field: value}
        self.trip_tags = {}   # id -> int change tag
        self.memories = {}    # id -> {"photo", "text", "by"}
        self.invited = None
        self.one_time = None  # the one-time link handed out
        self.links = 0
        self.claimed = False  # someone joined with it
        self.accepted = False
        self.zone = False
        self.now = 0.0        # moved on by the sleeps of a test that asks
        self.echo = None      # (trip, when) of a removal still to come back


class FakeApp(threading.Thread):
    """Answers lab commands like SharingLabRemote, with sync against FakeCloud.
    `faults` switches off one behaviour to see the script report it."""

    NOT_INVITED = 'refused: not invited <CKError 0x1: "Permission Failure" (10/2007)>'

    def __init__(self, folder, role, cloud, account, faults=(), pid=None):
        super().__init__(daemon=True)
        self.mailbox = Path(folder)
        self.role = role
        self.cloud = cloud
        self.account = account
        self.faults = set(faults)
        self.trips = {}
        self.memories = {}
        self.shared = set()
        self.phase = 'notShared'
        self.stopped = threading.Event()
        self.counter = 0
        # The lab's "iCloud is full" switch: memories written meanwhile are
        # held on this Mac until a try after there is space again.
        self.full_switch = False
        self.storage_full = False
        self.held = set()
        # The lab's "iCloud is busy" switch: memories written meanwhile wait
        # on this Mac and its page says iCloud is busy; while it says so the
        # app tries again by itself, which sends them once iCloud is free
        # (review item 11).
        self.busy_switch = False
        # What the Sharing page says went wrong (`SyncTrouble`), or None.
        self.trouble = None
        # Backups of this library, a restore asked for (it runs when the
        # app starts again) and the one the last start carried out.
        self.backups = {}
        self.pending_restore = None
        self.restored = None
        # Restored and not yet through the whole zone again.
        self.catching_up = False
        # Personal own-zone (`moments-own`) state on the owner's Mac.
        self.own_zone_active = 'no-own-zone' not in self.faults
        self.own_catching_up = False
        self.own_pending = 0
        # The old way: the restore took the sharing settings with it.
        self.sharing_off = False
        self.pid = pid or (4242 if role == 'owner' else 4343)
        # With the 'no-push' fault no push ever comes: like CKSyncEngine,
        # the app brings in the other Mac's changes only at launch (its
        # first fetch while shared), then never again.
        self.launch_fetch = True
        # Errors to answer a command with before doing it: op -> texts.
        self.fail_next = {}
        # The lab's "no connection" switch: nothing syncs, and leaving or
        # stopping fails as offline; memories written meanwhile wait.
        self.offline = False
        # Why the last try to leave or stop sharing kept this Mac in it.
        self.exit_problem = None
        # The lab's "iCloud refuses" switch: the next try to leave or stop
        # sharing is refused while syncing goes on.
        self.refuse_exit = False
        # Syncing never started again after a stop that kept the share
        # (only with the 'no-resume' fault); a reopen starts it.
        self.stalled = False
        # The lab's "signed out of iCloud" switch: drops the engine and goes
        # to signedOut until set back to real.
        self.account_signed_out = False
        self.saved_phase = None
        self.account_problem = None
        self.engine_missing = False
        self.unsent_asked = 0

    def carry_over(self, old):
        """The library and settings of the app that quit, as a reopened
        app finds them. A restore asked for runs first: sharing settings
        are not part of a backup and stay; changes held for a full iCloud
        belonged to the library that was replaced. Otherwise what waited
        to be sent is kept on disk and goes once the app runs again (the
        pretended offline ends with the app)."""
        self.trips = json.loads(json.dumps(old.trips))
        self.memories = json.loads(json.dumps(old.memories))
        self.shared = set(old.shared)
        self.phase = old.phase
        self.counter = old.counter
        if 'account-no-sync-after' in self.faults or 'second-device-no-sync' in self.faults:
            self.stalled = old.stalled
        self.full_switch, self.storage_full, self.held = old.full_switch, old.storage_full, set(old.held)
        self.backups = old.backups
        # What CloudKit is set to answer goes on with the role's next app.
        self.fail_next = old.fail_next
        if not old.pending_restore and 'stop-loses-sync-state' in self.faults:
            # With no sync state the app fetches the zone again, and the
            # zone's copy of a memory replaces what waited to be sent.
            self.held = set()
            with self.cloud.lock:
                for mid in old.held:
                    if mid in self.cloud.memories:
                        self.memories[mid] = dict(self.cloud.memories[mid])
        if 'offline-stop-forgets' in self.faults and old.exit_problem == 'offline':
            # The old way: a try to leave offline forgot the share on disk.
            self.shared, self.phase = set(), 'notShared'
        if old.pending_restore and 'restore-ignored' not in self.faults:
            backup = self.backups[old.pending_restore]
            self.trips, self.memories = copy.deepcopy(backup['trips']), copy.deepcopy(backup['memories'])
            if 'restore-keeps-unsent' in self.faults:
                if 'lab-trip-2' in old.trips and 'lab-trip-2' in self.trips:
                    self.trips['lab-trip-2']['name'] = old.trips['lab-trip-2']['name']
                if 'lab-private' in old.trips and 'lab-private' in self.trips:
                    self.trips['lab-private']['name'] = old.trips['lab-private']['name']
            self.restored = {'backupDate': backup['date'], 'failure': None}
            self.held = set()
            self.own_pending = 0
            if 'restore-reshares' in self.faults:
                # The trips shared when the backup was made, as if the
                # settings came back with the library.
                self.shared = set(backup['shared'])
            if 'restore-stops-sharing' in self.faults:
                self.shared, self.phase, self.sharing_off = set(), 'notShared', True
            else:
                self.catching_up = 'own-catching-up-only' not in self.faults
                self.own_catching_up = self.own_zone_active
                if 'own-catching-up-only' in self.faults:
                    # Simulate shared zone having already caught up before the
                    # first status check while ownSync.catchingUp is still True.
                    with self.cloud.lock:
                        for tid, t in self.cloud.trips.items():
                            if tid in self.trips:
                                self.trips[tid]['name'] = t['name']
                        for mid, m in self.cloud.memories.items():
                            self.memories.setdefault(mid, dict(m))

    def may_fetch(self):
        if 'no-push' not in self.faults:
            return True
        fetch, self.launch_fetch = self.launch_fetch, False
        return fetch

    def run(self):
        (self.mailbox / 'inbox').mkdir(parents=True, exist_ok=True)
        (self.mailbox / 'outbox').mkdir(parents=True, exist_ok=True)
        (self.mailbox / 'hello.json').write_text(json.dumps(self.status()))
        while not self.stopped.is_set():
            for path in sorted((self.mailbox / 'inbox').glob('*.json')):
                try:
                    command = json.loads(path.read_text())
                except FileNotFoundError:
                    # The script emptied the mailbox to start the app again.
                    continue
                try:
                    result, ok, error = self.perform(command['op'], command['args']), True, None
                except Exception as exc:  # noqa: BLE001 - the answer carries it
                    result, ok, error = {}, False, str(exc)
                answer = {'id': command['id'], 'op': command['op'], 'ok': ok, 'error': error,
                          'seconds': 0.0, 'result': result}
                (self.mailbox / 'outbox' / path.name).write_text(json.dumps(answer))
                path.unlink(missing_ok=True)
            # While the page says to wait, the app tries again by itself
            # (unless the 'never-retries' fault says it does not).
            if self.trouble in ('busy', 'offline') and 'never-retries' not in self.faults:
                self.sync()
            time.sleep(0.005)

    def status(self):
        phase = 'checking' if 'stuck-checking' in self.faults else self.phase
        engine_running = phase in ('invited', 'sharedOwner', 'sharedPartner') and not self.account_signed_out and not self.engine_missing
        if 'account-engine-stays-running' in self.faults and self.account_signed_out:
            engine_running = True
        return {'phase': phase, 'environment': 'development', 'sharedTrips': sorted(self.shared),
                'ownZoneActive': self.own_zone_active,
                'sync': {'pending': len(self.held), 'syncing': False, 'storageFull': self.storage_full,
                         'trouble': self.trouble,
                         'errorCode': 'CKErrorDomain/25' if self.storage_full else None,
                         'catchingUp': self.catching_up},
                'ownSync': {'pending': self.own_pending, 'syncing': False, 'storageFull': False,
                            'trouble': None, 'errorCode': None,
                            'catchingUp': self.own_catching_up},
                'account': {'phase': phase, 'accountProblem': self.account_problem,
                            'engineRunning': engine_running},
                'pid': self.pid,
                'lastError': None, 'restore': self.restored, 'exitProblem': self.exit_problem,
                'offline': self.offline}

    def snapshot(self):
        result = self.status()
        result['trips'] = [
            {'id': tid, 'name': t['name'], 'photos': sorted(t['photos']), 'fromPartner': len(t['photos']) if t['partner'] else 0,
             'partnerPreviews': len(t['photos']) if t['partner'] else 0, 'shared': tid in self.shared}
            for tid, t in sorted(self.trips.items())
        ]
        if 'unshare-loses-own-words' in self.faults and 'lab-trip-2' not in self.trips:
            self.memories = {mid: m for mid, m in self.memories.items() if not m['photo'].startswith('lab-trip-2-')}
        result['memories'] = [{'id': mid, 'photo': m['photo'], 'text': m['text'], 'mine': m['by'] == self.role}
                              for mid, m in sorted(self.memories.items())
                              if 'unshare-loses-words' not in self.faults or m['by'] == self.role
                              or any(m['photo'].startswith(tid + '-') for tid in self.shared)]
        return result

    def perform(self, op, args):
        if self.fail_next.get(op):
            error = self.fail_next[op].pop(0)
            if error is not None:
                raise RuntimeError(error)
        c = self.cloud
        if op == 'ping':
            return self.status()
        if op == 'snapshot':
            shown = self.snapshot()
            if 'busy-forgets' in self.faults and self.trouble == 'busy':
                # The line goes once read, as if a fetch iCloud answered had
                # ended it while iCloud still refuses every change.
                self.trouble = None
            return shown
        if op == 'seed':
            for spec in json.loads(args['trips']):
                self.trips.setdefault(spec['id'], {'name': spec['name'], 'partner': False,
                                                   'photos': [f"{spec['id']}-p{i}" for i in range(spec['photos'])]})
            return self.snapshot()
        if op == 'writeMemory':
            if not any(args['photo'] in t['photos'] for t in self.trips.values()):
                raise RuntimeError(f"not found: photo {args['photo']}")
            # As in the app: writing on a photo again adds a line to this
            # person's memory there.
            mid = next((k for k, m in self.memories.items() if m['photo'] == args['photo'] and m['by'] == self.role),
                       None)
            if mid:
                self.memories[mid]['text'] += '\n' + args['text']
            else:
                self.counter += 1
                mid = f'{self.role}-m{self.counter}'
                self.memories[mid] = {'photo': args['photo'], 'text': args['text'], 'by': self.role}
            if (self.full_switch or self.storage_full) and 'never-shows-full' not in self.faults:
                self.held.add(mid)
            if self.busy_switch:
                self.held.add(mid)
            if self.offline or self.stalled:
                self.held.add(mid)
            return self.snapshot()
        if op == 'renameTrip':
            self.trips[args['trip']]['name'] = args['name']
            if self.role == 'owner' and self.own_zone_active:
                self.own_pending += 1
            return self.snapshot()
        if op == 'stampUnknownField':
            if self.phase not in ('invited', 'sharedOwner', 'sharedPartner'):
                raise RuntimeError('refused: not syncing (no share on this Mac)')
            tid = args['trip']
            field = args.get('field', 'labUnknownField')
            value = args['value']
            with c.lock:
                if tid not in c.trips:
                    raise RuntimeError(f'not found: synced trip {tid}')
                c.trip_extra.setdefault(tid, {})[field] = value
                c.trip_tags[tid] = c.trip_tags.get(tid, 1) + 1
                tag = str(c.trip_tags[tid])
            result = self.status()
            result.update({'field': field, 'value': value, 'changeTag': tag})
            return result
        if op == 'readUnknownField':
            if self.phase not in ('invited', 'sharedOwner', 'sharedPartner'):
                raise RuntimeError('refused: not syncing (no share on this Mac)')
            tid = args['trip']
            field = args.get('field', 'labUnknownField')
            with c.lock:
                if tid not in c.trips:
                    raise RuntimeError(f'not found: synced trip {tid}')
                value = c.trip_extra.get(tid, {}).get(field)
                override_name = c.trips[tid]['name']
                tag = str(c.trip_tags.get(tid, 1))
            result = self.status()
            result.update({'field': field, 'value': value, 'overrideName': override_name, 'changeTag': tag})
            return result
        if op in ('shareTrip', 'unshareTrip'):
            if 'share-noop' not in self.faults:
                (self.shared.add if op == 'shareTrip' else self.shared.discard)(args['trip'])
            if op == 'unshareTrip' and 'own-removal-echo' in self.faults:
                # His own deletion comes back with a later read of the zone,
                # which the app makes at most every 15 s.
                c.echo = (args['trip'], c.now)
            return self.status()
        if op == 'invite':
            # The owner's sync engine starts here and fetches once.
            self.may_fetch()
            with c.lock:
                c.zone, c.invited = True, args['account']
            self.shared |= set(args['trips'].split(','))
            self.phase = 'invited'
            result = self.status()
            result['url'] = 'https://www.icloud.com/share/fake'
            return result
        if op in ('plainLink', 'inviteByLink'):
            with c.lock:
                c.zone = True
                if op == 'inviteByLink' and (c.one_time is None or (c.claimed and 'sends-the-used-link' not in self.faults)
                                             or 'new-link-each-time' in self.faults):
                    c.claimed = False
                    c.links += 1
                    if 'keeps-old-invitation' not in self.faults:
                        c.invited = None
                    c.one_time = f'https://www.icloud.com/share/one-time-{c.links}'
            self.shared |= set(args['trips'].split(','))
            self.phase = 'invited'
            result = self.status()
            result['url'] = c.one_time if op == 'inviteByLink' else 'https://www.icloud.com/share/plain'
            return result
        if op == 'accept' and self.role == 'owner':
            if 'joins-own-share' in self.faults:
                self.phase = 'sharedPartner'
            return self.status()
        if op == 'accept' and ('/one-time-' in args['url'] or args['url'].endswith('/plain')):
            with c.lock:
                left = c.claimed and not c.accepted and 'used-link-lets-her-back' not in self.faults
                if (args['url'] != c.one_time or left) and 'any-link-opens' not in self.faults:
                    raise RuntimeError(self.NOT_INVITED)
                c.accepted = c.claimed = True
            self.phase = 'sharedPartner'
            return self.status()
        if op == 'accept':
            if 'refuse-accept-quoting-the-account' in self.faults:
                # Apple's errors may quote the address, in any case.
                raise RuntimeError(f'refused: {self.account.upper()} is not a participant')
            with c.lock:
                if c.invited != self.account or 'refuse-accept' in self.faults:
                    raise RuntimeError(self.NOT_INVITED)
                c.accepted = True
            self.phase = 'sharedPartner'
            return self.status()
        if op == 'pass' and 'forgets-full' in self.faults and self.storage_full and not self.full_switch:
            # Says iCloud has room before trying; the memory stays unsent.
            self.storage_full = False
            return self.status()
        if op in ('sync', 'pass'):
            # Only the owner's page has Sync now, which tries at once.
            self.sync(trying=op == 'sync' and self.role == 'owner')
            if op == 'sync' and self.role == 'owner' and c.echo and c.now - c.echo[1] >= 15:
                self.trips.pop(c.echo[0], None)
                c.echo = None
            return self.status()
        if op == 'pretendStorageFull':
            if self.phase not in ('invited', 'sharedOwner', 'sharedPartner'):
                raise RuntimeError('refused: not syncing (no share on this Mac)')
            self.full_switch = args['full'] == 'true'
            return self.status()
        if op == 'pretendBusy':
            if self.phase not in ('invited', 'sharedOwner', 'sharedPartner'):
                raise RuntimeError('refused: not syncing (no share on this Mac)')
            self.busy_switch = args['busy'] == 'true'
            return self.status()
        if op == 'pretendAccount':
            state = args['state']
            if state not in ('signedOut', 'real'):
                raise RuntimeError(f'refused: state is signedOut or real, not {state}')
            if state == 'signedOut':
                self.account_signed_out = True
                if self.phase != 'signedOut':
                    self.saved_phase = self.phase
                if 'account-stays-shared' not in self.faults:
                    self.phase = 'signedOut'
                    self.trouble = None
            else:
                self.account_signed_out = False
                if 'account-no-reconnect' not in self.faults:
                    self.phase = self.saved_phase or 'sharedOwner'
                    self.trouble = 'signedOut' if 'account-keeps-trouble' in self.faults else None
                    if 'account-no-sync-after' in self.faults:
                        self.stalled = True
                    else:
                        self.launch_fetch = True
            return self.status()
        if op == 'resetLocalShareSettings':
            remove_received = args.get('removeReceived', 'false')
            if remove_received not in ('true', 'false'):
                raise RuntimeError(f'refused: removeReceived is true or false, not {remove_received}')
            self.shared = set()
            self.trouble = None
            self.engine_missing = False
            if remove_received == 'true':
                self.trips = {k: v for k, v in self.trips.items() if not v['partner']}
                kept_photos = {p for t in self.trips.values() for p in t['photos']}
                self.memories = {k: m for k, m in self.memories.items() if m['photo'] in kept_photos}
            if 'second-device-no-role' in self.faults:
                self.phase = 'notShared'
            elif 'second-device-wrong-role' in self.faults:
                self.phase = 'sharedPartner' if self.role == 'owner' else 'sharedOwner'
            else:
                with c.lock:
                    if self.role == 'owner' and c.zone:
                        self.phase = 'sharedOwner' if c.accepted else 'invited'
                        self.shared = set() if 'second-device-drops-trips' in self.faults else set(c.trips.keys())
                    elif self.role == 'partner' and c.zone and c.accepted:
                        self.phase = 'sharedPartner'
                    else:
                        self.phase = 'notShared'
                if 'second-device-no-engine' in self.faults:
                    self.engine_missing = True
                elif 'second-device-no-sync' in self.faults:
                    self.stalled = True
                else:
                    self.launch_fetch = True
            return self.status()
        if op == 'retryStorage':
            if not self.storage_full:
                raise RuntimeError('refused: nothing is waiting for space')
            if 'retry-sends-nothing' not in self.faults:
                self.sync(trying=True)
            return self.status()
        if op == 'backup':
            name = f'backup-{len(self.backups) + 1}'
            self.backups[name] = {'trips': copy.deepcopy(self.trips), 'memories': copy.deepcopy(self.memories),
                                  'shared': set(self.shared), 'date': f'2026-12-05T00:00:0{len(self.backups)}Z'}
            result = self.status()
            result['backup'] = name
            return result
        if op == 'restoreBackup':
            if args['backup'] not in self.backups:
                raise RuntimeError(f"not found: backup {args['backup']}")
            self.pending_restore = args['backup']
            result = self.status()
            result['restorePending'] = True
            return result
        if op == 'pretendOffline':
            # As in the app: turning it off never refuses.
            if args['offline'] == 'true' and self.phase not in ('invited', 'sharedOwner', 'sharedPartner'):
                raise RuntimeError('refused: not syncing (no share on this Mac)')
            self.offline = args['offline'] == 'true'
            if not self.offline:
                self.sync()
            return self.status()
        if op == 'refuseExit':
            if self.phase not in ('invited', 'sharedOwner', 'sharedPartner'):
                raise RuntimeError('refused: not syncing (no share on this Mac)')
            self.refuse_exit = True
            return self.status()
        if op == 'leavePrompt':
            result = self.status()
            result['unsent'] = 0 if 'no-unsent-prompt' in self.faults else len(self.held)
            return result
        if op == 'unsent':
            result = self.status()
            if 'no-engine-after-stop' in self.faults:
                # As in the app: without an engine the own zone is not active.
                result['ownZoneActive'] = False
            if not result['ownZoneActive']:
                result['engines'] = []
                return result
            stuck = 'stays-unsent' in self.faults or self.unsent_asked == 0 and 'slow-to-send' in self.faults
            self.unsent_asked += 1
            result['engines'] = [{'lastFailure': 'CKErrorDomain/2 > CKErrorDomain/26' if stuck else None,
                                  'zones': [{'zone': 'own', 'kinds': {'save Trip': 2, 'save MediaItem': 5} if stuck else {}}]}]
            return result
        if op == 'leave':
            self.exit_problem = None
            if args.get('sendFirst') == 'true' and 'leave-drops-last' not in self.faults:
                self.sync(trying=True)
                if self.held:
                    self.exit_problem = 'offline' if self.offline else f'unsent:{len(self.held)}'
                    return self.status()
            if self.offline and 'leaves-while-offline' not in self.faults:
                self.exit_problem = 'offline'
                if 'drops-offline-memory' in self.faults:
                    # The old way: the queue went before iCloud was asked.
                    self.held.clear()
                return self.status()
            if self.refused_exit():
                return self.status()
            with c.lock:
                c.accepted = False
            self.phase = 'notShared'
            self.trips = {k: v for k, v in self.trips.items() if not v['partner']}
            self.held.clear()
            return self.status()
        if op == 'stopSharing':
            self.exit_problem = None
            if self.offline and 'stop-half-done-offline' not in self.faults:
                self.exit_problem = 'offline'
                return self.status()
            if self.refused_exit():
                return self.status()
            with c.lock:
                c.zone, c.invited, c.accepted, c.claimed = False, None, False, False
                if 'link-outlives-the-share' not in self.faults:
                    c.one_time = None
                c.trips.clear()
                c.trip_extra.clear()
                c.trip_tags.clear()
                c.memories.clear()
            self.shared.clear()
            self.phase = 'notShared'
            return self.status()
        if op == 'wipeCloud':
            self.offline = False
            self.refuse_exit = False
            if self.account_signed_out:
                self.perform('pretendAccount', {'state': 'real'})
            if self.role == 'owner':
                return self.perform('stopSharing', {})
            return self.perform('leave', {})
        raise RuntimeError(f"unknown operation '{op}'")

    def refused_exit(self):
        """Whether iCloud refuses this try to leave or stop sharing (the
        switch is used up): the Mac stays in the share and, unless the
        'no-resume' fault is on, syncs on as before."""
        if not self.refuse_exit or 'leaves-when-refused' in self.faults:
            return False
        self.refuse_exit = False
        self.exit_problem = 'refused'
        if 'no-resume' in self.faults:
            self.stalled = True
        return True

    def sync(self, trying=False):
        c = self.cloud
        if self.sharing_off or self.stalled:
            return
        if self.offline and 'offline-leaks' not in self.faults:
            return
        if self.phase == 'sharedPartner' and not c.zone:
            self.phase = 'notShared'
            return
        held = set(self.held)
        if self.held:
            if self.full_switch:
                # Refused for space.
                self.storage_full = True
                if 'arrives-while-full' in self.faults:
                    held = set()
            elif self.busy_switch:
                # Refused the way CloudKit refuses saves while it is busy.
                if 'never-says-busy' not in self.faults:
                    self.trouble = 'busy'
                if 'busy-leaks' in self.faults:
                    held = set()
            elif trying or not self.storage_full or 'hold-leaks' in self.faults:
                held = set()
                self.held.clear()
                self.storage_full = False
                # A send iCloud took: what the page said is over.
                if 'busy-stays' not in self.faults:
                    self.trouble = None
        with c.lock:
            if self.role == 'owner':
                fetch = c.zone and self.may_fetch()
                # Her joining shows at once (while invited the owner's Mac
                # reads the share after any fetch it asks for), unless the
                # 'join-needs-fetch' fault says it takes a real fetch; her
                # leaving shows only with a real fetch.
                if c.zone and c.accepted:
                    if self.phase == 'sharedOwner' or fetch or 'join-needs-fetch' not in self.faults:
                        self.phase = 'sharedOwner'
                elif c.zone and (self.phase != 'sharedOwner' or fetch):
                    self.phase = 'invited'
                if not c.zone:
                    return
                if self.catching_up and 'restore-turns-back' not in self.faults:
                    # The zone's copies are newer than the restored library's.
                    for tid, t in c.trips.items():
                        if tid in self.trips:
                            self.trips[tid]['name'] = t['name']
                if self.own_zone_active:
                    if self.own_catching_up and 'restore-turns-back-own' not in self.faults:
                        for tid, t in c.own_trips.items():
                            if tid in self.trips and tid not in self.shared:
                                if 'restore-keeps-unsent' in self.faults and tid == 'lab-trip-2':
                                    continue
                                self.trips[tid]['name'] = t['name']
                    c.own_trips = {tid: {'name': t['name'], 'photos': list(t['photos'])}
                                   for tid, t in self.trips.items() if not t['partner']}
                    self.own_pending = 0
                    self.own_catching_up = False
                old_trips = c.trips
                c.trips = {tid: {'name': self.trips[tid]['name'], 'photos': list(self.trips[tid]['photos'])}
                           for tid in self.shared if tid in self.trips}
                for tid, saved in c.trips.items():
                    if old_trips.get(tid) != saved:
                        if 'unknown-field-no-save' not in self.faults:
                            c.trip_tags[tid] = c.trip_tags.get(tid, 1) + 1
                        if 'drops-unknown-field' in self.faults:
                            c.trip_extra.pop(tid, None)
                shared_photos = {p for t in c.trips.values() for p in t['photos']}
                if self.catching_up and 'restore-deletes-after-backup' in self.faults:
                    # The old way: what the restored library lacks reads as
                    # deleted here and is deleted for her too.
                    for mid in [k for k, m in c.memories.items() if m['by'] == 'owner' and k not in self.memories]:
                        del c.memories[mid]
                for mid, m in self.memories.items():
                    if m['by'] == 'owner' and m['photo'] in shared_photos and mid not in held:
                        c.memories[mid] = dict(m)
                if 'drop-partner-memory' not in self.faults and fetch:
                    for mid, m in c.memories.items():
                        if m['by'] == 'partner':
                            self.memories[mid] = dict(m)
                if self.catching_up:
                    # A restored Mac goes over the whole zone again.
                    if 'restore-forgets-zone' not in self.faults:
                        for mid, m in c.memories.items():
                            self.memories.setdefault(mid, dict(m))
                    self.catching_up = False
            elif self.phase == 'sharedPartner' and c.accepted:
                for mid, m in self.memories.items():
                    if m['by'] == 'partner' and mid not in held:
                        c.memories[mid] = dict(m)
                if not self.may_fetch():
                    return
                for tid in [k for k, v in self.trips.items() if v['partner'] and k not in c.trips]:
                    del self.trips[tid]
                for tid, t in c.trips.items():
                    self.trips[tid] = {'name': t['name'], 'photos': list(t['photos']), 'partner': True}
                for mid, m in c.memories.items():
                    if m['by'] == 'owner':
                        self.memories[mid] = dict(m)
                for mid in [k for k, m in self.memories.items() if m['by'] == 'owner' and k not in c.memories]:
                    del self.memories[mid]


class ScenarioTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.apps = []
        # Each reopen: whose app, and how many commands it had answered.
        self.reopens = []

    def tearDown(self):
        for app in self.apps:
            app.stopped.set()
            app.join(timeout=2)
        self.temp.cleanup()

    def start(self, owner_faults=(), partner_faults=()):
        cloud = FakeCloud()
        devices = []
        for role, faults in (('owner', owner_faults), ('partner', partner_faults)):
            device = lab.Device(role, self.root / role, answer_timeout=5, poll=0.005)
            device.reset()
            app = FakeApp(self.root / role, role, cloud, account='partner@example.invalid', faults=faults)
            app.start()
            self.apps.append(app)
            device.wait_hello(timeout=5)
            devices.append(device)
        return devices

    def scenario(self, owner, partner, **kwargs):
        kwargs.setdefault('wait_timeout', 2)
        kwargs.setdefault('push_wait', 0.5)
        kwargs.setdefault('reopen', self.reopen)
        # The fake apps try again at once.
        kwargs.setdefault('app_retry_wait', 0)
        # Nor do they limit how often the zone is read.
        kwargs.setdefault('direct_read_wait', 0)
        return lab.Scenario(owner, partner, 'partner@example.invalid', run_id='test', poll=0.01, **kwargs)

    def reopen(self, device):
        """As run_scenario does through the helper: the app quits and starts
        again on the same mailbox with its library as it was."""
        self.reopens.append((device.name, len(device.transcript)))
        device.reset()
        old = next(app for app in reversed(self.apps) if app.role == device.name)
        old.stopped.set()
        old.join(timeout=10)
        # Never two apps on one mailbox: each would take the other's commands.
        assert not old.is_alive(), f'{device.name}: the app before did not quit'
        app = FakeApp(old.mailbox, old.role, old.cloud, old.account, faults=old.faults, pid=old.pid + 1)
        app.carry_over(old)
        app.start()
        self.apps.append(app)
        device.wait_hello(timeout=5)
        device.transcript.append({'op': 'reopen', 'args': {}, 'ok': True, 'error': None, 'seconds': 0.0})

    def start_empty(self, device):
        """As run_scenario does through the helper: the app quits and starts
        again on the same mailbox from an empty library."""
        old = next(app for app in reversed(self.apps) if app.role == device.name)
        device.reset()
        old.stopped.set()
        old.join(timeout=10)
        assert not old.is_alive(), f'{device.name}: the app before did not quit'
        app = FakeApp(old.mailbox, old.role, old.cloud, old.account, faults=old.faults, pid=old.pid + 1)
        app.start()
        self.apps.append(app)
        device.wait_hello(timeout=5)

    def leave_behind(self, app):
        """An earlier run's trip, fetched before the wipe, one photo short."""
        app.trips['lab-trip-1'] = {'name': 'Lab Trip 1', 'partner': False,
                                   'photos': ['lab-trip-1-p0', 'lab-trip-1-p1']}

    def test_trips_fetched_before_the_wipe_are_gone_before_seeding(self):
        owner, partner = self.start()
        self.leave_behind(self.apps[0])
        report = self.scenario(owner, partner, start_empty=self.start_empty).run()
        self.assertEqual([(s.name, s.detail) for s in report.steps if s.status != 'passed'], [])
        self.assertEqual([app.role for app in self.apps[2:4]], ['owner', 'partner'])

    def test_an_app_started_empty_is_waited_for_until_its_account_is_checked(self):
        owner, partner = self.start()
        phases = []

        def slow_start(device):
            self.start_empty(device)
            app = self.apps[-1]
            status, left = app.status, [3]

            def checking_at_first():
                left[0] -= 1
                shown = status()
                if left[0] >= 0:
                    shown['phase'] = 'checking'
                phases.append((app.role, shown['phase']))
                return shown
            app.status = checking_at_first
        scenario = self.scenario(owner, partner, start_empty=slow_start)
        scenario.step_ready()
        scenario.step_clean()
        for role in ('owner', 'partner'):
            self.assertEqual([phase for name, phase in phases if name == role][:4], ['checking'] * 3 + ['notShared'])

    def test_a_library_that_is_not_empty_after_the_wipe_stops_the_run(self):
        owner, partner = self.start()
        self.leave_behind(self.apps[0])
        report = self.scenario(owner, partner).run()
        clean = next(s for s in report.steps if s.name == 'clean')
        self.assertEqual((clean.status, clean.detail),
                         ('failed', 'owner: the library is not empty after the wipe: lab-trip-1 2'))
        self.assertEqual(next(s for s in report.steps if s.name == 'seed').status, 'skipped')

    def test_a_trip_seeded_without_all_its_photos_stops_the_run(self):
        owner, partner = self.start()
        app = self.apps[0]
        perform = app.perform

        def arrives_while_seeding(op, args):
            if op == 'seed':
                self.leave_behind(app)
            return perform(op, args)
        app.perform = arrives_while_seeding
        report = self.scenario(owner, partner).run()
        seed = next(s for s in report.steps if s.name == 'seed')
        self.assertEqual((seed.status, seed.detail),
                         ('failed', 'owner: photos per trip after seeding: lab-private 2, lab-trip-1 2, lab-trip-2 2; '
                                    'expected lab-trip-1 3, lab-trip-2 2, lab-private 2'))
        self.assertEqual(next(s for s in report.steps if s.name == 'invite').status, 'skipped')

    def test_the_whole_flow_passes(self):
        owner, partner = self.start()
        report = self.scenario(owner, partner).run()
        failed = [(s.name, s.detail) for s in report.steps if s.status != 'passed']
        self.assertEqual(failed, [])
        self.assertTrue(report.passed)
        self.assertEqual([s.name for s in report.steps][:4], ['ready', 'clean', 'seed', 'invite'])
        self.assertEqual([s.name for s in report.steps][-8:],
                         ['full-partner', 'busy', 'restore', 'account', 'offline-leave', 'leave', 'stop', 'all-sent'])
        self.assertIn('✅', report.to_markdown())
        # Each app's process ID is kept for its lines in the system log; the
        # restore step reopens his app once (a restore runs at a launch), the
        # offline-leave step hers (the pretended offline ends with the app).
        self.assertEqual((owner.pids, partner.pids), ({4242, 4243}, {4343, 4344}))
        # Every change came by "push": nothing else was reopened.
        self.assertEqual(report.notes, [])
        self.assertEqual(len(self.apps), 4)

    def invite_link_scenario(self, owner, partner):
        return lab.InviteLinkScenario(owner, partner, 'partner@example.invalid', run_id='test', poll=0.01,
                                      wait_timeout=2, sleep=lambda _: time.sleep(0.01))

    def test_the_invitation_link_flow_passes(self):
        report = self.invite_link_scenario(*self.start()).run()
        self.assertEqual([(s.name, s.detail) for s in report.steps if s.status != 'passed'], [])
        self.assertEqual(len(report.steps), 12)

    def test_the_invitation_link_flow_catches_faults(self):
        for faults, step_name, expected in (
            (((), ('any-link-opens',)), 'plain-link', 'the plain link let her in'),
            ((('new-link-each-time',), ()), 'one-time-link', 'gave another link'),
            ((('keeps-old-invitation',), ()), 'one-time-link', 'the ended invitation by address let her in'),
            ((('joins-own-share',), ()), 'own-link', 'opening his own link went from phase invited to sharedPartner'),
            ((('sends-the-used-link',), ()), 'left', 'the link she had used was handed out again'),
            (((), ('used-link-lets-her-back',)), 'left', 'the link she had used before leaving let her in'),
            ((('link-outlives-the-share',), ()), 'removed', 'the link of a share that ended let her in'),
        ):
            with self.subTest(step=step_name):
                for app in self.apps:  # the last case's, on the same mailboxes
                    app.stopped.set()
                    app.join(timeout=2)
                report = self.invite_link_scenario(*self.start(*faults)).run()
                step = next(s for s in report.steps if s.status == 'failed')
                self.assertEqual(step.name, step_name)
                self.assertIn(expected, step.detail)

    def test_a_link_icloud_does_not_know_yet_is_opened_again(self):
        owner, partner = self.start()
        early = '<CKError 0x1: "Participant May Need Verification" (33/8013)>'
        scenario = self.invite_link_scenario(owner, partner)
        own_link = scenario.step_own_link

        def then_refuse_twice():
            # The next link she opens is the good one.
            self.apps[1].fail_next['accept'] = [early] * 2
            return own_link()

        scenario.step_own_link = then_refuse_twice
        report = scenario.run()
        self.assertTrue(report.passed, [(s.name, s.detail) for s in report.steps])
        self.assertEqual(self.apps[1].fail_next['accept'], [])

    def test_a_lost_connection_or_an_app_not_ready_is_not_taken_for_a_refused_link(self):
        for errors, expected in (([self.LOST] * 3, 'Network Failure'), (['Sharing is not ready yet.'], 'not ready')):
            with self.subTest(expected=expected):
                for app in self.apps:
                    app.stopped.set()
                    app.join(timeout=2)
                owner, partner = self.start()
                self.apps[-1].fail_next['accept'] = errors
                report = self.invite_link_scenario(owner, partner).run()
                step = next(s for s in report.steps if s.name == 'plain-link')
                self.assertEqual(step.status, 'failed')
                self.assertIn(expected, step.detail)

    # CloudKit's words, as the app answers them (20261206-203604 and -211615).
    LOST = ('<CKError 0x7c2ece0fc0: "Network Failure" (4/NSURLErrorDomain:-1005); "The network connection '
            'was lost."; task = LocalDataTask <...>.<9>; Retry after 3.0 seconds>')

    def recording_sleep(self):
        waits = []

        def sleep(seconds):
            waits.append(seconds)
            time.sleep(min(seconds, 0.01))
        return waits, sleep

    def test_a_passing_cloudkit_refusal_is_sent_again(self):
        owner, partner = self.start()
        owner_app, partner_app = self.apps
        owner_app.fail_next['invite'] = [self.LOST]
        owner_app.fail_next['wipeCloud'] = ['<CKError 0x1: "Service Unavailable" (6/2022); "busy">']
        # The app answers a failed accept with the error it noted, as
        # SharingController.labAccept does.
        partner_app.fail_next['accept'] = ['refused: <CKError 0x2: "Request Rate Limited" (7/2009); "slow down"; '
                                           'Retry after 30.0 seconds>']
        # A wipe at the end is sent again too, and the notes say so.
        partner_app.fail_next['wipeCloud'] = [None, self.LOST]
        waits, sleep = self.recording_sleep()
        report = self.scenario(owner, partner, sleep=sleep).run()
        self.assertTrue(report.passed, [(s.name, s.detail) for s in report.steps if s.status != 'passed'])
        # The wait CloudKit asks for, at least 5 s.
        self.assertEqual([w for w in waits if w >= 1], [5.0, 5.0, 30.0, 5.0])
        detail = {s.name: s.detail for s in report.steps}
        self.assertEqual(detail['clean'], 'owner wipeCloud: CloudKit said "Service Unavailable" (6/2022), so it '
                                          'was sent again after 5 s')
        self.assertEqual(detail['invite'], 'link made; owner invite: CloudKit said "Network Failure" '
                                           '(4/NSURLErrorDomain:-1005), so it was sent again after 5 s')
        self.assertIn('partner accept: CloudKit said "Request Rate Limited" (7/2009), so it was sent again '
                      'after 30 s', detail['accept'])
        self.assertEqual([t['op'] for t in owner.transcript].count('invite'), 2)
        self.assertEqual(report.retries, 4)
        self.assertEqual(report.to_json()['retries'], 4)
        self.assertIn('The lab sent a command again 4 time(s) after CloudKit refused it', ' '.join(report.notes))
        self.assertIn('cleanup: partner wipeCloud: CloudKit said "Network Failure" (4/NSURLErrorDomain:-1005), so '
                      'it was sent again after 5 s', report.notes)

    def test_the_wait_is_what_cloudkit_asks_for_up_to_five_minutes(self):
        owner, partner = self.start()
        self.apps[0].fail_next['invite'] = [
            '<CKError 0x4: "Request Rate Limited" (7/2009); "x"; Retry after 120.0 seconds>',
            '<CKError 0x4: "Request Rate Limited" (7/2009); "x"; Retry after 900.0 seconds>']
        waits, sleep = self.recording_sleep()
        report = self.scenario(owner, partner, sleep=sleep).run()
        self.assertTrue(report.passed)
        self.assertEqual([w for w in waits if w >= 1], [120.0, 300.0])

    def test_a_refusal_that_will_not_pass_is_not_sent_again(self):
        owner, partner = self.start()
        self.apps[0].fail_next['invite'] = ['<CKError 0x3: "Permission Failure" (10/2007); "no">']
        report = self.scenario(owner, partner).run()
        invite = next(s for s in report.steps if s.name == 'invite')
        self.assertEqual(invite.status, 'failed')
        self.assertEqual(invite.detail, 'owner invite: <CKError 0x3: "Permission Failure" (10/2007); "no">')
        self.assertEqual([t['op'] for t in owner.transcript].count('invite'), 1)
        self.assertEqual(report.retries, 0)

    def test_three_passing_refusals_in_a_row_fail_the_step(self):
        owner, partner = self.start()
        self.apps[0].fail_next['invite'] = [self.LOST] * 3
        waits, sleep = self.recording_sleep()
        report = self.scenario(owner, partner, sleep=sleep).run()
        invite = next(s for s in report.steps if s.name == 'invite')
        self.assertEqual(invite.status, 'failed')
        self.assertEqual(invite.detail.count('so it was sent again after 5 s'), 2)
        self.assertIn('The lab sent a command again 2 time(s)', ' '.join(report.notes))
        self.assertTrue(invite.detail.endswith('Retry after 3.0 seconds> (CloudKit refused it 3 times in a row)'),
                        invite.detail)
        self.assertEqual([t['op'] for t in owner.transcript].count('invite'), 3)
        self.assertEqual(next(s for s in report.steps if s.name == 'accept').status, 'skipped')

    def test_a_wipe_at_the_end_that_keeps_failing_is_noted_in_order(self):
        owner, partner = self.start()
        self.apps[1].fail_next['wipeCloud'] = [None] + [self.LOST] * 3
        report = self.scenario(owner, partner, sleep=lambda seconds: time.sleep(min(seconds, 0.01))).run()
        cleanup = [note for note in report.notes if note.startswith('cleanup')]
        self.assertEqual(len(cleanup), 3)
        self.assertTrue(cleanup[0].startswith('cleanup: partner wipeCloud: CloudKit said'), cleanup)
        self.assertTrue(cleanup[2].startswith('cleanup on partner: partner wipeCloud: <CKError'), cleanup)
        self.assertTrue(cleanup[2].endswith('(CloudKit refused it 3 times in a row)'), cleanup)

    def test_only_cloudkits_passing_refusals_count(self):
        passing = lab.PASSING_CKERROR
        for code in (3, 4, 6, 7, 23):
            self.assertIsNotNone(passing.search(f'x: <CKError 0x9: "Some Words" ({code}/1); "y">'), code)
        for text in ('<CKError 0x9: "Partial Failure" (2/1011); "y">', '<CKError 0x9: "Quota" (25/2035); "y">',
                     '<CKError 0x9: "Zone Not Found" (26/2036); "y">', 'owner invite: no answer within 60 s',
                     'Network Failure (4/1) without the CKError mark'):
            self.assertIsNone(passing.search(text), text)

    def test_a_memory_that_never_arrives_fails_that_step_and_skips_the_rest(self):
        owner, partner = self.start(owner_faults={'drop-partner-memory'})
        report = self.scenario(owner, partner).run()
        status = {s.name: s.status for s in report.steps}
        self.assertEqual(status['arrived'], 'passed')
        self.assertEqual(status['partner-memory'], 'failed')
        self.assertEqual(status['owner-memory'], 'skipped')
        self.assertEqual(status['stop'], 'skipped')
        failed = next(s for s in report.steps if s.name == 'partner-memory')
        self.assertIn("still not showing the partner's memory", failed.detail)
        self.assertFalse(report.passed)
        # Cleanup still ran on both sides.
        self.assertEqual(owner.transcript[-1]['op'], 'wipeCloud')
        self.assertEqual(partner.transcript[-1]['op'], 'wipeCloud')

    def test_with_no_push_each_change_arrives_once_the_app_is_reopened(self):
        # Neither app ever gets a push: like the real one, each brings in the
        # other Mac's changes only at launch.
        owner, partner = self.start(owner_faults={'no-push'}, partner_faults={'no-push'})
        report = self.scenario(owner, partner).run()
        failed = [(s.name, s.detail) for s in report.steps if s.status != 'passed']
        self.assertEqual(failed, [])
        steps = {s.name: s for s in report.steps}
        for name, device in (('partner-memory', 'owner'), ('owner-memory', 'partner'), ('rename', 'partner'),
                             ('share-more', 'partner'), ('unshare', 'partner'), ('full-owner', 'partner'),
                             ('full-partner', 'owner'), ('leave', 'owner')):
            with self.subTest(step=name):
                self.assertRegex(steps[name].detail, rf'{device}: not .* after \d+ s, so Moments was reopened there')
                self.assertGreaterEqual(steps[name].seconds, 0.5)
        # Joining is checked without a reopen: while invited, the owner's
        # Mac reads the share itself.
        self.assertNotIn('reopened', steps['joined'].detail)
        # The shared trip may also need one, depending on when the
        # partner's first fetch came.
        self.assertGreaterEqual(report.reopens, 8)
        count = report.reopens
        self.assertTrue(any(note.startswith(f'Moments was reopened {count} time(s)') for note in report.notes),
                        report.notes)
        self.assertIn(f'Result / 结果: PASSED 通过 (Moments reopened {count} time(s) / 重开过 {count} 次)',
                      report.to_markdown())
        # Each reopened app's process ID is kept too.
        self.assertGreater(len(owner.pids), 1)
        self.assertGreater(len(partner.pids), 1)

    def test_without_a_way_to_reopen_a_missing_push_fails_the_step(self):
        owner, partner = self.start(owner_faults={'no-push'})
        report = self.scenario(owner, partner, reopen=None, wait_timeout=1).run()
        step = next(s for s in report.steps if s.name == 'partner-memory')
        self.assertEqual(step.status, 'failed', [(s.name, s.detail) for s in report.steps])
        self.assertIn("still not showing the partner's memory after 1 s", step.detail)

    def test_a_change_that_reopening_does_not_bring_fails_and_says_so(self):
        owner, partner = self.start(owner_faults={'drop-partner-memory'})
        report = self.scenario(owner, partner, wait_timeout=1).run()
        step = next(s for s in report.steps if s.name == 'partner-memory')
        self.assertEqual(step.status, 'failed')
        self.assertRegex(step.detail, r"owner: still not showing the partner's memory \d+ s after Moments was "
                                      r"reopened there \(it was not after \d+ s before that\)")
        self.assertEqual(len([app for app in self.apps if app.role == 'owner']), 2)

    def test_a_reopen_that_fails_fails_the_step(self):
        owner, partner = self.start(owner_faults={'no-push'})

        def broken(device):
            raise lab.LabError(f'{device.name} helper, reopen: error: Moments did not start')
        report = self.scenario(owner, partner, reopen=broken).run()
        step = next(s for s in report.steps if s.name == 'partner-memory')
        self.assertEqual(step.status, 'failed')
        self.assertRegex(step.detail, r"^owner: still not showing the partner's memory after \d+ s, and reopening "
                                      r"Moments there failed: owner helper, reopen: error: Moments did not start$")

    def test_a_push_wait_of_0_never_reopens(self):
        owner, partner = self.start(owner_faults={'no-push'})
        report = self.scenario(owner, partner, push_wait=0, wait_timeout=1).run()
        step = next(s for s in report.steps if s.name == 'partner-memory')
        self.assertEqual(step.status, 'failed')
        self.assertIn("still not showing the partner's memory after 1 s", step.detail)
        self.assertEqual((len(self.apps), report.reopens), (2, 0))
        self.assertEqual(lab.Scenario(owner, partner, 'x').push_wait, 0)

    def test_joining_must_show_without_a_reopen(self):
        # An owner's Mac that would show her joining only after a real fetch
        # fails the step: a reopen is never tried there.
        owner, partner = self.start(owner_faults={'no-push', 'join-needs-fetch'})
        report = self.scenario(owner, partner, wait_timeout=1).run()
        step = next(s for s in report.steps if s.name == 'joined')
        self.assertEqual(step.status, 'failed')
        self.assertIn("did not show her joining without a reopen", step.detail)
        self.assertEqual(len(self.apps), 2)
        self.assertEqual(report.reopens, 0)

    def test_past_the_usual_wait_the_lab_syncs_every_30_seconds(self):
        now = [0.0]
        sleeps = []

        class Quiet:
            name = 'owner'

            def __init__(self):
                self.sent = []

            def send(self, op, **args):
                self.sent.append(op)
                return {'phase': 'sharedOwner'}

        def sleep(seconds):
            sleeps.append(seconds)
            now[0] += seconds
        owner, partner = Quiet(), Quiet()
        scenario = lab.Scenario(owner, partner, 'partner@example.invalid', run_id='test', wait_timeout=60, poll=3,
                                clock=lambda: now[0], sleep=sleep)
        with self.assertRaises(lab.LabError):
            scenario.wait_for(owner, 'showing it', lambda s: False, timeout=600)
        self.assertEqual(sleeps[:20], [3] * 20)
        self.assertTrue(all(pause <= 30 for pause in sleeps))
        # About 20 rounds in the first minute, then one every 30 s.
        self.assertLess(owner.sent.count('sync'), 21 + 19)

    def test_a_memory_written_while_icloud_is_full_waits_then_goes_by_itself(self):
        owner, partner = self.start()
        report = self.scenario(owner, partner).run()
        status = {s.name: s.status for s in report.steps}
        self.assertEqual((status['full-owner'], status['full-partner']), ('passed', 'passed'))
        for device in (owner, partner):
            ops = [entry['op'] for entry in device.transcript]
            # Switched on, then off again before the retry.
            self.assertEqual([entry['args'].get('full') for entry in device.transcript
                              if entry['op'] == 'pretendStorageFull'], ['true', 'false'])
            on, retry = ops.index('pretendStorageFull'), ops.index('retryStorage')
            # Nobody presses Sync now on the writer: its passes only, then
            # nothing but reading until the other Mac has the memory.
            self.assertNotIn('sync', ops[on:retry], device.name)
            self.assertEqual(ops[on:retry].count('pass'), 2, device.name)
            self.assertEqual(ops[retry + 1], 'snapshot', device.name)
        detail = next(s.detail for s in report.steps if s.name == 'full-owner')
        self.assertIn('1 change(s) held', detail)

    def full_step_fails(self, step, message, owner_faults=(), partner_faults=()):
        owner, partner = self.start(owner_faults=owner_faults, partner_faults=partner_faults)
        report = self.scenario(owner, partner).run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, step)
        self.assertIn(message, failed.detail)
        writer = owner if step == 'full-owner' else partner
        # The switch went off again even though the step failed.
        self.assertEqual([e['args'].get('full') for e in writer.transcript if e['op'] == 'pretendStorageFull'],
                         ['true', 'false'])

    def test_an_app_that_never_shows_icloud_full_fails_that_step(self):
        self.full_step_fails('full-owner', 'still not showing iCloud as full', owner_faults={'never-shows-full'})

    def test_a_memory_that_goes_out_while_full_fails_that_step(self):
        self.full_step_fails('full-owner', "arrived before owner's next try", owner_faults={'arrives-while-full'})

    def test_a_hold_that_lets_the_memory_out_before_the_next_try_fails_that_step(self):
        self.full_step_fails('full-partner', "arrived before partner's next try", partner_faults={'hold-leaks'})

    def test_an_app_that_stops_showing_full_before_its_next_try_fails_that_step(self):
        self.full_step_fails('full-owner', 'before its next try it shows full False', owner_faults={'forgets-full'})

    def test_a_retry_that_sends_nothing_fails_the_owners_step(self):
        # Nothing but the retry may send it: a Sync now on his Mac would.
        self.full_step_fails('full-owner', 'still not showing the memory written while iCloud was full',
                             owner_faults={'retry-sends-nothing'})

    def test_a_retry_that_sends_nothing_fails_the_partners_step(self):
        self.full_step_fails('full-partner', 'still not showing the memory written while iCloud was full',
                             partner_faults={'retry-sends-nothing'})

    def test_a_switch_that_cannot_be_turned_off_fails_the_step_with_a_note(self):
        owner, partner = self.start()
        scenario = self.scenario(owner, partner)
        send = owner.send

        def refusing(op, **args):
            if op == 'pretendStorageFull' and args.get('full') == 'false':
                raise lab.LabError('owner: no answer to pretendStorageFull')
            return send(op, **args)
        owner.send = refusing
        report = scenario.run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, 'full-owner')
        self.assertIn('could not end the pretended full iCloud', failed.detail)
        self.assertTrue(any('could not end' in note for note in report.notes))

    def test_a_memory_written_while_icloud_is_busy_waits_and_the_page_clears_by_itself(self):
        owner, partner = self.start()
        report = self.scenario(owner, partner).run()
        step = next(s for s in report.steps if s.name == 'busy')
        self.assertEqual(step.status, 'passed', step.detail)
        self.assertIn('1 change(s) held while iCloud was busy', step.detail)
        self.assertIn('had sent them by itself', step.detail)
        self.assertEqual([e['args'].get('busy') for e in partner.transcript if e['op'] == 'pretendBusy'],
                         ['true', 'false'])
        self.assertFalse(any(e['op'] == 'pretendBusy' for e in owner.transcript))
        ops = [entry['op'] for entry in partner.transcript]
        on = ops.index('pretendBusy')
        off = ops.index('pretendBusy', on + 1)
        # Nobody presses Sync now on her Mac: a pass after her save, then,
        # once iCloud is free, the lab only reads her page.
        self.assertNotIn('sync', ops[on:off])
        self.assertEqual(ops[on:off].count('pass'), 1)
        self.assertEqual(ops[off + 1], 'snapshot')

    def busy_step_fails(self, message, partner_faults):
        owner, partner = self.start(partner_faults=partner_faults)
        report = self.scenario(owner, partner).run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, 'busy')
        self.assertIn(message, failed.detail)
        # The switch went off again even though the step failed.
        self.assertEqual([e['args'].get('busy') for e in partner.transcript if e['op'] == 'pretendBusy'],
                         ['true', 'false'])

    def test_an_app_that_never_says_icloud_is_busy_fails_that_step(self):
        self.busy_step_fails('still not saying iCloud is busy', {'never-says-busy'})

    def test_a_memory_that_goes_out_while_icloud_is_busy_fails_that_step(self):
        self.busy_step_fails("arrived while partner's iCloud was busy", {'busy-leaks'})

    def test_a_page_that_still_says_busy_after_the_memory_went_fails_that_step(self):
        self.busy_step_fails('still not back to saying nothing is wrong', {'busy-stays'})

    def test_an_app_that_does_not_try_again_by_itself_fails_that_step(self):
        self.busy_step_fails('still not showing the memory written while iCloud was busy', {'never-retries'})

    def test_a_page_that_stops_saying_busy_while_icloud_still_refuses_fails_that_step(self):
        self.busy_step_fails('stopped saying iCloud is busy while it still refused', {'busy-forgets'})

    def test_the_busy_step_waits_out_the_apps_longest_wait_between_tries(self):
        # When iCloud is free again her app's next try may be as far off as
        # its longest wait (SyncTroubleState.retryWaits); the step waits
        # longer than that for him to have the memory.
        source = (ROOT / 'macos/MomentsCore/Sources/MomentsCore/Sync/SyncTrouble.swift').read_text()
        listed = source.split('retryWaits: [TimeInterval] = [', 1)[1].split(']', 1)[0]
        self.assertEqual(lab.APP_RETRY_LONGEST_WAIT, max(float(wait) for wait in listed.split(',')))

        class Busy:
            def __init__(self, name):
                self.name = name

            def send(self, op, **args):
                return {'sync': {'trouble': 'busy', 'pending': 1}, 'memories': []}

        timeouts = {}

        class Recording(lab.Scenario):
            def wait_for(self, device, what, check, **kwargs):
                timeouts[what] = kwargs.get('timeout')
                return {'sync': {'trouble': 'busy', 'pending': 1}}

        scenario = Recording(Busy('owner'), Busy('partner'), 'partner@example.invalid', run_id='test',
                             wait_timeout=300, poll=0, clock=lambda: 0.0, sleep=lambda _: None)
        scenario.step_busy()
        self.assertEqual(timeouts['showing the memory written while iCloud was busy'],
                         300 + lab.APP_RETRY_LONGEST_WAIT, "the usual wait after the longest between tries")

    def test_after_a_restore_sharing_goes_on_and_nothing_is_lost(self):
        owner, partner = self.start()
        report = self.scenario(owner, partner).run()
        step = next(s for s in report.steps if s.name == 'restore')
        self.assertEqual(step.status, 'passed', step.detail)
        self.assertIn('catching up shown: yes', step.detail)
        ops = [entry['op'] for entry in owner.transcript]
        backup, restore = ops.index('backup'), ops.index('restoreBackup')
        self.assertLess(backup, restore)
        # With moments-own active, the online private rename survives via own-zone
        # catch-up, while the offline unsent rename on unshared Lab Trip 2 reverts
        # to the backup's name (proving the library itself was restored).
        self.assertEqual([entry['args'].get('trip') for entry in owner.transcript[backup:restore] if entry['op'] == 'renameTrip'],
                         ['lab-trip-1', 'lab-private', 'lab-trip-2'])
        app = next(a for a in reversed(self.apps) if a.role == 'owner')
        self.assertEqual(app.trips['lab-private']['name'], 'Lab Private synced after the backup test')
        self.assertEqual(app.trips['lab-trip-2']['name'], 'Lab Trip 2')
        self.assertEqual(app.trips['lab-trip-1']['name'], 'Lab Trip 1 after the backup test')
        self.assertNotIn('lab-trip-2', app.shared)
        # Both of his lines on the photo reached her: the one written after
        # the backup and the one after the restore.
        theirs = next(a for a in reversed(self.apps) if a.role == 'partner')
        texts = [m['text'] for m in theirs.memories.values() if m['photo'] == 'lab-trip-1-p0' and m['by'] == 'owner']
        self.assertEqual(texts, ['Lab memory from the owner after the backup test\n'
                                 'Lab memory from the owner after the restore test'])

    def test_a_restore_without_own_zone_undoes_private_trip_rename(self):
        owner, partner = self.start(owner_faults={'no-own-zone'})
        report = self.scenario(owner, partner).run()
        step = next(s for s in report.steps if s.name == 'restore')
        self.assertEqual(step.status, 'passed', step.detail)
        app = next(a for a in reversed(self.apps) if a.role == 'owner')
        self.assertEqual(app.trips['lab-private']['name'], 'Lab Private')

    def test_a_restore_waits_for_own_sync_catching_up(self):
        owner, partner = self.start(owner_faults={'own-catching-up-only'})
        report = self.scenario(owner, partner).run()
        step = next(s for s in report.steps if s.name == 'restore')
        self.assertEqual(step.status, 'passed', step.detail)
        self.assertIn('catching up shown: yes', step.detail)

    def test_a_restore_that_drops_own_zone_private_rename_fails_that_step(self):
        self.restore_fails('restore-turns-back-own', "still not showing his memory and the trip's name from after the backup again")

    def test_a_restore_that_keeps_unsent_offline_rename_fails_that_step(self):
        self.restore_fails('restore-keeps-unsent', 'the library was not restored')

    def restore_fails(self, fault, message):
        owner, partner = self.start(owner_faults={fault})
        report = self.scenario(owner, partner).run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, 'restore')
        self.assertIn(message, failed.detail)
        self.assertEqual({s.name: s.status for s in report.steps}['leave'], 'skipped')

    def test_a_restore_that_turns_sharing_off_fails_that_step(self):
        self.restore_fails('restore-stops-sharing', 'sharing is off after the restore')

    def test_a_restore_that_deletes_what_she_has_fails_that_step(self):
        self.restore_fails('restore-deletes-after-backup',
                           "the owner's memory written after the backup is gone after he restored")

    def test_a_restored_mac_that_does_not_go_over_the_zone_again_fails_that_step(self):
        self.restore_fails('restore-forgets-zone', "still not showing his memory and the trip's name from after the backup again")

    def test_a_restore_that_turns_back_the_shared_trips_name_fails_that_step(self):
        self.restore_fails('restore-turns-back', "the shared trip's name went back to the one in his backup")

    def test_a_restore_that_shares_again_what_he_unshared_fails_that_step(self):
        self.restore_fails('restore-reshares', 'Lab Trip 2, unshared after the backup, came back after he restored')

    def test_a_restore_that_never_ran_fails_that_step(self):
        self.restore_fails('restore-ignored', 'no restore ran when the app started again')

    def test_a_run_that_cannot_start_the_app_again_fails_the_restore_step(self):
        owner, partner = self.start()
        report = self.scenario(owner, partner, reopen=None).run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, 'restore')
        self.assertIn('cannot start the app again', failed.detail)

    def test_leaving_offline_asks_first_stays_and_loses_nothing(self):
        owner, partner = self.start()
        report = self.scenario(owner, partner).run()
        steps = {s.name: s for s in report.steps}
        for name in ('offline-leave', 'leave', 'stop'):
            self.assertEqual(steps[name].status, 'passed', steps[name].detail)
        self.assertIn('Leave asked about 1 change(s)', steps['offline-leave'].detail)
        self.assertIn('offline and refused: stayed invited', steps['stop'].detail)
        # She tried both ways while offline; her app started again, which
        # ended the switch; iCloud refused "Leave anyway" once; at the end
        # she chose "Sync first, then leave".
        ops = [(e['op'], e['args'].get('offline') or e['args'].get('sendFirst')) for e in partner.transcript
               if e['op'] in ('pretendOffline', 'leave', 'refuseExit')]
        self.assertEqual(ops[:6], [('pretendOffline', 'true'), ('leave', 'true'), ('leave', 'false'),
                                   ('refuseExit', None), ('leave', 'false'), ('leave', 'true')])
        [at] = [answered for role, answered in self.reopens if role == 'partner']
        before = [e['op'] for e in partner.transcript[:at]]
        self.assertEqual((before.count('leave'), before.count('refuseExit')), (2, 0),
                         'her app starts again after the two tries offline, before iCloud refuses')
        # He has all three: the memory written offline, the one written
        # after iCloud refused her leaving and the one just before she left.
        his = next(a for a in reversed(self.apps) if a.role == 'owner')
        lines = '\n'.join(m['text'] for m in his.memories.values() if m['by'] == 'partner')
        self.assertIn('Lab memory from the partner while offline test', lines)
        self.assertIn('Lab memory from the partner after iCloud refused her leaving test', lines)
        self.assertIn('Lab memory from the partner just before leaving test', lines)
        # Restore uses pretendOffline('true') once before reopening; then
        # step_stop turns his Mac's switch on and off again, iCloud refuses
        # his stop once, and what he wrote after it went out.
        self.assertEqual([e['args'].get('offline') for e in owner.transcript if e['op'] == 'pretendOffline'],
                         ['true', 'true', 'false'])
        self.assertEqual([e['op'] for e in owner.transcript if e['op'] in ('refuseExit', 'stopSharing')][:3],
                         ['stopSharing', 'refuseExit', 'stopSharing'])
        cloud = his.cloud
        self.assertNotIn('Lab memory from the owner after iCloud refused the stop test',
                         [m['text'] for m in cloud.memories.values()], 'the zone is gone after the stop')
        self.assertIn('Lab memory from the owner after iCloud refused the stop test',
                      '\n'.join(m['text'] for m in his.memories.values() if m['by'] == 'owner'))

    def exit_step_fails(self, step, message, owner_faults=(), partner_faults=()):
        owner, partner = self.start(owner_faults=owner_faults, partner_faults=partner_faults)
        report = self.scenario(owner, partner).run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, step)
        self.assertIn(message, failed.detail)
        device = owner if step == 'stop' else partner
        # The switch went off again even though the step failed: turned
        # off, or ended with the app when it started again.
        switched = [k for k, e in enumerate(device.transcript) if e['op'] == 'pretendOffline']
        last = device.transcript[switched[-1]]['args'].get('offline')
        reopened = any(role == device.name and answered > switched[-1] for role, answered in self.reopens)
        self.assertTrue(last == 'false' or reopened, f'the switch stayed on ({last}, reopens {self.reopens})')
        return report

    def test_an_app_that_leaves_while_offline_fails_that_step(self):
        self.exit_step_fails('offline-leave', '"Leave anyway" left the share while offline',
                             partner_faults={'leaves-while-offline'})

    def test_a_leave_that_does_not_name_the_unsent_change_fails_that_step(self):
        self.exit_step_fails('offline-leave', 'Leave would not ask about the memory written offline',
                             partner_faults={'no-unsent-prompt'})

    def test_an_unshare_that_costs_the_owner_the_partners_words_fails_that_step(self):
        owner, partner = self.start(owner_faults={'unshare-loses-words'})
        report = self.scenario(owner, partner).run()
        step = next(s for s in report.steps if s.name == 'unshare')
        self.assertEqual(step.status, 'failed')
        self.assertIn('what the partner wrote', step.detail)

    def test_an_unshare_that_costs_the_partner_their_own_words_fails_that_step(self):
        owner, partner = self.start(partner_faults={'unshare-loses-own-words'})
        report = self.scenario(owner, partner).run()
        step = next(s for s in report.steps if s.name == 'unshare')
        self.assertEqual(step.status, 'failed')
        self.assertIn("partner's own memory", step.detail)

    def test_an_unshare_that_costs_the_owner_the_trip_fails_that_step(self):
        owner, partner = self.start(owner_faults={'own-removal-echo'})
        cloud = self.apps[0].cloud

        def sleep(seconds):
            cloud.now += seconds
            time.sleep(min(seconds, 0.01))

        # The lab's own wait, so a shorter one or no read at all passes here.
        report = self.scenario(owner, partner, sleep=sleep, direct_read_wait=lab.DIRECT_READ_INTERVAL + 1).run()
        step = next(s for s in report.steps if s.name == 'unshare')
        self.assertEqual(step.status, 'failed')
        self.assertIn('left his own library', step.detail)

    def test_leaving_offline_that_drops_the_memory_fails_that_step(self):
        self.exit_step_fails('offline-leave', 'after "Leave anyway" offline the memory is no longer waiting',
                             partner_faults={'drops-offline-memory'})

    def test_an_offline_switch_that_lets_the_memory_out_fails_that_step(self):
        self.exit_step_fails('offline-leave', 'the memory is no longer waiting', partner_faults={'offline-leaks'})

    def test_sync_first_that_leaves_without_sending_fails_the_leave_step(self):
        self.exit_step_fails('leave', 'with what she wrote last', partner_faults={'leave-drops-last'})

    def test_a_stop_that_goes_through_offline_fails_the_stop_step(self):
        self.exit_step_fails('stop', 'stopping offline went from phase invited to notShared',
                             owner_faults={'stop-half-done-offline'})

    def test_sync_state_lost_while_offline_fails_that_step(self):
        self.exit_step_fails('offline-leave', 'still not showing the memory she wrote offline, once her app started again',
                             partner_faults={'stop-loses-sync-state'})

    def test_a_try_to_leave_offline_that_forgot_the_share_on_disk_fails_that_step(self):
        self.exit_step_fails('offline-leave', 'out of the share after her app started again',
                             partner_faults={'offline-stop-forgets'})

    def test_a_leave_that_goes_through_when_icloud_refuses_fails_that_step(self):
        self.exit_step_fails('offline-leave', '"Leave anyway" that iCloud refused went to phase notShared',
                             partner_faults={'leaves-when-refused'})

    def test_syncing_that_stays_stopped_after_a_refused_leave_fails_that_step(self):
        report = self.exit_step_fails('offline-leave', 'showing the memory she wrote after iCloud refused her leaving',
                                      partner_faults={'no-resume'})
        # Her Mac pressed no Sync now: only the pass any edit starts.
        self.assertIn('refused', report.to_markdown())

    def test_a_stop_that_goes_through_when_icloud_refuses_fails_the_stop_step(self):
        self.exit_step_fails('stop', 'stopping, refused by iCloud, went from phase invited to notShared',
                             owner_faults={'leaves-when-refused'})

    def test_syncing_that_stays_stopped_after_a_refused_stop_fails_the_stop_step(self):
        self.exit_step_fails('stop', '1 change(s) still not sent after iCloud refused the stop',
                             owner_faults={'no-resume'})

    def all_sent_step(self, **faults):
        owner, partner = self.start(**faults)
        now = [0.0]

        def sleep(seconds):
            now[0] += max(seconds, 3.0)
            time.sleep(0.001)

        scenario = self.scenario(owner, partner, sleep=sleep, clock=lambda: now[0])
        try:
            return scenario.step_all_sent(), owner, partner
        except lab.LabError as error:
            return str(error), owner, partner

    def test_what_waits_after_the_stop_is_sent_before_the_wipe(self):
        detail, owner, partner = self.all_sent_step(owner_faults={'slow-to-send'})
        self.assertEqual(detail, 'owner had own: 5 save MediaItem, own: 2 save Trip, all sent; '
                                 'partner had nothing waiting')
        for device in (owner, partner):
            self.assertNotIn('sync', [e['op'] for e in device.transcript], 'nobody presses Sync now')

    def test_changes_that_stay_unsent_after_the_stop_fail_with_their_kinds_and_codes(self):
        for role in ('owner', 'partner'):
            detail, _, _ = self.all_sent_step(**{f'{role}_faults': {'stays-unsent'}})
            self.assertRegex(detail, rf'^{role}: still not sent \d+ s after sharing ended: '
                                     r'own: 5 save MediaItem, own: 2 save Trip; '
                                     r'last sync error: CKErrorDomain/2 > CKErrorDomain/26$')
            # The next pair uses the same folders: these must not answer for it.
            for app in self.apps:
                app.stopped.set()
                app.join(timeout=2)

    def test_no_engine_after_the_stop_is_not_taken_for_all_sent(self):
        detail, _, _ = self.all_sent_step(owner_faults={'no-engine-after-stop'})
        self.assertRegex(detail, r'^owner: still not sent \d+ s after sharing ended: no sync engine runs; ')

    def test_an_own_zone_still_catching_up_is_not_taken_for_all_sent(self):
        owner, partner = self.start()
        self.apps[0].own_catching_up = True
        now = [0.0]
        scenario = self.scenario(owner, partner, clock=lambda: now[0],
                                 sleep=lambda s: now.__setitem__(0, now[0] + max(s, 3.0)))
        with self.assertRaisesRegex(lab.LabError, 'own: still catching up'):
            scenario.step_all_sent()

    def test_a_mac_that_never_had_its_own_zone_needs_no_engine_after_the_stop(self):
        owner, partner = self.start(owner_faults={'no-own-zone'})
        scenario = self.scenario(owner, partner)
        scenario.note_own_zone(owner, owner.send('ping'))
        self.assertIn('owner had nothing waiting', scenario.step_all_sent())

    def test_the_offline_step_needs_a_run_that_can_start_the_app_again(self):
        owner, partner = self.start()
        scenario = self.scenario(owner, partner, reopen=None)
        with self.assertRaisesRegex(lab.LabError, 'cannot start the app again'):
            scenario.step_offline_leave()
        # Nothing was asked of her app before that.
        self.assertEqual(partner.transcript, [])

    def test_the_offline_step_writes_only_into_a_memory_already_in_the_zone(self):
        # A new memory would reach him even from an app that lost its sync
        # state, so the step would prove nothing about that state.
        owner, partner = self.start()
        with self.assertRaisesRegex(lab.LabError, 'no memory of hers on Lab Trip 1'):
            self.scenario(owner, partner).step_offline_leave()
        self.assertEqual(partner.transcript, [])

    def test_a_refused_accept_carries_the_apps_words(self):
        owner, partner = self.start(partner_faults={'refuse-accept'})
        report = self.scenario(owner, partner).run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, 'accept')
        self.assertIn('refused: not invited', failed.detail)

    def test_an_app_still_checking_icloud_fails_the_first_step(self):
        owner, partner = self.start(owner_faults={'stuck-checking'})
        ticks = iter(range(0, 100000, 10))
        report = self.scenario(owner, partner, clock=lambda: next(ticks), sleep=lambda _: None).run()
        self.assertEqual(report.steps[0].status, 'failed')
        self.assertIn('still checking iCloud', report.steps[0].detail)

    def test_sharing_a_trip_that_changes_nothing_fails_at_once(self):
        owner, partner = self.start(owner_faults={'share-noop'})
        report = self.scenario(owner, partner).run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, 'share-more')
        self.assertIn('not in the shared trips', failed.detail)

    def test_the_partners_account_stays_out_of_the_transcript(self):
        owner, partner = self.start()
        self.scenario(owner, partner).run()
        text = json.dumps(owner.transcript)
        self.assertNotIn('partner@example.invalid', text)
        self.assertIn('<redacted>', text)
        self.assertNotIn('icloud.com/share', json.dumps(partner.transcript))

    def test_unknown_field_kept_across_save_passes(self):
        owner, partner = self.start()
        report = self.scenario(owner, partner).run()
        step = next(s for s in report.steps if s.name == 'unknown-field')
        self.assertEqual(step.status, 'passed', step.detail)
        self.assertIn('labUnknownField kept across save', step.detail)
        ops = [entry['op'] for entry in owner.transcript]
        stamped = ops.index('stampUnknownField')
        read = ops.index('readUnknownField')
        self.assertLess(stamped, read)
        self.assertIn('renameTrip', ops[stamped:read])

    def test_a_cloud_that_drops_an_unknown_field_fails_that_step(self):
        owner, partner = self.start(owner_faults={'drops-unknown-field'})
        report = self.scenario(owner, partner).run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, 'unknown-field')
        self.assertIn('did not keep labUnknownField', failed.detail)

    def test_an_unchanged_server_record_fails_the_unknown_field_step(self):
        owner, partner = self.start(owner_faults={'unknown-field-no-save'})
        report = self.scenario(owner, partner).run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, 'unknown-field')
        self.assertIn('kept the same change tag', failed.detail)

    def test_owner_sign_out_and_back_in_reconnects_and_syncs_both_ways(self):
        owner, partner = self.start()
        report = self.scenario(owner, partner).run()
        names = [s.name for s in report.steps]
        self.assertEqual(names.index('restore') + 1, names.index('account'))
        self.assertEqual(names.index('account') + 1, names.index('offline-leave'))
        step = next(s for s in report.steps if s.name == 'account')
        self.assertEqual(step.status, 'passed', step.detail)
        self.assertEqual([e['args'].get('state') for e in owner.transcript if e['op'] == 'pretendAccount'],
                         ['signedOut', 'real'])
        ops = [entry['op'] for entry in owner.transcript]
        back = ops.index('pretendAccount', ops.index('pretendAccount') + 1)
        # Reconnecting does not press Sync now on his Mac.
        self.assertEqual(ops[back + 1], 'snapshot')

    def account_step_fails(self, message, owner_faults):
        owner, partner = self.start(owner_faults=owner_faults)
        report = self.scenario(owner, partner).run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, 'account')
        self.assertIn(message, failed.detail)
        # The pretended sign-out is always turned back off even when the step fails.
        self.assertEqual([e['args'].get('state') for e in owner.transcript if e['op'] == 'pretendAccount'],
                         ['signedOut', 'real'])

    def test_an_app_that_stays_shared_on_sign_out_fails_the_account_step(self):
        self.account_step_fails('not signedOut', {'account-stays-shared'})

    def test_an_app_that_keeps_an_engine_running_while_signed_out_fails_the_account_step(self):
        self.account_step_fails('sync engine is still running while signed out', {'account-engine-stays-running'})

    def test_an_app_that_does_not_reconnect_on_sign_in_fails_the_account_step(self):
        self.account_step_fails('back to sharing with no trouble after signing in again', {'account-no-reconnect'})

    def test_an_app_that_keeps_signed_out_trouble_after_reconnect_fails_the_account_step(self):
        self.account_step_fails('back to sharing with no trouble after signing in again', {'account-keeps-trouble'})

    def test_an_app_that_stops_syncing_after_reconnect_fails_the_account_step(self):
        self.account_step_fails("showing the partner's memory after signing back in", {'account-no-sync-after'})

    def test_both_second_device_scenarios_pass_and_use_reset_command(self):
        owner, partner = self.start()
        report = self.scenario(owner, partner).run()
        steps = {s.name: s for s in report.steps}
        self.assertEqual(steps['owner-second-device'].status, 'passed', steps['owner-second-device'].detail)
        self.assertIn('rediscovered sharedOwner with Lab Trip 1', steps['owner-second-device'].detail)
        self.assertEqual(steps['partner-second-device'].status, 'passed', steps['partner-second-device'].detail)
        self.assertIn('rediscovered sharedPartner, downloaded Lab Trip 1', steps['partner-second-device'].detail)
        self.assertIn('resetLocalShareSettings', [e['op'] for e in owner.transcript])
        partner_resets = [e for e in partner.transcript if e['op'] == 'resetLocalShareSettings']
        self.assertEqual(len(partner_resets), 1)
        self.assertEqual(partner_resets[0]['args'].get('removeReceived'), 'true')

    def second_device_step_fails(self, step_name, message, *, owner_faults=(), partner_faults=()):
        owner, partner = self.start(owner_faults=owner_faults, partner_faults=partner_faults)
        report = self.scenario(owner, partner).run()
        failed = next(s for s in report.steps if s.status == 'failed')
        self.assertEqual(failed.name, step_name)
        self.assertIn(message, failed.detail)

    def test_owner_second_device_fails_when_role_is_not_rediscovered(self):
        self.second_device_step_fails('owner-second-device', 'did not rediscover owner role',
                                      owner_faults={'second-device-no-role'})

    def test_owner_second_device_fails_when_wrong_role_is_inferred(self):
        self.second_device_step_fails('owner-second-device', 'did not rediscover owner role',
                                      owner_faults={'second-device-wrong-role'})

    def test_owner_second_device_fails_when_shared_trips_are_dropped(self):
        self.second_device_step_fails('owner-second-device', 'lost Lab Trip 1 from sharedTrips',
                                      owner_faults={'second-device-drops-trips'})

    def test_owner_second_device_fails_when_engine_does_not_start(self):
        self.second_device_step_fails('owner-second-device', 'sync engine is not running',
                                      owner_faults={'second-device-no-engine'})

    def test_owner_second_device_fails_when_sync_does_not_resume(self):
        self.second_device_step_fails('owner-second-device', "owner's second device",
                                      owner_faults={'second-device-no-sync'})

    def test_partner_second_device_fails_when_role_is_not_rediscovered(self):
        self.second_device_step_fails('partner-second-device', 'did not rediscover partner role',
                                      partner_faults={'second-device-no-role'})

    def test_partner_second_device_fails_when_wrong_role_is_inferred(self):
        self.second_device_step_fails('partner-second-device', 'did not rediscover partner role',
                                      partner_faults={'second-device-wrong-role'})

    def test_partner_second_device_fails_when_engine_does_not_start(self):
        self.second_device_step_fails('partner-second-device', 'sync engine is not running',
                                      partner_faults={'second-device-no-engine'})

    def test_partner_second_device_fails_when_shared_trip_never_arrives_again(self):
        self.second_device_step_fails('partner-second-device', "partner's second device",
                                      partner_faults={'second-device-no-sync'})


class FakeLab:
    """Stands in for the test users and their helpers: `launch` starts a
    fake app on the mailbox, and any step can be made to fail."""

    def __init__(self, root, account='partner@example.invalid', faults=None, fail=None, results_copy=''):
        self.root = Path(root)
        self.config = {'partner': {'account': account}, 'results_copy': results_copy}
        self.cloud = FakeCloud()
        self.faults = faults or {}
        self.fail = fail or {}
        self.apps = []
        self.calls = []
        self.older = set()

    def mailbox(self, role):
        return self.root / 'mailbox' / role

    def _step(self, name, role=None):
        self.calls.append((name, role))
        if name in self.fail and self.fail[name] in (role, None):
            if name == 'check_helper':
                raise lab.LabError(f"{role}: the test user is not logged in")
            raise subprocess.CalledProcessError(1, ['ditto', name])

    def setup_shared(self):
        self._step('setup_shared')

    def check_helper(self, role, wait=0):
        self._step('check_helper', role)
        if role in self.older:
            raise lab.OlderHelper(f'{role}: the helper is an older version')

    def renew_helper(self, role):
        self._step('renew_helper', role)
        self.older.discard(role)

    def deploy(self):
        self._step('deploy')

    def launch(self, role):
        self._step('launch', role)
        old = next((app for app in reversed(self.apps) if app.role == role), None)
        if old is not None:
            old.stopped.set()
            old.join(timeout=10)
            assert not old.is_alive(), f'{role}: the app before did not quit'
        self.start_app(role, pid=old.pid + 1 if old else None)

    def keep_before_reopen(self, role, device, number, minutes):
        self._step('keep_before_reopen', role)

    def collect_before_reopen(self, role, folder):
        self._step('collect_before_reopen', role)
        names = getattr(self, 'kept_before_reopen', {}).get(role, [])
        for name in names:
            (folder / name).write_text('stuck 1\n')
        return list(names)

    def reopen(self, role):
        self._step('reopen', role)
        old = next(app for app in reversed(self.apps) if app.role == role)
        old.stopped.set()
        old.join(timeout=10)
        # Never two apps on one mailbox: each would take the other's commands.
        assert not old.is_alive(), f'{role}: the app before did not quit'
        self.start_app(role, carry_over=old)

    def start_app(self, role, carry_over=None, pid=None):
        app = FakeApp(self.mailbox(role), role, self.cloud, account=self.config['partner']['account'],
                      faults=self.faults.get(role, ()), pid=carry_over.pid + 1 if carry_over else pid)
        if carry_over:
            app.carry_over(carry_over)
        app.start()
        self.apps.append(app)
        return app

    def collect_logs(self, role, folder, minutes, device=None):
        self._step('collect_logs', role)
        account = self.config['partner']['account']
        (folder / f'{role}-app.log').write_text(f'Moments: sharing with {account.upper()}\n')

    def collect_crashes(self, role, folder, minutes):
        self._step('collect_crashes', role)
        if 'crash' not in self.faults.get(role, ()):
            return []
        account = self.config['partner']['account']
        name = f'{role}-crash-Moments-2026-12-05-020553.ips'
        (folder / name).write_text(f'"exception": "EXC_BREAKPOINT", "user": "{account}"\n')
        return [name]

    def collect_stuck(self, role, folder):
        self._step('collect_stuck', role)
        if 'stuck' not in self.faults.get(role, ()):
            return None
        account = self.config['partner']['account']
        (folder / f'{role}-stuck.log').write_text(f'stuck 1: the main thread has not answered for 4.0 s ({account})\n')
        return f'{role}-stuck.log'

    def collect_pushes(self, folder, since):
        self._step('collect_pushes', 'both')
        (folder / 'pushes.log').write_text('owner: usernoted[1] Received push from topic\n')
        return dict(getattr(self, 'push_counts', {'owner': 2, 'partner': 1}))

    def collect_system_log(self, role, folder, since, pids=(), other_pids=()):
        self._step('collect_system_log', role)
        self.system_log_pids = getattr(self, 'system_log_pids', {})
        self.system_log_pids[role] = (set(pids), set(other_pids))
        (folder / f'{role}-system.log').write_text('Moments[4242] restoring windows\n')

    def app_pids(self, role):
        return set(getattr(self, 'beat_pids', {}).get(role, ()))

    def app_gone(self, role):
        return 'crash' in self.faults.get(role, ())

    def stop(self, role):
        self._step('stop', role)


class RunTests(unittest.TestCase):
    """`run` and `scenario` end to end with fake test users: a report is
    always written, both apps are always quit, and the partner's sign-in
    name is in no file and not on the screen."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.args = SimpleNamespace(wait=2.0, push_wait=0.5, keep_running=False, window=False)
        self.lab = None

    def tearDown(self):
        for app in self.lab.apps if self.lab else []:
            app.stopped.set()
            app.join(timeout=2)
        self.temp.cleanup()

    def run_lab(self, *, launch=True):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = lab.run_scenario(self.lab, self.args, launch=launch, poll=0.005, step_poll=0.01)
        return code, out.getvalue()

    def report(self):
        [folder] = (self.root / 'results').iterdir()
        return folder, json.loads((folder / 'report.json').read_text())

    def test_a_change_with_no_push_reopens_that_test_users_app(self):
        self.lab = FakeLab(self.root, faults={'partner': {'no-push'}})
        code, printed = self.run_lab()
        self.assertEqual(code, 0, printed)
        folder, report = self.report()
        steps = {s['name']: s for s in report['steps']}
        self.assertRegex(steps['unshare']['detail'], r'partner: not without Lab Trip 2 after \d+ s, so Moments was '
                                                     r'reopened there')
        # Once for the missed push, besides the offline step's reopen.
        self.assertGreater(self.lab.calls.count(('reopen', 'partner')), 1)
        # Each reopen is in her transcript too.
        transcript = json.loads((folder / 'transcript.json').read_text())
        self.assertEqual(sum(1 for e in transcript['partner'] if e['op'] == 'reopen' and e['ok']),
                         self.lab.calls.count(('reopen', 'partner')))
        # His app, which gets its pushes, is reopened only by the restore
        # step: a restore runs at a launch.
        self.assertEqual(self.lab.calls.count(('reopen', 'owner')), 1)
        # The app's own log is kept before each reopen, then collected.
        calls = self.lab.calls
        self.assertLess(calls.index(('keep_before_reopen', 'partner')), calls.index(('reopen', 'partner')))
        self.assertIn(('collect_before_reopen', 'partner'), calls)
        self.assertGreater(report['reopens'], 0)
        self.assertIn('Moments reopened', (folder / 'summary.md').read_text())
        self.assertTrue(any(note.startswith('Moments was reopened ') for note in report['notes']))
        # The reopened app's lines are in its system log too.
        partner_pids, _ = self.lab.system_log_pids['partner']
        self.assertGreater(len(partner_pids), 1)

    def test_the_push_wait_from_the_command_line_reaches_the_run(self):
        self.lab = FakeLab(self.root, faults={'owner': {'drop-partner-memory'}})
        self.args.push_wait = 1.0
        code, printed = self.run_lab()
        self.assertEqual(code, 1, printed)
        _, report = self.report()
        step = next(s for s in report['steps'] if s['name'] == 'partner-memory')
        self.assertRegex(step['detail'], r"Moments was reopened there \(it was not after 1 s before that\)")

    def test_push_wait_is_a_command_line_option(self):
        parser_args = []

        def capture(args):
            parser_args.append(args)
            return 0
        with unittest.mock.patch.object(lab, 'cmd_scenario', capture), \
                unittest.mock.patch.object(lab, 'stay_awake', lambda argv: None):
            lab.main(['scenario', '--push-wait', '45'])
            lab.main(['scenario'])
        self.assertEqual(parser_args[0].push_wait, 45.0)
        # Off unless asked for.
        self.assertEqual(parser_args[1].push_wait, 0.0)

    def test_a_run_passes_and_quits_both_apps(self):
        self.lab = FakeLab(self.root)
        code, printed = self.run_lab()
        folder, report = self.report()
        self.assertEqual(code, 0, printed)
        self.assertTrue(report['passed'])
        self.assertEqual(report['steps'][0]['name'], 'setup')
        self.assertEqual({f.name for f in folder.iterdir()},
                         {'report.json', 'summary.md', 'transcript.json', 'owner-app.log', 'partner-app.log',
                          'owner-system.log', 'partner-system.log', 'pushes.log'})
        self.assertEqual(report['notes'],
                         ['Pushes that reached each test user during the run (pushes.log): owner 2, partner 1'])
        self.assertIn(('stop', 'owner'), self.lab.calls)
        self.assertIn(('stop', 'partner'), self.lab.calls)

    def test_a_crash_report_from_a_test_user_is_named_in_the_summary(self):
        self.lab = FakeLab(self.root, faults={'partner': {'crash'}})
        code, printed = self.run_lab()
        folder, report = self.report()
        self.assertIn('partner: Moments crashed or hung during the run: '
                      'partner-crash-Moments-2026-12-05-020553.ips', report['notes'])
        self.assertIn('partner-crash-Moments-2026-12-05-020553.ips', (folder / 'summary.md').read_text())
        # Redacted like every other file of the run.
        self.assertNotIn('partner@example.invalid',
                         (folder / 'partner-crash-Moments-2026-12-05-020553.ips').read_text())
        self.assertIn(('collect_crashes', 'owner'), self.lab.calls)

    def test_a_stall_before_a_reopen_is_named_in_the_summary(self):
        self.lab = FakeLab(self.root)
        self.lab.kept_before_reopen = {'owner': ['owner-app-before-reopen-1.log', 'owner-stuck-before-reopen-1.log']}
        self.run_lab()
        folder, report = self.report()
        self.assertIn("owner: before a reopen, the app's main thread had stopped answering for over 3 s; see "
                      'owner-stuck-before-reopen-1.log', report['notes'])
        self.assertTrue((folder / 'owner-app-before-reopen-1.log').exists())

    def test_logs_kept_before_a_reopen_are_collected_without_a_launch_too(self):
        self.lab = FakeLab(self.root)
        for role in lab.ROLES:
            self.lab.launch(role)
        self.lab.kept_before_reopen = {'partner': ['partner-app-before-reopen-1.log']}
        self.run_lab(launch=False)
        folder, _ = self.report()
        self.assertIn(('collect_before_reopen', 'partner'), self.lab.calls)
        self.assertTrue((folder / 'partner-app-before-reopen-1.log').exists())

    def test_a_main_thread_stall_is_named_in_the_summary(self):
        self.lab = FakeLab(self.root, faults={'owner': {'stuck'}})
        self.run_lab()
        folder, report = self.report()
        self.assertIn("owner: the app's main thread stopped answering for over 3 s; where it was is in "
                      'owner-stuck.log', report['notes'])
        self.assertNotIn('partner@example.invalid', (folder / 'owner-stuck.log').read_text())

    def test_a_failed_crash_collection_still_collects_the_stall_log(self):
        self.lab = FakeLab(self.root, faults={'owner': {'stuck'}}, fail={'collect_crashes': 'owner'})
        self.run_lab()
        _, report = self.report()
        self.assertTrue(any(note.startswith('owner: crash reports could not be collected') for note in report['notes']))
        self.assertTrue(any('owner-stuck.log' in note for note in report['notes']))

    def test_scenario_mode_uses_the_apps_already_listening(self):
        self.lab = FakeLab(self.root)
        for role in ('owner', 'partner'):
            self.lab.start_app(role)
            lab.Device(role, self.lab.mailbox(role), poll=0.005).wait_hello(timeout=5)
        code, printed = self.run_lab(launch=False)
        _, report = self.report()
        self.assertEqual(code, 0, printed)
        self.assertTrue(report['passed'])
        self.assertNotIn('launch', [name for name, _ in self.lab.calls])
        self.assertNotIn('stop', [name for name, _ in self.lab.calls])

    def test_a_failed_deploy_still_writes_a_report_and_quits_both_apps(self):
        self.lab = FakeLab(self.root, fail={'deploy': None})
        code, printed = self.run_lab()
        _, report = self.report()
        self.assertEqual(code, 1)
        self.assertFalse(report['passed'])
        self.assertEqual(report['steps'][0]['status'], 'failed')
        self.assertIn('ditto', report['steps'][0]['detail'])
        self.assertEqual(len(report['steps']), 1)
        self.assertIn(('stop', 'owner'), self.lab.calls)
        self.assertIn(('stop', 'partner'), self.lab.calls)
        self.assertIn('FAILED', printed)

    def test_an_older_helper_is_restarted_after_the_build_is_in_place(self):
        self.lab = FakeLab(self.root)
        self.lab.older = {'partner'}
        code, printed = self.run_lab()
        self.assertEqual(code, 0, printed)
        names = [(name, role) for name, role in self.lab.calls]
        # Once to get listening, once more, empty, after the wipe.
        self.assertEqual([role for name, role in names if name == 'launch'], ['owner', 'partner'] * 2)
        self.assertLess(names.index(('deploy', None)), names.index(('renew_helper', 'partner')))
        self.assertLess(names.index(('renew_helper', 'partner')), names.index(('launch', 'owner')))
        self.assertNotIn(('renew_helper', 'owner'), names)

    def test_a_test_user_not_logged_in_stops_before_anything_starts(self):
        self.lab = FakeLab(self.root, fail={'check_helper': 'partner'})
        code, _ = self.run_lab()
        _, report = self.report()
        self.assertEqual(code, 1)
        self.assertIn('not logged in', report['steps'][0]['detail'])
        self.assertNotIn('launch', [name for name, _ in self.lab.calls])

    def test_an_app_that_refuses_the_lab_fails_setup_with_its_reason(self):
        self.lab = FakeLab(self.root)
        mailbox = self.lab.mailbox('owner')
        mailbox.mkdir(parents=True)
        (mailbox / 'hello.json').write_text(json.dumps({'refused': 'the lab runs only inside a virtual Mac'}))
        code, _ = self.run_lab(launch=False)
        _, report = self.report()
        self.assertEqual(code, 1)
        self.assertIn('only inside a virtual Mac', report['steps'][0]['detail'])

    def test_the_partners_account_is_in_no_file_and_not_printed(self):
        copy = self.root / 'copy'
        self.lab = FakeLab(self.root / 'lab', faults={'partner': {'refuse-accept-quoting-the-account', 'stuck'}},
                           results_copy=str(copy))
        self.root = self.root / 'lab'
        code, printed = self.run_lab()
        self.assertEqual(code, 1)
        account = 'partner@example.invalid'
        files = [p for p in list((self.root / 'results').rglob('*')) + list(copy.rglob('*')) if p.is_file()]
        # Report, summary, transcript, two app logs, two system logs, the
        # pushes and the partner's stall log, here and in the copy.
        self.assertEqual(len(files), 18)
        for path in files:
            self.assertNotIn(account, path.read_text().lower(), path)
        self.assertNotIn(account, printed.lower())
        _, report = self.report()
        accept = next(s for s in report['steps'] if s['name'] == 'accept')
        self.assertIn('<redacted> is not a participant', accept['detail'])


class SeedTests(unittest.TestCase):
    def test_the_partners_photos_take_colours_none_of_the_owners_have(self):
        def hues(trips):
            # SharingLab.swift seed: hue (5 * trip index + photo) mod 12.
            return {(5 * t.get('index', i) + p) % 12 for i, t in enumerate(trips) for p in range(t['photos'])}
        self.assertFalse(hues(lab.OWNER_TRIPS) & hues(lab.PARTNER_TRIPS))


class RedactorTests(unittest.TestCase):
    def test_a_phone_number_is_found_however_it_is_written(self):
        redactor = lab.Redactor('+86 138 0013 8000')
        for text in ('+86 138 0013 8000', '+8613800138000', '8613800138000', '(138) 0013-8000', '+86-138-0013-8000'):
            self.assertNotIn('0013', redactor.text(f'no such user {text} here'), text)
        self.assertEqual(redactor.text('photo 42 of 2024'), 'photo 42 of 2024')

    def test_an_email_address_in_any_case(self):
        redactor = lab.Redactor('Partner@Example.invalid')
        self.assertEqual(redactor.text('PARTNER@EXAMPLE.INVALID and partner@example.invalid'),
                         '<redacted> and <redacted>')

    def test_links_to_shares_go_too_even_without_an_account(self):
        self.assertEqual(lab.Redactor('').text('"https://www.icloud.com/share/0abSynthetic#Title", https://example.invalid'),
                         '"<link>", https://example.invalid')
        self.assertEqual(lab.Redactor('').text('open https://www.icloud.com.cn/share/0abSynthetic now'), 'open <link> now')

    def test_a_name_learned_during_the_run(self):
        redactor = lab.Redactor('partner@example.invalid')
        redactor.add('_ownersynthetic')
        redactor.add('')
        self.assertEqual(redactor.text('partner@example.invalid _ownersynthetic'), '<redacted> <redacted>')

    def test_a_record_id_with_and_without_its_prefix(self):
        redactor = lab.Redactor('userRecordID:_0ab1synthetic2')
        self.assertEqual(redactor.text('userRecordID:_0ab1synthetic2, <CKRecordID: _0ab1synthetic2>'),
                         '<redacted>, <CKRecordID: <redacted>>')


class DeviceTests(unittest.TestCase):
    def test_no_answer_times_out_with_the_operation_named(self):
        with tempfile.TemporaryDirectory() as temp:
            ticks = iter(range(1000))
            device = lab.Device('owner', Path(temp), answer_timeout=3, poll=0, clock=lambda: next(ticks), sleep=lambda _: None)
            device.reset()
            with self.assertRaises(lab.LabError) as caught:
                device.send('ping')
            self.assertIn('owner ping: no answer', str(caught.exception))
            self.assertTrue((Path(temp) / 'inbox' / '0001.json').exists())

    def test_an_app_that_is_no_longer_running_fails_at_once(self):
        with tempfile.TemporaryDirectory() as temp:
            now = [0.0]

            def sleep(seconds):
                now[0] += 1

            device = lab.Device('partner', Path(temp), answer_timeout=180, poll=1, clock=lambda: now[0], sleep=sleep)
            device.reset()
            looks = []
            device.gone = lambda: looks.append(now[0]) or True
            with self.assertRaises(lab.LabError) as caught:
                device.send('sync')
            self.assertIn('partner sync: Moments is no longer running', str(caught.exception))
            # Two looks 10 s apart, not the whole 180 s.
            self.assertLess(now[0], 30)
            self.assertEqual(len(looks), 2)
            self.assertEqual(device.transcript[-1]['error'], 'app not running')

    def test_an_app_seen_running_again_keeps_waiting(self):
        with tempfile.TemporaryDirectory() as temp:
            now = [0.0]

            def sleep(seconds):
                now[0] += 1

            device = lab.Device('owner', Path(temp), answer_timeout=60, poll=1, clock=lambda: now[0], sleep=sleep)
            device.reset()
            answers = iter([True, False, True, False, True, False, True])
            device.gone = lambda: next(answers)
            with self.assertRaises(lab.LabError) as caught:
                device.send('sync')
            self.assertIn('no answer within 60 s', str(caught.exception))

    def test_clearing_empties_the_mailbox_but_keeps_its_folders(self):
        with tempfile.TemporaryDirectory() as temp:
            device = lab.Device('owner', Path(temp))
            device.reset()
            inbox = Path(temp) / 'inbox'
            before = inbox.stat().st_ino
            (inbox / '0001.json').write_text('{"op": "invite", "args": {"account": "x"}}')
            (Path(temp) / 'outbox' / '0001.json').write_text('{}')
            device.clear()
            self.assertEqual(list(inbox.iterdir()), [])
            self.assertEqual(list((Path(temp) / 'outbox').iterdir()), [])
            self.assertEqual(inbox.stat().st_ino, before)

    def test_hello_missing_is_an_error(self):
        with tempfile.TemporaryDirectory() as temp:
            ticks = iter(range(1000))
            device = lab.Device('partner', Path(temp), poll=0, clock=lambda: next(ticks), sleep=lambda _: None)
            device.reset()
            with self.assertRaises(lab.LabError) as caught:
                device.wait_hello(timeout=3)
            self.assertIn('did not start listening within 3 s', str(caught.exception))
            self.assertIn('partner-system.log', str(caught.exception))

    def test_waiting_for_hello_stops_once_the_app_is_gone(self):
        with tempfile.TemporaryDirectory() as temp:
            now = [0.0]

            def sleep(seconds):
                now[0] += seconds
            device = lab.Device('owner', Path(temp), poll=1, clock=lambda: now[0], sleep=sleep)
            device.gone = lambda: True
            device.reset()
            with self.assertRaises(lab.LabError) as caught:
                device.wait_hello(timeout=180)
            self.assertIn('quit before it started listening', str(caught.exception))
            # Two looks, 10 s apart, not three minutes.
            self.assertGreaterEqual(now[0], 20)
            self.assertLessEqual(now[0], 21)

    def test_an_app_seen_gone_once_gets_more_time(self):
        with tempfile.TemporaryDirectory() as temp:
            now = [0.0]
            looks = iter([True, False, True, True])

            def sleep(seconds):
                now[0] += seconds
            device = lab.Device('owner', Path(temp), poll=1, clock=lambda: now[0], sleep=sleep)
            device.gone = lambda: next(looks)
            device.reset()
            with self.assertRaises(lab.LabError) as caught:
                device.wait_hello(timeout=180)
            self.assertIn('quit before it started listening', str(caught.exception))
            # Gone, back, gone, gone: it stops at the fourth look.
            self.assertGreaterEqual(now[0], 40)
            self.assertLessEqual(now[0], 41)

    def test_a_running_app_gets_the_whole_wait(self):
        with tempfile.TemporaryDirectory() as temp:
            now = [0.0]

            def sleep(seconds):
                now[0] += seconds
            device = lab.Device('owner', Path(temp), poll=1, clock=lambda: now[0], sleep=sleep)
            device.gone = lambda: False
            device.reset()
            with self.assertRaises(lab.LabError) as caught:
                device.wait_hello(timeout=60)
            self.assertIn('did not start listening within 60 s', str(caught.exception))
            self.assertGreaterEqual(now[0], 60)


class AwakeTests(unittest.TestCase):
    def test_a_run_goes_on_under_caffeinate_once(self):
        calls = []
        saved_platform, saved_env = lab.sys.platform, dict(lab.os.environ)
        try:
            lab.sys.platform = 'darwin'
            lab.os.environ.pop('MOMENTS_LAB_AWAKE', None)
            lab.stay_awake(['scripts/sharing_lab.py', 'run', '--no-build'],
                           execv=lambda name, args: calls.append(args), which=lambda name: '/usr/bin/' + name)
            self.assertEqual(calls[0][:2], ['caffeinate', '-ims'])
            self.assertEqual(calls[0][-2:], ['run', '--no-build'])
            # The run inside caffeinate does not wrap itself again.
            lab.stay_awake(['scripts/sharing_lab.py', 'run'], execv=lambda name, args: calls.append(args),
                           which=lambda name: '/usr/bin/' + name)
            self.assertEqual(len(calls), 1)
        finally:
            lab.sys.platform = saved_platform
            lab.os.environ.clear()
            lab.os.environ.update(saved_env)


class ToolTests(unittest.TestCase):
    def test_the_build_is_development_signed_with_the_icloud_entitlement(self):
        cmd = lab.build_command(Path('/repo'), Path('/dd'), 'TEAM123')
        self.assertIn('-allowProvisioningUpdates', cmd)
        self.assertIn('MOMENTS_ENTITLEMENTS=Config/Moments.entitlements', cmd)
        self.assertIn('MOMENTS_APS_ENVIRONMENT=development', cmd)
        self.assertIn('-configuration', cmd)
        self.assertEqual(cmd[cmd.index('-configuration') + 1], 'Debug')
        self.assertIn('DEVELOPMENT_TEAM=TEAM123', cmd)
        self.assertNotIn('DEVELOPMENT_TEAM=None', lab.build_command(Path('/repo'), Path('/dd'), None))

    def test_init_writes_a_template_that_load_refuses_until_filled_in(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            with contextlib.redirect_stdout(io.StringIO()):
                lab.main(['--root', str(root), 'init'])
            config = json.loads((root / 'config.json').read_text())
            self.assertEqual(set(config), set(lab.CONFIG_TEMPLATE))
            with self.assertRaises(SystemExit) as caught:
                lab.Lab.load(root)
            self.assertIn('partner.account', str(caught.exception))
            # Setting up the shared folder needs only the users.
            self.assertEqual(lab.Lab.load(root, needs_account=False).user('owner'), 'momentsowner')
            config['partner']['account'] = 'partner@example.invalid'
            config['shared'] = str(root / 'shared')
            (root / 'config.json').write_text(json.dumps(config))
            loaded = lab.Lab.load(root)
            self.assertEqual(loaded.mailbox('partner'), root / 'shared' / 'partner')


class HelperTests(unittest.TestCase):
    """The script's side of the helper in each test user: its heartbeat and
    its requests, against a fake helper answering through the same files."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name)
        self.now = [1000.0]
        config = {'owner': {'user': 'labowner'}, 'partner': {'user': 'labpartner', 'account': 'x@example.invalid'},
                  'shared': str(root / 'shared')}
        self.lab = lab.Lab(root=root, config=config, clock=lambda: self.now[0], sleep=self.tick)
        for role in lab.ROLES:
            (self.lab.control(role)).mkdir(parents=True)
            (self.lab.mailbox(role) / 'logs').mkdir(parents=True)
        self.answers = {}
        self.asked = []

    def tearDown(self):
        self.temp.cleanup()

    def tick(self, seconds):
        """Each wait, the fake helper answers what it was asked."""
        self.now[0] += seconds
        for role in lab.ROLES:
            for request in self.lab.control(role).glob('*.request'):
                base = request.name[:-len('.request')]
                name = base.split('.')[0]
                self.asked.append((role, name, request.read_text()))
                request.unlink()
                if name == 'logs':
                    (self.lab.mailbox(role) / 'logs' / 'app.log').write_text('from the helper\n')
                (self.lab.control(role) / f'{base}.done').write_text(self.answers.get(name, 'ok') + '\n')

    def beat(self, role, user, age):
        (self.lab.mailbox(role) / 'helper.json').write_text(
            json.dumps({'user': user, 'time': self.now[0] - age, 'problem': ''}))

    def test_a_fresh_heartbeat_from_the_right_user_is_ready(self):
        self.beat('owner', 'labowner', age=5)
        self.assertEqual(self.lab.check_helper('owner')['user'], 'labowner')

    def test_no_stale_or_foreign_heartbeat_is_ready(self):
        with self.assertRaises(lab.LabError) as caught:
            self.lab.check_helper('partner')
        self.assertIn("'labpartner' is not logged in", str(caught.exception))
        self.beat('partner', 'labpartner', age=600)
        with self.assertRaises(lab.LabError):
            self.lab.check_helper('partner')
        self.beat('partner', 'someoneelse', age=1)
        with self.assertRaises(lab.LabError) as caught:
            self.lab.check_helper('partner')
        self.assertIn('someoneelse', str(caught.exception))

    def test_a_helper_started_before_an_update_is_not_ready(self):
        # A helper that predates the safety checks beats without "problem".
        (self.lab.mailbox('owner') / 'helper.json').write_text(json.dumps({'user': 'labowner', 'time': self.now[0]}))
        with self.assertRaises(lab.OlderHelper):
            self.lab.check_helper('owner')

    def test_an_older_helper_is_asked_its_own_way_and_comes_back_new(self):
        mailbox = self.lab.mailbox('owner')
        seen = []
        old_tick = self.tick

        def older_helper(seconds):
            self.now[0] += seconds
            request = self.lab.control('owner') / 'launch.request'
            if request.exists():
                # The old helper starts the build, which restarts it
                # because the mailbox asks for that.
                seen.append((mailbox / 'restart-helper').exists())
                request.unlink()
                (mailbox / 'helper.json').write_text(
                    json.dumps({'user': 'labowner', 'time': self.now[0], 'problem': ''}))

        self.lab.sleep = older_helper
        self.assertEqual(self.lab.renew_helper('owner')['problem'], '')
        self.assertEqual(seen, [True])
        self.assertFalse((mailbox / 'restart-helper').exists())
        self.lab.sleep = lambda seconds: self.now.__setitem__(0, self.now[0] + seconds)
        with self.assertRaises(lab.LabError) as caught:
            self.lab.renew_helper('partner', timeout=10)
        self.assertIn('paste the install line again', str(caught.exception))
        self.assertFalse((self.lab.control('partner') / 'launch.request').exists())
        self.assertFalse((self.lab.mailbox('partner') / 'restart-helper').exists())
        self.lab.sleep = old_tick

    def test_a_helper_with_a_problem_is_not_ready(self):
        (self.lab.mailbox('owner') / 'helper.json').write_text(json.dumps(
            {'user': 'labowner', 'time': self.now[0], 'problem': 'labowner is an administrator'}))
        with self.assertRaises(lab.LabError) as caught:
            self.lab.check_helper('owner')
        self.assertIn('is an administrator', str(caught.exception))

    def test_each_request_has_its_own_answer(self):
        self.assertEqual(self.lab.ask('owner', 'quit'), 'ok')
        # A late answer to an earlier request is never read as this one's.
        (self.lab.control('owner') / 'quit.done').write_text('error: stale\n')
        self.assertEqual(self.lab.ask('owner', 'quit'), 'ok')
        self.assertEqual([name for _, name, _ in self.asked], ['quit', 'quit'])

    def test_the_app_saves_its_own_log_and_the_raw_copy_goes(self):
        folder = self.lab.root / 'results'
        folder.mkdir()
        raw = self.lab.mailbox('owner') / 'logs' / 'app.log'

        class Listening:
            def listening(self):
                return True

            def send(self, op, wait=None, **args):
                assert op == 'saveLog' and args == {'minutes': '12'}, (op, args)
                raw.write_text('from the app\n')
                return {'lines': 1}

        self.lab.collect_logs('owner', folder, 12, Listening())
        self.assertEqual((folder / 'owner-app.log').read_text(), 'from the app\n')
        self.assertFalse(raw.exists())
        self.assertEqual(self.asked, [])

    def test_the_helper_saves_the_log_when_the_app_cannot(self):
        folder = self.lab.root / 'results'
        folder.mkdir()

        class Gone:
            def listening(self):
                return True

            def send(self, op, wait=None, **args):
                raise lab.LabError('owner saveLog: no answer within 60 s')

        self.lab.collect_logs('owner', folder, 7, Gone())
        self.lab.collect_logs('partner', folder, 7, None)
        self.assertEqual((folder / 'owner-app.log').read_text(), 'from the helper\n')
        self.assertEqual([(role, name, arg) for role, name, arg in self.asked],
                         [('owner', 'logs', '7'), ('partner', 'logs', '7')])
        self.assertFalse((self.lab.mailbox('partner') / 'logs' / 'app.log').exists())

    def test_crash_reports_come_from_the_helper_and_leave_the_shared_folder(self):
        folder = self.lab.root / 'results'
        folder.mkdir()
        logs = self.lab.mailbox('partner') / 'logs'
        real_tick = self.tick

        def tick(seconds):
            if any(self.lab.control('partner').glob('crashes.*.request')):
                (logs / 'crash-Moments-2026-12-05-020553.ips').write_text('{"bug_type":"309"}')
            real_tick(seconds)
        self.lab.sleep = tick
        names = self.lab.collect_crashes('partner', folder, 30)
        self.assertEqual(names, ['partner-crash-Moments-2026-12-05-020553.ips'])
        self.assertEqual((folder / names[0]).read_text(), '{"bug_type":"309"}')
        self.assertEqual(list(logs.glob('crash-*')), [])
        self.assertEqual(self.asked, [('partner', 'crashes', '30')])

    def test_a_failed_system_log_read_still_redacts_and_copies_the_results(self):
        report = lab.Report(run_id='20261206-010739', started='2026-12-06T01:07:39')
        fake = FakeLab(self.lab.root / 'fake')

        def broken(role, folder, since, pids=(), other_pids=()):
            raise OSError('disk full')
        fake.collect_system_log = broken
        devices = {role: lab.Device(role, fake.mailbox(role)) for role in lab.ROLES}
        out = lab.write_results(fake, report, devices, lab.Redactor('partner@example.invalid'), log_minutes=5)
        self.assertIn('disk full', (out / 'owner-system.log').read_text())
        self.assertNotIn('partner@example.invalid', (out / 'partner-app.log').read_text().lower())

    def test_the_stall_log_leaves_the_shared_folder_for_the_results(self):
        folder = self.lab.root / 'results'
        folder.mkdir()
        self.assertIsNone(self.lab.collect_stuck('owner', folder))
        raw = self.lab.mailbox('owner') / 'logs' / 'stuck.log'
        raw.write_text('stuck 1: the main thread has not answered for 3.2 s\n')
        self.assertEqual(self.lab.collect_stuck('owner', folder), 'owner-stuck.log')
        self.assertIn('3.2 s', (folder / 'owner-stuck.log').read_text())
        self.assertFalse(raw.exists())

    def test_logs_kept_before_a_reopen_leave_the_shared_folder_for_the_results(self):
        logs = self.lab.mailbox('owner') / 'logs'
        (logs / 'stuck.log').write_text('stuck 1: the main thread has not answered for 3.4 s\n')
        (logs / 'app.log').write_text('from an earlier ask\n')
        device = lab.Device('owner', self.lab.mailbox('owner'))
        # Not listening (no hello): its log cannot be asked for; the stall log
        # is still kept, and a stale app.log is not taken for this app's.
        self.lab.keep_before_reopen('owner', device, 1, 5)
        self.assertFalse((logs / 'stuck.log').exists())
        self.assertFalse((logs / 'app.log').exists())
        folder = self.lab.root / 'results'
        folder.mkdir()
        self.assertEqual(self.lab.collect_before_reopen('owner', folder), ['owner-stuck-before-reopen-1.log'])
        self.assertIn('3.4 s', (folder / 'owner-stuck-before-reopen-1.log').read_text())
        self.assertEqual(list(logs.glob('*before-reopen*')), [])
        self.assertEqual(self.lab.collect_before_reopen('partner', folder), [])

    def test_the_system_log_is_read_by_this_user_for_each_apps_own_process(self):
        folder = self.lab.root / 'results'
        folder.mkdir()
        commands = []

        def fake_run(cmd, **kwargs):
            commands.append(cmd)
            self.assertEqual(kwargs.get('errors'), 'replace')
            return subprocess.CompletedProcess(cmd, 0, stdout='Moments[4242] restoring windows\n', stderr='')
        saved = lab.run
        lab.run = fake_run
        try:
            # Its process IDs from its answers: only those lines.
            self.lab.collect_system_log('owner', folder, '2026-12-06 01:06:39', {4242, 4250})
            # It never answered: both lab apps' lines, and the file says so.
            self.lab.collect_system_log('partner', folder, '2026-12-06 01:06:39', (), {4242, 4250})
        finally:
            lab.run = saved
        owner, partner = commands
        self.assertEqual(owner[:5], ['/usr/bin/log', 'show', '--start', '2026-12-06 01:06:39', '--info'])
        self.assertEqual(owner[-1], 'process == "Moments" AND processIdentifier IN {4242, 4250}')
        self.assertEqual((folder / 'owner-system.log').read_text(), 'Moments[4242] restoring windows\n')
        # Homes come from the user database, here the usual place for users
        # it does not know.
        paths, _, others = partner[-1].partition(' AND NOT ')
        self.assertEqual(others, 'processIdentifier IN {4242, 4250}')
        clauses = paths.strip('()').split(' OR ')
        self.assertEqual(len(clauses), 2, partner[-1])
        self.assertTrue(clauses[0].startswith('processImagePath BEGINSWITH "/'), clauses[0])
        self.assertTrue(clauses[0].endswith('/labowner/MomentsLab.noindex/Moments.app/"'), clauses[0])
        self.assertTrue(clauses[1].endswith('/labpartner/MomentsLab.noindex/Moments.app/"'), clauses[1])
        text = (folder / 'partner-system.log').read_text()
        self.assertTrue(text.startswith("# This app's process ID is not known"), text)
        self.assertIn('Moments[4242] restoring windows', text)

    def test_pushes_are_counted_for_each_test_user_from_its_usernoted(self):
        folder = self.lab.root / 'results'
        folder.mkdir()
        uids = {'labowner': 504, 'labpartner': 505}

        class Entry:
            def __init__(self, uid):
                self.pw_uid = uid
                self.pw_dir = '/nowhere'

        def fake_getpwnam(name):
            if name not in uids:
                raise KeyError(name)
            return Entry(uids[name])

        log = ("Timestamp               Ty Process[PID:TID]\n"
               "2026-12-06 14:12:45.792 Df usernoted[53114:192d224] [com.apple.unc:push] Push Client "
               "com.momentsphotomemory.Moments registered push with environment development\n"
               "2026-12-06 14:33:46.017 Df usernoted[53744:195cc57] [com.apple.unc:push] Received push from "
               "topic com.apple.icloud-container.com.momentsphotomemory.Moments\n"
               '            cid = "iCloud.com.momentsphotomemory.Moments";\n'
               "2026-12-06 14:33:46.045 Df usernoted[53114:195cc4f] [com.apple.unc:push] Received push from "
               "topic com.apple.icloud-container.com.momentsphotomemory.Moments\n"
               "2026-12-06 14:34:00.000 Df usernoted[724:1] [com.apple.unc:push] Received push from topic "
               "com.apple.icloud-container.com.momentsphotomemory.Moments\n")
        commands = []

        def fake_run(cmd, **kwargs):
            commands.append(cmd)
            if cmd[0] == '/bin/ps':
                return subprocess.CompletedProcess(cmd, 0, stdout=(
                    '  724   501 /usr/sbin/usernoted\n53114   504 /usr/sbin/usernoted\n'
                    '53142   504 /System/Library/PrivateFrameworks/CloudKitDaemon.framework/Support/cloudd\n'
                    '53744   505 /usr/sbin/usernoted\n'), stderr='')
            return subprocess.CompletedProcess(cmd, 0, stdout=log, stderr='')
        saved_run, saved_pwd = lab.run, lab.pwd.getpwnam
        lab.run, lab.pwd.getpwnam = fake_run, fake_getpwnam
        try:
            counts = self.lab.collect_pushes(folder, '2026-12-06 14:11:29')
        finally:
            lab.run, lab.pwd.getpwnam = saved_run, saved_pwd
        self.assertEqual(counts, {'owner': 1, 'partner': 1})
        self.assertEqual(commands[1][:4], ['/usr/bin/log', 'show', '--start', '2026-12-06 14:11:29'])
        lines = (folder / 'pushes.log').read_text().splitlines()
        # Another user's pushes and a push's payload stay out.
        self.assertEqual([line.split(' ')[0] for line in lines], ['owner:', 'partner:', 'owner:'])
        self.assertFalse(any('usernoted[724:' in line or 'cid =' in line for line in lines))

    def test_each_system_log_gets_its_apps_pids_from_answers_hellos_and_beats(self):
        report = lab.Report(run_id='20261206-141229', started='2026-12-06T14:12:29')
        fake = FakeLab(self.lab.root / 'fake')
        fake.beat_pids = {'owner': {4250}}
        devices = {role: lab.Device(role, fake.mailbox(role)) for role in lab.ROLES}
        devices['owner'].note_pid(4242)
        devices['partner'].note_pid(True)   # not a process ID
        devices['partner'].note_pid('4343')  # nor is a string from the app
        lab.write_results(fake, report, devices, lab.Redactor('partner@example.invalid'), log_minutes=5)
        self.assertEqual(fake.system_log_pids['owner'], ({4242, 4250}, set()))
        self.assertEqual(fake.system_log_pids['partner'], (set(), {4242, 4250}))

    def test_the_hello_gives_the_apps_process_id(self):
        device = lab.Device('owner', self.lab.mailbox('owner'))
        device.reset()
        device.hello_file.write_text(json.dumps({'phase': 'notShared', 'pid': 4242}))
        device.wait_hello(timeout=1)
        self.assertEqual(device.pids, {4242})

    def test_unreadable_pushes_are_unknown_not_none(self):
        folder = self.lab.root / 'results'
        folder.mkdir()
        uids = {'labowner': 504, 'labpartner': 505}

        class Entry:
            def __init__(self, uid):
                self.pw_uid = uid
                self.pw_dir = '/nowhere'

        def run_with(listing, code):
            def fake_run(cmd, **kwargs):
                if cmd[0] == '/bin/ps':
                    self.assertEqual(cmd[1:3], ['-axww', '-o'])
                    return subprocess.CompletedProcess(cmd, 0, stdout=listing, stderr='')
                return subprocess.CompletedProcess(cmd, code, stdout='', stderr='log: Must be admin\n')
            saved_run, saved_pwd = lab.run, lab.pwd.getpwnam
            lab.run, lab.pwd.getpwnam = fake_run, lambda name: Entry(uids[name])
            try:
                return self.lab.collect_pushes(folder, '2026-12-06 14:11:29')
            finally:
                lab.run, lab.pwd.getpwnam = saved_run, saved_pwd
        both = '53114   504 (usernoted)\n53744   505 /usr/sbin/usernoted\n'
        # The log could not be read: nobody's count is known.
        self.assertEqual(run_with(both, 64), {'owner': None, 'partner': None})
        self.assertIn('Must be admin', (folder / 'pushes.log').read_text())
        # Read, but the partner's usernoted is not running: only hers is unknown.
        self.assertEqual(run_with('53114   504 (usernoted)\n', 0), {'owner': 0, 'partner': None})

        report = lab.Report(run_id='20261206-141229', started='2026-12-06T14:12:29')
        report.steps.append(lab.Step(name='setup', title='setup', status='passed'))
        fake = FakeLab(self.lab.root / 'fake')
        fake.push_counts = {'owner': 0, 'partner': None}
        devices = {role: lab.Device(role, fake.mailbox(role)) for role in lab.ROLES}
        out = lab.write_results(fake, report, devices, lab.Redactor('partner@example.invalid'), log_minutes=5)
        summary = (out / 'summary.md').read_text()
        self.assertIn('owner 0, partner unknown', summary)
        self.assertIn('owner: no push came', summary)
        self.assertIn('partner: the pushes could not be read', summary)
        self.assertNotIn('partner: no push came', summary)

    def test_a_failed_push_read_is_a_note_and_the_report_is_still_written(self):
        report = lab.Report(run_id='20261206-141229', started='2026-12-06T14:12:29')
        fake = FakeLab(self.lab.root / 'fake')

        def broken(folder, since):
            raise subprocess.TimeoutExpired(['/usr/bin/log'], 300)
        fake.collect_pushes = broken
        devices = {role: lab.Device(role, fake.mailbox(role)) for role in lab.ROLES}
        out = lab.write_results(fake, report, devices, lab.Redactor('partner@example.invalid'), log_minutes=5)
        self.assertIn('The pushes could not be read', (out / 'summary.md').read_text())
        self.assertTrue((out / 'report.json').exists())

    def test_the_report_says_how_many_pushes_came_and_what_none_means(self):
        report = lab.Report(run_id='20261206-141229', started='2026-12-06T14:12:29')
        fake = FakeLab(self.lab.root / 'fake')
        fake.push_counts = {'owner': 1, 'partner': 0}
        report.steps.append(lab.Step(name='setup', title='setup', status='passed'))
        devices = {role: lab.Device(role, fake.mailbox(role)) for role in lab.ROLES}
        out = lab.write_results(fake, report, devices, lab.Redactor('partner@example.invalid'), log_minutes=5)
        summary = (out / 'summary.md').read_text()
        self.assertIn('Pushes that reached each test user during the run (pushes.log): owner 1, partner 0', summary)
        self.assertIn('partner: no push came', summary)
        self.assertNotIn('owner: no push came', summary)

    def test_an_unexpected_user_name_is_not_put_in_a_log_predicate(self):
        folder = self.lab.root / 'results'
        folder.mkdir()
        self.lab.config['partner']['user'] = 'lab"partner'
        saved = lab.run
        lab.run = lambda cmd, **kwargs: self.fail(f'ran {cmd}')
        try:
            self.lab.collect_system_log('owner', folder, '2026-12-06 01:06:39', {4242})
        finally:
            lab.run = saved
        self.assertIn('not read', (folder / 'owner-system.log').read_text())

    def test_a_fresh_beat_without_a_process_means_the_app_is_gone(self):
        path = self.lab.mailbox('owner') / 'helper.json'
        path.write_text(json.dumps({'user': 'labowner', 'time': self.now[0] - 5, 'pid': '', 'problem': ''}))
        self.assertTrue(self.lab.app_gone('owner'))
        path.write_text(json.dumps({'user': 'labowner', 'time': self.now[0] - 5, 'pid': '4242', 'problem': ''}))
        self.assertFalse(self.lab.app_gone('owner'))
        # A stale beat says nothing about the app.
        path.write_text(json.dumps({'user': 'labowner', 'time': self.now[0] - 300, 'pid': '', 'problem': ''}))
        self.assertFalse(self.lab.app_gone('owner'))
        self.assertFalse(self.lab.app_gone('partner'))

    def test_a_request_waits_for_the_helpers_answer(self):
        self.assertEqual(self.lab.ask('owner', 'launch'), 'ok')
        self.answers['launch'] = 'error: no build at the shared folder'
        with self.assertRaises(lab.LabError) as caught:
            self.lab.launch('partner')
        self.assertIn('no build', str(caught.exception))

    def test_a_helper_that_never_answers_times_out(self):
        self.tick = lambda seconds: self.now.__setitem__(0, self.now[0] + seconds)
        silent = lab.Lab(root=self.lab.root, config=self.lab.config, clock=lambda: self.now[0], sleep=self.tick)
        with self.assertRaises(lab.LabError) as caught:
            silent.ask('owner', 'quit', timeout=10)
        self.assertIn('no answer', str(caught.exception))

    def test_deploy_without_a_build_says_how_to_make_one(self):
        with self.assertRaises(lab.LabError) as caught:
            self.lab.deploy()
        self.assertIn('sharing_lab.py build', str(caught.exception))


class SetupTests(unittest.TestCase):
    """`setup`: the shared folder belongs to the user that runs the lab, the
    helper and build are writable by that user only, and each role's folder
    is open to its own test user only. The macOS tools are recorded."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name)
        self.shared = root / 'shared'
        self.config = {'owner': {'user': 'labowner'}, 'partner': {'user': 'labpartner', 'account': 'x@example.invalid'},
                       'shared': str(self.shared)}
        self.lab = lab.Lab(root=root, config=self.config)
        self.users = {'labowner'}
        self.commands = []
        self.saved_run = lab.run

        self.listings = {}

        def fake_run(cmd, **kwargs):
            self.commands.append(cmd)
            code = 0 if cmd[0] != 'id' or cmd[-1] in self.users else 1
            return subprocess.CompletedProcess(cmd, code, self.listings.get(cmd[-1], '') if cmd[0] == 'ls' else '', '')

        lab.run = fake_run

    def tearDown(self):
        lab.run = self.saved_run
        self.temp.cleanup()

    def mode(self, path):
        return oct(path.stat().st_mode & 0o777)

    def test_deploy_stages_the_app_outside_spotlight(self):
        self.lab.app.mkdir(parents=True)
        self.lab.deploy()
        folder = self.shared / 'build.noindex'
        self.assertEqual(self.mode(folder), '0o755')
        self.assertIn(['ditto', str(self.lab.app), str(folder / 'Moments.app')], self.commands)

    def test_a_missing_test_user_is_named_or_refused(self):
        self.assertEqual(self.lab.setup_shared(strict=False), ['labpartner'])
        with self.assertRaises(lab.LabError) as caught:
            self.lab.setup_shared()
        self.assertIn("no macOS user 'labpartner'", str(caught.exception))

    def test_each_role_folder_is_open_to_its_own_test_user_only(self):
        self.users.add('labpartner')
        self.assertEqual(self.lab.setup_shared(), [])
        self.assertEqual(self.mode(self.shared), oct(0o755))
        self.assertEqual(self.mode(self.shared / 'helper.sh'), oct(0o644))
        self.assertEqual((self.shared / 'helper.sh').read_bytes(), lab.HELPER.read_bytes())
        for role, user in (('owner', 'labowner'), ('partner', 'labpartner')):
            for sub in ('', 'inbox', 'outbox', 'control', 'logs'):
                folder = self.shared / role / sub
                self.assertEqual(self.mode(folder), oct(0o700), folder)
                grants = [cmd for cmd in self.commands if cmd[:2] == ['chmod', '+a'] and cmd[-1] == str(folder)]
                self.assertEqual(len(grants), 1, folder)
                self.assertTrue(grants[0][2].startswith(f'user:{user} allow '), grants[0])
        cleared = {cmd[-1] for cmd in self.commands if cmd[:2] == ['chmod', '-N']}
        self.assertIn(str(self.shared), cleared)
        self.assertIn(str(self.shared / 'helper.sh'), cleared)

    def test_a_folder_already_right_is_left_alone(self):
        # Taking the entries away for a moment would fail an app writing
        # there while a run goes on.
        inbox = self.shared / 'owner' / 'inbox'
        rights = ','.join(reversed(lab.ACL_RIGHTS.split(',')))
        self.listings[str(inbox)] = f'drwx------+ 2 me staff 64 Dec  4 01:00 {inbox}\n 0: user:labowner allow {rights}\n'
        self.lab.setup_shared(strict=False)
        touched = {cmd[-1] for cmd in self.commands if cmd[0] == 'chmod'}
        self.assertNotIn(str(inbox), touched)
        self.assertIn(str(self.shared / 'owner' / 'outbox'), touched)
        # Another entry beside it is taken away.
        self.commands.clear()
        self.listings[str(inbox)] += ' 1: group:everyone allow list\n'
        self.lab.setup_shared(strict=False)
        self.assertIn(['chmod', '-N', str(inbox)], self.commands)

    def test_the_helper_is_replaced_only_when_it_changed(self):
        self.lab.setup_shared(strict=False)
        helper = self.shared / 'helper.sh'
        os.utime(helper, (1000, 1000))
        self.lab.setup_shared(strict=False)
        self.assertEqual(helper.stat().st_mtime, 1000)
        helper.write_text('an older helper')
        self.lab.setup_shared(strict=False)
        self.assertEqual(helper.read_bytes(), lab.HELPER.read_bytes())
        self.assertEqual(list(self.shared.glob('.helper*')), [])

    def test_a_test_user_cannot_run_the_lab(self):
        import pwd
        me = pwd.getpwuid(os.getuid()).pw_name
        self.config['partner']['user'] = me
        with self.assertRaises(lab.LabError) as caught:
            self.lab.setup_shared(strict=False)
        self.assertIn('one of the lab', str(caught.exception))
        self.assertFalse(self.shared.exists())

    @unittest.skipUnless(hasattr(os, 'geteuid') and os.geteuid() == 0, 'needs root to give the folder away')
    def test_a_shared_folder_of_another_user_is_refused(self):
        self.shared.mkdir()
        os.chown(self.shared, 4321, 4321)
        with self.assertRaises(lab.LabError) as caught:
            self.lab.setup_shared(strict=False)
        self.assertIn('belongs to another user', str(caught.exception))
        self.assertFalse((self.shared / 'helper.sh').exists())

    def test_setup_reports_a_refusal_instead_of_a_traceback(self):
        import pwd
        root = self.lab.root / 'lab'
        root.mkdir()
        config = dict(self.config, owner={'user': pwd.getpwuid(os.getuid()).pw_name})
        (root / 'config.json').write_text(json.dumps(config))
        err = io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
            code = lab.main(['--root', str(root), 'setup'])
        self.assertEqual(code, 1)
        self.assertIn('Setup failed', err.getvalue())
        self.assertEqual(self.mode(root), oct(0o700))
        self.assertEqual(self.mode(root / 'config.json'), oct(0o600))


STUBS = {
    # macOS tools the helper calls, stood in for on Linux. Each records its
    # arguments; `open` starts a "Moments" that pgrep then finds.
    'stat': '\n'.join([
        'case "$2" in',
        '  %Su) case "$3" in */helper.sh) echo "${STUB_HELPER_OWNER:-$STUB_SHARED_OWNER}" ;; *) echo "$STUB_SHARED_OWNER" ;; esac ;;',
        '  %Lp) case "$3" in */build.noindex|*/build.noindex/*) echo "${STUB_BUILD_MODE:-${STUB_MODE:-755}}" ;;'
        ' *) echo "${STUB_MODE:-755}" ;; esac ;;',
        'esac']),
    'id': '[ "$1" = "-Gn" ] && { echo "${STUB_GROUPS:-staff everyone}"; exit 0; }; exec "$REAL_ID" "$@"',
    'ls': 'echo "${STUB_ACL:-}"',
    'launchctl': 'echo "launchctl $*" >> "$STUB/calls"',
    'open': 'echo "open $*" >> "$STUB/calls"; echo 4242 > "$STUB/running"',
    'pgrep': '[ -f "$STUB/running" ] && cat "$STUB/running"; true',
    'pkill': 'echo "pkill $*" >> "$STUB/calls"; rm -f "$STUB/running"',
    'ditto': 'cp -R "$1" "$2"',
    'defaults': 'echo "defaults $*" >> "$STUB/calls"',
    'log': 'echo "log $*"',
    'sleep': 'exec /bin/sleep 0.05',
}


@unittest.skipUnless(Path('/bin/bash').exists(), 'needs bash')
class HelperScriptTests(unittest.TestCase):
    """scripts/sharing_lab_helper.sh with the macOS tools it calls stubbed:
    install refuses the lab's own user, serve answers launch, logs and quit."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name)
        self.shared, self.home, self.stub = root / 'shared', root / 'home', root / 'stub'
        bin_dir = self.stub / 'bin'
        bin_dir.mkdir(parents=True)
        for name, body in STUBS.items():
            path = bin_dir / name
            path.write_text('#!/bin/bash\n' + body + '\n')
            path.chmod(0o755)
        for sub in ('owner/control', 'owner/logs', 'build.noindex/Moments.app/Contents'):
            (self.shared / sub).mkdir(parents=True)
        (self.shared / 'build.noindex/Moments.app/Contents/Info.plist').write_text('synthetic')
        (self.shared / 'helper.sh').write_text((ROOT / 'scripts' / 'sharing_lab_helper.sh').read_text())
        self.home.mkdir()
        self.env = {'PATH': f"{bin_dir}:/usr/bin:/bin", 'HOME': str(self.home), 'STUB': str(self.stub),
                    'MOMENTS_LAB_SHARED': str(self.shared), 'STUB_SHARED_OWNER': 'labrunner',
                    'REAL_ID': shutil.which('id')}
        self.mark = self.home / 'Library/Application Support/Moments Sharing Lab/lab-user'
        self.served = None

    def tearDown(self):
        if self.served:
            self.served.kill()
            self.served.wait()
        self.temp.cleanup()

    def helper(self, *args, **env):
        return subprocess.run(['/bin/bash', str(self.shared / 'helper.sh'), *args], capture_output=True, text=True,
                              env=dict(self.env, **env), timeout=30)

    def test_install_refuses_the_user_that_runs_the_lab(self):
        me = subprocess.run(['id', '-un'], capture_output=True, text=True).stdout.strip()
        result = self.helper('install', 'owner', STUB_SHARED_OWNER=me)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Install the helper in a user set aside for the lab', result.stderr)
        self.assertFalse((self.home / 'Library').exists())

    def test_install_refuses_an_administrator(self):
        result = self.helper('install', 'owner', STUB_GROUPS='staff admin everyone')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('is an administrator', result.stderr)
        self.assertFalse(self.mark.exists())

    def test_install_marks_the_user_and_loads_the_agent(self):
        result = self.helper('install', 'owner')
        self.assertEqual(result.returncode, 0, result.stderr)
        mark = self.home / 'Library/Application Support/Moments Sharing Lab/lab-user'
        self.assertEqual(mark.read_text().strip(), 'owner')
        plist = (self.home / 'Library/LaunchAgents/com.momentsphotomemory.sharing-lab-helper.plist').read_text()
        self.assertIn('<string>serve</string><string>owner</string>', plist)
        self.assertIn('launchctl bootstrap', (self.stub / 'calls').read_text())
        self.assertNotEqual(self.helper('install', 'someone').returncode, 0)

    asked = 0

    def ask(self, name, argument=''):
        control = self.shared / 'owner' / 'control'
        self.asked += 1
        base = f'{name}.test{self.asked}'
        (control / f'{base}.request').write_text(argument)
        done = control / f'{base}.done'
        deadline = time.monotonic() + 20
        while not done.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        answer = done.read_text().strip()
        done.unlink()
        return answer

    def serve(self, **env):
        self.served = subprocess.Popen(['/bin/bash', str(self.shared / 'helper.sh'), 'serve', 'owner'],
                                       env=dict(self.env, **env), stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL)

    def beat(self):
        path = self.shared / 'owner' / 'helper.json'
        deadline = time.monotonic() + 20
        while not path.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        return json.loads(path.read_text())

    def beat_with(self, key, value):
        """The first heartbeat that says key is value: the beat written
        while a request ran may say what was true halfway through it."""
        beat = self.beat()
        deadline = time.monotonic() + 20
        while beat.get(key) != value and time.monotonic() < deadline:
            time.sleep(0.05)
            beat = self.beat()
        return beat

    def test_serve_launches_from_an_empty_library_saves_the_log_and_quits(self):
        library = self.home / 'Library/Application Support/Moments'
        library.mkdir(parents=True)
        (library / 'Moments.store').write_text('old run')
        old_app = self.home / 'Applications/Moments.app'
        old_app.mkdir(parents=True)
        self.mark.parent.mkdir(parents=True)
        self.mark.write_text('owner\n')
        self.serve()
        self.assertEqual(self.beat()['problem'], '')
        self.assertEqual(self.ask('launch'), 'ok')
        self.assertFalse(library.exists())
        # The last run's library is kept aside, not deleted.
        self.assertEqual((self.mark.parent / 'previous-library/Moments.store').read_text(), 'old run')
        self.assertFalse(old_app.exists())
        self.assertTrue((self.home / 'MomentsLab.noindex/Moments.app/Contents/Info.plist').exists())
        calls = (self.stub / 'calls').read_text()
        self.assertIn(f"open -n -g {self.home}/MomentsLab.noindex/Moments.app --args -MomentsSharingLab {self.shared}/owner "
                      f"-MomentsUITestStuckLog {self.shared}/owner/logs/stuck.log", calls)
        self.assertEqual(self.beat()['role'], 'owner')
        self.assertEqual(self.ask('logs', '12'), 'ok')
        self.assertIn('processIdentifier == 4242', (self.shared / 'owner/logs/app.log').read_text())
        self.assertEqual(self.ask('quit'), 'ok')
        self.assertFalse((self.stub / 'running').exists())
        self.assertIn('pkill -TERM', (self.stub / 'calls').read_text())
        self.assertTrue(self.ask('fly').startswith('error: unknown request'))

    def test_a_link_never_opens_another_copy_of_moments(self):
        """`openlink`: other copies leave this user's list of apps and come
        back; while macOS would still choose one, nothing is opened."""
        self.mark.parent.mkdir(parents=True)
        self.mark.write_text('partner\n')
        ours = f'{self.home}/MomentsLab.noindex/Moments.app'
        released = '/Applications/Moments.app'
        for name, body in {
            'osascript': 'case "$*" in *CGWindow*) echo Finder; [ -f "$STUB/opened" ] && echo SharingUI; true ;;'
                         ' *) cat "$STUB/chosen" ;; esac',
            'open': 'echo "open $*" >> "$STUB/calls"; echo 4242 > "$STUB/running"; case "$1" in https*) touch "$STUB/opened"; esac',
            # Takes the copy off and puts it back; "stuck" ignores -u, "broken" fails -f.
            'lsregister': 'echo "lsregister $*" >> "$STUB/calls"\n'
                          f'if [ "$1" = -u ]; then [ -f "$STUB/stuck" ] || echo "{ours}" > "$STUB/chosen"; exit 0; fi\n'
                          '[ -f "$STUB/broken" ] && exit 3; echo "$2" > "$STUB/chosen"',
            'ps': '[ -f "$STUB/stray" ] && echo "99999999 $(id -u) /Applications/Moments.app/Contents/MacOS/Moments"; true',
            'pgrep': 'case "$*" in *Safari*) ;; *) [ -f "$STUB/running" ] && cat "$STUB/running" ;; esac; true',
        }.items():
            path = self.stub / 'bin' / name
            path.write_text('#!/bin/bash\n' + body + '\n')
            path.chmod(0o755)
        (self.stub / 'chosen').write_text(released + '\n')
        self.serve(MOMENTS_LAB_LSREGISTER=str(self.stub / 'bin/lsregister'))
        self.beat()
        link = 'https://www.icloud.com/share/0abcDEF_-1#Synthetic_chapter'
        self.assertEqual(self.ask('openlink', link), 'error: Moments is not running in this user')
        self.assertEqual(self.ask('launch'), 'ok')
        for bad in ('', 'https://example.invalid/share/0a', 'file:///etc/hosts', link + ' -a Mail', '-a', link + '\n-a'):
            self.assertEqual(self.ask('openlink', bad), 'error: not a share link', bad)
        self.assertEqual(self.ask('openlink', link), 'open: 0\nok')
        self.assertEqual(self.ask('checklink'), 'new window: SharingUI\nok')

        def seen():
            return [c for c in (self.stub / 'calls').read_text().splitlines() if 'lsregister' in c or 'https' in c]
        # The other copy stays off the list until the links are over.
        self.assertEqual(seen(), [f'lsregister -u {released}', f'open {link}'])
        self.assertEqual(self.ask('closelinks'), f'put back: {released}, lsregister said 0\n'
                         f'macOS chose before: {released}\nmacOS chooses now: {released}\nok')
        self.assertEqual(self.ask('closelinks'), 'ok')
        self.assertEqual(seen()[2:], [f'lsregister -f {released}'])
        # A copy that starts late is noticed, also between two requests.
        (self.stub / 'chosen').write_text(released + '\n')
        self.assertEqual(self.ask('openlink', link), 'open: 0\nok')
        (self.stub / 'stray').touch()
        time.sleep(0.6)
        (self.stub / 'stray').unlink()
        self.assertIn('started another copy', self.ask('checklink'))
        self.assertIn('nothing was opened', self.ask('openlink', link))
        # Quitting puts the list right too, should the script have died.
        self.assertTrue(self.ask('quit').endswith(f'macOS chooses now: {released}\nok'))
        self.assertEqual(seen()[-1], f'lsregister -f {released}')
        # A list that did not come back is an error, with its reason.
        self.assertEqual(self.ask('launch'), 'ok')
        self.assertEqual(self.ask('openlink', link), 'open: 0\nok')
        (self.stub / 'broken').touch()
        self.assertEqual(self.ask('closelinks'), f'put back: {released}, lsregister said 3\n'
                         f'macOS chose before: {released}\nmacOS chooses now: ~/MomentsLab.noindex/Moments.app\n'
                         "error: this user's list of apps is not as it was")
        (self.stub / 'broken').unlink()
        self.assertEqual(self.ask('launch'), 'ok')
        # macOS keeps choosing the released app: nothing is opened.
        (self.stub / 'chosen').write_text(released + '\n')
        (self.stub / 'stuck').touch()
        self.assertIn('nothing was opened', self.ask('openlink', link))
        self.assertEqual(sum('https' in c for c in (self.stub / 'calls').read_text().splitlines()), 3)

    def test_serve_reopens_moments_with_its_library_as_it_is(self):
        self.mark.parent.mkdir(parents=True)
        self.mark.write_text('owner\n')
        self.serve()
        self.beat()
        self.assertEqual(self.ask('reopen'), 'error: Moments was never launched in this user')
        self.assertEqual(self.ask('launch'), 'ok')
        library = self.home / 'Library/Application Support/Moments'
        library.mkdir(parents=True)
        (library / 'Moments.store').write_text('this run')
        # A restore asked for in the app runs at this start (the restore
        # step); the seeded photos' files stay for it.
        (library / 'restore-pending.json').write_text('{"backupPath": "synthetic"}')
        (self.mark.parent / 'originals').mkdir()
        (self.shared / 'owner/logs/stuck.log').write_text('stuck 1')
        saved_state = self.home / 'Library/Saved Application State/com.momentsphotomemory.Moments.savedState'
        saved_state.mkdir(parents=True)
        launched_calls = (self.stub / 'calls').read_text()
        self.assertEqual(self.ask('reopen'), 'ok')
        # Its window state goes (macOS would ask to restore windows), and
        # nothing else of its settings.
        self.assertFalse(saved_state.exists())
        self.assertNotIn('defaults', (self.stub / 'calls').read_text()[len(launched_calls):])
        self.assertEqual((library / 'Moments.store').read_text(), 'this run')
        self.assertTrue((library / 'restore-pending.json').exists())
        self.assertTrue((self.mark.parent / 'originals').exists())
        self.assertFalse((self.mark.parent / 'previous-library').exists())
        # What the app wrote about a stall before it was reopened stays.
        self.assertEqual((self.shared / 'owner/logs/stuck.log').read_text(), 'stuck 1')
        calls = (self.stub / 'calls').read_text().splitlines()
        self.assertEqual([c.split()[0] for c in calls if c.startswith(('open', 'pkill -TERM'))],
                         ['pkill', 'open', 'pkill', 'open'])
        self.assertTrue((self.stub / 'running').exists())

    def test_serve_copies_only_recent_moments_crash_reports(self):
        self.mark.parent.mkdir(parents=True)
        self.mark.write_text('owner\n')
        reports = self.home / 'Library/Logs/DiagnosticReports'
        (reports / 'Retired').mkdir(parents=True)
        (reports / 'Moments-2026-12-05-020553.ips').write_text('{"bug_type":"309"}')
        (reports / 'Photos-2026-12-05-020000.ips').write_text('not ours')
        old = reports / 'Retired' / 'Moments-2026-11-01-000000.ips'
        old.write_text('long ago')
        os.utime(old, (time.time() - 3 * 3600, time.time() - 3 * 3600))
        (self.shared / 'owner/logs/crash-left-over.ips').write_text('from an earlier ask')
        self.serve()
        self.beat()
        answer = self.ask('crashes', '60')
        self.assertEqual(answer.splitlines(), ['1 report(s)', 'ok'])
        copied = sorted(p.name for p in (self.shared / 'owner/logs').glob('crash-*'))
        self.assertEqual(copied, ['crash-Moments-2026-12-05-020553.ips'])
        self.assertEqual((self.shared / 'owner/logs/crash-Moments-2026-12-05-020553.ips').read_text(),
                         '{"bug_type":"309"}')

    def test_serve_launches_phone_mode_preserves_on_reopen_and_switches_profiles(self):
        self.mark.parent.mkdir(parents=True)
        self.mark.write_text('owner\n')
        self.serve()
        self.beat()
        self.assertTrue(self.ask('launch', 'bogus').startswith('error: unknown launch mode'))
        self.assertTrue(self.ask('switch', 'bogus').startswith('error: unknown profile'))
        self.assertEqual(self.ask('launch', 'phone'), 'ok')
        open_calls = [c for c in (self.stub / 'calls').read_text().splitlines() if c.startswith('open ')]
        self.assertIn('-MomentsPhonePushOnly', open_calls[-1])

        library = self.home / 'Library/Application Support/Moments'
        library.mkdir(parents=True)
        (library / 'Moments.store').write_text('phone-store')
        self.assertEqual(self.ask('reopen'), 'ok')
        open_calls = [c for c in (self.stub / 'calls').read_text().splitlines() if c.startswith('open ')]
        self.assertIn('-MomentsPhonePushOnly', open_calls[-1])
        self.assertEqual((library / 'Moments.store').read_text(), 'phone-store')

        self.assertEqual(self.ask('switch', 'mac'), 'ok')
        open_calls = [c for c in (self.stub / 'calls').read_text().splitlines() if c.startswith('open ')]
        self.assertNotIn('-MomentsPhonePushOnly', open_calls[-1])
        self.assertFalse(library.exists())
        self.assertEqual((self.mark.parent / 'profiles/phone/Moments.store').read_text(), 'phone-store')

        library.mkdir(parents=True)
        (library / 'Moments.store').write_text('mac-store')
        self.assertEqual(self.ask('switch', 'phone'), 'ok')
        open_calls = [c for c in (self.stub / 'calls').read_text().splitlines() if c.startswith('open ')]
        self.assertIn('-MomentsPhonePushOnly', open_calls[-1])
        self.assertEqual((library / 'Moments.store').read_text(), 'phone-store')
        self.assertEqual((self.mark.parent / 'profiles/mac/Moments.store').read_text(), 'mac-store')

    def test_serve_touches_nothing_in_a_user_not_set_aside(self):
        library = self.home / 'Library/Application Support/Moments'
        library.mkdir(parents=True)
        (library / 'Moments.store').write_text('a real library')
        cases = [({}, 'not marked as a lab user'),
                 ({'STUB_GROUPS': 'staff admin'}, 'is an administrator'),
                 ({'STUB_MODE': '777'}, 'may be changed by someone other than labrunner'),
                 ({'STUB_HELPER_OWNER': 'someoneelse'}, 'may be changed by someone other than labrunner'),
                 ({'STUB_BUILD_MODE': '757'}, 'build.noindex may be changed by someone other than labrunner'),
                 ({'STUB_ACL': ' 0: group:everyone allow add_file,delete_child'}, 'may be changed'),
                 ({'STUB_SHARED_OWNER': subprocess.run(['id', '-un'], capture_output=True, text=True).stdout.strip()},
                  'must belong to the user that runs the lab')]
        for env, why in cases:
            with self.subTest(why=why, env=env):
                if env:
                    self.mark.parent.mkdir(parents=True, exist_ok=True)
                    self.mark.write_text('owner\n')
                (self.shared / 'owner' / 'helper.json').unlink(missing_ok=True)
                self.serve(**env)
                self.assertIn(why, self.beat()['problem'])
                answer = self.ask('launch')
                self.assertTrue(answer.startswith('error: '), answer)
                self.assertIn(why, answer)
                self.served.kill()
                self.served.wait()
                self.served = None
        self.assertEqual((library / 'Moments.store').read_text(), 'a real library')
        self.assertFalse((self.stub / 'calls').exists())

    def test_serve_makes_way_for_a_new_helper(self):
        self.serve()
        self.beat()
        helper = self.shared / 'helper.sh'
        helper.write_text(helper.read_text() + '\n# a newer helper\n')
        self.assertEqual(self.served.wait(timeout=20), 0)


class FakeOwnZoneCloud:
    """Fake multi-zone CloudKit backend modeling `moments-own` (encrypted
    fields + HMAC `ok-*` record names), `moments-own-previews` (on-demand
    previews excluded from bulk fetch), and `moments-shared` (partner share)."""

    FORBIDDEN_SHARED_TYPES = frozenset({'Person', 'FaceObservation', 'PeopleGroup', 'KnownPlaceBook'})

    def __init__(self):
        self.lock = threading.Lock()
        # moments-own: keyed HMAC recordName -> {"type", "encrypted": dict, "plaintext": dict, "asset": bool}
        self.own_records = {}
        # moments-own-previews: photo_id -> {"recordName": "ok-...", "bytes": b"..."}
        self.own_previews = {}
        # moments-shared: plain record dicts + share state
        self.shared_trips = {}
        self.shared_types = set()
        self.invited = None
        self.accepted = False

    @staticmethod
    def keyed_name(prefix: str, ident: str) -> str:
        import hashlib
        digest = hashlib.sha256(f'fake-hmac-key:{prefix}:{ident}'.encode()).hexdigest()[:32]
        return f'ok-{digest}'


class FakeOwnZoneApp(threading.Thread):
    """Fake Mac / iPhone / partner app behind the Sharing Lab mailbox for
    testing `OwnZoneMacIPhoneScenario` headlessly on Linux."""

    def __init__(self, folder, role, cloud: FakeOwnZoneCloud, account: str, faults=()):
        super().__init__(daemon=True)
        self.mailbox = Path(folder)
        self.role = role  # 'mac', 'iphone', 'partner'
        self.cloud = cloud
        self.account = account
        self.faults = set(faults)
        self.stopped = threading.Event()
        self.trips = {}
        self.memories = {}
        self.people = {}
        self.people_groups = {}
        self.known_places = {}
        self.favorites = set()
        self.cached_previews = set()
        self.shared = set()
        self.phase = 'notShared'
        self.counter = 0

    def run(self):
        (self.mailbox / 'inbox').mkdir(parents=True, exist_ok=True)
        (self.mailbox / 'outbox').mkdir(parents=True, exist_ok=True)
        (self.mailbox / 'hello.json').write_text(json.dumps(self.status()))
        while not self.stopped.is_set():
            for path in sorted((self.mailbox / 'inbox').glob('*.json')):
                try:
                    command = json.loads(path.read_text())
                except FileNotFoundError:
                    continue
                try:
                    result, ok, error = self.perform(command['op'], command['args']), True, None
                except Exception as exc:  # noqa: BLE001
                    result, ok, error = {}, False, str(exc)
                answer = {'id': command['id'], 'op': command['op'], 'ok': ok, 'error': error,
                          'seconds': 0.0, 'result': result}
                (self.mailbox / 'outbox' / path.name).write_text(json.dumps(answer))
                path.unlink(missing_ok=True)
            time.sleep(0.005)

    def status(self):
        return {
            'phase': self.phase,
            'environment': 'development',
            'sharedTrips': sorted(self.shared),
            'ownZoneActive': self.role in ('mac', 'iphone'),
            'sync': {'pending': 0, 'syncing': False},
            'ownSync': {'pending': 0, 'syncing': False},
            'pid': 5000 + {'mac': 1, 'iphone': 2, 'partner': 3}[self.role],
            'lastError': None,
        }

    def snapshot(self):
        res = self.status()
        res['trips'] = [
            {'id': tid, 'name': t['name'], 'photos': sorted(t['photos']), 'shared': tid in self.shared}
            for tid, t in sorted(self.trips.items())
        ]
        res['memories'] = [
            {'id': mid, 'photo': m['photo'], 'text': m['text'], 'mine': m['mine']}
            for mid, m in sorted(self.memories.items())
        ]
        res['people'] = [dict(p) for _, p in sorted(self.people.items())]
        res['peopleGroups'] = [dict(g) for _, g in sorted(self.people_groups.items())]
        res['knownPlaces'] = [dict(kp) for _, kp in sorted(self.known_places.items())]
        res['favorites'] = sorted(self.favorites)
        res['ownPreviewsCached'] = sorted(self.cached_previews)
        with self.cloud.lock:
            plaintext = [
                f"{rec['type']}.{k}"
                for rec in self.cloud.own_records.values()
                for k in rec.get('plaintext', {})
            ]
            non_keyed = [name for name in self.cloud.own_records if not name.startswith('ok-')]
            forbidden_shared = sorted(self.cloud.shared_types & self.cloud.FORBIDDEN_SHARED_TYPES)
        res['ownZoneWire'] = {'plaintextFields': sorted(plaintext), 'nonKeyedRecordNames': sorted(non_keyed)}
        res['sharedZoneWire'] = {'forbiddenTypes': forbidden_shared}
        return res

    def perform(self, op, args):
        c = self.cloud
        if op == 'ping':
            return self.status()
        if op == 'snapshot':
            return self.snapshot()
        if op == 'wipeCloud':
            with c.lock:
                c.own_records.clear()
                c.own_previews.clear()
                c.shared_trips.clear()
                c.shared_types.clear()
                c.invited = None
                c.accepted = False
            self.trips.clear()
            self.memories.clear()
            self.people.clear()
            self.people_groups.clear()
            self.known_places.clear()
            self.favorites.clear()
            self.cached_previews.clear()
            self.shared.clear()
            self.phase = 'notShared'
            return self.status()
        if op == 'seed':
            for spec in json.loads(args['trips']):
                self.trips[spec['id']] = {
                    'name': spec['name'],
                    'photos': [f"{spec['id']}-p{i}" for i in range(spec['photos'])],
                }
            return self.snapshot()
        if op == 'seedOwnZone':
            pid = args.get('person', 'lab-person-1')
            self.people[pid] = {
                'id': pid,
                'name': args.get('personName', 'Lab Person 1'),
                'relation': 'partner',
                'hasAvatar': True,
                'faceCount': 1,
                'photo': args['photo'],
            }
            gid = args.get('group', 'lab-group-1')
            self.people_groups[gid] = {
                'id': gid,
                'name': args.get('groupName', 'Lab Family'),
                'members': [pid],
            }
            kpid = args.get('knownPlace', 'lab-home')
            self.known_places[kpid] = {
                'id': kpid,
                'name': args.get('knownPlaceName', 'Lab Home'),
                'role': 'home',
            }
            return self.snapshot()
        if op == 'fetchOwnPreview':
            photo = args['photo']
            with c.lock:
                found = photo in c.own_previews
            if found:
                self.cached_previews.add(photo)
            snap = self.snapshot()
            snap['fetched'] = found
            snap['photo'] = photo
            return snap
        if op == 'writeMemory':
            self.counter += 1
            mid = f'{self.role}-m{self.counter}'
            self.memories[mid] = {'photo': args['photo'], 'text': args['text'], 'mine': True}
            return self.snapshot()
        if op == 'setFavorite':
            if args['favorite'] == 'true':
                self.favorites.add(args['photo'])
            else:
                self.favorites.discard(args['photo'])
            return self.snapshot()
        if op == 'deletePhoto':
            photo = args['photo']
            for t in self.trips.values():
                if photo in t['photos']:
                    t['photos'].remove(photo)
            if self.role == 'iphone' and 'iphone-deletes-mac-photo' in self.faults:
                with c.lock:
                    for rec in c.own_records.values():
                        if rec['type'] == 'OwnTrip' and photo in rec['encrypted']['photos']:
                            rec['encrypted']['photos'].remove(photo)
            return self.snapshot()
        if op == 'invite':
            self.shared |= set(args['trips'].split(','))
            self.phase = 'invited'
            with c.lock:
                c.invited = args['account']
            res = self.status()
            res['url'] = 'https://www.icloud.com/share/fake-own-zone'
            return res
        if op == 'accept':
            with c.lock:
                if c.invited != self.account:
                    raise RuntimeError('refused: not invited')
                c.accepted = True
            self.phase = 'sharedPartner'
            return self.status()
        if op == 'sync':
            self.sync()
            return self.status()
        raise RuntimeError(f"unknown operation '{op}'")

    def sync(self):
        c = self.cloud
        with c.lock:
            if self.role == 'mac':
                if c.accepted and self.shared:
                    self.phase = 'sharedOwner'
                # Pull iPhone write-backs from moments-own (memories + favorites, plus faulted deletions)
                for rec in c.own_records.values():
                    if rec['type'] == 'OwnMemory':
                        self.memories[rec['encrypted']['id']] = dict(rec['encrypted'])
                    elif rec['type'] == 'OwnFavorite':
                        self.favorites.add(rec['encrypted']['photo'])
                    elif rec['type'] == 'OwnTrip' and 'iphone-deletes-mac-photo' in self.faults:
                        tid = rec['encrypted']['id']
                        if tid in self.trips:
                            self.trips[tid]['photos'] = list(rec['encrypted']['photos'])
                for tid, t in self.trips.items():
                    rname = f'Trip:{tid}' if 'non-keyed-own-name' in self.faults else c.keyed_name('Trip', tid)
                    rec = {'type': 'OwnTrip', 'encrypted': {'id': tid, 'name': t['name'], 'photos': list(t['photos'])},
                           'plaintext': {'name': t['name']} if 'plaintext-own-field' in self.faults else {}}
                    c.own_records[rname] = rec
                    for pid in t['photos']:
                        c.own_previews[pid] = {'recordName': c.keyed_name('PreviewAsset', f'preview:{pid}'), 'bytes': b'jpg'}
                for pid, p in self.people.items():
                    c.own_records[c.keyed_name('Person', pid)] = {'type': 'OwnPerson', 'encrypted': dict(p), 'plaintext': {}}
                for gid, g in self.people_groups.items():
                    c.own_records[c.keyed_name('PeopleGroup', gid)] = {'type': 'OwnPeopleGroup', 'encrypted': dict(g), 'plaintext': {}}
                for kpid, kp in self.known_places.items():
                    c.own_records[c.keyed_name('KnownPlaceBook', kpid)] = {'type': 'OwnKnownPlaceBook', 'encrypted': dict(kp), 'plaintext': {}}
                # Push shared trips ONLY to moments-shared
                c.shared_trips = {tid: {'name': self.trips[tid]['name'], 'photos': list(self.trips[tid]['photos'])}
                                  for tid in self.shared if tid in self.trips}
                c.shared_types.add('Trip')
                if 'leak-person-to-shared' in self.faults:
                    c.shared_types.add('Person')
            elif self.role == 'iphone':
                # Pull moments-own (metadata + avatars, NEVER bulk previews unless faulted)
                for rec in c.own_records.values():
                    enc = rec['encrypted']
                    if rec['type'] == 'OwnTrip':
                        self.trips.setdefault(enc['id'], {'name': enc['name'], 'photos': list(enc['photos'])})
                    elif rec['type'] == 'OwnPerson':
                        self.people[enc['id']] = dict(enc)
                    elif rec['type'] == 'OwnPeopleGroup':
                        self.people_groups[enc['id']] = dict(enc)
                    elif rec['type'] == 'OwnKnownPlaceBook':
                        self.known_places[enc['id']] = dict(enc)
                if 'bulk-download-previews' in self.faults:
                    self.cached_previews.update(c.own_previews.keys())
                # Push iPhone own words & favorites back to moments-own (never photo deletions)
                if 'drop-iphone-writeback' not in self.faults:
                    for mid, m in self.memories.items():
                        c.own_records[c.keyed_name('Memory', mid)] = {
                            'type': 'OwnMemory',
                            'encrypted': {'id': mid, 'photo': m['photo'], 'text': m['text'], 'mine': True},
                            'plaintext': {},
                        }
                    for fav in self.favorites:
                        c.own_records[c.keyed_name('Favorite', fav)] = {
                            'type': 'OwnFavorite',
                            'encrypted': {'photo': fav},
                            'plaintext': {},
                        }
            elif self.role == 'partner' and self.phase == 'sharedPartner' and c.accepted:
                self.trips = {tid: {'name': t['name'], 'photos': list(t['photos'])} for tid, t in c.shared_trips.items()}
                if 'leak-private-trip-to-partner' in self.faults:
                    for rec in c.own_records.values():
                        if rec['type'] == 'OwnTrip':
                            self.trips[rec['encrypted']['id']] = {
                                'name': rec['encrypted']['name'],
                                'photos': list(rec['encrypted']['photos']),
                            }
                if 'leak-person-to-shared' in self.faults:
                    for rec in c.own_records.values():
                        if rec['type'] == 'OwnPerson':
                            self.people[rec['encrypted']['id']] = dict(rec['encrypted'])


class OwnZoneMacIPhoneScenarioTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.apps = []

    def tearDown(self):
        for app in self.apps:
            app.stopped.set()
            app.join(timeout=2)
        self.temp.cleanup()

    def start(self, *, mac_faults=(), iphone_faults=(), partner_faults=()):
        run_dir = self.root / f'run-{len(self.apps)}'
        cloud = FakeOwnZoneCloud()
        devices = {}
        for role, faults in (('mac', mac_faults), ('iphone', iphone_faults), ('partner', partner_faults)):
            device = lab.Device(role, run_dir / role, answer_timeout=5, poll=0.005)
            device.reset()
            app = FakeOwnZoneApp(run_dir / role, role, cloud, account='partner@example.invalid', faults=faults)
            app.start()
            self.apps.append(app)
            device.wait_hello(timeout=5)
            devices[role] = device
        return devices['mac'], devices['iphone'], devices['partner']

    def scenario(self, mac, iphone, partner):
        return lab.OwnZoneMacIPhoneScenario(
            mac, iphone, partner=partner, partner_account='partner@example.invalid',
            run_id='test-own-zone', wait_timeout=2, poll=0.01,
        )

    def test_own_zone_mac_iphone_full_flow_passes_with_zero_shared_leakage(self):
        mac, iphone, partner = self.start()
        report = self.scenario(mac, iphone, partner).run()
        failed = [(s.name, s.detail) for s in report.steps if s.status != 'passed']
        self.assertEqual(failed, [])
        self.assertTrue(report.passed)
        self.assertEqual(
            [s.name for s in report.steps],
            ['ready', 'clean', 'seed-own', 'own-push-pull', 'own-preview-on-demand',
             'iphone-writeback', 'iphone-delete-guard', 'shared-isolation'],
        )

    def test_own_zone_catches_plaintext_fields_and_non_keyed_record_names(self):
        for fault, expected in (('plaintext-own-field', 'plaintext fields'),
                                ('non-keyed-own-name', 'non-HMAC record names')):
            with self.subTest(fault=fault):
                mac, iphone, partner = self.start(mac_faults={fault})
                report = self.scenario(mac, iphone, partner).run()
                step = next(s for s in report.steps if s.name == 'own-push-pull')
                self.assertEqual(step.status, 'failed')
                self.assertIn(expected, step.detail)

    def test_own_zone_catches_bulk_preview_download(self):
        mac, iphone, partner = self.start(iphone_faults={'bulk-download-previews'})
        report = self.scenario(mac, iphone, partner).run()
        step = next(s for s in report.steps if s.name == 'own-preview-on-demand')
        self.assertEqual(step.status, 'failed')
        self.assertIn('bulk-downloaded', step.detail)

    def test_own_zone_catches_lost_iphone_writeback(self):
        mac, iphone, partner = self.start(iphone_faults={'drop-iphone-writeback'})
        report = self.scenario(mac, iphone, partner).run()
        step = next(s for s in report.steps if s.name == 'iphone-writeback')
        self.assertEqual(step.status, 'failed')
        self.assertIn('personal memory and favorite', step.detail)

    def test_own_zone_catches_iphone_delete_propagating_to_mac(self):
        mac, iphone, partner = self.start(
            mac_faults={'iphone-deletes-mac-photo'},
            iphone_faults={'iphone-deletes-mac-photo'},
        )
        report = self.scenario(mac, iphone, partner).run()
        step = next(s for s in report.steps if s.name == 'iphone-delete-guard')
        self.assertEqual(step.status, 'failed')
        self.assertIn('deleted Mac photo', step.detail)

    def test_own_zone_catches_shared_zone_privacy_leakage(self):
        for mac_faults, partner_faults, expected in (
            ({'leak-person-to-shared'}, {'leak-person-to-shared'}, 'people'),
            (set(), {'leak-private-trip-to-partner'}, 'unshared private trip'),
        ):
            with self.subTest(expected=expected):
                mac, iphone, partner = self.start(mac_faults=mac_faults, partner_faults=partner_faults)
                report = self.scenario(mac, iphone, partner).run()
                step = next(s for s in report.steps if s.name == 'shared-isolation')
                self.assertEqual(step.status, 'failed')
                self.assertIn(expected, step.detail)


class CoupleRitualsScenarioTests(unittest.TestCase):
    """Fake-device coverage for CoupleRitualsScenario (`--scenario couple-rituals`)."""

    class _FakePeer:
        def __init__(self, name, cloud, *, leak_when_off=False):
            self.name = name
            self.cloud = cloud
            self.leak_when_off = leak_when_off
            self.enabled = False
            self.phase = 'notShared'
            self.trips = []
            self.memories = []
            self.stamps = []
            self.capsules = []
            self.milestones = []
            self.wishes = []

        def send(self, op, **args):
            if op == 'ping':
                return {'environment': 'development', 'phase': self.phase}
            if op == 'setCoupleRituals':
                self.enabled = (args['enabled'] == 'true')
                return {'coupleRitualsEnabled': self.enabled}
            if op == 'wipeCloud':
                self.cloud.clear()
                self.phase = 'notShared'
                self.trips, self.memories, self.stamps, self.capsules, self.milestones, self.wishes = [], [], [], [], [], []
                return {'phase': self.phase}
            if op == 'seed':
                self.trips = [{'id': t['id'], 'name': t['name']} for t in json.loads(args['trips'])]
                return {'trips': self.trips}
            if op == 'invite':
                self.phase = 'sharedOwner'
                self.cloud['shared_trips'] = [t for t in self.trips if t['id'] in args['trips'].split(',')]
                return {'url': 'https://example.invalid/share/1', 'phase': self.phase}
            if op == 'accept':
                self.phase = 'sharedPartner'
                return {'phase': self.phase}
            if op == 'writeMemory':
                row = {'id': f"mem-{args['photo']}", 'photo': args['photo'], 'text': args['text'], 'mine': True}
                self.memories.append(row)
                self.cloud.setdefault('memories', []).append({**row, 'mine': False})
                return {'ok': True}
            if op == 'seedCoupleRituals':
                p = args.get('prefix', 'lab')
                if args.get('memory'):
                    self.stamps.append({'id': f"{args['memory']}:me", 'memoryID': args['memory'], 'mine': True})
                self.capsules.append({'id': f'{p}-cap-standalone', 'mediaID': None, 'tripID': None, 'mine': True})
                if args.get('sharedPhoto'):
                    self.capsules.append({'id': f'{p}-cap-shared', 'mediaID': args['sharedPhoto'], 'tripID': args.get('sharedTrip'), 'mine': True})
                if args.get('privatePhoto'):
                    self.capsules.append({'id': f'{p}-cap-private', 'mediaID': args['privatePhoto'], 'tripID': None, 'mine': True})
                self.milestones.append({'id': args.get('milestoneID', 'couple:together-start'), 'linkedTripID': args.get('sharedTrip'), 'mine': True})
                self.wishes.append({'id': f'{p}-wish', 'visitedTripID': args.get('sharedTrip'), 'mine': True})
                return self.send('snapshot')
            if op == 'sync':
                if self.name == 'owner':
                    if self.enabled or self.leak_when_off:
                        self.cloud['stamps'] = [{**s, 'mine': False} for s in self.stamps]
                        self.cloud['capsules'] = [{**c, 'mine': False} for c in self.capsules if c['mediaID'] != 'lab-private-p1']
                        self.cloud['milestones'] = [{**m, 'mine': False} for m in self.milestones]
                        self.cloud['wishes'] = [{**w, 'mine': False} for w in self.wishes]
                elif self.phase == 'sharedPartner':
                    for t in self.cloud.get('shared_trips', []):
                        if not any(x['id'] == t['id'] for x in self.trips):
                            self.trips.append(t)
                    for m in self.cloud.get('memories', []):
                        if not any(x['id'] == m['id'] for x in self.memories):
                            self.memories.append(m)
                    if self.enabled or self.leak_when_off:
                        for attr, key in (('stamps', 'stamps'), ('capsules', 'capsules'), ('milestones', 'milestones'), ('wishes', 'wishes')):
                            cur = getattr(self, attr)
                            for row in self.cloud.get(key, []):
                                if not any(x['id'] == row['id'] for x in cur):
                                    cur.append(row)
                return {'phase': self.phase}
            if op == 'leave':
                self.phase = 'notShared'
                removed_trips = {t['id'] for t in self.cloud.get('shared_trips', [])}
                self.stamps = [s for s in self.stamps if s['mine']]
                self.capsules = [c for c in self.capsules if c['mine']]
                self.milestones = [
                    {**m, 'linkedTripID': None if m.get('linkedTripID') in removed_trips else m.get('linkedTripID')}
                    for m in self.milestones if m['mine']
                ]
                self.wishes = [
                    {**w, 'visitedTripID': None if w.get('visitedTripID') in removed_trips else w.get('visitedTripID')}
                    for w in self.wishes if w['mine']
                ]
                return {'phase': self.phase}
            if op == 'snapshot':
                return {
                    'phase': self.phase, 'trips': self.trips, 'memories': self.memories,
                    'memoryStamps': self.stamps, 'timeCapsules': self.capsules,
                    'milestoneDates': self.milestones, 'wishlistPlaces': self.wishes,
                }
            raise AssertionError(f'unexpected op {op}')

    def test_couple_rituals_scenario_passes_and_catches_flag_off_leak(self):
        cloud = {}
        owner = self._FakePeer('owner', cloud)
        partner = self._FakePeer('partner', cloud)
        report = lab.CoupleRitualsScenario(owner, partner, 'partner@example.invalid', wait_timeout=2, poll=0.0, sleep=lambda _: None).run()
        self.assertTrue(report.passed, [(s.name, s.status, s.detail) for s in report.steps])

        leaky_cloud = {}
        leaky_owner = self._FakePeer('owner', leaky_cloud, leak_when_off=True)
        leaky_partner = self._FakePeer('partner', leaky_cloud, leak_when_off=True)
        leaky_report = lab.CoupleRitualsScenario(leaky_owner, leaky_partner, 'partner@example.invalid', wait_timeout=2, poll=0.0, sleep=lambda _: None).run()
        step = next(s for s in leaky_report.steps if s.name == 'flag_off_gate')
        self.assertEqual(step.status, 'failed')
        self.assertIn('CoupleRitualsFlag was OFF', step.detail)


class DailyCircleScenarioTests(unittest.TestCase):
    """Pure-Python fake-device coverage for DailyCircleScenario (`--scenario daily-circle`)."""

    class _FakePeer:
        def __init__(self, name, cloud, *, faults=()):
            self.name = name
            self.cloud = cloud
            self.faults = set(faults)
            self.enabled = 'flag-off-by-default' not in self.faults
            self.phase = 'notShared'
            self.shared_trips = set()
            self.trips = {}
            self.memories = []
            self.comments = []
            self.people = []
            self.faces = 0
            self.groups = []
            self.places = []
            self.circles = {}
            self.daily_moments = {}
            self.daily_replies = {}
            self.daily_reactions = {}
            self.bindings = {}

        def send(self, op, **args):
            if op == 'ping':
                return {
                    'environment': 'development', 'phase': self.phase,
                    'ownZoneActive': True, 'dailyCirclesEnabled': self.enabled,
                }
            if op == 'setDailyCircles':
                self.enabled = (args['enabled'] == 'true')
                return {'dailyCirclesEnabled': self.enabled, 'phase': self.phase}
            if op == 'wipeCloud':
                self.cloud.clear()
                self.phase = 'notShared'
                self.shared_trips.clear()
                self.trips.clear(); self.memories.clear(); self.comments.clear()
                self.people.clear(); self.faces = 0; self.groups.clear(); self.places.clear()
                self.circles.clear(); self.daily_moments.clear()
                self.daily_replies.clear(); self.daily_reactions.clear(); self.bindings.clear()
                return {'phase': self.phase}
            if op == 'seed':
                for t in json.loads(args['trips']):
                    self.trips[t['id']] = {
                        'id': t['id'], 'name': t['name'],
                        'photos': [f"{t['id']}-p{i}" for i in range(t['photos'])],
                        'shared': False,
                    }
                return self.send('snapshot')
            if op == 'writeMemory':
                row = {'id': f"mem-{args['photo']}-{len(self.memories)}", 'photo': args['photo'], 'text': args['text'], 'mine': True}
                self.memories.append(row)
                if self.phase == 'sharedOwner':
                    self.cloud.setdefault('partner_memories', []).append({**row, 'mine': False})
                return self.send('snapshot')
            if op == 'writeComment':
                self.comments.append({'id': args.get('id', 'c1'), 'memory': args['memory']})
                return self.send('snapshot')
            if op == 'seedOwnZone':
                self.people.append({'id': args['person'], 'hasAvatar': True, 'faceCount': 1})
                self.faces += 1
                self.groups.append({'id': args['group'], 'members': [args['person']]})
                self.places.append({'id': args['knownPlace'], 'name': args['knownPlaceName']})
                return self.send('snapshot')
            if op == 'setPersonBinding':
                self.bindings[args['person']] = {'personID': args['person'], 'target': args['target'], 'autoSend': args.get('autoSend') == 'true'}
                return self.send('snapshot')
            if op == 'createCircle':
                cid = args['id']
                self.circles[cid] = {'id': cid, 'zoneName': f'moments-circle-{cid}', 'isSharedDatabase': False, 'kind': args.get('kind', 'group'), 'mine': True}
                self.cloud.setdefault('circles', {})[cid] = {'moments': {}, 'replies': {}, 'reactions': {}}
                if 'overwrite-partner-share' in self.faults and self.phase == 'sharedOwner':
                    self.phase = 'notShared'
                    self.shared_trips.clear()
                snap = self.send('snapshot')
                snap['circleID'] = cid
                return snap
            if op == 'inviteCircle':
                return {'url': f"https://example.invalid/circle/{args['circle']}", 'circleID': args['circle']}
            if op == 'invite':
                self.phase = 'invited'
                self.shared_trips = set(args['trips'].split(','))
                for tid in self.shared_trips:
                    if tid in self.trips:
                        self.trips[tid]['shared'] = True
                self.cloud['partner_share'] = {'trips': [self.trips[tid] for tid in self.shared_trips if tid in self.trips], 'accepted': False}
                return {'url': 'https://example.invalid/partner/1', 'phase': self.phase}
            if op == 'accept':
                url = args['url']
                if '/circle/' in url:
                    cid = url.rsplit('/', 1)[-1]
                    self.circles[cid] = {'id': cid, 'zoneName': f'moments-circle-{cid}', 'isSharedDatabase': True, 'kind': 'group', 'mine': False}
                    if 'overwrite-partner-share' in self.faults:
                        self.phase = 'notShared'
                        self.trips.pop('lab-trip-1', None)
                    return {'phase': self.phase}
                self.phase = 'sharedPartner'
                self.cloud['partner_share']['accepted'] = True
                return {'phase': self.phase}
            if op == 'sendDailyMoment':
                cid = args['target'].split(':', 1)[1]
                mid = args['id']
                if args.get('undoAfterMs') is not None:
                    if 'undo-leaks' in self.faults:
                        row = {'id': mid, 'circleID': cid, 'mediaKind': 'photo', 'hasRemark': True, 'hasPreview': True, 'promotedMediaID': None, 'promotedTripID': None, 'mine': False}
                        self.cloud['circles'][cid]['moments'][mid] = row
                    snap = self.send('snapshot')
                    snap.update({'undone': True, 'sent': False})
                    return snap
                row = {'id': mid, 'circleID': cid, 'mediaKind': 'photo', 'hasRemark': bool(args.get('remark')), 'hasPreview': True, 'promotedMediaID': None, 'promotedTripID': None, 'mine': True}
                self.daily_moments[mid] = row
                self.cloud['circles'][cid]['moments'][mid] = {**row, 'mine': False}
                snap = self.send('snapshot')
                snap.update({'undone': False, 'sent': True, 'momentIDs': [mid]})
                return snap
            if op == 'seedDailyReply':
                mid = args['moment']
                cid = self.daily_moments[mid]['circleID']
                rid = args.get('id', 'r1')
                row = {'id': rid, 'dailyMomentID': mid, 'hasText': True, 'mine': True}
                self.daily_replies[rid] = row
                self.cloud['circles'][cid]['replies'][rid] = {**row, 'mine': False}
                return self.send('snapshot')
            if op == 'seedDailyReaction':
                mid = args['moment']
                cid = self.daily_moments[mid]['circleID']
                rxid = f"{mid}:{self.name}"
                row = {'id': rxid, 'dailyMomentID': mid, 'isLiked': args.get('liked', 'true') == 'true', 'mine': True}
                self.daily_reactions[rxid] = row
                self.cloud['circles'][cid]['reactions'][rxid] = {**row, 'mine': False}
                return self.send('snapshot')
            if op == 'promoteDailyMoment':
                tid = 'lab-promoted-trip-1'
                media_id = 'lab-promoted-media-1'
                t_row = {'id': tid, 'name': args['chapterName'], 'photos': [media_id], 'shared': False}
                self.trips[tid] = t_row
                if 'promote-shares-back' in self.faults:
                    self.cloud['leaked_promoted_trip'] = t_row
                if 'promote-leaks-orphan-media' in self.faults:
                    self.cloud['promote-leaks-orphan-media'] = True
                if 'promote-leaks-memory' in self.faults:
                    self.cloud['promote-leaks-memory'] = True
                snap = self.send('snapshot')
                snap.update({'promotedTripID': tid, 'promotedMediaID': media_id, 'createdNewChapter': True, 'alreadyPromoted': False})
                return snap
            if op == 'leaveCircle':
                cid = args['circle']
                if cid == 'lab-circle-1':
                    self.cloud['left_lab_circle_1'] = True
                if 'leave-keeps-circle-records' not in self.faults:
                    self.circles.pop(cid, None)
                    removed_mids = {mid for mid, m in self.daily_moments.items() if m['circleID'] == cid}
                    for mid in removed_mids:
                        self.daily_moments.pop(mid, None)
                    self.daily_replies = {k: v for k, v in self.daily_replies.items() if v['dailyMomentID'] not in removed_mids}
                    self.daily_reactions = {k: v for k, v in self.daily_reactions.items() if v['dailyMomentID'] not in removed_mids}
                if 'leave-deletes-promoted' in self.faults:
                    self.trips.pop('lab-promoted-trip-1', None)
                return self.send('snapshot')
            if op == 'dissolveCircle':
                self.circles.pop(args['circle'], None)
                self.cloud.get('circles', {}).pop(args['circle'], None)
                return self.send('snapshot')
            if op == 'sync':
                if self.name == 'owner':
                    if self.cloud.get('partner_share', {}).get('accepted') and self.phase == 'invited':
                        self.phase = 'sharedOwner'
                    if self.bindings and self.enabled:
                        self.cloud['own_binding'] = {
                            'presentInOwnZone': True,
                            'isKeyedRecordName': 'binding-non-keyed' not in self.faults,
                            'recordType': 'OwnPeopleGroup',
                            'plaintextFields': ['memberPersonIDs'] if 'binding-plaintext' in self.faults else [],
                            'encryptedFieldCount': 7,
                            'presentInSharedOrCircle': 'binding-in-shared' in self.faults,
                        }
                    if 'leaked_promoted_trip' in self.cloud:
                        t_row = self.cloud['leaked_promoted_trip']
                        self.trips[t_row['id']] = t_row
                    if 'promote-leaks-orphan-media' in self.cloud:
                        self.cloud['owner_extra_media'] = 1
                    if 'promote-leaks-memory' in self.cloud:
                        if not any(m['id'] == 'leaked-promoted-mem' for m in self.memories):
                            self.memories.append({'id': 'leaked-promoted-mem', 'photo': 'lab-promoted-media-1', 'text': 'leaked', 'mine': False})
                else:
                    if self.phase == 'sharedPartner':
                        for t in self.cloud.get('partner_share', {}).get('trips', []):
                            self.trips[t['id']] = dict(t)
                        for m in self.cloud.get('partner_memories', []):
                            if not any(x['id'] == m['id'] for x in self.memories):
                                self.memories.append(dict(m))
                    if 'binding-leaks-to-partner' in self.faults and self.phase == 'sharedPartner':
                        self.bindings['lab-person-1'] = {'personID': 'lab-person-1', 'target': 'partner', 'autoSend': False}
                    if 'leave-reappears-on-sync' in self.faults and 'left_lab_circle_1' in self.cloud:
                        self.circles['lab-circle-1'] = {'id': 'lab-circle-1', 'zoneName': 'moments-circle-lab-circle-1', 'isSharedDatabase': True, 'kind': 'group', 'mine': False}
                for cid in list(self.circles.keys()):
                    zone = self.cloud.get('circles', {}).get(cid, {})
                    for mid, m in zone.get('moments', {}).items():
                        self.daily_moments.setdefault(mid, dict(m))
                    for rid, r in zone.get('replies', {}).items():
                        self.daily_replies.setdefault(rid, dict(r))
                    for rxid, rx in zone.get('reactions', {}).items():
                        self.daily_reactions.setdefault(rxid, dict(rx))
                if self.name == 'partner':
                    if 'late-undo-arrival' in self.faults and 'lab-daily-1' in self.daily_moments:
                        self.daily_moments['lab-undo-1'] = {
                            'id': 'lab-undo-1', 'circleID': 'lab-circle-1', 'mediaKind': 'photo',
                            'hasRemark': True, 'hasPreview': True, 'promotedMediaID': None, 'promotedTripID': None, 'mine': False,
                        }
                    if 'leak-trip' in self.faults:
                        self.trips['leaked-trip'] = {'id': 'leaked-trip', 'name': 'Leaked', 'photos': [], 'shared': False}
                    if 'leak-memory' in self.faults:
                        self.memories = [{'id': 'leaked-mem', 'photo': 'p', 'text': 'leaked', 'mine': False}]
                    if 'leak-comment' in self.faults:
                        self.comments = [{'id': 'leaked-c', 'memory': 'm'}]
                    if 'leak-person' in self.faults:
                        self.people = [{'id': 'leaked-p', 'hasAvatar': False, 'faceCount': 0}]
                    if 'leak-face' in self.faults:
                        self.faces = 1
                return {'phase': self.phase}
            if op == 'inspectOwnZoneBinding':
                return {'ownZoneBinding': self.cloud.get('own_binding', {'presentInOwnZone': False})}
            if op == 'snapshot':
                moments_out = [dict(v) for v in self.daily_moments.values()]
                if 'expose-remark-text' in self.faults and moments_out:
                    moments_out[0]['remarkText'] = 'leaked private remark'
                extra_media = (1 if 'leak-media' in self.faults else 0) + (self.cloud.get('owner_extra_media', 0) if self.name == 'owner' else 0)
                media_count = sum(len(t['photos']) for t in self.trips.values()) + extra_media
                return {
                    'phase': self.phase, 'sharedTrips': sorted(self.shared_trips),
                    'ownZoneActive': True, 'dailyCirclesEnabled': self.enabled,
                    'trips': list(self.trips.values()), 'memories': list(self.memories),
                    'mediaItemCount': media_count, 'commentCount': len(self.comments),
                    'people': list(self.people), 'faceObservationCount': self.faces,
                    'peopleGroups': list(self.groups), 'knownPlaces': list(self.places),
                    'dailyCircles': list(self.circles.values()), 'dailyMoments': moments_out,
                    'dailyReplies': list(self.daily_replies.values()), 'dailyReactions': list(self.daily_reactions.values()),
                    'personBindings': list(self.bindings.values()),
                }
            raise AssertionError(f'unexpected op {op}')

    def _run(self, owner_faults=(), partner_faults=(), *, sleep=None):
        cloud = {}
        owner = self._FakePeer('owner', cloud, faults=owner_faults)
        partner = self._FakePeer('partner', cloud, faults=partner_faults)
        report = lab.DailyCircleScenario(
            owner, partner, 'partner@example.invalid',
            run_id='test-daily', wait_timeout=2, poll=0.0, sleep=sleep or (lambda _: None),
        ).run()
        return report, owner, partner

    def test_daily_circle_full_flow_passes_and_resets_flag(self):
        report, owner, partner = self._run()
        self.assertTrue(report.passed, [(s.name, s.status, s.detail) for s in report.steps])
        self.assertEqual(
            [s.name for s in report.steps],
            ['ready', 'clean', 'enable_and_seed', 'create_and_invite_circle', 'undo_5s_zero_records',
             'circle_sync_and_isolation', 'promote_no_reshare', 'leave_circle_cleanup',
             'circle_keeps_partner_share', 'person_binding_own_zone', 'cleanup'],
        )
        self.assertFalse(owner.enabled)
        self.assertFalse(partner.enabled)

    def test_daily_circle_waits_for_undo_expiry_and_direct_read_gate(self):
        events = []

        class _TracingPeer(self._FakePeer):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, **kwargs)
                self._depth = 0

            def send(self, op, **args):
                if self._depth == 0:
                    events.append((self.name, op))
                self._depth += 1
                try:
                    return super().send(op, **args)
                finally:
                    self._depth -= 1

        cloud = {}
        owner = _TracingPeer('owner', cloud)
        partner = _TracingPeer('partner', cloud)
        sleeps = []

        def record_sleep(seconds):
            sleeps.append(seconds)
            events.append(('sleep', seconds))

        report = lab.DailyCircleScenario(
            owner, partner, 'partner@example.invalid',
            run_id='test-timing', wait_timeout=2, poll=0.0, sleep=record_sleep,
        ).run()
        self.assertTrue(report.passed, [(s.name, s.status, s.detail) for s in report.steps])
        # Undo settle wait (> 5.0 s) must occur after sendDailyMoment(undo) and before owner/partner sync.
        self.assertTrue(any(s >= 5.0 and s < 15.0 for s in sleeps), sleeps)
        # At least four > 15 s direct-read waits: undo, promote, post-leave, person-binding.
        direct_read_waits = [s for s in sleeps if s >= 15.0]
        self.assertGreaterEqual(len(direct_read_waits), 4, sleeps)
        # Verify ordering: promoteDailyMoment -> partner sync -> sleep >= 15 -> owner sync.
        p_idx = events.index(('partner', 'promoteDailyMoment'))
        self.assertEqual(events[p_idx + 1], ('partner', 'sync'))
        self.assertEqual(events[p_idx + 2][0], 'sleep')
        self.assertGreaterEqual(events[p_idx + 2][1], 15.0)
        self.assertEqual(events[p_idx + 3], ('owner', 'sync'))
        # Verify post-leave sync occurs after sleep >= 15.
        l_idx = events.index(('partner', 'leaveCircle'))
        self.assertEqual(events[l_idx + 1][0], 'sleep')
        self.assertGreaterEqual(events[l_idx + 1][1], 15.0)
        self.assertEqual(events[l_idx + 2], ('partner', 'sync'))

    def test_daily_circle_fault_injection_catches_every_invariant(self):
        cases = [
            ({'undo-leaks'}, set(), 'undo_5s_zero_records', 'undone daily moment'),
            (set(), {'late-undo-arrival'}, 'circle_sync_and_isolation', 'arrived late'),
            (set(), {'leak-trip'}, 'circle_sync_and_isolation', 'Trip(1)'),
            (set(), {'leak-media'}, 'circle_sync_and_isolation', 'MediaItem(1)'),
            (set(), {'leak-memory'}, 'circle_sync_and_isolation', 'Memory(1)'),
            (set(), {'leak-comment'}, 'circle_sync_and_isolation', 'Comment(1)'),
            (set(), {'leak-person'}, 'circle_sync_and_isolation', 'Person(1)'),
            (set(), {'leak-face'}, 'circle_sync_and_isolation', 'FaceObservation(1)'),
            (set(), {'expose-remark-text'}, 'circle_sync_and_isolation', 'exposed private/sealed field'),
            (set(), {'promote-shares-back'}, 'promote_no_reshare', 'shared back to circle owner'),
            (set(), {'promote-leaks-orphan-media'}, 'promote_no_reshare', 'mediaItemCount grew'),
            (set(), {'promote-leaks-memory'}, 'promote_no_reshare', 'promoted memory shared back'),
            (set(), {'leave-keeps-circle-records'}, 'leave_circle_cleanup', 'still present after leaveCircle'),
            (set(), {'leave-reappears-on-sync'}, 'leave_circle_cleanup', 'after post-leave sync'),
            (set(), {'leave-deletes-promoted'}, 'leave_circle_cleanup', 'deleted promoter'),
            ({'overwrite-partner-share'}, set(), 'circle_keeps_partner_share', 'owner: circle creation/invite overwrote partner share'),
            (set(), {'overwrite-partner-share'}, 'circle_keeps_partner_share', 'partner: accepting circle invite overwrote partner share'),
            ({'binding-plaintext'}, set(), 'person_binding_own_zone', 'plaintext fields'),
            ({'binding-non-keyed'}, set(), 'person_binding_own_zone', 'non-HMAC record name'),
            ({'binding-in-shared'}, set(), 'person_binding_own_zone', 'moments-shared or moments-circle'),
            (set(), {'binding-leaks-to-partner'}, 'person_binding_own_zone', 'partner received personBindings'),
            ({'flag-off-by-default'}, set(), 'ready', 'DailyCirclesFlag must be on by default'),
        ]
        for owner_faults, partner_faults, step_name, expected in cases:
            with self.subTest(step=step_name, expected=expected):
                report, _, _ = self._run(owner_faults=owner_faults, partner_faults=partner_faults)
                step = next(s for s in report.steps if s.name == step_name)
                self.assertEqual(step.status, 'failed')
                self.assertIn(expected, step.detail)

    def test_cli_dispatches_daily_circle_scenario(self):
        with unittest.mock.patch.object(lab, 'run_scenario', return_value=0) as run_mock, \
             unittest.mock.patch.object(lab.Lab, 'load', return_value=SimpleNamespace()), \
             unittest.mock.patch.object(lab, 'stay_awake'):
            rc = lab.main(['scenario', '--scenario', 'daily-circle'])
        self.assertEqual(rc, 0)
        self.assertEqual(run_mock.call_args.args[1].scenario, 'daily-circle')


class VoiceMemoriesScenarioTests(unittest.TestCase):
    """Fake-device coverage for VoiceMemoriesScenario (`--scenario voice-memories`)."""

    class _FakePeer:
        def __init__(self, name, cloud, *, faults=()):
            self.name = name
            self.cloud = cloud
            self.faults = set(faults)
            self.enabled = False
            self.phase = 'notShared'
            self.trips = []
            self.voices = {}

        def send(self, op, **args):
            if op == 'ping':
                return {'environment': 'development', 'phase': self.phase}
            if op == 'setVoiceMemories':
                self.enabled = (args['enabled'] == 'true')
                return {'voiceMemoriesEnabled': self.enabled}
            if op == 'wipeCloud':
                self.cloud.clear()
                self.phase = 'notShared'
                self.trips, self.voices = [], {}
                return {'phase': self.phase}
            if op == 'seed':
                self.trips = [
                    {'id': t['id'], 'name': t['name'], 'photos': [f"{t['id']}-p{i}" for i in range(t['photos'])]}
                    for t in json.loads(args['trips'])
                ]
                return {'trips': self.trips}
            if op == 'invite':
                self.phase = 'sharedOwner'
                self.cloud['shared_trips'] = [t for t in self.trips if t['id'] in args['trips'].split(',')]
                return {'url': 'https://example.invalid/share/v14', 'phase': self.phase}
            if op == 'accept':
                self.phase = 'sharedPartner'
                return {'phase': self.phase}
            if op == 'seedVoiceMemory':
                known_photos = {p for t in self.trips for p in t.get('photos', ())}
                if args['photo'] not in known_photos:
                    raise lab.LabError(f"{self.name}: seedVoiceMemory unknown photo {args['photo']}")
                self.voices[args['id']] = {
                    'id': args['id'], 'mediaID': args['photo'],
                    'transcript': args.get('transcript'), 'hasAudio': True, 'mine': True,
                }
                return self.send('snapshot')
            if op == 'editVoiceTranscript':
                self.voices[args['id']]['transcript'] = args['transcript']
                return self.send('snapshot')
            if op == 'evictVoiceCache':
                if args['id'] in self.voices:
                    self.voices[args['id']]['hasAudio'] = False
                return self.send('snapshot')
            if op == 'fetchVoiceAudio':
                if 'refetch-fails' in self.faults:
                    return {**self.send('snapshot'), 'fetched': False}
                if args['id'] in self.voices and args['id'] in self.cloud.get('voices', {}):
                    self.voices[args['id']]['hasAudio'] = True
                    return {**self.send('snapshot'), 'fetched': True}
                return {**self.send('snapshot'), 'fetched': False}
            if op == 'sync':
                if self.name == 'owner':
                    if self.enabled or 'leak-when-off' in self.faults:
                        shared = {}
                        for vid, row in self.voices.items():
                            if row['mediaID'] != 'lab-private-p1' or 'leak-private' in self.faults:
                                shared[vid] = {**row, 'mine': False}
                        self.cloud['voices'] = shared
                elif self.phase == 'sharedPartner':
                    for t in self.cloud.get('shared_trips', []):
                        if not any(x['id'] == t['id'] for x in self.trips):
                            self.trips.append(t)
                    if self.enabled or 'leak-when-off' in self.faults:
                        for vid, row in self.cloud.get('voices', {}).items():
                            existing = self.voices.get(vid)
                            if existing is None:
                                self.voices[vid] = dict(row)
                            else:
                                existing['transcript'] = row['transcript']
                return {'phase': self.phase}
            if op == 'leave':
                self.phase = 'notShared'
                if 'leave-keeps-partner' not in self.faults:
                    self.voices = {vid: r for vid, r in self.voices.items() if r['mine']}
                return {'phase': self.phase}
            if op == 'snapshot':
                return {'phase': self.phase, 'trips': self.trips, 'voiceMemories': list(self.voices.values())}
            raise AssertionError(f'unexpected op {op}')

    def test_voice_memories_scenario_passes_and_catches_faults(self):
        cloud = {}
        report = lab.VoiceMemoriesScenario(
            self._FakePeer('owner', cloud), self._FakePeer('partner', cloud),
            'partner@example.invalid', wait_timeout=2, poll=0.0, sleep=lambda _: None
        ).run()
        self.assertTrue(report.passed, [(s.name, s.status, s.detail) for s in report.steps])

        for faults, step_name, expected in (
            (('leak-when-off',), 'flag_off_gate', 'VoiceMemoriesFlag was OFF'),
            (('leak-private',), 'flag_on_sync', 'privacy leak'),
            (('refetch-fails',), 'transcript_and_refetch', 'fetchVoiceAudio failed'),
            (('leave-keeps-partner',), 'leave_cleanup', 'still holds received VoiceMemory'),
        ):
            with self.subTest(faults=faults):
                c = {}
                r = lab.VoiceMemoriesScenario(
                    self._FakePeer('owner', c, faults=faults),
                    self._FakePeer('partner', c, faults=faults),
                    'partner@example.invalid', wait_timeout=2, poll=0.0, sleep=lambda _: None
                ).run()
                step = next(s for s in r.steps if s.name == step_name)
                self.assertEqual(step.status, 'failed')
                self.assertIn(expected, step.detail)

    def test_cli_dispatches_voice_memories_scenario(self):
        with unittest.mock.patch.object(lab, 'run_scenario', return_value=0) as run_mock, \
             unittest.mock.patch.object(lab.Lab, 'load', return_value=SimpleNamespace()), \
             unittest.mock.patch.object(lab, 'stay_awake'):
            rc = lab.main(['scenario', '--scenario', 'voice-memories'])
        self.assertEqual(rc, 0)
        self.assertEqual(run_mock.call_args.args[1].scenario, 'voice-memories')


class PhoneShareScenarioTests(unittest.TestCase):
    """Pure-Python fake-device coverage for PhoneShareScenario (`--scenario phone-share`)."""

    class _FakePeer:
        def __init__(self, name, cloud, *, phone_push_only=True, faults=()):
            self.name = name
            self.cloud = cloud
            self.phone_push_only = phone_push_only
            self.faults = set(faults)
            self.phase = 'notShared'
            self.offline = False
            self.shared_trips = set()
            self.trips = {}
            self.memories = []
            self.previews_cached = set()
            self.pending_memories = []
            self.mac_syncs = 0
            self.checking_pings_left = 0
            self.stop_sharing_offline_left = 0
            self.stop_sharing_calls = 0

        def send(self, op, **args):
            if op == 'ping':
                ppo = self.phone_push_only
                if 'wrong-phone-mode' in self.faults:
                    ppo = not ppo
                if self.checking_pings_left > 0:
                    self.checking_pings_left -= 1
                    return {'environment': 'development', 'phase': 'checking',
                            'ownZoneActive': False, 'phonePushOnly': ppo}
                own_active = 'own-zone-never-active' not in self.faults
                return {'environment': 'development', 'phase': self.phase,
                        'ownZoneActive': own_active, 'phonePushOnly': ppo}
            if op == 'wipeCloud':
                self.cloud.clear()
                self.phase = 'notShared'
                self.offline = False
                self.shared_trips.clear(); self.trips.clear(); self.memories.clear()
                self.previews_cached.clear(); self.pending_memories.clear()
                return {'phase': self.phase}
            if op == 'phoneCreatePrivateChapter':
                tid = args['trip']
                photos = [f"{tid}-p{i}" for i in range(int(args.get('photos', '2')))]
                self.trips[tid] = {'id': tid, 'name': args['name'], 'photos': list(photos),
                                   'fromPartner': 0, 'partnerPreviews': 0, 'shared': False}
                self.previews_cached.update(photos)
                if args.get('memory'):
                    self.memories.append({'id': f"mem-{photos[0]}", 'photo': photos[0], 'text': args['memory'], 'mine': True})
                return self.send('snapshot')
            if op == 'phoneAddMediaToTrip':
                tid, pid = args['trip'], args['photo']
                self.trips[tid]['photos'].append(pid)
                self.previews_cached.add(pid)
                return self.send('snapshot')
            if op == 'phoneRenameTrip':
                tid, new_name = args['trip'], args['name']
                if self.phase == 'sharedPartner' and tid in self.trips and self.trips[tid].get('fromPartner', 0) > 0:
                    if 'allow-partner-rename' in self.faults:
                        self.trips[tid]['name'] = new_name
                        return self.send('snapshot')
                    if 'mutate-partner-title-on-refuse' in self.faults:
                        self.trips[tid]['name'] = new_name
                    raise lab.LabError(f'{self.name} phoneRenameTrip: partner cannot rename shared trip {tid}')
                self.trips[tid]['name'] = new_name
                return self.send('snapshot')
            if op == 'phoneLocalDeleteMedia':
                pid = args['photo']
                for t in self.trips.values():
                    if pid in t['photos']:
                        t['photos'].remove(pid)
                self.previews_cached.discard(pid)
                if 'phone-delete-propagates-to-mac' in self.faults:
                    for t in self.cloud.get('own_trips', {}).values():
                        if pid in t['photos']:
                            t['photos'].remove(pid)
                return self.send('snapshot')
            if op == 'invite':
                self.phase = 'invited'
                tids = set(args['trips'].split(','))
                self.shared_trips.update(tids)
                for tid in tids:
                    if tid in self.trips:
                        self.trips[tid]['shared'] = True
                self.cloud['share_active'] = True
                self.cloud['partner_accepted'] = False
                self.cloud['owner_scope'] = set(self.shared_trips)
                return {'url': 'https://example.invalid/share/phone', 'phase': self.phase, 'sharedTrips': sorted(self.shared_trips)}
            if op == 'accept':
                self.phase = 'sharedPartner'
                self.cloud['partner_accepted'] = True
                return {'phase': self.phase}
            if op == 'shareTrip':
                if self.checking_pings_left > 0:
                    raise lab.LabError(f'{self.name} shareTrip: changed nothing (phase checking)')
                tid = args['trip']
                self.shared_trips.add(tid)
                if tid in self.trips:
                    self.trips[tid]['shared'] = True
                self.cloud['owner_scope'] = set(self.shared_trips)
                return {'phase': self.phase, 'sharedTrips': sorted(self.shared_trips)}
            if op == 'unshareTrip':
                if self.checking_pings_left > 0:
                    raise lab.LabError(f'{self.name} unshareTrip: changed nothing (phase checking)')
                tid = args['trip']
                self.shared_trips.discard(tid)
                if tid in self.trips:
                    self.trips[tid]['shared'] = False
                    if 'unshare-deletes-owner-local' in self.faults:
                        self.trips.pop(tid, None)
                self.cloud['owner_scope'] = set(self.shared_trips)
                self.cloud.get('shared_trips', {}).pop(tid, None)
                return {'phase': self.phase, 'sharedTrips': sorted(self.shared_trips)}
            if op == 'fetchOwnPreview':
                pid = args['photo']
                if 'own-preview-fetch-fails' in self.faults or pid not in self.cloud.get('own_previews', set()):
                    return {**self.send('snapshot'), 'fetched': False, 'photo': pid}
                self.previews_cached.add(pid)
                return {**self.send('snapshot'), 'fetched': True, 'photo': pid}
            if op == 'pretendOffline':
                self.offline = (args['offline'] == 'true')
                return {'offline': self.offline, 'phase': self.phase}
            if op == 'writeMemory':
                row = {'id': f"mem-{args['photo']}-{len(self.memories)}", 'photo': args['photo'], 'text': args['text'], 'mine': True}
                self.memories.append(row)
                if self.offline:
                    self.pending_memories.append(row)
                else:
                    self.cloud.setdefault('shared_memories', []).append({**row, 'mine': False, 'author': self.name})
                return self.send('snapshot')
            if op == 'leavePrompt':
                unsent = 0 if 'offline-unsent-zero' in self.faults else len(self.pending_memories)
                return {'unsent': unsent, 'phase': self.phase}
            if op == 'leave':
                if self.offline and 'offline-leave-succeeds' not in self.faults:
                    return {'phase': self.phase, 'exitProblem': 'offline'}
                if args.get('sendFirst') == 'true':
                    for row in self.pending_memories:
                        self.cloud.setdefault('shared_memories', []).append({**row, 'mine': False, 'author': self.name})
                self.pending_memories.clear()
                self.phase = 'notShared'
                self.cloud['partner_accepted'] = False
                self.trips = {tid: t for tid, t in self.trips.items() if t.get('fromPartner', 0) == 0}
                return {'phase': self.phase, 'exitProblem': None}
            if op == 'stopSharing':
                self.stop_sharing_calls += 1
                if self.stop_sharing_offline_left > 0:
                    self.stop_sharing_offline_left -= 1
                    return {'phase': self.phase, 'exitProblem': 'offline'}
                self.phase = 'notShared'
                self.shared_trips.clear()
                for t in self.trips.values():
                    t['shared'] = False
                if 'stop-sharing-clears-owner-local' in self.faults:
                    self.trips.clear()
                self.cloud['share_active'] = False
                self.cloud['partner_accepted'] = False
                self.cloud['owner_scope'] = set()
                self.cloud['shared_trips'] = {}
                return {'phase': self.phase, 'exitProblem': None}
            if op == 'sync':
                if self.offline:
                    return {'phase': self.phase}
                if self.name.startswith('owner'):
                    if not self.cloud.get('share_active', False):
                        self.phase = 'notShared'
                        self.shared_trips.clear()
                    else:
                        self.phase = 'sharedOwner' if self.cloud.get('partner_accepted') else 'invited'
                    if self.phone_push_only:
                        own_trips = self.cloud.setdefault('own_trips', {})
                        for tid, t in self.trips.items():
                            # Phone never deletes existing photos from moments-own on sync.
                            prev_photos = list(own_trips.get(tid, {}).get('photos', []))
                            merged_photos = list(dict.fromkeys(list(t['photos']) + prev_photos))
                            own_trips[tid] = {**t, 'photos': merged_photos, 'shared': False}
                        self.cloud.setdefault('own_previews', set()).update(self.previews_cached)
                        shared = {}
                        for tid in self.shared_trips:
                            if tid in self.trips:
                                shared[tid] = {**self.trips[tid], 'photos': list(self.trips[tid]['photos']), 'shared': True}
                        if 'leak-private-to-partner' in self.faults and 'lab-phone-private' in self.trips:
                            shared['lab-phone-private'] = {**self.trips['lab-phone-private'], 'photos': list(self.trips['lab-phone-private']['photos']), 'shared': True}
                        self.cloud['shared_trips'] = shared
                        for m in self.memories:
                            if m['mine'] and not any(x['id'] == m['id'] for x in self.cloud.get('shared_memories', [])):
                                self.cloud.setdefault('shared_memories', []).append({**m, 'mine': False, 'author': 'owner'})
                        for m in self.cloud.get('shared_memories', []):
                            if m['author'] != 'owner' and not any(x['id'] == m['id'] for x in self.memories):
                                self.memories.append({k: v for k, v in m.items() if k != 'author'})
                    else:
                        # Owner-Mac: pull moments-own + adopt owner_scope, then reconcile.
                        self.mac_syncs += 1
                        for tid, t in self.cloud.get('own_trips', {}).items():
                            self.trips[tid] = {**t, 'photos': list(t['photos']), 'shared': tid in self.cloud.get('owner_scope', set())}
                        if 'mac-reconcile-drops-scope' in self.faults and self.mac_syncs >= 2:
                            self.shared_trips = set()
                            self.cloud['shared_trips'] = {}
                        elif 'mac-reconcile-deletes-shared' in self.faults and self.mac_syncs >= 2:
                            self.shared_trips = set(self.cloud.get('owner_scope', set()))
                            self.cloud['shared_trips'] = {}
                        elif 'mac-reconcile-repushes-unshared' in self.faults and not self.cloud.get('owner_scope'):
                            self.shared_trips = set()
                            if 'lab-phone-shared' in self.trips:
                                self.cloud['shared_trips'] = {'lab-phone-shared': {**self.trips['lab-phone-shared'], 'photos': list(self.trips['lab-phone-shared']['photos']), 'shared': True}}
                        else:
                            self.shared_trips = set(self.cloud.get('owner_scope', set()))
                            for tid, t in self.trips.items():
                                t['shared'] = tid in self.shared_trips
                        if 'phone-delete-propagates-to-mac' in self.faults:
                            for tid, t in self.cloud.get('own_trips', {}).items():
                                self.trips[tid]['photos'] = list(t['photos'])
                else:
                    if not self.cloud.get('share_active', False):
                        self.phase = 'notShared'
                        if 'stop-sharing-leaves-partner-data' not in self.faults:
                            self.trips = {tid: t for tid, t in self.trips.items() if t.get('fromPartner', 0) == 0}
                    elif self.phase == 'sharedPartner':
                        shared = self.cloud.get('shared_trips', {})
                        for tid in list(self.trips.keys()):
                            if self.trips[tid].get('fromPartner', 0) > 0 and tid not in shared:
                                del self.trips[tid]
                        for tid, t in shared.items():
                            n = len(t['photos'])
                            prev_count = 0 if 'missing-partner-preview' in self.faults else n
                            self.trips[tid] = {**t, 'photos': list(t['photos']), 'fromPartner': n, 'partnerPreviews': prev_count, 'shared': True}
                        for m in self.cloud.get('shared_memories', []):
                            if m['author'] == 'owner' and not any(x['id'] == m['id'] for x in self.memories):
                                self.memories.append({k: v for k, v in m.items() if k != 'author'})
                return {'phase': self.phase}
            if op == 'snapshot':
                return {
                    'phase': self.phase, 'phonePushOnly': self.phone_push_only, 'ownZoneActive': True,
                    'sharedTrips': sorted(self.shared_trips), 'trips': list(self.trips.values()),
                    'memories': list(self.memories), 'ownPreviewsCached': sorted(self.previews_cached),
                }
            raise AssertionError(f'unexpected op {op}')

    def _run(self, owner_phone_faults=(), owner_mac_faults=(), partner_faults=(), *, sleep=None):
        cloud = {}
        op = self._FakePeer('owner-phone', cloud, phone_push_only=True, faults=owner_phone_faults)
        om = self._FakePeer('owner-mac', cloud, phone_push_only=False, faults=owner_mac_faults)
        pp = self._FakePeer('partner-phone', cloud, phone_push_only=True, faults=partner_faults)
        report = lab.PhoneShareScenario(
            op, pp, 'partner@example.invalid', owner_mac=om,
            run_id='test-phone-share', wait_timeout=2, poll=0.0,
            direct_read_gap=16.0 if sleep is not None else 0.0,
            sleep=sleep or (lambda _: None),
        ).run()
        return report, op, om, pp

    def test_phone_share_full_flow_passes_with_three_devices(self):
        report, _, _, _ = self._run()
        self.assertTrue(report.passed, [(s.name, s.status, s.detail) for s in report.steps])
        self.assertEqual(
            [s.name for s in report.steps],
            ['ready', 'clean', 'phone_create_and_share', 'partner_receive',
             'owner_edit_and_q3_guard', 'owner_mac_reconcile', 'phone_unshare_mac_keeps',
             'phone_delete_guard', 'reshare_offline_leave', 'rejoin_and_stop', 'cleanup'],
        )

    def test_phone_share_profile_switch_mode_passes_and_toggles_owner(self):
        cloud = {}
        profiles = {
            'phone': self._FakePeer('owner', cloud, phone_push_only=True),
            'mac': self._FakePeer('owner', cloud, phone_push_only=False),
        }
        switches = []

        def switch_owner(profile):
            switches.append(profile)
            return profiles[profile]

        partner = self._FakePeer('partner', cloud, phone_push_only=True)
        report = lab.PhoneShareScenario(
            profiles['phone'], partner, 'partner@example.invalid',
            switch_owner=switch_owner, run_id='test-switch', wait_timeout=2, poll=0.0,
            direct_read_gap=0.0, sleep=lambda _: None,
        ).run()
        self.assertTrue(report.passed, [(s.name, s.status, s.detail) for s in report.steps])
        self.assertEqual(switches, ['mac', 'phone', 'mac', 'phone', 'mac', 'phone', 'mac'])

    def test_phone_share_waits_for_checking_and_own_zone_after_profile_switch(self):
        """Regression for real lab run 20261218-111758: after switch_app boots a
        fresh profile, the first ping(s) report phase=checking and ownZoneActive=false
        until checkAccount + discoverRole + OwnZoneKeychain finish. Waiting in
        _wait_ready lets both Owner-Mac and Owner-iPhone activate before acting."""
        cloud = {}
        profiles = {
            'phone': self._FakePeer('owner', cloud, phone_push_only=True),
            'mac': self._FakePeer('owner', cloud, phone_push_only=False),
        }
        profiles['phone'].checking_pings_left = 2

        def switch_owner(profile):
            dev = profiles[profile]
            dev.checking_pings_left = 2
            return dev

        partner = self._FakePeer('partner', cloud, phone_push_only=True)
        partner.checking_pings_left = 1
        report = lab.PhoneShareScenario(
            profiles['phone'], partner, 'partner@example.invalid',
            switch_owner=switch_owner, run_id='test-delayed-ready', wait_timeout=2, poll=0.0,
            direct_read_gap=0.0, sleep=lambda _: None,
        ).run()
        self.assertTrue(report.passed, [(s.name, s.status, s.detail) for s in report.steps])
        self.assertEqual(profiles['mac'].checking_pings_left, 0)
        self.assertEqual(profiles['phone'].checking_pings_left, 0)

    def test_phone_share_retries_transient_stop_sharing_offline_and_fails_persistent(self):
        """Regression for real lab run 20261218-153435: CloudKit dropped the TCP
        connection (NSURLErrorDomain:-1005 -> exitProblem=offline) mid-stopSharing.
        Transient offline/refused exits must retry, while persistent offline still fails."""
        cloud = {}
        op = self._FakePeer('owner-phone', cloud, phone_push_only=True)
        op.stop_sharing_offline_left = 2
        om = self._FakePeer('owner-mac', cloud, phone_push_only=False)
        pp = self._FakePeer('partner-phone', cloud, phone_push_only=True)
        report = lab.PhoneShareScenario(
            op, pp, 'partner@example.invalid', owner_mac=om, run_id='test-stop-retry',
            wait_timeout=2, poll=0.0, direct_read_gap=0.0, sleep=lambda _: None,
        ).run()
        self.assertTrue(report.passed, [(s.name, s.status, s.detail) for s in report.steps])
        self.assertEqual(op.stop_sharing_calls, 3)

        cloud2 = {}
        op2 = self._FakePeer('owner-phone', cloud2, phone_push_only=True)
        op2.stop_sharing_offline_left = 10
        om2 = self._FakePeer('owner-mac', cloud2, phone_push_only=False)
        pp2 = self._FakePeer('partner-phone', cloud2, phone_push_only=True)
        report2 = lab.PhoneShareScenario(
            op2, pp2, 'partner@example.invalid', owner_mac=om2, run_id='test-stop-fail',
            wait_timeout=2, poll=0.0, direct_read_gap=0.0, sleep=lambda _: None,
        ).run()
        step = next(s for s in report2.steps if s.name == 'rejoin_and_stop')
        self.assertEqual(step.status, 'failed')
        self.assertIn('exitProblem=offline', step.detail)
        self.assertEqual(op2.stop_sharing_calls, 4)

    def test_phone_share_waits_past_direct_read_gate_before_negative_checks(self):
        sleeps = []
        report, _, _, _ = self._run(sleep=sleeps.append)
        self.assertTrue(report.passed, [(s.name, s.status, s.detail) for s in report.steps])
        self.assertGreaterEqual(len([s for s in sleeps if s >= 15.0]), 3, sleeps)

    def test_phone_share_fault_injection_catches_every_invariant(self):
        cases = [
            ({'wrong-phone-mode'}, set(), set(), 'ready', 'phonePushOnly=true'),
            (set(), set(), {'wrong-phone-mode'}, 'ready', 'phonePushOnly=true'),
            ({'leak-private-to-partner'}, set(), set(), 'partner_receive', 'privacy leak'),
            (set(), set(), {'missing-partner-preview'}, 'partner_receive', 'timed out'),
            (set(), set(), {'allow-partner-rename'}, 'owner_edit_and_q3_guard', 'Q3 violation'),
            (set(), set(), {'mutate-partner-title-on-refuse'}, 'owner_edit_and_q3_guard', 'Q3 violation'),
            (set(), {'wrong-phone-mode'}, set(), 'owner_mac_reconcile', 'phonePushOnly=false'),
            (set(), {'own-zone-never-active'}, set(), 'owner_mac_reconcile', 'ownZoneActive is false'),
            (set(), {'own-preview-fetch-fails'}, set(), 'owner_mac_reconcile', 'failed to fetch phone-uploaded own preview'),
            (set(), {'mac-reconcile-drops-scope'}, set(), 'owner_mac_reconcile', 'reconcile dropped lab-phone-shared'),
            (set(), {'mac-reconcile-deletes-shared'}, set(), 'owner_mac_reconcile', 'reconcile deleted lab-phone-shared'),
            ({'unshare-deletes-owner-local'}, set(), set(), 'phone_unshare_mac_keeps', 'unshare deleted local chapter data'),
            (set(), {'mac-reconcile-repushes-unshared'}, set(), 'phone_unshare_mac_keeps', 're-pushed unshared lab-phone-shared'),
            ({'phone-delete-propagates-to-mac'}, {'phone-delete-propagates-to-mac'}, set(), 'phone_delete_guard', 'delete guard broken'),
            (set(), set(), {'offline-unsent-zero'}, 'reshare_offline_leave', 'unsentChanges >= 1'),
            (set(), set(), {'offline-leave-succeeds'}, 'reshare_offline_leave', 'offline leave'),
            ({'stop-sharing-clears-owner-local'}, set(), set(), 'rejoin_and_stop', 'disturbed local chapters'),
            (set(), set(), {'stop-sharing-leaves-partner-data'}, 'rejoin_and_stop', 'timed out'),
        ]
        for op_f, om_f, pp_f, step_name, expected in cases:
            with self.subTest(step=step_name, expected=expected):
                report, _, _, _ = self._run(owner_phone_faults=op_f, owner_mac_faults=om_f, partner_faults=pp_f)
                step = next(s for s in report.steps if s.name == step_name)
                self.assertEqual(step.status, 'failed')
                self.assertIn(expected, step.detail)

    def test_cli_dispatches_phone_share_scenario_and_prepare_passes_phone_mode(self):
        with unittest.mock.patch.object(lab, 'run_scenario', return_value=0) as run_mock, \
             unittest.mock.patch.object(lab.Lab, 'load', return_value=SimpleNamespace()), \
             unittest.mock.patch.object(lab, 'stay_awake'):
            rc = lab.main(['scenario', '--scenario', 'phone-share', '--owner-mac-mailbox', '/tmp/mac-mb'])
        self.assertEqual(rc, 0)
        self.assertEqual(run_mock.call_args.args[1].scenario, 'phone-share')
        self.assertEqual(run_mock.call_args.args[1].owner_mac_mailbox, '/tmp/mac-mb')

        launched = []
        fake_lab = SimpleNamespace(
            setup_shared=lambda: None, check_helper=lambda role, wait=0: {}, deploy=lambda: None,
            launch=lambda role, phone_push_only=False: launched.append((role, phone_push_only)),
            sleep=lambda _: None,
        )
        fake_devices = {
            role: SimpleNamespace(reset=lambda: None, wait_hello=lambda timeout=0: {'phase': 'notShared', 'phonePushOnly': True})
            for role in lab.ROLES
        }
        detail = lab.prepare(fake_lab, fake_devices, launch=True, phone_push_only=True)
        self.assertEqual(launched, [('owner', True), ('partner', True)])
        self.assertIn('owner notShared', detail)


if __name__ == '__main__':
    unittest.main()
