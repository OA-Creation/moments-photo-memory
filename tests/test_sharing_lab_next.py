"""`friend-again` and `friend-engine` of the sharing lab against made-up
answers that follow or break what is asked (scripts/sharing_lab_friend_next.py)."""
import unittest

from tests import test_sharing_lab_gate as gate_tests

lab, CaseApp = gate_tests.lab, gate_tests.CaseApp

WAYS = ('record placeholder', 'record account', 'changes placeholder', 'changes account')


class SpellApp(CaseApp):
    """An iCloud that spells the owner as it was asked, or always one way."""

    def word(self, way, record):
        faults = self.cloud.faults
        if 'record-as-account' in faults:
            return 'account' if record else 'placeholder'
        if 'changes-as-placeholder' in faults:
            return 'placeholder' if way.startswith('changes') else 'account'
        return way.split()[1]

    def send(self, op, **args):
        cloud, faults, share = self.cloud, self.cloud.faults, self.share()
        if op == 'spellLook':
            rows = []
            for way in WAYS:
                one, two = self.word(way, False), self.word(way, True)
                rows.append({'way': way, 'share': one, 'record': two, 'kept': two, 'same': one == two})
            app = {'share': self.word('record account', False), 'record': self.word('changes account', True)}
            return {'rows': rows, 'app': app | {'same': app['share'] == app['record']}, 'listed': 'placeholder'}
        if op == 'spellSend':
            sent = {'share': self.word(args['shareWay'], False), 'record': self.word(args['recordWay'], True)}
            same, stale, gate = sent['share'] == sent['record'], args['stale'], args['gate']
            apart = 'two-spellings-two-requests' in faults and not same
            do_share, do_record = stale == 'none' or apart and stale != 'share', stale == 'none' or apart and stale != 'record'
            if 'ignores-tags' in faults:
                do_share = do_record = True
            if 'offline' in faults:
                return {'request': {'saved': {}, 'whole': 4}, 'same': same, 'sent': sent, 'answered': {}, 'shareChanged': False, 'recordChanged': False}
            if 'refuses-two-spellings' in faults and not same:
                return {'request': {'saved': {}, 'whole': 12}, 'same': same, 'sent': sent, 'answered': {}, 'shareChanged': False, 'recordChanged': False}
            if do_share:
                share['tag'] += 1
            if do_record:
                cloud.commit('owner', [(gate, args['value'], None)], force=True)
            codes = {'cloudkit.zoneshare': 0 if do_share else 14 if stale == 'share' else 22, gate: 0 if do_record else 14 if stale == 'record' else 22}
            return {'request': {'saved': codes, 'whole': 2 if any(codes.values()) else 0}, 'same': same, 'sent': sent,
                    'answered': sent if do_share else {}, 'shareChanged': do_share, 'recordChanged': do_record}
        if op == 'askRequest' and 'never-again' in faults and share['removed']:
            return {'whole': 2, 'share': 15}
        return super().send(op, **args)


class EngineApp:
    """Chapters with words, and an engine that keeps how far it has read
    each chapter; `cloud` holds the chapters of both accounts."""

    def __init__(self, name, cloud):
        self.name, self.cloud, self.transcript = name, cloud, []
        self.engines, self.states = {}, {}
        cloud.__dict__.setdefault('zones', {})

    def send(self, op, **args):
        zones, faults, chapter = self.cloud.zones, self.cloud.faults, args.get('chapter')
        if op == 'ping':
            return {'phase': 'notShared', 'environment': 'development'}
        if op in ('wipeCloud', 'engineDrop', 'sync'):
            return {}
        if op == 'snapshot':
            return {'phase': 'notShared', 'trips': []}
        if op == 'askChapter':
            chapter = f'moments-chapter-gate-{len(zones)}'
            zones[chapter] = {'words': [args['word']], 'asks': False, 'in': False}
            return self.describe(chapter) | {'chapter': chapter, 'url': f'https://example.invalid/{chapter}'}
        if op == 'engineZone':
            if 'word' in args:
                zones[chapter] = {'words': [args['word']], 'asks': False, 'in': False}
            return {}
        if op == 'engineFetch':
            return self.fetch(**args)
        zone = zones.get(chapter)
        if op == 'askAccess':
            return {'listed': True, 'readCode': 0, 'records': zone['words']} if zone and zone['in'] else {'listed': False, 'readCode': 26}
        if op == 'gateRead':
            return {'records': [{'name': word, 'text': 'Synthetic words'} for word in zone['words']], 'members': [], 'pages': 1}
        if op == 'gateMe':
            return {'gate': f'gate-of-{self.name}'}
        if op == 'askList':
            return self.describe(chapter)
        if op == 'askRequest':
            zone['asks'] = True
            return {'whole': 0, 'share': 0}
        if op == 'askAnswer':
            zone |= {'asks': False, 'in': True}
            return self.describe(chapter)
        if op == 'askOpen':
            return {'lookedAt': 0, 'accepted': 0}
        if op == 'askStop':
            del zones[chapter]
            return {}
        assert op == 'gateSave', op
        zone['words'].append(args['word'])
        return {'request': {'saved': {args['word']: 0}, 'deleted': {}, 'whole': 0}, 'tries': [{}]}

    def describe(self, chapter):
        zone = self.cloud.zones[chapter]
        return {'requesters': [{'gate': 'gate-of-partner'}] if zone['asks'] else [], 'members': [], 'requestsAllowed': True, 'isPrivate': True, 'tag': '1'}

    def fetch(self, label, database, start, zones, state=None, keep=None, wait=None):
        faults, cloud = self.cloud.faults, self.cloud.zones
        if start != 'on':
            self.engines[label] = {} if start == 'new' else dict(self.states[state])
        read = self.engines[label]
        named = list(cloud) + list(read) if zones == 'all' else zones.split(',')
        out = {'code': 0, 'inner': [], 'deleted': {}, 'changed': [], 'records': {}, 'zoneCodes': {}, 'others': 0}
        if 'offline' in faults and label.startswith('later') and start == 'on':
            return out | {'code': -2}
        if 'fetches-everything' in faults:
            named = [*cloud, *(name for name in read if name not in cloud)]
        for name in dict.fromkeys(named):
            if name not in cloud:
                if name in read and not ('silent' in faults and zones != 'all' or 'nobody-hears' in faults):
                    del read[name]
                    if 'only-an-error' in faults:
                        out['zoneCodes'][name] = 26
                    else:
                        out['deleted'][name] = 'deleted'
                elif 'missing-fails' in faults and name not in read:
                    return out | {'code': 2, 'inner': [26], 'zoneCodes': {name: 26}}
                continue
            words, seen = cloud[name]['words'], read.get(name, 0)
            if words[seen:]:
                out['records'][name] = words[seen:]
            read[name] = len(words)
        if 'passes-by' in faults and zones != 'all':
            # Its place in the database moves on past what was not named.
            read |= {name: len(zone['words']) for name, zone in cloud.items() if name not in named}
        if keep:
            self.states[keep] = dict(read)
        return out


class FriendNextTests(unittest.TestCase):
    again, engine = lab.FRIEND_NEXT
    run_with, green, expect = (
        gate_tests.FriendCasesTests.run_with, gate_tests.FriendCasesTests.green, gate_tests.FriendCasesTests.expect)

    def test_one_spelling_everywhere(self):
        report, _, verdict = self.run_with(self.again, app=SpellApp)
        self.assertEqual([(s.name, s.detail) for s in report.steps if s.status != 'passed'], [])
        self.assertIn('FACTS ALL HOLD', verdict)
        self.assertIn('SAME SPELLING as the app reads: yes; in every way to read: yes (6 of 6 looks)', verdict)
        steps = self.green(self.again, app=SpellApp)
        self.assertIn('after the new yes: same spelling: yes (as the app reads: share account, record account', steps['removed'].detail)
        self.assertIn('after leaving: same spelling: yes', steps['left'].detail)
        self.assertIn('share account with record account, old: none: taken whole', steps['one-request'].detail)

    def test_two_spellings_are_an_answer(self):
        for fault, words in (('record-as-account', 'app reads: NO; in every way to read: NO'),
                             ('changes-as-placeholder', 'app reads: NO; in every way to read: yes')):
            report, steps, verdict = self.run_with(self.again, fault, app=SpellApp)
            self.assertEqual([(s.name, s.detail) for s in report.steps if s.status != 'passed'], [])
            self.assertIn(f'SAME SPELLING as the {words}', verdict)
            self.assertIn('same spelling: no', steps['first'].detail)
            self.assertIn('old: record: nothing changed', steps['one-request'].detail)

    def test_two_requests_out_of_one_is_a_fault(self):
        self.expect(self.again, ('record-as-account', 'two-spellings-two-requests'), 'NOT ALL HOLD', 'one-request',
                    'only the record of the request was taken (old: share)', app=SpellApp)
        steps = self.green(self.again, 'record-as-account', 'refuses-two-spellings', app=SpellApp)
        self.assertIn('old: none: nothing changed (request 12)', steps['one-request'].detail)
        self.expect(self.again, 'ignores-tags', 'NOT ALL HOLD', 'one-request', 'a request with an old share was taken', app=SpellApp)
        self.expect(self.again, 'offline', 'NOT ALL CLEAR', 'one-request', 'nothing changed: request 4', app=SpellApp)

    def test_who_was_removed_and_cannot_ask_again(self):
        _, steps, verdict = self.run_with(self.again, 'never-again', app=SpellApp)
        self.assertTrue(verdict.startswith('FACTS NOT ALL CLEAR'), verdict)
        self.assertIn('refuses the new request of somebody who was removed; after the removal: same spelling: yes', steps['removed'].detail)
        self.assertIn('in every way to read: not known (5 of 6 looks)', verdict)

    def test_an_engine_that_tells_and_reads_all(self):
        steps = self.green(self.engine, app=EngineApp)
        self.assertIn('running: a deletion in 1 fetch(es), codes [(0, ())]; started again: a deletion', steps['deleted-shared'].detail)
        self.assertIn('named after a new start: 2 of 2 old words', steps['later-own'].detail)
        self.assertIn('once it exists, its word comes: True', steps['missing'].detail)
        steps = self.green(self.engine, 'only-an-error', app=EngineApp)
        self.assertIn('only an error for that chapter (26)', steps['deleted-own'].detail)

    def test_an_engine_that_does_not(self):
        for fault, verdict, step, words in (
                ('silent', 'NOT ALL HOLD', 'deleted-shared', 'does not say that a named chapter was deleted (running, started again)'),
                ('silent', 'NOT ALL HOLD', 'deleted-own', 'told to fetch everything: a deletion'),
                ('nobody-hears', 'NOT ALL CLEAR', 'deleted-own', 'does not hear of it either'),
                ('passes-by', 'NOT ALL HOLD', 'later-shared', 'named by the running engine: a chapter that was left out before does not come completely'),
                ('passes-by', 'NOT ALL HOLD', 'later-own', 'after one more change there: 1 of 3'),
                ('missing-fails', 'NOT ALL HOLD', 'missing', 'makes the whole fetch fail'),
                ('fetches-everything', 'NOT ALL HOLD', 'later-own', 'fetched a chapter that was not named'),
                ('offline', 'NOT ALL CLEAR', 'later-own', "the named chapter's new word does not come")):
            with self.subTest(fault):
                self.expect(self.engine, fault, verdict, step, words, app=EngineApp)


if __name__ == '__main__':
    unittest.main()
