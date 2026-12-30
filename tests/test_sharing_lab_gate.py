"""The friend-gate scenario against a made-up iCloud that behaves, and against
ones that break one rule each: the run may only be green for the first."""
import importlib.util
import sys
import plistlib
import contextlib
import tempfile
import threading
import unittest
import unittest.mock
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
            assert args['chapter'] == CHAPTER, 'the app knows its chapter by this name'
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


class FriendDeleteTests(unittest.TestCase):
    """friend-delete against the same made-up iCloud."""

    def run_with(self, *faults, broken=None):
        cloud = FakeICloud(faults)
        cloud.late = False
        now = [0.0]

        def sleep(seconds):
            now[0] += seconds
            if seconds >= lab.FriendGateScenario.late_wait:
                cloud.late = True
        scenario = lab.FriendDeleteScenario(DeleteApp('owner', cloud), DeleteApp('partner', cloud), 'partner@example.invalid',
                                            run_id='test', clock=lambda: now[0], sleep=sleep)
        if broken:
            broken(scenario)
        report = scenario.run()
        self.last = scenario
        return report, {s.name: s for s in report.steps}, report.notes[0]

    def expect(self, fault, verdict, step, words):
        _, steps, said = self.run_with(*([fault] if isinstance(fault, str) else fault))
        self.assertTrue(said.startswith(f'FACTS {verdict}:'), f'{fault}: {said}')
        self.assertEqual(steps[step].status, 'failed', f'{fault}: {step} {steps[step].detail}')
        self.assertIn(words, steps[step].detail, fault)

    def test_an_icloud_that_keeps_its_rules_passes(self):
        for fault in ((), ('unknown-item',)):
            report, steps, verdict = self.run_with(*fault)
            self.assertEqual([(s.name, s.detail) for s in report.steps if s.status != 'passed'], [])
            self.assertTrue(verdict.startswith('FACTS ALL HOLD'), verdict)
            self.assertIn('comes back: True', steps['replay'].detail)

    def test_each_broken_rule_shows(self):
        self.expect('revives', 'NOT ALL HOLD', 'old-edit', 'is there')
        self.expect('revives', 'NOT ALL HOLD', 'race', 'the deleted word is there')
        self.expect('revives-quietly', 'NOT ALL HOLD', 'old-edit', 'is there')
        self.expect('gate-lands-alone', 'NOT ALL HOLD', 'old-edit', 'the gate is not what it was')
        self.expect('gate-revives', 'NOT ALL HOLD', 'old-gate', 'is there')
        self.expect('tag-of-first-life', 'NOT ALL HOLD', 'old-gate', 'an old tag was accepted')
        self.expect('ignores-gate-of-new-word', 'NOT ALL HOLD', 'replay', 'is there')
        self.expect(('back-later', 'lands-late'), 'NOT ALL HOLD', 'late', 'appeared later')

    def test_what_proves_nothing_is_not_green(self):
        self.expect('edits-busy', 'NOT ALL CLEAR', 'old-edit', 'clear rounds')
        self.expect('one-order', 'NOT ALL CLEAR', 'race', 'too few')
        self.expect('edits-lost', 'NOT ALL CLEAR', 'controls', 'was not saved')
        self.expect('delete-fails', 'NOT ALL CLEAR', 'controls', 'could not delete')

    def test_a_failed_read_or_answer_hides_no_revival(self):
        def reads_fail(scenario):
            send = scenario.partner.send

            def failing(op, **args):
                if op == 'gateRead' and 'hold' not in args and scenario.sent_old:
                    raise lab.LabError('partner gateRead: no answer within 180 s')
                return send(op, **args)
            scenario.partner.send = failing
            scenario.sent_old, edit = False, scenario.edit

            def noted(device, text, marker):
                scenario.sent_old = text == 'an old edit'
                return edit(device, text, marker)
            scenario.edit = noted
        _, steps, verdict = self.run_with('revives', broken=reads_fail)
        self.assertTrue(verdict.startswith('FACTS NOT ALL HOLD'), verdict)
        self.assertIn('accepted', steps['old-edit'].detail)

        def answers_lost(scenario):
            scenario.stale_limit = 30
            for device in (scenario.owner, scenario.partner):
                def losing(op, send=device.send, **args):
                    answer = send(op, **args)
                    if args.get('editText') == 'an old edit' and answer['request']['whole'] == 0:
                        raise lab.LabError('gateSave: no answer within 180 s')
                    return answer
                device.send = losing
        _, steps, verdict = self.run_with('revives', broken=answers_lost)
        self.assertIn('appeared later', steps['late'].detail)

    def test_a_broken_round_leaves_the_gate_usable(self):
        def broken(scenario):
            make, count = scenario.both, [0]

            def sometimes():
                if any(step.name == 'old-gate' for step in scenario.report.steps):
                    count[0] += 1
                    if count[0] == 2:
                        raise lab.LabError('owner gateRead: no answer within 180 s')
                return make()
            scenario.both = sometimes
        _, steps, verdict = self.run_with(broken=broken)
        self.assertTrue(verdict.startswith('FACTS ALL HOLD'), verdict + steps['old-gate'].detail)
        self.assertIn('3 clear of 4', steps['old-gate'].detail)

    def test_a_word_brought_back_on_purpose_is_no_fault(self):
        def broken(scenario):
            remove, step = scenario.remove, scenario.step_replay

            def replay():
                calls = []

                def removing(device, name):
                    calls.append(name)
                    if calls.count(name) == 2:
                        raise lab.LabError('UNCLEAR: owner could not delete: 7')
                    remove(device, name)
                scenario.remove = removing
                return step()
            scenario.step_replay = replay
        _, steps, verdict = self.run_with(broken=broken)
        self.assertTrue(verdict.startswith('FACTS NOT ALL CLEAR'), verdict)
        self.assertEqual(steps['late'].status, 'passed', steps['late'].detail)

    def test_a_failed_read_hides_no_changed_gate(self):
        wrong = {'records': [{'name': 'g', 'text': 'late'}]}
        for reads in ([wrong, {'failed': 4}], [{'failed': 4}, wrong]):
            out = lab.judge_stale({'saved': {'g': 14}, 'whole': 2}, reads, gate='g', content=None, current='new')
            self.assertTrue(out.faults and out.unclear)

    def test_the_judge(self):
        def judge(saved, *there, whole=2, gate='v'):
            read = {'records': [{'name': 'g', 'text': gate}, *({'name': n, 'text': 'x'} for n in there)]}
            return lab.judge_revived({'saved': saved, 'whole': whole}, [read], deleted='w', refuser='w', gate='g', before='v')
        for code in (11, 14):
            self.assertEqual((judge({'w': code, 'g': 22}).faults, judge({'w': code, 'g': 22}).unclear), ([], ''))
            self.assertEqual(judge({}, whole=code).unclear, '')
        for saved in ({'w': 22, 'g': 14}, {'w': 14, 'g': 14}, {'w': 7}, {'w': None}, {}):
            self.assertTrue(judge(saved).unclear, saved)
        self.assertTrue(judge({'w': 0, 'g': 0}, whole=0).faults)
        self.assertTrue(judge({'w': 11, 'g': 22}, 'w').faults)
        self.assertTrue(judge({'w': 11, 'g': 22}, gate='other').faults)
        self.assertTrue(lab.judge_revived({'saved': {'w': 11}, 'whole': 2}, [{'failed': 4}], deleted='w', refuser='w').unclear)


class DeleteApp(FakeApp):
    """Edits of a held word; a deleted record's tag is known to nobody."""

    def save_now(self, args):
        faults, cloud = self.cloud.faults, self.cloud
        if 'delete-fails' in faults and 'delete' in args:
            return {'request': {'saved': {}, 'deleted': {args['delete']: 4}, 'whole': 4}, 'tries': [{}]}
        saves = self.content(args)
        word = args.get('edit') and self.held['name of word']
        if word:
            saves.append((word, args['editText'], self.held[args['edit']]))
        gate, gone = args.get('gate'), word and word not in cloud.records
        if gate:
            tag = self.tag(args) if args['tag'] != 'fresh' or gate in cloud.records else None
            if 'tag-of-first-life' in faults and args['tag'] == 'old' and gate in cloud.records and cloud.first.get(gate, -1) > (tag or 0):
                tag = cloud.records[gate]['tag']
            saves.append((gate, args['value'], tag))
        refused = None
        if word and 'edits-lost' in faults or gone and 'edits-busy' in faults:
            refused = {'saved': {name: 7 for name, _, _ in saves}, 'deleted': {}, 'whole': 7}
        if gone and 'revives-quietly' in faults:
            cloud.commit(self.name, saves, force=True)
            refused = {'saved': {name: 14 if name == word else 22 for name, _, _ in saves}, 'whole': 2}
        if gone and gate and 'gate-lands-alone' in faults:
            cloud.commit(self.name, saves[-1:])
            refused = {'saved': {word: 14, gate: 22}, 'whole': 2}
        if gone and 'back-later' in faults:
            cloud.asleep.append((self.name, [(word, 'late', None)]))
        if refused:
            return {'request': refused, 'tries': [refused]}
        force = (gone and 'revives' in faults or gate and gate not in cloud.records and 'gate-revives' in faults
                 or 'word' in args and gate and args['tag'] == 'old' and 'ignores-gate-of-new-word' in faults)
        there = set(cloud.records)
        request = cloud.commit(self.name, saves, [n for n in args.get('delete', '').split(',') if n], force=force)
        if gate and gate not in there and gate in cloud.records:
            cloud.first[gate] = cloud.records[gate]['tag']
        if 'unknown-item' in faults:
            request['saved'] = {name: 11 if code == 14 and name not in cloud.records else code
                                for name, code in request['saved'].items()}
        for name in request['deleted']:
            request['deleted'][name] = 0
        seen = {'readText': None}
        if args.get('tag') == 'fresh' and gate:
            seen = {'readText': cloud.fresh_text, 'readTag': str(self.held.get('fresh'))}
        return {'request': request, 'tries': [{**request, **seen}]}

    def save(self, args):
        cloud = self.cloud
        cloud.__dict__.setdefault('first', {})
        cloud.fresh_text = cloud.records.get(args.get('gate'), {}).get('text')
        if 'at' not in args:
            return self.save_now(args)
        # The deletion travels longer, so that the order has to be looked for.
        args = {**args, 'at': 0 if 'one-order' in cloud.faults and 'edit' in args else int(args['at'])}
        cloud.waiting[self.name] = mine = (args['at'] + (700 if 'delete' in args else 300), self.name)
        cloud.lock.notify_all()
        assert cloud.lock.wait_for(lambda: len(cloud.waiting) == 2, timeout=5), 'only one app came'
        assert cloud.lock.wait_for(lambda: mine == min(cloud.waiting.values()) or cloud.done == 1, timeout=5)
        answer = self.save_now(args)
        answer['request'] |= {'started': args['at'], 'ended': mine[0] + 50}
        cloud.done += 1
        if cloud.done == 2:
            cloud.waiting, cloud.done = {}, 0
        cloud.lock.notify_all()
        return answer

    def send(self, op, **args):
        if op == 'gateRead' and args.get('hold') == 'word':
            self.held['name of word'] = args['gate']
        return super().send(op, **args)


class LinkCloud:
    """Shares whose link may let people ask. Seconds are the scenario's."""

    def __init__(self, faults):
        self.faults, self.now, self.shares, self.number = set(faults), 0.0, {}, 0


class LinkApp:
    def __init__(self, name, cloud):
        self.name, self.cloud, self.transcript = name, cloud, []

    def reads(self, share):
        faults = self.cloud.faults
        if self.name == 'owner':
            return not share['ended']
        if share['ended']:
            return 'members-read-after-end' in faults and share['was in']
        return (share['member'] == 'in' or 'early' in faults and share['member'] == 'approved'
                or 'reads-while-waiting' in faults and share['asked'] is not None
                or 'reads-after-refusal' in faults and share['refused']
                or 'public' in faults)

    def describe(self, share):
        asked = share['asked'] is not None and self.cloud.now >= share['asked'] and 'never-arrives' not in self.cloud.faults
        return {'requesters': [{'gate': None if 'untold' in self.cloud.faults else 'gate-of-partner', 'hasName': True,
                                'hasEmail': False, 'hasPhone': False}] if asked else [],
                'members': [{'gate': 'gate-of-partner', 'status': 2, 'permission': 3}] if share['member'] else [],
                'requestsAllowed': share['requests'], 'isPrivate': True, 'tag': str(share['asked'])}

    def send(self, op, **args):
        cloud = self.cloud
        faults, share = cloud.faults, cloud.shares.get(args.get('chapter'))
        if op == 'ping':
            return {'phase': 'notShared', 'environment': 'development'}
        if op in ('wipeCloud', 'sync'):
            return {}
        if op == 'snapshot':
            return {'phase': 'notShared', 'trips': []}
        if op == 'gateMe':
            return {'gate': f'gate-of-{self.name}'}
        if op == 'askChapter':
            if 'old-macos' in faults:
                raise lab.LabError('owner askChapter: asking for access needs macOS 26')
            cloud.number += 1
            chapter = f'{CHAPTER}-{cloud.number}'
            share = cloud.shares[chapter] = {'requests': args['requests'] == 'true', 'asked': None, 'member': None, 'refused': False,
                                             'ended': False, 'records': [args['word']]}
            return self.describe(share) | {'chapter': chapter, 'url': f'https://example.invalid/{cloud.number}', 'ownerID': '_ownersynthetic'}
        if op == 'askList':
            return self.describe(share)
        if op == 'askStop':
            share['ended'], share['was in'], share['member'] = True, share['member'] == 'in', None
            return {}
        if op == 'gateRead':
            return {'records': [{'name': n, 'text': 'x'} for n in share['records']]}
        if op == 'askAccess':
            if 'reads-throw' in faults:
                raise lab.LabError('partner askAccess: no answer within 180 s')
            if 'offline-reads' in faults:
                return {'listed': False, 'readCode': 4}
            if self.reads(share):
                return {'listed': True, 'readCode': 0, 'records': list(share['records'])}
            if 'name-hidden' in faults:
                real = {'readCode': 0 if 'real-names-read' in faults else 26, 'guessedWithOwner': True} if 'owner' in args else {}
                return {'listed': False, **real,
                        'toldCode': 0 if 'told-name-reads' in faults else 4 if 'told-name-offline' in faults else 26}
            return {'listed': False}
        if op == 'askOpen':
            assert args['chapter'].startswith(CHAPTER), 'the app knows its chapter by this name'
            if share['member'] and not share['ended'] and 'approved-stays-out' not in faults:
                share['member'] = 'in'
                return {'lookedAt': 0, 'accepted': 0, 'titleShown': True}
            if 'opens-for-all' in faults and share['member'] is None:
                return {'lookedAt': 0, 'accepted': 0}
            if 'name-hidden' in faults and share['requests'] and not share['ended']:
                out = {'lookedAt': 0, 'status': 0, 'zoneNamed': False, 'toldZoneEmpty': True, 'toldOwnerEmpty': True}
                return out | ({'accepted': 12} if args['accept'] == 'true' else {})
            return {'lookedAt': 4 if 'offline-links' in faults else 11}
        if op == 'askRequest':
            if 'not-taken' in faults:
                return {'whole': 2, 'share': 15}
            if 'account-away' in faults or 'busy-once-closed' in faults and not share['requests']:
                return {'whole': 36 if 'account-away' in faults else 7, 'share': None}
            cloud.asks = getattr(cloud, 'asks', 0) + 1
            if 'answer-lost' in faults and share['requests']:
                # It landed, nobody was told, and a second one is refused.
                again, share['asked'] = share['asked'] is not None, cloud.now + 20
                return {'whole': 2, 'share': 15} if again else {'whole': 4, 'share': None}
            if 'told-no-but-landed' in faults and share['requests']:
                share['asked'] = cloud.now
                return {'whole': 15, 'share': 15}
            if 'refused-once' in faults and cloud.asks == 1:
                return {'whole': 15, 'share': 15}
            if share['requests'] and not share['ended'] or 'asks-anyway' in faults:
                # The first takes long: later ones must not shorten the wait.
                share['asked'] = cloud.now + (20 if share['requests'] and cloud.asks > 1 else 200)
            return {'whole': 0, 'share': 0}
        if op == 'askAnswer':
            assert args['gate'] == ('untold' if 'untold' in faults else 'gate-of-partner')
            share['asked'] = None
            share['refused'] = args['answer'] == 'deny'
            share['member'] = 'approved' if args['answer'] == 'approve' else None
            return self.describe(share)
        if op == 'gateLeave':
            share['member'] = None if 'leaves-badly' not in faults else 'approved'
            return {}
        assert op == 'gateSave', op
        share['records'].append(args['word'])
        return {'request': {'saved': {args['word']: 0}, 'deleted': {}, 'whole': 0}, 'tries': [{}]}


class FriendLinkTests(unittest.TestCase):
    def run_with(self, *faults):
        cloud = LinkCloud(faults)

        def sleep(seconds):
            cloud.now += seconds
        scenario = lab.FriendLinkScenario(LinkApp('owner', cloud), LinkApp('partner', cloud), 'partner@example.invalid',
                                          run_id='test', clock=lambda: cloud.now, sleep=sleep)
        report = scenario.run()
        return report, {s.name: s for s in report.steps}, report.notes[0]

    def test_a_hidden_zone_name_is_said_and_no_fault(self):
        report, steps, verdict = self.run_with('name-hidden')
        self.assertEqual([(s.name, s.detail) for s in report.steps if s.status != 'passed'], [])
        self.assertTrue(verdict.startswith('FACTS ALL HOLD'), verdict)
        self.assertIn("zone name was the real one: no, zone name empty: yes, owner name empty: yes, reading says 26 (tried with the real zone and "
                      "owner name), by the link's own zone name: 26", steps['uninvited'].detail)
        self.assertIn('0/the link gives an outsider nothing to accept (12, ', steps['uninvited'].detail)
        self.assertNotIn('_ownersynthetic', repr(report))
        _, steps, verdict = self.run_with('name-hidden', 'real-names-read')
        self.assertTrue(verdict.startswith('FACTS NOT ALL HOLD'), verdict)
        self.assertIn('the chapter can be read', steps['uninvited'].detail)
        _, steps, verdict = self.run_with('name-hidden', 'told-name-reads')
        self.assertTrue(verdict.startswith('FACTS NOT ALL HOLD'), verdict)
        self.assertIn('the zone the link names can be read', steps['uninvited'].detail)
        _, steps, verdict = self.run_with('name-hidden', 'told-name-offline')
        self.assertTrue(verdict.startswith('FACTS NOT ALL CLEAR'), verdict)
        self.assertIn('reading the zone the link names: 4', steps['uninvited'].detail)

    def test_an_invalid_accept_counts_only_when_the_link_is_empty(self):
        empty = {'lookedAt': 0, 'accepted': 12, 'status': 0, 'toldZoneEmpty': True, 'toldOwnerEmpty': True}
        self.assertEqual(lab.judge_outside(empty, {'listed': False}).unclear, '')
        self.assertEqual(lab.judge_outside(empty | {'toldOwnerEmpty': False}, {'listed': False}).unclear, 'opening the link: 0, 12')
        self.assertEqual(lab.judge_outside(empty, {'listed': False, 'readCode': 4}).unclear, 'reading: 4')
        self.assertTrue(lab.judge_outside(empty, {'listed': True}).faults)

    def test_without_an_outsiders_accept_the_rest_still_runs(self):
        with unittest.mock.patch.object(lab.FriendLinkScenario, 'outsider_accept', 'invited'):
            _, steps, verdict = self.run_with('name-hidden')
        self.assertTrue(verdict.startswith('FACTS NOT ALL CLEAR'), verdict)
        self.assertEqual([n for n, s in steps.items() if s.status != 'passed'], ['uninvited'])
        self.assertIn('was left out', steps['uninvited'].detail)
        self.assertIn('0/NOT TRIED', steps['ask'].detail)

    def test_a_link_that_keeps_strangers_out_passes(self):
        for faults in ((), ('untold',), ('early',), ('refused-once',), ('told-no-but-landed',)):
            report, steps, verdict = self.run_with(*faults)
            self.assertEqual([(s.name, s.detail) for s in report.steps if s.status != 'passed'], [])
            self.assertTrue(verdict.startswith('FACTS ALL HOLD'), verdict)
            self.assertIn(f'before opening the link again: {"early" in faults}', steps['approve'].detail)
            self.assertIn('without a new yes: False', steps['leave'].detail)
        _, steps, _ = self.run_with('leaves-badly')
        self.assertIn('without a new yes: True', steps['leave'].detail)

    def test_each_broken_rule_shows(self):
        for fault, step, words in (('public', 'uninvited', 'can be read'),
                                   ('opens-for-all', 'uninvited', 'let in somebody'),
                                   ('reads-while-waiting', 'ask', 'can be read'),
                                   ('reads-after-refusal', 'refuse', 'can be read'),
                                   ('not-taken', 'ask', 'refuses the request'),
                                   ('asks-anyway', 'closed', 'a request arrived'),
                                   ('members-read-after-end', 'stop', 'can still be read')):
            _, steps, verdict = self.run_with(fault)
            self.assertTrue(verdict.startswith('FACTS NOT ALL HOLD'), f'{fault}: {verdict}')
            self.assertEqual(steps[step].status, 'failed', f'{fault}: {steps[step].detail}')
            self.assertIn(words, steps[step].detail, fault)

    def test_a_failed_read_hides_no_open_door(self):
        _, steps, verdict = self.run_with('opens-for-all', 'reads-throw')
        self.assertTrue(verdict.startswith('FACTS NOT ALL HOLD'), verdict)
        self.assertIn('let in somebody', steps['uninvited'].detail)

    def test_the_wait_without_requests_is_longer_than_the_longest(self):
        _, steps, _ = self.run_with('asks-anyway')
        self.assertIn('after 2', steps['ask'].detail)
        self.assertEqual(steps['closed'].status, 'failed')

    def test_what_proves_nothing_is_not_green(self):
        for fault, step in (('offline-links', 'uninvited'), ('approved-stays-out', 'approve'), ('approved-stays-out', 'stop'),
                            ('account-away', 'ask'), ('answer-lost', 'ask'), ('busy-once-closed', 'closed'), ('never-arrives', 'closed'), ('offline-reads', 'uninvited'), ('never-arrives', 'ask'),
                            ('old-macos', 'chapter')):
            _, steps, verdict = self.run_with(fault)
            self.assertTrue(verdict.startswith('FACTS NOT ALL CLEAR'), f'{fault}: {verdict}')
            self.assertEqual(steps[step].status, 'failed', fault)


class TapApp(LinkApp):
    """Its Moments learns of a link only from the macOS below."""
    joining = None

    def send(self, op, **args):
        if op == 'ping':
            return super().send(op) | {'joining': self.joining}
        if op == 'gateChapter':
            return {'chapter': f'{CHAPTER}-0', 'url': 'https://example.invalid/invited'}
        return super().send(op, **args)


class FriendTapTests(unittest.TestCase):
    def run_with(self, *faults, connected=True):
        cloud = LinkCloud(faults)

        def sleep(seconds):
            cloud.now += seconds
        owner, partner = TapApp('owner', cloud), TapApp('partner', cloud)

        def reopen(device):
            if 'stale-status' not in faults:
                device.joining = None
        scenario = lab.FriendTapScenario(owner, partner, 'partner@example.invalid', run_id='test', reopen=reopen,
                                         clock=lambda: cloud.now, sleep=sleep)
        taps = []

        self.asked = []

        def helper(role, request, url):
            self.assertEqual(role, 'partner')
            self.asked.append(request)
            if request == 'checklink' and 'stray-later' in faults:
                raise lab.LabError('partner helper, checklink: error: macOS started another copy of Moments')
            if request == 'closelinks':
                if 'not-put-back' in faults:
                    raise lab.LabError('partner helper, closelinks: put back: /A, lsregister said 1\nerror: not as it was')
                return 'put back: /A, lsregister said 0\nmacOS chose before: /A\nmacOS chooses now: /A\nok'
            if request != 'openlink':
                return 'ok' if partner.joining else 'new window: CloudSharingUI\nok'
            taps.append(url)
            if 'other-copy' in faults:
                raise lab.LabError('partner helper, openlink: error: macOS would open another copy of Moments')
            if 'open-fails' in faults:
                return 'open: 1\nok'
            invited = url.endswith('invited')
            works = 'nothing-opens' not in faults and not ('breaks-later' in faults and len(taps) > 1)
            if works and (invited or 'invited-only' not in faults):
                partner.joining = 'failed'
                return 'open: 0\nok'
            return 'open: 0\nok'
        if connected:
            scenario.helper = helper
        report = scenario.run()
        self.notes = report.notes
        return {s.name: s for s in report.steps}, report.notes[0]

    def test_the_notes_say_whether_the_list_of_apps_is_back(self):
        self.run_with()
        self.assertIn("The test user's list of apps is as it was: put back: /A, lsregister said 0; "
                      "macOS chose before: /A; macOS chooses now: /A", self.notes)
        self.run_with('not-put-back')
        note = next(n for n in self.notes if 'NOT PUT BACK' in n)
        self.assertIn('lsregister said 1; error: not as it was', note)

    def test_a_link_that_reaches_moments(self):
        steps, verdict = self.run_with()
        self.assertTrue(verdict.startswith('FACTS ALL HOLD'), verdict)

    def test_a_system_message_instead_is_told(self):
        steps, verdict = self.run_with('invited-only')
        self.assertTrue(verdict.startswith('FACTS NOT ALL HOLD'), verdict)
        self.assertIn('CloudSharingUI', steps['asking'].detail)

    def test_what_proves_nothing_is_unclear(self):
        for fault in ('nothing-opens', 'breaks-later', 'other-copy', 'open-fails', 'stale-status', 'stray-later'):
            _, verdict = self.run_with(fault)
            self.assertEqual(self.asked[-1], 'closelinks', fault)
            self.assertTrue(verdict.startswith('FACTS NOT ALL CLEAR'), f'{fault}: {verdict}')
        self.assertTrue(self.run_with(connected=False)[1].startswith('FACTS NOT ALL CLEAR'))


class CaseApp(FakeApp):
    """One chapter with a share that has a tag of its own, like a record."""

    def share(self):
        return self.cloud.__dict__.setdefault('share', None)

    def member(self):
        return self.name == 'owner' or self.share()['member'] == 2

    def describe(self):
        share, untold = self.share(), 'untold' in self.cloud.faults
        gate = None if untold else 'gate-of-partner'
        return {'requesters': [{'gate': gate, 'hasName': True, 'hasEmail': False, 'hasPhone': False}] if share['asks'] else [],
                'members': [{'gate': gate, 'status': share['member'], 'permission': 3}] if share['member'] else [],
                'requestsAllowed': True, 'isPrivate': True, 'tag': str(share['tag'])}

    def leave(self):
        share = self.share()
        share['member'] = {'leaves-no-trace': 2, 'gone-from-list': 0}.get(next(iter(self.cloud.faults), ''), 1)
        share['out'], share['tag'] = True, share['tag'] + 1

    def send(self, op, **args):
        cloud, faults, share = self.cloud, self.cloud.faults, self.share()
        if op == 'sync':
            return {}
        if op == 'askChapter':
            cloud.share = {'tag': 1, 'asks': False, 'member': 0, 'out': False, 'removed': False}
            cloud.records.clear()
            cloud.commit('owner', [(args['word'], 'Synthetic words', None)])
            return self.describe() | {'chapter': CHAPTER, 'url': 'https://example.invalid/1'}
        if op == 'askList':
            return self.describe()
        if op == 'askRequest':
            share['asks'] = True
            return {'whole': 0, 'share': 0}
        if op == 'askHold':
            cloud.held_share, cloud.held_people = share['tag'], (share['asks'], bool(share['member']))
            return {}
        if op == 'askTouch':
            share['tag'] += 1
            return {}
        if op == 'askMixed':
            assert args['person'] == ('untold' if 'untold' in faults else 'gate-of-partner'), args
            if not cloud.held_people[0 if args['answer'] == 'approve' else 1]:
                raise lab.LabError(f'{self.name} askMixed: refused: not the one the command names')
            record = cloud.records[args['gate']]
            stale_share, stale_record = cloud.held_share != share['tag'], self.held[args['tag']] != record['tag']
            if 'no-mixed' in faults:
                return {'request': {'saved': {}, 'whole': 12}}
            do_share, do_record = not (stale_share or stale_record), not (stale_share or stale_record)
            if 'halves-apart' in faults:
                do_share, do_record = not stale_share, not stale_record
            if 'share-tag-ignored' in faults:
                do_share = do_record = not stale_record
            if 'quiet-half' in faults:
                do_share = not stale_share
            if do_share:
                share |= {'tag': share['tag'] + 1, 'asks': False, 'member': 1 if args['answer'] == 'approve' else 0,
                          'removed': args['answer'] == 'remove', 'out': args['answer'] == 'remove'}
            if do_record:
                cloud.commit(self.name, [(args['gate'], args['value'], None)], force=True)
            quiet = 'quiet-half' in faults and stale_record
            codes = {'cloudkit.zoneshare': 0 if do_share and not quiet else 14 if stale_share else 22,
                     args['gate']: 0 if do_record else 14 if stale_record else 22}
            return {'request': {'saved': codes, 'whole': 0 if not any(codes.values()) else 2}}
        if op == 'askAnswer':
            share |= {'asks': False, 'member': 1, 'tag': share['tag'] + 1}
            return self.describe()
        if op == 'askOpen':
            known = share['member'] and not ('no-way-back' in faults and share['out'])
            if share['removed'] and 'removed-comes-back' in faults:
                known, share['member'] = True, 1
            if not known:
                return {'lookedAt': 11}
            out = {'lookedAt': 0, 'status': share['member']}
            if args.get('accept') in ('true', 'invited'):
                share['member'], out['accepted'] = 2, 0
            return out
        if op == 'askAccess':
            if not self.member():
                return {'listed': False}
            return {'listed': True, 'readCode': 0, 'records': sorted(cloud.records)}
        if op == 'gateLeave':
            self.leave()
            if 'leaves-no-trace' in faults:
                share['member'] = 2
                cloud.shut = True
            return {}
        if op == 'gateLeaveWhile':
            return self.leave_while(args)
        if op == 'gateRead' and not self.member():
            raise lab.LabError(f'{self.name} gateRead: <CKError 0x1: "Zone Not Found" (26/2036)>')
        if op == 'gateSave' and not self.member() and 'zero-over-refusals' in faults:
            # As iCloud answered on 12-30.
            if 'photo-lands-all-the-same' in faults:
                cloud.commit(self.name, self.content(args), force=True)
            said = {args['gate']: 22} | ({} if 'one-answer-missing' in faults else {args['photo']: 26})
            return {'request': {'saved': said, 'whole': 0}, 'tries': [{}]}
        if op == 'gateSave' and not self.member() and 'uploads-from-outside' not in faults:
            return {'request': {'saved': {}, 'whole': 4 if 'offline-outside' in faults else 26}, 'tries': [{}]}
        if op == 'gateSave' and args.get('tag') == 'old' and share['out'] and 'old-tag-after-return' in faults:
            return self.save_now({**args, 'force': 'true'})
        return super().send(op, **args)

    def leave_while(self, args):
        cloud, faults = self.cloud, self.cloud.faults
        saves = self.content(args) + [(args['gate'], args['value'], self.held[args['tag']])]
        travel = 4500 if 'zero-over-refusals' in faults else 700
        act, left = (args['actAfter'], int(args['actAfter']) + travel), (args['leaveAfter'], int(args['leaveAfter']) + 250)
        answer = {'saved': {name: 26 for name, *_ in saves}, 'whole': 0} if travel > 700 else {'saved': {}, 'whole': 26}
        if act[1] < left[1] or 'always-lands' in faults:
            answer = cloud.commit(self.name, saves)
        elif 'half-upload' in faults:
            cloud.commit(self.name, saves[:1])
        elif 'lands-later' in faults:
            cloud.asleep.append((self.name, saves[:1]))
            cloud.faults.add('lands-late')
        self.leave()
        return {'act': answer | {'started': int(act[0]), 'ended': act[1] + 50},
                'left': {'code': 0, 'started': int(left[0]), 'ended': left[1]}}


class FriendCasesTests(unittest.TestCase):
    leave, approve, caption, settings = lab.FRIEND_CASES

    def run_with(self, kind, *faults, broken=None, app=CaseApp):
        cloud = FakeICloud(faults)
        cloud.late = False
        now = [0.0]

        def sleep(seconds):
            now[0] += seconds
            if seconds >= lab.FriendGateScenario.late_wait:
                cloud.late = True
        scenario = kind(app('owner', cloud), app('partner', cloud), 'partner@example.invalid', run_id='test',
                        clock=lambda: now[0], sleep=sleep)
        if broken:
            broken(scenario)
        report = scenario.run()
        return report, {s.name: s for s in report.steps}, report.notes[0]

    def green(self, kind, *faults, **more):
        report, steps, verdict = self.run_with(kind, *faults, **more)
        self.assertEqual([(s.name, s.detail) for s in report.steps if s.status != 'passed'], [], faults)
        self.assertTrue(verdict.startswith('FACTS ALL HOLD'), verdict)
        return steps

    def expect(self, kind, fault, verdict, step, words, **more):
        _, steps, said = self.run_with(kind, *([fault] if isinstance(fault, str) else fault), **more)
        self.assertTrue(said.startswith(f'FACTS {verdict}:'), f'{fault}: {said}')
        self.assertEqual(steps[step].status, 'failed', f'{fault}: {step} {steps[step].detail}')
        self.assertIn(words, steps[step].detail, fault)

    def test_an_icloud_that_keeps_its_rules_passes(self):
        steps = self.green(self.leave)
        self.assertIn("the link says 1 and the starter's list 1", steps['leave'].detail)
        self.assertIn('never accepted: True', steps['leave'].detail)
        steps = self.green(self.approve)
        self.assertIn('told before the yes: True', steps['chapter'].detail)
        self.assertIn('told before the yes: False', self.green(self.approve, 'untold')['chapter'].detail)
        self.green(self.caption, app=DeleteApp)

    def test_leaving(self):
        self.expect(self.leave, 'leaves-no-trace', 'NOT ALL CLEAR', 'leave', 'still reads')
        self.expect(self.leave, 'no-way-back', 'NOT ALL CLEAR', 'back', 'cannot read')
        self.expect(self.leave, 'uploads-from-outside', 'NOT ALL HOLD', 'old-upload', 'after its sender had left')
        self.expect(self.leave, 'offline-outside', 'NOT ALL CLEAR', 'old-upload', 'only 0 clear')
        self.expect(self.leave, 'old-tag-after-return', 'NOT ALL HOLD', 'old-upload', 'an old tag was accepted')
        self.expect(self.leave, 'half-upload', 'NOT ALL HOLD', 'race', 'do not match')
        self.expect(self.leave, 'lands-later', 'NOT ALL HOLD', 'late', 'appeared later')
        self.expect(self.leave, 'always-lands', 'NOT ALL HOLD', 'race', 'sent after leaving was confirmed')

    def test_a_request_that_ends_with_0_although_all_of_it_was_refused(self):
        steps = self.green(self.leave, 'zero-over-refusals')
        self.assertNotIn('landed 0', steps['race'].detail)  # Found, although it turns ten times later than expected.
        self.assertNotIn('did not 0', steps['race'].detail)
        self.expect(self.leave, ('zero-over-refusals', 'photo-lands-all-the-same'), 'NOT ALL HOLD', 'old-upload',
                    'the upload of somebody who had left is there')
        self.expect(self.leave, ('zero-over-refusals', 'one-answer-missing'), 'NOT ALL CLEAR', 'old-upload', 'only 0 clear rounds')

    def test_what_counts_as_taken_and_as_refused(self):
        for request, taken, refused in (
                ({'saved': {'g': 22, 'p': 26}, 'whole': 0}, False, True),
                ({'saved': {'g': 26, 'p': 26}, 'whole': 2}, False, True),
                ({'saved': {'g': 0, 'p': 26}, 'whole': 0}, True, None),
                ({'saved': {'g': 0, 'p': 0}, 'whole': 4}, True, None),
                ({'saved': {}, 'whole': 0}, True, None),
                ({'whole': 0}, True, None),
                ({'code': 0}, True, None),
                ({'code': 26}, False, True),
                ({'saved': {}, 'whole': 26}, False, True),
                ({'saved': {}, 'whole': 4}, False, False),
                ({'saved': {}, 'whole': None}, False, False),
                ({'saved': {'p': 26}, 'whole': 0}, False, False),
                ({'saved': {'g': 22, 'p': 22}, 'whole': 0}, False, False),
                ({'saved': {'g': 26, 'p': 4}, 'whole': 0}, False, False),
                ({'saved': {'g': 14, 'p': 22}, 'whole': 0}, False, False),
                ({'saved': {'g': 26, 'p': 26}, 'whole': 4}, False, False)):
            with self.subTest(request):
                self.assertEqual(lab.taken(request), taken)
                if refused is not None:
                    self.assertEqual(lab.not_refused(request, ['g', 'p']) == '', refused)
        self.assertEqual(lab.gate_verdict({'saved': {'g': 0, 'p': 26}, 'whole': 0}, 'g', ['p']), 'half')

    def test_a_failed_read_hides_no_upload_after_leaving(self):
        answer = {'act': {'saved': {'g': 0, 'p': 0}, 'whole': 0, 'started': 900, 'ended': 1200},
                  'left': {'code': 0, 'started': 100, 'ended': 400}}

        def broken(scenario):
            send, state = scenario.owner.send, {}

            def leave_while(op, **args):
                if op != 'gateLeaveWhile' or state:
                    return scenario.partner_send(op, **args)
                state['read'] = True
                scenario.partner.leave()
                return {**answer, 'act': answer['act'] | {'saved': {args['gate']: 0, args['photo']: 0}}}

            def failing(op, **args):
                if op == 'gateRead' and state.pop('read', False):
                    state['done'] = True
                    raise lab.LabError('owner gateRead: no answer within 180 s')
                return send(op, **args)
            scenario.partner_send, scenario.partner.send, scenario.owner.send = scenario.partner.send, leave_while, failing
        self.expect(self.leave, (), 'NOT ALL HOLD', 'race', 'sent after leaving was confirmed', broken=broken)

    def test_no_return_without_having_left(self):
        def broken(scenario):
            send = scenario.partner.send

            def failing(op, **args):
                if op == 'gateLeave':
                    raise lab.LabError('partner gateLeave: no answer within 180 s')
                return send(op, **args)
            scenario.partner.send = failing
        self.expect(self.leave, (), 'NOT ALL CLEAR', 'back', 'nobody had left', broken=broken)

    def test_leaving_that_cannot_be_told_is_not_green(self):
        def broken(scenario):
            look = scenario.look
            scenario.look = lambda: look() | {'list': 2}
        self.expect(self.leave, (), 'NOT ALL CLEAR', 'leave', "still say 'in'", broken=broken)

    def person(self, does):
        """`does` runs at the third look, as a person who takes their time would."""
        def broken(scenario):
            looks = [0]

            def seen():
                looks[0] += 1
                return does(scenario) if looks[0] == 3 else None
            scenario.seen = seen
        return broken

    @contextlib.contextmanager
    def settings_files(self):
        with tempfile.TemporaryDirectory() as folder, unittest.mock.patch.multiple(
                self.settings, seen_file=Path(folder) / 'seen', click_file=Path(folder) / 'Click me.webloc'):
            yield Path(folder)

    def test_the_link_to_click_is_there_only_while_somebody_looks(self):
        found = []
        with self.settings_files() as folder:
            def look(scenario):
                found.append((plistlib.loads(scenario.click_file.read_bytes())['URL'], scenario.url))
                return 'Safari, then Moments'
            steps = self.green(self.settings, broken=self.person(look))
            self.assertEqual(found[0][0], found[0][1])
            self.assertEqual(list(folder.iterdir()), [])
            self.assertNotIn(found[0][1], steps['settings'].detail)
            with unittest.mock.patch.object(self.settings, 'click_file', folder / 'missing' / 'x.webloc'):
                self.green(self.settings, broken=self.person(lambda _: 'nothing'))

    def test_leaving_in_system_settings(self):
        leaves = self.person(lambda scenario: scenario.partner.leave())
        with self.settings_files() as folder:
            steps = self.green(self.settings, broken=leaves)
            self.assertIn('left there', steps['settings'].detail)
            self.assertIn("the link says 1 and the starter's list 1", steps['after'].detail)
            steps = self.green(self.settings, broken=self.person(lambda _: 'no such entry'))
            self.assertIn('the person saw: no such entry', steps['settings'].detail)
            self.expect(self.settings, (), 'NOT ALL CLEAR', 'settings', 'nobody left')
            self.expect(self.settings, 'uploads-from-outside', 'NOT ALL HOLD', 'after', 'accepted after its sender had left', broken=leaves)

    def test_a_moment_offline_does_not_end_the_wait(self):
        def broken(scenario):
            self.person(lambda _: 'no such entry')(scenario)
            send, asked = scenario.partner.send, [0]

            def failing(op, **args):
                if op == 'askAccess' and 'settings' in [s.name for s in scenario.report.steps]:
                    asked[0] += 1
                    if asked[0] == 2:
                        raise lab.LabError('partner askAccess: offline')
                return send(op, **args)
            scenario.partner.send = failing
        with self.settings_files() as folder:
            self.green(self.settings, broken=broken)

            def no_trace(scenario):
                self.person(lambda scenario: scenario.partner.leave())(scenario)
                look = scenario.look
                scenario.look = lambda: look() | ({'list': 2} if scenario.left else {})
            self.expect(self.settings, (), 'NOT ALL CLEAR', 'after', "still say 'in'", broken=no_trace)

            def offline_once(scenario):
                self.person(lambda scenario: scenario.partner.leave())(scenario)
                look, failed = scenario.look, []

                def failing():
                    if scenario.left and not failed:
                        failed.append(1)
                        raise lab.LabError('owner askList: offline')
                    return look()
                scenario.look = failing
            self.assertIn("the starter's list 1", self.green(self.settings, broken=offline_once)['after'].detail)

    def test_one_step(self):
        self.expect(self.approve, 'halves-apart', 'NOT ALL HOLD', 'approve-old', 'at least in part')
        self.expect(self.approve, 'share-tag-ignored', 'NOT ALL HOLD', 'approve-old', 'at least in part')
        self.expect(self.approve, 'quiet-half', 'NOT ALL HOLD', 'approve-old', 'list of people changed')
        self.expect(self.approve, 'no-mixed', 'NOT ALL CLEAR', 'approve-old', 'only 0 clear')
        self.expect(self.approve, 'no-mixed', 'NOT ALL CLEAR', 'approve', 'does not go through')
        self.expect(self.approve, 'removed-comes-back', 'NOT ALL HOLD', 'remove', 'let in somebody')

    def test_a_failed_look_hides_no_half_step(self):
        def broken(scenario):
            send, mixed = scenario.owner.send, [0]

            def failing(op, **args):
                if op == 'askMixed':
                    mixed[0] += 1
                elif op == 'gateRead' and mixed[0] == 1:
                    mixed[0] += 1
                    raise lab.LabError('owner gateRead: no answer within 180 s')
                return send(op, **args)
            scenario.owner.send = failing
        self.expect(self.approve, 'halves-apart', 'NOT ALL HOLD', 'approve-old', 'at least in part', broken=broken)

    def test_a_passing_error_is_no_broken_rule(self):
        def broken(scenario):
            send = scenario.partner.send

            def failing(op, **args):
                if op == 'askAccess' and scenario.outcome.get('approve') == 'holds' and 'remove-old' not in scenario.outcome:
                    return {'listed': True, 'readCode': 4}
                return send(op, **args)
            scenario.partner.send = failing
        self.expect(self.approve, (), 'NOT ALL CLEAR', 'remove-old', 'whether the person is still in', broken=broken)

    def test_a_step_whose_answer_is_lost_may_land_late(self):
        """After the read of the record and before the look at the list."""
        for at in ('askList', 'askHold', 'askMixed'):
            def broken(scenario):
                send, state = scenario.owner.send, {}

                def late(op, **args):
                    if op == 'askMixed' and scenario.outcome.get('approve-old') and not state:
                        if at == 'askMixed':  # Landed at once, and the lab got no answer at all.
                            state['done'] = send(op, **args)
                            raise lab.LabError('owner askMixed: no answer within 180 s')
                        cloud = scenario.owner.cloud
                        state['held'] = dict(args), scenario.owner.held['old'], cloud.held_share, cloud.held_people
                        return {'request': {'saved': {}, 'whole': 4}}
                    if op == at and 'held' in state:
                        cloud = scenario.owner.cloud
                        held, scenario.owner.held['old'], cloud.held_share, cloud.held_people = state.pop('held')
                        state['done'] = True
                        send('askMixed', **held)
                    return send(op, **args)
                scenario.owner.send = late
            _, steps, verdict = self.run_with(self.approve, broken=broken)
            self.assertFalse(verdict.startswith('FACTS NOT ALL HOLD'), f'{at}: {verdict} {steps["approve"].detail}')

    def test_a_failed_list_hides_no_changed_record(self):
        def broken(scenario):
            send, state = scenario.owner.send, {}

            def failing(op, **args):
                if op == 'askMixed' and not state:
                    state['now'] = True
                    answer = send(op, **args)
                    scenario.owner.cloud.records[args['gate']]['text'] = 'changed'
                    return answer
                if op == 'askList' and state.pop('now', False):
                    state['done'] = True
                    raise lab.LabError('owner askList: no answer within 180 s')
                return send(op, **args)
            scenario.owner.send = failing
        self.expect(self.approve, (), 'NOT ALL HOLD', 'approve-old', 'record changed', broken=broken)

    def test_a_refused_step_that_lands_before_the_approval_shows(self):
        def broken(scenario):
            step = scenario.step_approve

            def later():
                scenario.owner.cloud.records[scenario.person]['text'] = 'landed late'
                return step()
            scenario.step_approve = later
        self.expect(self.approve, (), 'NOT ALL HOLD', 'approve', 'a later read shows an older gate', broken=broken)

    def test_somebody_back_in_the_list_shows_late(self):
        def broken(scenario):
            late = scenario.step_late

            def back():
                scenario.owner.share()['member'] = 1
                return late()
            scenario.step_late = back
        self.expect(self.approve, (), 'NOT ALL HOLD', 'late', 'in the list again', broken=broken)

    def test_a_word_under_a_photo(self):
        class Loses(DeleteApp):
            """The word goes with its photo; or the photo survives a word."""
            def save_now(self, args):
                answer = super().save_now(args)
                faults, records = self.cloud.faults, self.cloud.records
                self.cloud.under = args.get('under') or getattr(self.cloud, 'under', None)
                if 'word-goes-too' in faults and 'delete' in args and args['delete'].startswith('photo'):
                    for name in [n for n in records if n.startswith('word')]:
                        records.pop(name)
                if 'photo-comes-back' in faults and 'under' in args:
                    records.setdefault(args['under'], {'text': None, 'tag': -1, 'by': self.name, 'changedBy': self.name, 'batch': 0})
                return answer
        self.expect(self.caption, 'word-goes-too', 'NOT ALL HOLD', 'race', 'cannot be read', app=Loses)
        self.expect(self.caption, 'photo-comes-back', 'NOT ALL HOLD', 'race', 'the deleted photo is there', app=Loses)
        self.expect(self.caption, 'delete-fails', 'NOT ALL CLEAR', 'controls', 'could not delete', app=DeleteApp)


class EndApp(CaseApp):
    """Chapters that end: `ended` names those whose zone was deleted."""

    clock = 0

    def send(self, op, **args):
        cloud, faults = self.cloud, self.cloud.faults
        gone = getattr(cloud, 'gone', False) or cloud.late  # The last step looks only at ended ones.
        if op == 'askChapter':
            cloud.gone = False
            cloud.stopped = threading.Event()
        elif op == 'stopThere':
            return {'there': not gone or ('comes-back' in faults and cloud.late)}
        elif op == 'stopHoldLink':
            return {'status': 0 if 'yes-never-shows' in faults else 2 if 'in-by-the-yes' in faults else 1}
        elif op == 'stopWhile':
            beside = {}
            if 'with' in args:
                beside = super().send(args['with'], **{k: v for k, v in args.items() if k not in ('at', 'with', 'stopAt')})
                away = 5000 if 'owner-too-early' in faults else 0
                beside['request'] |= {'started': args['at'] - away, 'ended': args['at'] + 500 - away}
            if 'stop-fails' in faults:
                return {'stop': {'code': 4, 'started': args['stopAt'], 'ended': args['stopAt'] + 400}, 'with': beside}
            cloud.stopped.wait(0.05)
            cloud.gone, cloud.ended_at = True, args['stopAt'] + 400
            return {'stop': {'code': 0, 'started': args['stopAt'], 'ended': cloud.ended_at}, 'with': beside}
        elif op == 'stopAccept':
            if gone and 'at' not in args:
                return {'code': 0 if 'old-link-lets-in' in faults else 26, 'started': 0, 'ended': 1}
            late = 10_000 if 'accepts-after-the-end' in faults else 0
            cloud.stopped.set()
            return {'code': 0, 'started': args['at'] + late, 'ended': args['at'] + late + 500}
        elif gone:
            if op == 'askAccess':
                return {'listed': 'member-stays' in faults, 'readCode': 26}
            if op == 'askOpen':
                return {'lookedAt': 11}
            if op == 'askMixed':
                back = 'old-approval-lands' in faults or 'old-approval-lands-late' in faults and cloud.late
                return {'request': {'saved': {'cloudkit.zoneshare': 0 if back else 26, args['gate']: 0 if back else 26}, 'whole': 0 if back else 2}}
            if op in ('askAnswer', 'askList', 'gateRead'):
                raise lab.LabError(f'{self.name} {op}: refused: <CKError code: "text left out" (26/0)>')
            if op == 'gateSave':
                if 'offline-after' in faults:
                    return {'request': {'saved': {}, 'whole': 4}}
                if 'writes-after-the-end' in faults:
                    return {'request': {'saved': {args['word']: 0}, 'whole': 0}}
                if 'zero-over-refusals' in faults:
                    return {'request': {'saved': {args[k]: 26 for k in ('gate', 'word', 'photo') if k in args}, 'whole': 0}}
                return {'request': {'saved': {}, 'whole': 26}}
        elif op == 'gateSave' and 'at' in args:
            if 'member-offline' in faults:
                cloud.stopped.set()
                return {'request': {'saved': {}, 'whole': 4, 'started': args['at'], 'ended': args['at'] + 900}}
            answer = super().send(op, **{k: v for k, v in args.items() if k != 'at'})
            answer['request'] |= {'started': args['at'], 'ended': args['at'] + 900}
            cloud.stopped.set()
            return answer
        return super().send(op, **args)


class ManyApp(FakeApp):
    def wake(self, forced=False):
        """A given-up request that was still on its way."""
        saves, self.cloud.on_its_way = getattr(self.cloud, 'on_its_way', None), None
        if saves:
            with self.cloud.lock:
                if forced:
                    saves[-1] = (*saves[-1][:2], self.cloud.records[saves[-1][0]]['tag'])
                self.cloud.commit('partner', saves)

    def send(self, op, *, wait=None, **args):
        cloud, faults = self.cloud, self.cloud.faults
        if op == 'manyRead':
            if 'read-fails' in faults:
                raise lab.LabError('owner manyRead: offline')
            texts = {name: record['text'] for name, record in cloud.records.items()}
            return {'texts': texts, 'pages': 1, 'started': 0, 'listed': 500, 'ended': 9000,
                    'pictures': {name: 'other bytes' if 'wrong-bytes' in faults else 'h' + name for name in texts
                                 if name.startswith(args['prefix'] + '-photo-')}}
        if op != 'manySave':
            if op == 'gateRead':
                self.wake()
            answer = super().send(op, **args)
            if op == 'gateSave':
                if getattr(cloud, 'cut_off', False):
                    raise lab.LabError(f'{self.name} gateSave: offline')
                if 'lands-after-the-change' in faults:
                    self.wake(forced=True)
                answer['request'] |= {'started': 100, 'ended': 300} if 'never-beside' not in faults else {'started': 90_000, 'ended': 90_300}
            return answer
        with cloud.lock:
            names = [f"{args['prefix']}-{kind}-{index}" for index in range(args['count']) for kind in ('photo', 'word')]
            hashes = {name: 'h' + name for name in names if '-photo-' in name}
            saves = [(name, 'Synthetic words', None) for name in names]
            gate = (args['gate'], args['value'], self.held[args['tag']])
            times = {'started': 0, 'ended': 20_000}
            if 'sixty-too-large' in faults and args['count'] == 60:
                return {'request': {'saved': {}, 'whole': 27, **times}, 'hashes': hashes, 'bytes': 36_000_000}
            if 'zero-over-refusals' in faults:
                return {'request': {'saved': dict.fromkeys([*names, args['gate']], 26), 'whole': 0, **times}, 'hashes': hashes, 'bytes': 1}
            if 'refused-as-old' in faults:
                return {'request': {'saved': {args['gate']: 14}, 'whole': 2, **times}, 'hashes': hashes, 'bytes': 1}
            if 'only-the-record-refused' in faults and args['count'] == 30 and not getattr(cloud, 'once', False):
                cloud.once = True
                cloud.commit(self.name, saves)
                return {'request': {'saved': dict.fromkeys(names, 0) | {args['gate']: 14}, 'whole': 2, **times}, 'hashes': hashes, 'bytes': 1}
            if {'half-answer-then-offline', 'mixed-answer-then-offline'} & set(faults) and args['count'] == 30:
                cloud.cut_off = True
                refused = 14 if 'mixed-answer-then-offline' in faults else 22
                return {'request': {'saved': {names[0]: 0, names[1]: refused}, 'whole': 2, **times}, 'hashes': hashes, 'bytes': 1}
            if 'cancelAfter' in args and 'offline' in faults:
                return {'request': {'saved': {}, 'whole': 4, **times}, 'hashes': hashes, 'bytes': 1}
            if 'cancelAfter' in args and {'lands-after-giving-up', 'lands-after-the-change'} & set(faults):
                cloud.on_its_way = saves + [gate]
                return {'request': {'saved': {}, 'whole': 20, **times}, 'hashes': hashes, 'bytes': 1}
            if args.get('cancelAfter', 9999) < 2000:
                return {'request': {'saved': {}, 'whole': 20, **times}, 'hashes': hashes, 'bytes': 1}
            if 'half-of-many' in faults and args['count'] > 1:
                saves = saves[:5]
            answer = cloud.commit(self.name, saves + [gate])
            if 'cancelAfter' in args:
                answer = {'saved': {}, 'whole': 20}
            return {'request': answer | times, 'hashes': hashes, 'bytes': args['count'] * 600_000}


class FriendEndsTests(unittest.TestCase):
    stop, many = lab.FRIEND_ENDS
    run_with, green, expect = FriendCasesTests.run_with, FriendCasesTests.green, FriendCasesTests.expect

    def test_ending(self):
        steps = self.green(self.stop, app=EndApp)
        self.assertIn('3 close rounds of 3', steps['approval'].detail)
        self.assertIn('9 ended chapters', steps['late'].detail)
        self.green(self.stop, 'zero-over-refusals', app=EndApp)
        # Measured 12-30: whoever asked is in with the yes itself.
        steps = self.green(self.stop, 'in-by-the-yes', app=EndApp)
        self.assertIn('does not exist by request', steps['joining'].detail)
        self.assertIn('6 ended chapters', steps['late'].detail)
        for fault, verdict, step, words in (
                ('writes-after-the-end', 'NOT ALL HOLD', 'posts', 'accepted after the end'),
                ('old-link-lets-in', 'NOT ALL HOLD', 'joining', 'accepting with the held link: accepted after the end'),
                ('accepts-after-the-end', 'NOT ALL HOLD', 'joining', 'sent after the end was confirmed'),
                ('member-stays', 'NOT ALL HOLD', 'posts', 'the member still reads'),
                ('old-approval-lands', 'NOT ALL HOLD', 'approval', 'the held approval: accepted after the end'),
                ('old-approval-lands-late', 'NOT ALL HOLD', 'late', 'the held approval: accepted after the end'),
                ('member-offline', 'NOT ALL CLEAR', 'posts', "the member's photo: request 4, records []"),
                ('owner-too-early', 'NOT ALL CLEAR', 'posts', 'the two never met'),
                ('yes-never-shows', 'NOT ALL CLEAR', 'joining', 'the link does not show the yes: 0'),
                ('comes-back', 'NOT ALL HOLD', 'late', 'is there again'),
                ('offline-after', 'NOT ALL CLEAR', 'posts', "held upload: request 4, records []"),
                ('stop-fails', 'NOT ALL CLEAR', 'posts', 'ending the chapter: 4')):
            with self.subTest(fault):
                self.expect(self.stop, fault, verdict, step, words, app=EndApp)

    def test_many_at_once(self):
        steps = self.green(self.many, app=ManyApp)
        self.assertIn('60 (36 MB): sent in 20 s', steps['sizes'].detail)
        self.assertIn('4 given up of 4, landed all the same: 2', steps['given-up'].detail)
        self.green(self.many, 'lands-after-giving-up', app=ManyApp)
        self.assertIn('60 (36 MB): TOO LARGE', self.green(self.many, 'sixty-too-large', app=ManyApp)['sizes'].detail)
        for fault, verdict, step, words in (
                ('half-of-many', 'NOT ALL HOLD', 'sizes', 'only 5 of 60 records'),
                ('half-answer-then-offline', 'NOT ALL HOLD', 'sizes', 'a part of the request was saved'),
                ('mixed-answer-then-offline', 'NOT ALL HOLD', 'sizes', 'a part of the request was saved'),
                ('only-the-record-refused', 'NOT ALL HOLD', 'sizes', 'a part of the request was saved'),
                ('lands-after-the-change', 'NOT ALL HOLD', 'given-up', 'the old request was taken after'),
                ('refused-as-old', 'NOT ALL CLEAR', 'sizes', "no yes and no \"too large\" (['14'])"),
                ('zero-over-refusals', 'NOT ALL CLEAR', 'sizes', "no yes and no \"too large\" (['0', '26'])"),
                ('offline', 'NOT ALL CLEAR', 'given-up', 'fewer than two were given up'),
                ('never-beside', 'NOT ALL CLEAR', 'beside', 'no word was under way beside them'),
                ('wrong-bytes', 'NOT ALL HOLD', 'sizes', '1 picture(s) without the right bytes'),
                ('read-fails', 'NOT ALL CLEAR', 'sizes', 'the read failed')):
            with self.subTest(fault):
                self.expect(self.many, fault, verdict, step, words, app=ManyApp)


class AskedApp(CaseApp):
    """The friend asks, is approved, and only then is in."""

    def send(self, op, **args):
        if op == 'askList' and 'never-asks' in self.cloud.faults:
            return self.describe()
        if op == 'askOpen' and 'approved-stays-out' in self.cloud.faults:
            return {'lookedAt': 33}
        if op in ('gateChapter', 'gateInvite', 'gateJoin'):
            raise AssertionError('no invitation is used')
        if op == 'askRequest' and self.share()['member']:
            return {'whole': 0, 'share': 0}  # Still on the list: the owner is not asked again.
        if op == 'askRequest' and 'never-asks' in self.cloud.faults:
            return {'whole': 2, 'share': 15}
        return super().send(op, **args)


class JoiningTests(unittest.TestCase):
    run_with, green = FriendCasesTests.run_with, FriendCasesTests.green

    @staticmethod
    def ask(scenario):
        scenario.joins = 'ask'

    def test_the_friend_can_come_in_by_asking(self):
        steps = self.green(lab.FriendGateScenario, app=AskedApp, broken=self.ask)
        self.assertEqual(steps['chapter'].detail, 'each made its own gate')

    def test_who_does_not_get_in_is_unclear_not_a_fault(self):
        for fault, words in (('never-asks', 'the owner sees no request to join (iCloud took it: False)'),
                             ('approved-stays-out', 'the approved friend does not get in: 33/None')):
            with self.subTest(fault):
                _, steps, verdict = self.run_with(lab.FriendGateScenario, fault, app=AskedApp, broken=self.ask)
                self.assertTrue(verdict.startswith('FACTS NOT ALL CLEAR'), verdict)
                self.assertIn(words, steps['chapter'].detail)

    def test_a_friend_whose_chapter_never_shows_is_unclear(self):
        class Lost(AskedApp):
            def send(self, op, **args):
                out = super().send(op, **args)
                return out | {'zoneFound': False} if op == 'askOpen' and out.get('accepted') == 0 else out
        _, steps, verdict = self.run_with(lab.FriendGateScenario, app=Lost, broken=self.ask)
        self.assertTrue(verdict.startswith('FACTS NOT ALL CLEAR'), verdict)
        self.assertIn('not among the shared ones', steps['chapter'].detail)

    def test_a_refused_invitation_says_what_icloud_knew(self):
        class Refused(FakeApp):
            def send(self, op, **args):
                if op == 'gateJoin':
                    raise lab.LabError('partner gateJoin: <CKError 0x1: "Participant May Need Verification" (33/8013)>')
                out = super().send(op, **args)
                return out | {'known': False, 'matched': False} if op == 'gateChapter' else out
        _, steps, _ = self.run_with(lab.FriendGateScenario, app=Refused)
        self.assertIn('(33/8013)', steps['chapter'].detail)
        self.assertIn('found an account: False, the saved share names one: False', steps['chapter'].detail)

    def test_the_chosen_order_reaches_the_app(self):
        seen = []

        class Noting(LinkApp):
            def send(self, op, **args):
                if op == 'askChapter':
                    seen.append(args['order'])
                return super().send(op, **args)

        def choose(scenario):
            scenario.requests_order = 'saved'
        cloud = LinkCloud(())
        scenario = lab.FriendLinkScenario(Noting('owner', cloud), Noting('partner', cloud), 'partner@example.invalid', run_id='test')
        choose(scenario)
        scenario.make(requests=True)
        self.assertEqual(seen, ['saved'])

    def test_a_crash_names_the_last_step(self):
        with tempfile.TemporaryDirectory() as temp:
            now = [0.0]

            def sleep(_):
                now[0] += 1
            device = lab.Device('owner', Path(temp), poll=1, clock=lambda: now[0], sleep=sleep)
            step = Path(temp) / 'last-step.txt'
            step.write_text('of an earlier crash')

            def gone():
                if step.exists():
                    self.assertNotIn('earlier', step.read_text())
                step.write_text('allowsAccessRequests = true')
                return True
            device.gone = gone
            with self.assertRaises(lab.LabError) as caught:
                device.send('askChapter')
            self.assertIn('its last step: allowsAccessRequests = true', str(caught.exception))
            device.reset()
            self.assertEqual(device.last_step(), '')


if __name__ == '__main__':
    unittest.main()
