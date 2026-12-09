from pathlib import Path
import importlib.util
import os
import re
import subprocess
import tempfile
import textwrap
import unittest
from unittest import mock
from datetime import datetime, timedelta, timezone

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('main_batch_gate', ROOT / 'scripts' / 'main_batch_gate.py')
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)
UI = (ROOT / '.github/workflows/ui-tests.yml').read_text()
MAC = (ROOT / '.github/workflows/macos.yml').read_text()
REPLICA = (ROOT / 'macos/Sources/Moments/Library/PhotoReplica.swift').read_text()
risk_spec = importlib.util.spec_from_file_location('check_high_risk', ROOT / 'scripts' / 'check_high_risk.py')
risk = importlib.util.module_from_spec(risk_spec)
risk_spec.loader.exec_module(risk)


def step_script(text, name):
    lines = text.splitlines()
    i = next(n for n, l in enumerate(lines) if l.strip() == f'- name: {name}')
    i = next(n for n in range(i, len(lines)) if lines[n].strip() == 'run: |')
    indent = len(lines[i]) - len(lines[i].lstrip())
    body = []
    for line in lines[i + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        body.append(line)
    return textwrap.dedent('\n'.join(body))


def choose(files, contents=None, base_files=None, script_body=None, event='pull_request', extra_env=None):
    """Run the workflow's own "Choose the UI tests" step on a throwaway
    repository whose pull request changes `files` (it runs the repository's
    scripts/check_high_risk.py, copied in, or `script_body`)."""
    def write(p, body):
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(body) if isinstance(body, bytes) else p.write_text(body)
    with tempfile.TemporaryDirectory() as tmp:
        git = lambda *a: subprocess.run(['git', '-C', tmp, *a], check=True, capture_output=True, text=True).stdout.strip()
        git('init', '-q'); git('config', 'user.email', 't@example.invalid'); git('config', 'user.name', 't')
        script = 'scripts/check_high_risk.py'
        for path, body in {**(base_files or {'README.txt': 'x'}),
                           script: script_body or (ROOT / script).read_text()}.items():
            write(Path(tmp, path), body)
        git('add', '-A'); git('commit', '-qm', 'base'); base = git('rev-parse', 'HEAD')
        for f in files:
            write(Path(tmp, f), (contents or {}).get(f, 'changed\n'))
        git('add', '-A'); git('commit', '-qm', 'head'); head = git('rev-parse', 'HEAD')
        out = Path(tmp, 'out.txt')
        env = dict(os.environ, GITHUB_EVENT_NAME=event, BASE_SHA=base, HEAD_SHA=head,
                   ONLY_TESTING='', GITHUB_OUTPUT=str(out), **(extra_env or {}))
        subprocess.run(['bash', '-c', step_script(UI, 'Choose the UI tests')], cwd=tmp, env=env,
                       check=True, capture_output=True, text=True)
        return dict(l.split('=', 1) for l in out.read_text().splitlines())['mode']


class GateDecision(unittest.TestCase):
    def test_three_merges_start_a_batch(self):
        self.assertFalse(gate.is_due(2, 0.5))
        self.assertTrue(gate.is_due(3, 0.0))

    def test_a_single_merge_waits_at_most_three_hours(self):
        self.assertFalse(gate.is_due(1, 2.9))
        self.assertTrue(gate.is_due(1, 3.0))

    def test_force_needs_something_to_check(self):
        self.assertFalse(gate.is_due(0, 10.0, force=True))
        self.assertTrue(gate.is_due(1, 0.0, force=True))

    def test_each_workflow_follows_its_own_pull_request_filter(self):
        mac = gate.ci_paths('macos.yml')
        ui = gate.ci_paths('ui-tests.yml')
        self.assertFalse(gate.triggers(['AGENTS.md', 'docs/a.txt'], *mac))
        self.assertTrue(gate.triggers(['AGENTS.md', 'macos/Sources/Moments/Models.swift'], *mac))
        self.assertFalse(gate.triggers(['scripts/page_probe_summary.py', 'src/app.js'], *ui))
        self.assertTrue(gate.triggers(['macos/Sources/Moments/Models.swift'], *ui))

    def test_batch_result(self):
        run = lambda status, conclusion, name='macOS': dict(status=status, conclusion=conclusion, name=name)
        self.assertIsNone(gate.batch_result([run('completed', 'success'), run('in_progress', None)]))
        self.assertEqual(gate.batch_result([run('completed', 'success'), run('completed', 'skipped')])[0], 'success')
        state, desc = gate.batch_result([run('completed', 'success'), run('completed', 'failure', 'macOS UI tests')])
        self.assertEqual(state, 'failure'); self.assertIn('macOS UI tests failure', desc)

    def test_a_failed_daily_check_says_so(self):
        # With run-name set, a run's `name` is its title too (seen on GitHub).
        daily = dict(status='completed', conclusion='failure', name='Daily check on macos-15: macOS UI tests',
                     display_title='Daily check on macos-15: macOS UI tests')
        regular = dict(status='completed', conclusion='success', name='macOS UI tests', display_title='macOS UI tests')
        state, desc = gate.batch_result([regular, daily], ['ui-tests.yml'])
        self.assertEqual((state, desc), ('failure', 'Mac batch (ui-tests.yml): macOS UI tests on macos-15 failure'))
        state, desc = gate.batch_result([regular, dict(daily, conclusion='success')], ['ui-tests.yml'])
        self.assertEqual((state, desc), ('success', 'Mac batch (ui-tests.yml) and daily check on macos-15 passed'))

    def test_four_failed_runs_all_fit_the_status(self):
        # GitHub keeps 140 characters of a status: every failed run, the
        # last daily one included, has to be in them.
        runs = []
        for name in ('macOS', 'macOS UI tests'):
            runs.append(dict(status='completed', conclusion='failure', name=name, display_title=name))
            title = f'Daily check on macos-15: {name}'
            runs.append(dict(status='completed', conclusion='failure', name=title, display_title=title))
        state, desc = gate.batch_result(runs, ['macos.yml', 'ui-tests.yml'])
        self.assertEqual(state, 'failure')
        self.assertLessEqual(len(desc), 140, desc)
        self.assertTrue(desc.endswith(', macOS UI tests on macos-15 failure'), desc)

    def test_three_failed_runs_and_a_daily_one_fit_the_status(self):
        runs = [dict(status='completed', conclusion='failure', name=name, display_title=name)
                for name in ('macOS', 'macOS UI tests', 'iPhone')]
        title = 'Daily check on macos-15: macOS UI tests'
        runs.append(dict(status='completed', conclusion='failure', name=title, display_title=title))
        state, desc = gate.batch_result(runs, list(gate.WORKFLOWS))
        self.assertLessEqual(len(desc), 140, desc)
        self.assertTrue(desc.endswith(', macOS UI tests on macos-15 failure'), desc)

    def test_a_batch_of_iphone_merges_starts_only_ios(self):
        files = ['scripts/ios_ci.py']
        hit = [w for w, (kind, pats) in {w: gate.ci_paths(w) for w in gate.WORKFLOWS}.items() if gate.triggers(files, kind, pats)]
        self.assertEqual(hit, ['ios.yml'])
        self.assertEqual(gate.WORKFLOWS['ios.yml'], ['-f', 'suite=check'])
        self.assertNotIn('ios.yml', gate.DAILY)

    def test_the_daily_runs_are_told_apart_by_their_title(self):
        self.assertTrue(gate.is_daily(dict(display_title='Daily check on macos-15: macOS')))
        self.assertFalse(gate.is_daily(dict(display_title='macOS')))
        self.assertFalse(gate.is_daily(dict(name='macOS')))
        self.assertEqual(gate.daily_workflows('Mac batch started for 3 merge(s): macos.yml, ui-tests.yml'), [])
        self.assertEqual(gate.daily_workflows('Mac batch started for 3 merge(s): macos.yml, ui-tests.yml; '
                                              'daily check on macos-15: ui-tests.yml'), ['ui-tests.yml'])


class FakeHub:
    """main() against a scripted GitHub: commits newest first, each with
    files, an optional batch status, and the batch runs found."""

    def __init__(self, commits, runs=(), fail_dispatch=None, created='2026-12-03T00:00:00Z', daily_due=(),
                 fail_daily=None):
        self.commits, self.runs, self.calls, self.descriptions, self.urls = commits, list(runs), [], [], []
        self.fail_dispatch, self.fail_daily, self.created = fail_dispatch, fail_daily, created
        self.due = set(daily_due)

    def api(self, path):
        if path.startswith('commits?'):
            return [dict(sha=c['sha'], commit=dict(message=c['sha'], committer=dict(date=c.get('date', '2026-12-03T00:00:00Z'))))
                    for c in self.commits]
        sha = path.split('/')[1]
        c = next(c for c in self.commits if c['sha'] == sha)
        if '/statuses' in path:
            if not c.get('status'):
                return []
            started = dict(context='batch-checks', state='pending', created_at=self.created,
                           description=c.get('started', 'Mac batch started: macos.yml'))
            if c['status'] == 'pending':
                return [started]
            # A closed batch: its closing status is newer than the runs.
            return [dict(context='batch-checks', state=c['status'], created_at='2099-12-31T00:00:00Z',
                         description=c.get('desc', 'Mac batch (macos.yml) passed')), started]
        return dict(files=[dict(filename=f) for f in c['files']])

    def status(self, sha, state, desc, url=None):
        self.calls.append(('status', sha, state))
        self.descriptions.append(desc)
        self.urls.append(url)

    def dispatch(self, workflow, extra):
        daily = 'daily_check=true' in extra
        self.calls.append(('dispatch', workflow, 'daily') if daily else ('dispatch', workflow))
        if workflow == (self.fail_daily if daily else self.fail_dispatch):
            raise subprocess.CalledProcessError(1, 'gh', stderr='HTTP 500')

    def batch_runs(self, since, workflows, daily=()):
        return [r for r in self.runs if r.get('workflow', 'macos.yml') in (daily if gate.is_daily(r) else workflows)
                and r.get('created_at', '2026-12-03T00:00:01Z') >= since]

    def daily_due(self, workflow):
        if workflow == 'unreadable':
            raise subprocess.CalledProcessError(1, 'gh', stderr='HTTP 502')
        return workflow in self.due


APP = 'macos/Sources/Moments/Models.swift'


def minutes_ago(n):
    return (datetime.now(timezone.utc) - timedelta(minutes=n)).strftime('%Y-%m-%dT%H:%M:%SZ')


class GateRun(unittest.TestCase):
    def run_gate(self, hub, *args):
        return gate.main(list(args), hub=hub)

    def test_counts_back_to_the_last_batch_and_starts_both(self):
        hub = FakeHub([dict(sha='c3', files=[APP]), dict(sha='c2', files=[APP]), dict(sha='c1', files=[APP]),
                       dict(sha='c0', files=[APP], status='success')])
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [('status', 'c3', 'pending'), ('dispatch', 'macos.yml'), ('dispatch', 'ui-tests.yml'), ('dispatch', 'ios.yml')])

    def test_two_recent_merges_wait(self):
        hub = FakeHub([dict(sha='c2', files=[APP], date='2099-01-01T00:00:00Z'),
                       dict(sha='c1', files=[APP], date='2099-01-01T00:00:00Z'),
                       dict(sha='c0', files=[APP], status='success')])
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [])

    def test_docs_only_merges_start_nothing(self):
        hub = FakeHub([dict(sha='c3', files=['AGENTS.md']), dict(sha='c2', files=['docs/x.txt']),
                       dict(sha='c1', files=['README.md']), dict(sha='c0', files=[APP], status='success')])
        self.assertEqual(self.run_gate(hub, '--force'), 0)
        self.assertEqual(hub.calls, [])

    def test_ui_suite_only_for_its_own_paths(self):
        hub = FakeHub([dict(sha='c2', files=['scripts/check_localization.py']), dict(sha='c1', files=['src/a.js']),
                       dict(sha='c0', files=[APP], status='success')])
        self.run_gate(hub, '--force')
        self.assertEqual([c for c in hub.calls if c[0] == 'dispatch'], [('dispatch', 'macos.yml')])

    def test_one_batch_at_a_time(self):
        hub = FakeHub([dict(sha='c2', files=[APP]), dict(sha='c1', files=[APP]), dict(sha='c0', files=[APP]),
                       dict(sha='b', files=[APP], status='pending')],
                      runs=[dict(status='in_progress', conclusion=None, name='macOS', html_url='u')])
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [])

    def test_a_red_batch_is_marked_and_fails_the_job(self):
        hub = FakeHub([dict(sha='b', files=[APP], status='pending')],
                      runs=[dict(status='completed', conclusion='failure', name='macOS', html_url='u')])
        self.assertEqual(self.run_gate(hub), 1)
        self.assertEqual(hub.calls, [('status', 'b', 'failure')])

    def test_an_errored_start_is_not_a_batch(self):
        hub = FakeHub([dict(sha='c1', files=[APP], status='error'), dict(sha='c0', files=[APP], status='success')])
        self.run_gate(hub, '--force')
        self.assertIn(('dispatch', 'macos.yml'), hub.calls)


    def test_a_red_batch_rerun_green_turns_green(self):
        hub = FakeHub([dict(sha='b', files=[APP], status='failure', desc='Mac batch (macos.yml): macOS failure')],
                      runs=[dict(status='completed', conclusion='success', name='macOS', html_url='u')])
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [('status', 'b', 'success')])

    def test_a_red_batch_still_red_fails_without_a_new_status(self):
        hub = FakeHub([dict(sha='b', files=[APP], status='failure', desc='Mac batch (macos.yml): macOS failure')],
                      runs=[dict(status='completed', conclusion='failure', name='macOS', html_url='u')])
        self.assertEqual(self.run_gate(hub), 1)
        self.assertEqual(hub.calls, [])

    def test_waits_for_every_workflow_the_batch_started(self):
        hub = FakeHub([dict(sha='b', files=[APP], status='pending', started='Mac batch started: macos.yml, ui-tests.yml')],
                      runs=[dict(status='completed', conclusion='success', name='macOS', html_url='u',
                                 created_at=minutes_ago(5))],
                      created=minutes_ago(10))
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [])

    def test_a_batch_whose_runs_never_appear_becomes_an_error(self):
        hub = FakeHub([dict(sha='b', files=[APP], status='pending')])
        self.assertEqual(self.run_gate(hub), 1)
        self.assertEqual(hub.calls, [('status', 'b', 'error')])

    def test_once_a_day_a_batch_also_starts_the_daily_check(self):
        hub = FakeHub([dict(sha='c3', files=[APP]), dict(sha='c2', files=[APP]), dict(sha='c1', files=[APP]),
                       dict(sha='c0', files=[APP], status='success')], daily_due=['macos.yml', 'ui-tests.yml'])
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [('status', 'c3', 'pending'), ('dispatch', 'macos.yml'), ('dispatch', 'ui-tests.yml'), ('dispatch', 'ios.yml'),
                                     ('dispatch', 'macos.yml', 'daily'), ('dispatch', 'ui-tests.yml', 'daily')])
        self.assertIn('; daily check on macos-15: macos.yml, ui-tests.yml', hub.descriptions[0])

    def test_the_batch_starts_both_daily_checks(self):
        # macos.yml joined once every unit test passed on macOS 15 (#351).
        self.assertEqual(sorted(gate.DAILY_STARTED), ['macos.yml', 'ui-tests.yml'])

    def test_a_failed_look_at_the_daily_runs_starts_the_batch_without_it(self):
        hub = FakeHub([dict(sha='c3', files=[APP]), dict(sha='c2', files=[APP]), dict(sha='c1', files=[APP]),
                       dict(sha='c0', files=[APP], status='success')])
        hub.daily_due = lambda workflow: FakeHub.daily_due(hub, 'unreadable')
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [('status', 'c3', 'pending'), ('dispatch', 'macos.yml'), ('dispatch', 'ui-tests.yml'), ('dispatch', 'ios.yml')])
        self.assertNotIn('daily check', hub.descriptions[0])

    def test_each_workflow_in_daily_started_gets_its_daily_check(self):
        hub = FakeHub([dict(sha='c3', files=[APP]), dict(sha='c2', files=[APP]), dict(sha='c1', files=[APP]),
                       dict(sha='c0', files=[APP], status='success')], daily_due=['macos.yml', 'ui-tests.yml'])
        with mock.patch.object(gate, 'DAILY_STARTED', list(gate.WORKFLOWS)):
            self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [('status', 'c3', 'pending'), ('dispatch', 'macos.yml'), ('dispatch', 'ui-tests.yml'), ('dispatch', 'ios.yml'),
                                     ('dispatch', 'macos.yml', 'daily'), ('dispatch', 'ui-tests.yml', 'daily')])

    def test_the_daily_check_follows_the_workflows_the_batch_starts(self):
        hub = FakeHub([dict(sha='c1', files=['scripts/check_localization.py']), dict(sha='c0', files=[APP], status='success')],
                      daily_due=['macos.yml', 'ui-tests.yml'])
        with mock.patch.object(gate, 'DAILY_STARTED', list(gate.WORKFLOWS)):
            self.run_gate(hub, '--force')
        self.assertEqual([c for c in hub.calls if c[0] == 'dispatch'], [('dispatch', 'macos.yml'), ('dispatch', 'macos.yml', 'daily')])

    def test_a_batch_waits_for_its_daily_runs_and_a_red_one_turns_it_red(self):
        started = 'Mac batch started for 3 merge(s): macos.yml; daily check on macos-15: macos.yml'
        regular = dict(status='completed', conclusion='success', name='macOS', html_url='u', display_title='macOS')
        daily = dict(regular, name='Daily check on macos-15: macOS', display_title='Daily check on macos-15: macOS',
                     status='in_progress', conclusion=None)
        hub = FakeHub([dict(sha='b', files=[APP], status='pending', started=started)], runs=[regular, daily])
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [])
        hub = FakeHub([dict(sha='b', files=[APP], status='pending', started=started)],
                      runs=[regular, dict(daily, status='completed', conclusion='failure', html_url='daily-url')])
        self.assertEqual(self.run_gate(hub), 1)
        self.assertEqual(hub.calls, [('status', 'b', 'failure')])
        # The status links to the run that failed.
        self.assertEqual(hub.urls, ['daily-url'])

    def test_a_batch_whose_daily_run_never_appears_closes_on_the_rest(self):
        # A daily run that could not start: the batch closes on its regular
        # runs once they are done, and does not hold up the next batch.
        started = 'Mac batch started for 3 merge(s): macos.yml; daily check on macos-15: macos.yml'
        regular = dict(status='completed', conclusion='success', name='macOS', html_url='u', display_title='macOS',
                       created_at=minutes_ago(50))
        hub = FakeHub([dict(sha='b', files=[APP], status='pending', started=started)], runs=[regular], created=minutes_ago(60))
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [('status', 'b', 'success')])
        self.assertEqual(hub.descriptions, ['Mac batch (macos.yml) passed'])
        # Not before the half hour a dispatched run has to show up.
        hub = FakeHub([dict(sha='b', files=[APP], status='pending', started=started)],
                      runs=[dict(regular, created_at=minutes_ago(5))], created=minutes_ago(10))
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [])
        # Regular runs still missing after the half hour: an error, as before.
        hub = FakeHub([dict(sha='b', files=[APP], status='pending', started=started)], created=minutes_ago(60))
        self.assertEqual(self.run_gate(hub), 1)
        self.assertEqual(hub.calls, [('status', 'b', 'error')])

    def test_a_daily_run_that_cannot_start_leaves_the_batch_running(self):
        hub = FakeHub([dict(sha='c3', files=[APP]), dict(sha='c2', files=[APP]), dict(sha='c1', files=[APP]),
                       dict(sha='c0', files=[APP], status='success')], daily_due=['macos.yml', 'ui-tests.yml'],
                      fail_daily='ui-tests.yml')
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [('status', 'c3', 'pending'), ('dispatch', 'macos.yml'), ('dispatch', 'ui-tests.yml'), ('dispatch', 'ios.yml'),
                                     ('dispatch', 'macos.yml', 'daily'), ('dispatch', 'ui-tests.yml', 'daily')])
        # The first one failing does not keep the second from starting.
        hub = FakeHub([dict(sha='c3', files=[APP]), dict(sha='c2', files=[APP]), dict(sha='c1', files=[APP]),
                       dict(sha='c0', files=[APP], status='success')], daily_due=['macos.yml', 'ui-tests.yml'],
                      fail_daily='macos.yml')
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [('status', 'c3', 'pending'), ('dispatch', 'macos.yml'), ('dispatch', 'ui-tests.yml'), ('dispatch', 'ios.yml'),
                                     ('dispatch', 'macos.yml', 'daily'), ('dispatch', 'ui-tests.yml', 'daily')])

    def test_a_red_daily_run_rerun_green_turns_the_batch_green(self):
        started = 'Mac batch started for 3 merge(s): macos.yml; daily check on macos-15: macos.yml'
        regular = dict(status='completed', conclusion='success', name='macOS', html_url='u', display_title='macOS')
        daily = dict(regular, name='Daily check on macos-15: macOS', display_title='Daily check on macos-15: macOS')
        red = 'Mac batch (macos.yml) and daily check on macos-15: macOS on macos-15 failure'
        hub = FakeHub([dict(sha='b', files=[APP], status='failure', desc=red, started=started)], runs=[regular, daily])
        self.assertEqual(self.run_gate(hub), 0)
        self.assertEqual(hub.calls, [('status', 'b', 'success')])
        self.assertEqual(hub.descriptions, ['Mac batch (macos.yml) and daily check on macos-15 passed'])

    def test_the_longest_start_fits_a_status_and_reads_back(self):
        # GitHub keeps 140 characters of a status; the closing run reads the
        # workflows back from them.
        commits = [dict(sha=f'c{n}', files=[APP]) for n in range(gate.LOOKBACK - 1, 0, -1)]
        hub = FakeHub(commits + [dict(sha='c0', files=[APP], status='success')], daily_due=list(gate.WORKFLOWS))
        # Every daily check there is: DAILY_STARTED lists them all.
        self.run_gate(hub, '--force')
        description = hub.descriptions[0]
        self.assertLessEqual(len(description), 140, description)
        self.assertEqual(gate.started_workflows(description), list(gate.WORKFLOWS))
        self.assertEqual(gate.daily_workflows(description), list(gate.DAILY))

    def test_batch_runs_reads_the_newest_regular_and_daily_run_of_each_workflow(self):
        class Hub(gate.GitHub):
            def __init__(self, pages):
                super().__init__('acme/app', True)
                self.pages = pages

            def api(self, path):
                return dict(workflow_runs=self.pages[path.split('/')[2]])

        bot, person = dict(login=gate.BOT), dict(login='someone')
        # `actor` started the run; `triggering_actor` started its latest
        # attempt, so it is whoever re-ran it.
        run = lambda n, title, actor=bot, rerun_by=None: dict(
            id=n, display_title=title, name=title, actor=actor, triggering_actor=rerun_by or actor,
            created_at=f'2026-12-05T0{n}:00:00Z')
        mac = [run(1, 'macOS'), run(2, 'macOS'), run(3, 'Daily check on macos-15: macOS'),
               run(4, 'macOS', person), run(5, 'Daily check on macos-15: macOS', person)]
        # The batch's runs, both re-run by someone: still the batch's.
        ui = [run(6, 'macOS UI tests', rerun_by=person), run(7, 'Daily check on macos-15: macOS UI tests', rerun_by=person)]
        hub = Hub({'macos.yml': mac, 'ui-tests.yml': ui})
        ids = lambda runs: sorted(r['id'] for r in runs)
        self.assertEqual(ids(hub.batch_runs('2026-12-05T00:00:00Z', ['macos.yml', 'ui-tests.yml'], ['macos.yml'])), [2, 3, 6])
        self.assertEqual(ids(hub.batch_runs('2026-12-05T00:00:00Z', ['macos.yml', 'ui-tests.yml'],
                                            ['macos.yml', 'ui-tests.yml'])), [2, 3, 6, 7])
        self.assertEqual(ids(hub.batch_runs('2026-12-05T00:00:00Z', ['macos.yml'])), [2])

    def test_daily_due_reads_the_bots_last_daily_run(self):
        class Hub(gate.GitHub):
            def __init__(self, runs):
                super().__init__('acme/app', True)
                self.runs = runs

            def api(self, path):
                return dict(workflow_runs=self.runs)

        bot = dict(login=gate.BOT)
        daily = lambda hours, **kw: dict(dict(display_title='Daily check on macos-15: macOS', actor=bot, triggering_actor=bot,
                                              created_at=(datetime.now(timezone.utc) - timedelta(hours=hours)).strftime('%Y-%m-%dT%H:%M:%SZ')), **kw)
        self.assertTrue(Hub([]).daily_due('macos.yml'))
        self.assertFalse(Hub([daily(2)]).daily_due('macos.yml'))
        self.assertTrue(Hub([daily(21)]).daily_due('macos.yml'))
        self.assertFalse(Hub([daily(30), daily(5)]).daily_due('macos.yml'))
        # A run someone started by hand, or a regular batch run, is not the daily check.
        self.assertTrue(Hub([daily(2, actor=dict(login='someone'), triggering_actor=dict(login='someone'))]).daily_due('macos.yml'))
        # The bot's daily run that someone re-ran still is.
        self.assertFalse(Hub([daily(2, triggering_actor=dict(login='someone'))]).daily_due('macos.yml'))
        self.assertTrue(Hub([daily(2, display_title='macOS')]).daily_due('macos.yml'))

    def test_a_failed_start_is_marked_as_an_error(self):
        hub = FakeHub([dict(sha='c1', files=[APP]), dict(sha='c0', files=[APP], status='success')],
                      fail_dispatch='ui-tests.yml')
        self.assertEqual(self.run_gate(hub, '--force'), 1)
        self.assertEqual(hub.calls[-1], ('status', 'c1', 'error'))

    def test_repository_from_the_remote(self):
        for url in ['https://github.com/acme/app.git', 'https://github.com/acme/app', 'git@github.com:acme/app.git',
                    'http://proxy@127.0.0.1:1234/git/acme/app']:
            with self.subTest(url=url):
                self.assertEqual(gate.repo_from_url(url), 'acme/app' if 'github.com' in url else None)
        self.assertEqual(gate.started_workflows('Mac batch started for 3 merge(s): macos.yml'), ['macos.yml'])


class DailyCheck(unittest.TestCase):
    """The daily check's half in the two workflows."""

    def test_both_workflows_take_the_gates_inputs_and_title_their_runs(self):
        for name, text in (('macos.yml', MAC), ('ui-tests.yml', UI)):
            with self.subTest(workflow=name):
                self.assertIn('      daily_check:\n', text)
                self.assertIn("run-name: \"${{ inputs.daily_check && format('Daily check on {0}: {1}', inputs.runner || 'the default Mac', github.workflow) || '' }}\"", text)
                self.assertTrue('Daily check on {0}'.startswith(gate.DAILY_TITLE))
                self.assertIn('uses: ./.github/actions/newest-xcode', text)
        self.assertEqual(gate.DAILY['ui-tests.yml'], ['-f', 'suite=smoke', '-f', 'runner=macos-15', '-f', 'daily_check=true'])
        self.assertEqual(gate.DAILY['macos.yml'], ['-f', 'runner=macos-15', '-f', 'daily_check=true'])
        self.assertLessEqual(set(gate.DAILY_STARTED), set(gate.DAILY))

    def test_the_app_tests_leave_out_only_the_icon_tests_and_only_without_the_icon(self):
        # The newest-xcode action sets SKIP_ICON_TESTS where it leaves the
        # app icon out of the build (GitHub's macOS 15 image); the app's
        # test run passes it on, and the class it names is the icon's tests.
        # The step runs xcodebuild through a function, so that on the owner's
        # Mac it can run the tests once more (12-07).
        line = next(l for l in MAC.splitlines() if '"$@"' in l and 'SKIP_ICON_TESTS' in l)
        self.assertTrue(line.strip().startswith('"$@" ${SKIP_ICON_TESTS:+"$SKIP_ICON_TESTS"}'), line)
        self.assertIn('run_xcodebuild build test || status=$?', MAC)
        action = (ROOT / '.github/actions/newest-xcode/action.yml').read_text()
        self.assertIn('echo "SKIP_ICON_TESTS=-skip-testing:MomentsTests/AppIconTests" >> "$GITHUB_ENV"', action)
        self.assertIn('final class AppIconTests: XCTestCase', (ROOT / 'macos/Tests/MomentsTests/AppIconTests.swift').read_text())

    def test_the_ui_picks_the_core_list_and_may_name_an_image(self):
        self.assertEqual(choose(['README.txt'], event='workflow_dispatch', extra_env=dict(DAILY_CHECK='true')), 'core')
        self.assertEqual(choose(['README.txt'], event='workflow_dispatch', extra_env=dict(DAILY_CHECK='false')), 'full')
        self.assertEqual(choose(['README.txt'], event='workflow_dispatch'), 'full')
        plan = UI[UI.index('  plan:'):UI.index('  ui:')]
        self.assertIn("ALLOW_IMAGE: 'true'", plan)

    def test_the_ui_daily_check_never_runs_on_the_owners_mac(self):
        # It writes the app's defaults on its Mac; the owner's Mac would keep
        # them if the job were cut off before it puts them back.
        plan = UI[UI.index('  plan:'):UI.index('  ui:')]
        refuse = plan.index("- name: Keep the daily check on GitHub's Macs")
        self.assertLess(plan.index('- name: Pick the Mac'), refuse)
        self.assertLess(refuse, plan.index('- name: Choose the UI tests'))
        self.assertIn("if: inputs.daily_check && steps.mac.outputs.self == 'true'", plan[refuse:])
        self.assertIn('exit 1', step_script(plan, "Keep the daily check on GitHub's Macs"))

    def test_the_daily_check_keeps_its_own_build_cache(self):
        lines = [l.strip() for l in MAC.splitlines() if 'deriveddata-' in l and 'echo' not in l]
        self.assertEqual(len(lines), 3)
        for line in lines:
            self.assertIn("deriveddata-${{ runner.os }}${{ inputs.daily_check && '-daily' || '' }}-", line)
        # The MomentsCore build cache is the regular runs': a daily run only
        # restores it.
        save = MAC[MAC.index('- name: Save the MomentsCore build'):]
        self.assertIn('&& !inputs.daily_check }}', save[:save.index('uses:')])

    def test_the_ui_keeps_the_release_builds_default_of_the_photo_replica(self):
        # PhotoReplica.isEnabled: the default under `#else` (Release). While it
        # is off, the daily check turns the replica off; once Release turns it
        # on, that step has to go (or say what else Release changes).
        body = REPLICA[REPLICA.index('static var isEnabled'):]
        body = body[:body.index('}()')]
        release = re.search(r'#else\s+let byDefault: Bool = (true|false)\s+#endif', body)
        self.assertIsNotNone(release, 'PhotoReplica.isEnabled no longer reads as "#else let byDefault: Bool = …": '
                                      'update this test and the daily check\'s Release defaults in ui-tests.yml together')
        sets_off = 'defaults write com.momentsphotomemory.Moments MomentsPhotoReplica -bool NO' in UI
        self.assertEqual(sets_off, release.group(1) == 'false',
                         "PhotoReplica's Release default changed: change the step 'Keep the Release build's "
                         "defaults (daily check)' in ui-tests.yml to match")

    def test_the_app_skips_only_checks_of_the_source_and_sdk(self):
        skipped = {m.group(1) for m in re.finditer(r"- name: ([^\n]+)\n(?:        [^\n]*\n)*?        if: [^\n]*!inputs\.daily_check", MAC)}
        # Saving a cache is no check (test_the_daily_check_keeps_its_own_build_cache).
        skipped.discard('Save the MomentsCore build')
        self.assertEqual(skipped, {
            'Check the source does not compare Dates with >= or <=', 'Build Release app',
            'Check the Release app is Apple silicon only', 'Compile native UI smoke tests',
            'Did MomentsCore change', 'Export localizations'})


class HighRiskPullRequests(unittest.TestCase):
    """The marks themselves are tested in test_check_high_risk.py; these run
    the workflow's own step on them."""

    def test_every_high_risk_file_starts_the_ui_workflow(self):
        kind, patterns = gate.ci_paths('ui-tests.yml')
        marked = risk.high_risk_files(ROOT)
        self.assertGreater(len(marked), 40)
        for path in marked:
            with self.subTest(path=path):
                self.assertTrue(gate.triggers([path], kind, patterns))

    def test_a_merge_queue_group_always_runs_the_core_smoke_list(self):
        # Merge-queue groups run the fast core smoke list so the queue stays
        # fast; high-risk PRs already ran the full suite on pull_request, and
        # main's batch runs the full 2-part suite right after merge.
        self.assertEqual(choose(['macos/Sources/Moments/Library/A.swift'], event='merge_group'), 'core')
        self.assertEqual(choose(['scripts/ui_core_tests.txt'], event='merge_group'), 'core')

    def test_a_high_risk_file_in_a_merge_queue_group_runs_the_core_smoke_list(self):
        # High-risk files run the full 2-part suite on pull_request and again
        # in main's post-merge batch; merge_group stays on the fast smoke list.
        path = 'macos/Sources/Moments/Models.swift'
        real = (ROOT / path).read_text()
        self.assertEqual(choose([path], {path: real + '\n'}, {path: real}, event='merge_group'), 'core')

    def test_pr_ui_test_file_edits_keep_core_while_workflow_and_lists_run_full(self):
        self.assertEqual(choose(['macos/Tests/MomentsUITests/MomentsUITests.swift']), 'core')
        self.assertEqual(choose(['scripts/ui_core_tests.txt']), 'full')
        self.assertEqual(choose(['scripts/ui_quarantine_tests.txt']), 'full')
        self.assertEqual(choose(['scripts/ui_machine_failure.py']), 'full')
        self.assertEqual(choose(['.github/workflows/ui-tests.yml']), 'full')

    def test_pr_behind_main_only_checks_its_own_changes_via_merge_base(self):
        # Unrelated workflow changes merged to main after a PR branched must
        # not force that PR into mode=full (three-dot / merge-base diff).
        with tempfile.TemporaryDirectory() as tmp:
            git = lambda *a: subprocess.run(['git', '-C', tmp, *a], check=True, capture_output=True, text=True).stdout.strip()
            git('init', '-q', '-b', 'main'); git('config', 'user.email', 't@example.invalid'); git('config', 'user.name', 't')
            script = Path(tmp, 'scripts/check_high_risk.py')
            script.parent.mkdir(parents=True, exist_ok=True)
            script.write_text((ROOT / 'scripts/check_high_risk.py').read_text())
            Path(tmp, 'README.txt').write_text('base\n')
            git('add', '-A'); git('commit', '-qm', 'base')
            git('checkout', '-q', '-b', 'pr')
            app = Path(tmp, 'macos/Sources/Moments/Library/A.swift')
            app.parent.mkdir(parents=True, exist_ok=True)
            app.write_text('let a = 1\n')
            git('add', '-A'); git('commit', '-qm', 'pr change'); head = git('rev-parse', 'HEAD')
            git('checkout', '-q', 'main')
            wf = Path(tmp, '.github/workflows/ui-tests.yml')
            wf.parent.mkdir(parents=True, exist_ok=True)
            wf.write_text('name: macOS UI tests\n')
            git('add', '-A'); git('commit', '-qm', 'main change'); base = git('rev-parse', 'HEAD')
            out = Path(tmp, 'out.txt')
            env = dict(os.environ, GITHUB_EVENT_NAME='pull_request', BASE_SHA=base, HEAD_SHA=head,
                       ONLY_TESTING='', GITHUB_OUTPUT=str(out))
            subprocess.run(['bash', '-c', step_script(UI, 'Choose the UI tests')], cwd=tmp, env=env,
                           check=True, capture_output=True, text=True)
            mode = dict(l.split('=', 1) for l in out.read_text().splitlines())['mode']
            self.assertEqual(mode, 'core')

    def test_ui_workflow_keeps_required_check_retry_jobs_and_quarantine_observability(self):
        import yaml
        wf = yaml.safe_load(UI)
        jobs = wf['jobs']
        self.assertEqual(jobs['passed']['name'], 'UI checks passed')
        for job_id in ('ui', 'ui-again', 'ui-part-1', 'ui-part-1-again', 'ui-part-2', 'ui-part-2-again'):
            self.assertIn(job_id, jobs)
            self.assertEqual(len(jobs[job_id]['steps']), len(jobs['ui']['steps']))
        self.assertEqual(jobs['ui']['name'], 'UI smoke suite')
        self.assertEqual(jobs['ui-part-1']['name'], 'UI suite, part 1 of 2')
        self.assertEqual(jobs['ui-part-2']['name'], 'UI suite, part 2 of 2')
        for retry_id, primary_id in (('ui-again', 'ui'), ('ui-part-1-again', 'ui-part-1'), ('ui-part-2-again', 'ui-part-2')):
            self.assertEqual(jobs[retry_id]['runs-on'], 'macos-latest')
            self.assertIn(f"needs.{primary_id}.outputs.verdict != 'true'", jobs[retry_id]['if'])
            self.assertIn('!inputs.daily_check', jobs[retry_id]['if'])
        step_names = [s.get('name') for s in jobs['ui']['steps']]
        self.assertIn("Check that the Mac's test runner connected", step_names)
        self.assertIn('Note that the tests gave a verdict', step_names)
        self.assertIn('Run quarantined UI tests (post-merge observability)', step_names)
        # Verify mac_pick.gave_verdict() compatibility with ui-tests.yml step names.
        mp_spec = importlib.util.spec_from_file_location('mac_pick', ROOT / 'scripts' / 'mac_pick.py')
        mp = importlib.util.module_from_spec(mp_spec)
        mp_spec.loader.exec_module(mp)
        self.assertIn(mp.VERDICT_STEP, step_names)
        self.assertIn(mp.RUNNER_STEP, step_names)
        self.assertIn(mp.SCREEN_STEP, step_names)
        self.assertIn(mp.SUITE_STEP, step_names)
        self.assertTrue(mp.gave_verdict({'steps': [
            {'name': mp.SUITE_STEP, 'conclusion': 'failure'},
            {'name': mp.SCREEN_STEP, 'conclusion': 'success'},
            {'name': mp.RUNNER_STEP, 'conclusion': 'success'},
            {'name': mp.VERDICT_STEP, 'conclusion': 'success'},
        ]}))
        self.assertFalse(mp.gave_verdict({'steps': [
            {'name': mp.SUITE_STEP, 'conclusion': 'failure'},
            {'name': mp.SCREEN_STEP, 'conclusion': 'success'},
            {'name': mp.RUNNER_STEP, 'conclusion': 'failure'},
            {'name': mp.VERDICT_STEP, 'conclusion': 'success'},
        ]}))

    def test_ui_checks_passed_step_accepts_retry_pass_and_rejects_unretried_failure(self):
        script = step_script(UI, 'Every job above passed or was skipped')
        run = lambda **env: subprocess.run(['bash', '-c', script], env=dict(os.environ, **env),
                                           capture_output=True, text=True).returncode
        base = dict(PLAN='success', UI='skipped', UI_AGAIN='skipped',
                    P1='skipped', P1_AGAIN='skipped', P2='skipped', P2_AGAIN='skipped')
        self.assertEqual(run(**base), 0)
        self.assertEqual(run(**{**base, 'UI': 'failure', 'UI_AGAIN': 'success'}), 0)
        self.assertEqual(run(**{**base, 'P1': 'success', 'P2': 'failure', 'P2_AGAIN': 'success'}), 0)
        self.assertNotEqual(run(**{**base, 'UI': 'failure', 'UI_AGAIN': 'skipped'}), 0)
        self.assertNotEqual(run(**{**base, 'P1': 'success', 'P2': 'failure', 'P2_AGAIN': 'failure'}), 0)
        self.assertNotEqual(run(**{**base, 'PLAN': 'failure'}), 0)

    def test_high_risk_files_run_the_whole_suite(self):
        # Each kind of file the repository marks, with its real contents, so
        # a mark the step cannot read fails here.
        for path in ['macos/Sources/Moments/Models.swift',
                     'macos/Sources/Moments/Library/ReplicaSnapshotFile.swift',
                     'macos/MomentsCore/Sources/MomentsCore/Sync/SyncSchema.swift',
                     'macos/Config/Signing.xcconfig',
                     'macos/Config/Moments-Info.plist',
                     'macos/Config/Moments.entitlements',
                     'scripts/release_mac.sh']:
            with self.subTest(path=path):
                real = (ROOT / path).read_text()
                self.assertEqual(choose([path], {path: real + '\n'}, {path: real}), 'full')

    def test_the_cloudkit_schema_runs_the_whole_suite(self):
        # It cannot hold a mark; the script lists it.
        f = 'macos/Config/CloudKitSchema.ckdb'
        real = (ROOT / f).read_text()
        self.assertEqual(choose([f], {f: real + '\n'}, {f: real}), 'full')

    def test_when_the_script_cannot_tell_the_whole_suite_runs(self):
        self.assertEqual(choose(['macos/Sources/Moments/Library/LibraryView.swift'],
                                script_body='import sys\nsys.exit("broken")\n'), 'full')

    def test_a_binary_file_keeps_the_core_list(self):
        f = 'macos/Sources/Moments/Resources/WorldOutline.bin'
        self.assertEqual(choose([f], {f: b'\xff\xfe' + bytes(range(256))}, {f: bytes(range(256))}), 'core')

    def test_a_file_that_drops_its_mark_still_runs_the_whole_suite(self):
        f = 'macos/Sources/Moments/Library/Kept.swift'
        mark = '// high' + '-risk: a file beside the store\n'
        self.assertEqual(choose([f], {f: 'let a = 1\n'}, {f: mark + 'let a = 1\n'}), 'full')

    def test_a_file_declaring_stored_data_runs_the_whole_suite(self):
        f = 'macos/Sources/Moments/Notes/NoteRecords.swift'
        self.assertEqual(choose([f], {f: 'import SwiftData\n\n@Model\nfinal class PhotoNote {}\n'}), 'full')

    def test_a_version_bump_runs_the_whole_suite(self):
        base = {'macos/project.yml': '        # Bump MARKETING_VERSION by hand\n        MARKETING_VERSION: "0.10.0"\n'}
        bumped = {'macos/project.yml': '        # Bump MARKETING_VERSION by hand\n        MARKETING_VERSION: "0.11.0"\n'}
        comment = {'macos/project.yml': '        # Bump MARKETING_VERSION for each release\n        MARKETING_VERSION: "0.10.0"\n'}
        self.assertEqual(choose(['macos/project.yml'], bumped, base), 'full')
        self.assertEqual(choose(['macos/project.yml'], comment, base), 'core')

    def test_ordinary_changes_keep_the_core_list(self):
        for path in ['macos/Sources/Moments/Library/LibraryView.swift',
                     'macos/Sources/Moments/Chapters/ChaptersView.swift',
                     'macos/MomentsCore/Sources/MomentsCore/Trips/TripRules.swift']:
            with self.subTest(path=path):
                self.assertEqual(choose([path]), 'core')


if __name__ == '__main__':
    unittest.main()
