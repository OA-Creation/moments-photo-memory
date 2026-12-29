"""The friend-gate scenario against a made-up iCloud that behaves, and against
ones that break one rule each: the run may only be green for the first."""
import importlib.util
import sys
import threading
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location('sharing_lab_gate_under_test',
                                              Path(__file__).resolve().parents[1] / 'scripts' / 'sharing_lab.py')
lab = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = lab
SPEC.loader.exec_module(lab)

CHAPTER = 'moments-chapter-gate-test'


class FakeICloud:
    """One zone. Every save that lands gets a number, which is its tag."""

    def __init__(self, faults=()):
        self.faults = set(faults)
        self.records, self.writes, self.batch, self.asleep = {}, 0, 0, []
        self.lock = threading.Condition()
        self.waiting, self.done = {}, 0
        self.before, self.holds = {}, 0

    def commit(self, who, saves, deletes=(), *, force=False, atomic=True):
        """`saves`: (name, text, tag); tag None for a new record."""
        ignore = force or 'ignore-tags' in self.faults or ('ignore-tag-of-gate-alone' in self.faults and len(saves) == 1)
        codes = {}
        for name, _, tag in saves:
            current = self.records.get(name, {}).get('tag')
            old = tag != current or 'tags-get-lost' in self.faults and tag is not None
            codes[name] = 14 if old and not ignore else 0
        gone = {name: 0 if name in self.records or 'gone-fails' not in self.faults else 11 for name in deletes}
        if atomic and (any(codes.values()) or any(gone.values())):
            codes = {name: code or 22 for name, code in codes.items()}
            if 'not-atomic' in self.faults:
                codes = {name: 0 if code == 22 else code for name, code in codes.items()}
            gone = {name: code or 22 for name, code in gone.items()}
        self.batch += not all(codes.values())
        for name, text, _ in saves:
            if codes[name] == 0:
                self.writes += 1
                if name in self.records:
                    self.before[name] = self.records[name]
                maker = self.records.get(name, {}).get('by', who)
                self.records[name] = {'text': text, 'tag': self.writes, 'by': maker, 'changedBy': who, 'batch': self.batch}
        for name, code in gone.items():
            if code == 0:
                self.records.pop(name, None)
        whole = 2 if any(codes.values()) or any(gone.values()) else 0
        if 'always-busy' in self.faults and len(saves) == 2:
            for name, _, _ in saves:
                self.records.pop(name, None) if name.startswith(('word', 'photo')) else None
            return {'saved': {}, 'deleted': {}, 'whole': 7, 'retryAfter': 2}
        return {'saved': codes, 'deleted': gone, 'whole': whole}


class FakeApp:
    def __init__(self, name, cloud):
        self.name, self.cloud, self.held, self.latest = name, cloud, {}, 0
        self.transcript = []

    def gate(self, who):
        if 'other-id' in self.cloud.faults and who != self.name:
            return f'gate-of-{who}-by-another-name'
        return f'gate-of-{who}'

    def read(self, args, *, behind=False):
        out = []
        for name, record in sorted(self.cloud.records.items()):
            if behind and record['batch'] == self.cloud.batch:
                continue
            out.append({'name': name, 'text': record['text'],
                        **{k: {'gate': self.gate(record[k]), 'saidAsMe': record[k] == self.name} for k in ('by', 'changedBy')}})
        size = int(args.get('pageSize', 1000))
        return {'records': out, 'members': [{'gate': self.gate(n)} for n in ('owner', 'partner')],
                'pages': max(1, -(-len(out) // size)), 'started': 0, 'ended': 1}

    def content(self, args):
        return [(args[k], 'Synthetic words', None) for k in ('word', 'photo') if k in args]

    def tag(self, args):
        tag, gate = args['tag'], args['gate']
        return None if tag == 'new' else self.cloud.records[gate]['tag'] if tag == 'fresh' else self.held[tag]

    def send(self, op, **args):
        cloud = self.cloud
        if op == 'ping':
            return {'phase': 'notShared', 'environment': 'development'}
        if op in ('wipeCloud', 'gateLeave'):
            return {}
        if op == 'snapshot':
            return {'phase': 'notShared', 'trips': []}
        if op == 'gateChapter':
            return {'chapter': CHAPTER, 'url': 'https://example.invalid'}
        if op == 'gateInvite':
            return {'url': 'https://example.invalid'}
        if op == 'gateJoin':
            return {'chapter': CHAPTER}
        if op == 'gateMe':
            return {'gate': f'gate-of-{self.name}'}
        with cloud.lock:
            if op == 'gateRead':
                if 'lands-late' in cloud.faults and cloud.asleep and 'hold' not in args and args.get('late', True) and cloud.late:
                    for who, saves in cloud.asleep:
                        cloud.commit(who, saves, force=True)
                    cloud.asleep = []
                if 'hold' in args:
                    answer = self.read(args)
                    if 'hold-behind' in cloud.faults and cloud.before.get(args['gate']):
                        cloud.holds += 1
                        if cloud.holds % 9 == 0:
                            old = cloud.before[args['gate']]
                            self.held[args['hold']] = old['tag']
                            next(r for r in answer['records'] if r['name'] == args['gate'])['text'] = old['text']
                            return answer
                    self.held[args['hold']] = cloud.records[args['gate']]['tag']
                    return answer
                return self.read(args)
            if op == 'gateRace':
                return self.race(args)
            return self.save(args)

    def race(self, args):
        cloud = self.cloud
        tag = self.held[args['tag']]
        travel = 900 if 'photo' in args else 300
        act = (args['actAfter'] + travel, 'act', self.content(args) + [(args['gate'], args['value'], tag)])
        settle = (args['settleAfter'] + 250, 'settle', [(args['gate'], args['settleValue'], tag)])
        cancelled = args.get('cancelAfter')
        requests = [settle]
        # A cancelled request that had already left still lands.
        if cancelled is None or cancelled > travel // 3:
            requests.append(act)
        said = {}
        read = None
        for landing, who, saves in sorted(requests):
            if who == 'act' and 'lands-late' in cloud.faults and read is not None:
                cloud.asleep.append((self.name, saves))
                said[who] = {'saved': {}, 'whole': 20}
                continue
            said[who] = cloud.commit(self.name, saves)
            if who == 'settle':
                read = self.read(args, behind='read-behind' in cloud.faults and said[who]['whole'] != 0)
        if 'settle-sent-twice' in cloud.faults and said['settle']['whole'] == 0:
            said['settle'] = {'saved': {args['gate']: 14}, 'whole': 2}
        if cancelled is not None and 'answers-in-time' in cloud.faults:
            pass
        elif cancelled is not None and cancelled < travel + 50 or 'act' not in said:
            said['act'] = {'saved': {args['gate']: 0, self.content(args)[0][0]: 20} if said.get('act', {}).get('whole') == 0 else {}, 'whole': 20}
        said.setdefault('act', {'saved': {}, 'whole': 20})
        for who, begin, end in (('act', args['actAfter'], act[0] + 50), ('settle', args['settleAfter'], settle[0] + 50)):
            said[who] |= {'started': begin, 'ended': end}
        return {**said, 'read': read}

    def save(self, args):
        cloud = self.cloud
        at = args.get('at')
        if at is None:
            answer = self.save_now(args)
            return answer
        # The other app's request goes at the same time: in order of landing.
        travel = 900 if 'photo' in args else 300
        if args['tag'] == 'fresh':
            travel = 500
        mine = (at + travel, self.name)
        cloud.waiting[self.name] = mine
        cloud.lock.notify_all()
        assert cloud.lock.wait_for(lambda: len(cloud.waiting) == 2, timeout=5), 'only one app came'
        assert cloud.lock.wait_for(lambda: mine == min(cloud.waiting.values()) or cloud.done == 1, timeout=5)
        answer = self.save_now(args)
        for attempt in [answer['request'], *answer['tries']]:
            attempt |= {'started': at, 'ended': at + travel}
        if 'thenRead' in args and 'thenRead-behind' in cloud.faults:
            answer['read'] = self.read(args) | {'records': [r for r in self.read(args)['records']
                                                           if not r['name'].startswith(('word', 'photo'))]}
        cloud.done += 1
        if cloud.done == 2:
            cloud.waiting, cloud.done = {}, 0
        cloud.lock.notify_all()
        return answer

    def save_now(self, args):
        saves = self.content(args)
        if 'gate' in args:
            saves.append((args['gate'], args['value'], self.tag(args)))
        record = self.cloud.records.get(args.get('gate')) if args.get('tag') == 'fresh' else None
        seen = {'readText': record['text'], 'readTag': str(record['tag'])} if record else {}
        if record and 'fresh-behind' in self.cloud.faults and 'at' in args:
            seen = {'readText': 'the gate before', 'readTag': '0'}
        request = self.cloud.commit(self.name, saves, [n for n in args.get('delete', '').split(',') if n],
                                    force=args.get('force') == 'true', atomic=args.get('atomic') != 'false')
        if 'keep' in args and request['saved'].get(args['gate']) == 0:
            self.held[args['keep']] = self.cloud.records[args['gate']]['tag']
        answer = {'request': request, 'tries': [{**request, **seen}]}
        if 'thenRead' in args:
            answer['read'] = self.read(args)
        return answer


class FriendGateTests(unittest.TestCase):
    def run_with(self, *faults, broken=None):
        cloud = FakeICloud(faults)
        cloud.late = False
        now = [0.0]

        def sleep(seconds):
            now[0] += seconds
            if seconds >= lab.FriendGateScenario.late_wait:
                cloud.late = True
        scenario = lab.FriendGateScenario(FakeApp('owner', cloud), FakeApp('partner', cloud), 'partner@example.invalid',
                                          run_id='test', clock=lambda: now[0], sleep=sleep)
        if broken:
            broken(scenario)
        report = scenario.run()
        self.last = scenario
        return report, {s.name: s for s in report.steps}, report.notes[0]

    def test_an_icloud_that_keeps_its_rules_passes(self):
        report, steps, verdict = self.run_with()
        self.assertEqual([(s.name, s.detail) for s in report.steps if s.status != 'passed'], [])
        self.assertTrue(verdict.startswith('FACTS ALL HOLD'), verdict)
        races = [r for r in report.rounds if 'cancelAfter' in str(r) or r['case'].endswith('given up')]
        self.assertTrue(any(r['first'] == 'act' and r['answer']['act']['whole'] == 20 for r in races),
                        'an act that landed without an answer was played')

    def expect(self, fault, verdict, step, words):
        _, steps, said = self.run_with(fault)
        self.assertTrue(said.startswith(f'FACTS {verdict}:'), f'{fault}: {said}')
        self.assertEqual(steps[step].status, 'failed', f'{fault}: {step} {steps[step].detail}')
        self.assertIn(words, steps[step].detail, fault)

    def test_each_broken_rule_shows(self):
        self.expect('ignore-tags', 'NOT ALL HOLD', 'stale', 'an old tag was accepted')
        self.expect('ignore-tag-of-gate-alone', 'NOT ALL HOLD', 'stale', 'an old tag was accepted')
        self.expect('read-behind', 'NOT ALL HOLD', 'race', 'does not show the gate')
        self.expect('read-behind', 'NOT ALL HOLD', 'lost', 'does not show the gate')
        self.expect('thenRead-behind', 'NOT ALL HOLD', 'cross', 'does not show what had landed')
        self.expect('lands-late', 'NOT ALL HOLD', 'late', 'appeared later')
        self.expect('fresh-behind', 'NOT ALL HOLD', 'cross', 'a read of the change shows an older gate')
        self.expect('hold-behind', 'NOT ALL HOLD', 'race', 'a later read shows an older gate')

    def test_a_request_cloudkit_sent_twice_by_itself_is_no_fault(self):
        _, steps, verdict = self.run_with('settle-sent-twice')
        self.assertTrue(verdict.startswith('FACTS ALL HOLD'), verdict + steps['race'].detail)

    def test_giving_up_must_really_have_happened(self):
        self.expect('answers-in-time', 'NOT ALL CLEAR', 'lost', 'too few')

    def test_a_failed_command_costs_a_round_and_hides_no_fault(self):
        def fails_at(which, landed=False):
            def broken(scenario):
                send, count = scenario.partner.send, [0]

                def sometimes(op, **args):
                    if op == 'gateRace':
                        count[0] += 1
                        if which(count[0]):
                            if landed:
                                send(op, **args)
                            raise lab.LabError('partner gateRace: no answer within 180 s')
                    return send(op, **args)
                scenario.partner.send = sometimes
            return broken
        _, steps, verdict = self.run_with(broken=fails_at(lambda n: n == 3))
        self.assertTrue(verdict.startswith('FACTS ALL HOLD'), verdict)
        self.assertIn('10 clear of 11', steps['race'].detail)
        _, steps, verdict = self.run_with(broken=fails_at(lambda n: n > 5))
        self.assertTrue(verdict.startswith('FACTS NOT ALL CLEAR'), verdict)
        # The answer is lost after the requests landed: no older gate is read.
        _, steps, verdict = self.run_with(broken=fails_at(lambda n: 5 < n < 9, landed=True))
        self.assertTrue(verdict.startswith('FACTS NOT ALL CLEAR'), verdict)
        self.assertEqual(self.last.faults, [])
        _, steps, verdict = self.run_with('read-behind', broken=fails_at(lambda n: n > 5))
        self.assertTrue(verdict.startswith('FACTS NOT ALL HOLD'), verdict)
        self.assertEqual(self.last.outcome['race'], 'does not hold')

    def test_a_check_that_proves_nothing_is_never_green(self):
        # Refused for the wrong reason: a tag that never arrives.
        self.expect('tags-get-lost', 'NOT ALL CLEAR', 'controls', 'was not saved')
        self.expect('always-busy', 'NOT ALL CLEAR', 'controls', 'was not saved')

    def test_the_other_questions_go_red_by_themselves(self):
        self.expect('other-id', 'ALL HOLD', 'same-id', 'another name')
        self.expect('gone-fails', 'ALL HOLD', 'gone', 'left something')

    def test_a_fault_stays_when_settling_after_it_fails(self):
        def broken(scenario):
            scenario.stale_round = lambda *args, **kwargs: lab.GateRound(faults=['late content'], unclear='no answer')
            scenario.step_controls = lambda: ''

            def cannot(gate):
                raise lab.LabError('UNCLEAR: no network')
            scenario.settle = cannot
        _, steps, verdict = self.run_with(broken=broken)
        self.assertTrue(verdict.startswith('FACTS NOT ALL HOLD'), verdict)
        self.assertIn('late content', steps['stale'].detail)

    def test_an_error_is_not_a_refusal(self):
        for code in (3, 4, 6, 7, 11, 20, 22, 23, 25, None):
            request = {'saved': {'g': code, 'w': 22}, 'whole': 2}
            self.assertTrue(lab.gate_verdict(request, 'g', ['w']).startswith('unclear'), code)
        self.assertEqual(lab.gate_verdict({'saved': {'g': 14, 'w': 0}, 'whole': 2}, 'g', ['w']), 'half')
        self.assertEqual(lab.gate_verdict({'saved': {'g': 14, 'w': 22}, 'whole': 2}, 'g', ['w']), 'refused')
        self.assertTrue(lab.gate_verdict({'saved': {}, 'whole': -2}, 'g', []).startswith('unclear'))

    def test_the_judges(self):
        def request(gate, word=None):
            return {'saved': {'g': gate} | ({} if word is None else {'w': word}), 'whole': 0 if gate == 0 else 2}

        def read(gate, *names):
            return {'records': [{'name': 'g', 'text': gate}, *({'name': n, 'text': 'x'} for n in names)]}

        def race(act, settle, seen):
            return lab.judge_race({'act': act, 'settle': settle, 'read': seen}, gate='g', content='w', value='a', settle_value='s')
        self.assertEqual(race(request(0, 0), request(14), read('a', 'w')).faults, [])
        self.assertEqual(race(request(14, 22), request(0), read('s')).faults, [])
        self.assertTrue(race(request(0, 0), request(0), read('s', 'w')).faults)
        self.assertTrue(race({'saved': {}, 'whole': 20}, request(0), read('s', 'w')).faults)
        self.assertTrue(race({'saved': {}, 'whole': 20}, request(14), read('old')).faults)
        self.assertTrue(race(request(14, 22), request(0), read('old')).faults)
        self.assertEqual(race(request(14, 22), request(14), read('s')).faults, [], 'the settle request was sent twice')
        self.assertTrue(race(request(14, 22), request(14), read('old')).faults)
        self.assertTrue(race({'saved': {}, 'whole': 20}, request(14), read('a')).faults, 'the gate without its content')
        self.assertTrue(race(request(0, 0), request(4), read('a', 'w')).unclear)
        self.assertTrue(race(request(0, 0), request(14), {'failed': 4}).unclear)

        def cross(act, seen, *texts):
            tries = [{'readText': text} for text in texts]
            return lab.judge_cross(act, {'request': request(0), 'tries': tries, 'read': seen}, gate='g', content='w',
                                   known='old', value='a', change_value='c')
        self.assertEqual(cross(request(0, 0), read('c', 'w'), 'old', 'a').faults, [])
        self.assertEqual(cross(request(14, 22), read('c'), 'old').faults, [])
        self.assertEqual(cross(request(14, 22), read('c', 'w'), 'a').faults, [], 'the act was sent twice')
        self.assertTrue(cross(request(0, 0), read('c', 'w'), 'old').faults)
        self.assertTrue(cross(request(0, 0), read('c'), 'a').faults)
        self.assertTrue(cross(request(14, 22), read('c', 'w'), 'old').faults)
        self.assertTrue(cross(request(14, 22), read('old'), 'old').faults)
        self.assertTrue(cross(request(14, 22), read('c'), 'older', 'old').faults)
        unanswered = cross({'saved': {}, 'whole': 4}, read('c'), 'old')
        self.assertTrue(unanswered.unclear)
        self.assertIs(unanswered.lands, False)
        same = {'saved': {'g': 14}, 'readTag': '5'}
        self.assertTrue(lab.judge_tries([same, {'saved': {'g': 0}, 'readTag': '5'}], 'g'))
        self.assertFalse(lab.judge_tries([same, {'saved': {'g': 0}, 'readTag': '6'}], 'g'))


if __name__ == '__main__':
    unittest.main()
