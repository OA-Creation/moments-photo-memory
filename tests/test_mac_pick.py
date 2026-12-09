"""Tests for scripts/mac_pick.py: where Mac jobs go, and moving waiting jobs."""
import importlib.util, io, json, os, unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('mac_pick', ROOT / 'scripts' / 'mac_pick.py')
mp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mp)

NOW = datetime.now(timezone.utc)


def ago(minutes):
    return (NOW - timedelta(minutes=minutes)).strftime('%Y-%m-%dT%H:%M:%SZ')


def beat(id_, status='completed', conclusion='success', minutes=5):
    return dict(id=id_, status=status, conclusion=conclusion, created_at=ago(minutes + 1), updated_at=ago(minutes),
                path='.github/workflows/mac-heartbeat.yml', name="Owner's Mac heartbeat")


class FakeHub:
    def __init__(self, beats=(), fast=True, runs=(), jobs=None, fail=False, ui_runs=(), answers=None):
        self.beats, self.fast, self.runs, self.jobs, self.fail = list(beats), fast, list(runs), jobs or {}, fail
        self.ui_runs = list(ui_runs)
        # What a requested heartbeat does: None = never runs, else a conclusion.
        self.answers = answers
        self.posts = []
        self.reads = []

    def get(self, path):
        self.reads.append(path)
        if self.fail:
            raise OSError('offline')
        if path.startswith('actions/workflows/mac-heartbeat.yml/runs'):
            return {'workflow_runs': self.beats}
        if path.startswith('actions/workflows/ui-tests.yml/runs'):
            return {'workflow_runs': self.ui_runs}
        if path.startswith('actions/workflows/macos.yml/runs'):
            return {'workflow_runs': getattr(self, 'native_runs', [])}
        if path.startswith('actions/workflows/mac-rescue.yml/runs'):
            return {'workflow_runs': getattr(self, 'rescues', [])}
        if path.startswith('actions/runs?event=merge_group&status=completed'):
            return {'workflow_runs': [r for r in self.runs if r.get('event') == 'merge_group'
                                      and r.get('status') == 'completed']}
        if path.startswith('actions/runs?per_page='):
            return {'workflow_runs': self.runs}
        if path.startswith('actions/runs?status='):
            status = path.split('status=')[1].split('&')[0]
            return {'workflow_runs': [r for r in self.runs if r['status'] == status]}
        if '/jobs' in path:
            run_id = int(path.split('/')[2])
            if any(b['id'] == run_id for b in self.beats):
                step = dict(name='Fast enough for jobs', conclusion='success' if self.fast else 'skipped')
                return {'jobs': [dict(status='completed', steps=[step])]}
            return {'jobs': self.jobs.get(run_id, [])}
        if '/attempts/' in path:
            return {'conclusion': getattr(self, 'attempts', {}).get(path)}
        if path.startswith('actions/runs/'):
            return {'status': 'completed'}
        raise AssertionError(path)

    def post(self, path, data=None):
        self.posts.append(path)
        if path.endswith('mac-heartbeat.yml/dispatches') and self.answers:
            self.beats.insert(0, beat(99, conclusion=self.answers, minutes=0))


def run(id_, status='queued', attempt=1, path='.github/workflows/macos.yml'):
    return dict(id=id_, status=status, run_attempt=attempt, path=path, name='macOS', head_branch='b')


def mac_job(status='queued', minutes=25, lane='build', runner=None, ran=5):
    return dict(status=status, created_at=ago(minutes), started_at=ago(ran) if status == 'in_progress' else None,
                runner_name=runner,
                labels=['self-hosted', 'macOS', 'ARM64', f'moments-photo-memory-mac-{lane}'])


NO_SLEEP = dict(sleep=lambda s: None)


class MacState(unittest.TestCase):
    def test_a_fresh_fast_heartbeat_means_reachable(self):
        self.assertTrue(mp.mac_state(FakeHub([beat(1, minutes=10)]), NOW, **NO_SLEEP)[0])

    def test_a_slow_download_means_unreachable(self):
        up, reason = mp.mac_state(FakeHub([beat(1)], fast=False), NOW, **NO_SLEEP)
        self.assertFalse(up); self.assertIn('slowly', reason)

    def test_an_old_heartbeat_means_unreachable(self):
        self.assertFalse(mp.mac_state(FakeHub([beat(1, minutes=50)]), NOW, **NO_SLEEP)[0])

    def test_a_heartbeat_waiting_20_minutes_means_unreachable(self):
        hub = FakeHub([beat(2, status='queued', conclusion=None, minutes=24), beat(1, minutes=25)])
        self.assertFalse(mp.mac_state(hub, NOW, **NO_SLEEP)[0])

    def test_a_short_wait_is_fine(self):
        hub = FakeHub([beat(2, status='queued', conclusion=None, minutes=5), beat(1, minutes=12)])
        self.assertTrue(mp.mac_state(hub, NOW, **NO_SLEEP)[0])

    def test_cancelled_heartbeats_are_ignored(self):
        hub = FakeHub([beat(2, conclusion='cancelled', minutes=1), beat(1, minutes=10)])
        self.assertTrue(mp.mac_state(hub, NOW, **NO_SLEEP)[0])

    def test_an_old_heartbeat_asks_for_a_fresh_one(self):
        hub = FakeHub([beat(1, minutes=300)], answers='success')
        up, reason = mp.mac_state(hub, NOW, **NO_SLEEP)
        self.assertTrue(up, reason)
        self.assertEqual(hub.posts, ['actions/workflows/mac-heartbeat.yml/dispatches'])

    def test_a_fresh_heartbeat_that_never_runs_means_unreachable(self):
        hub = FakeHub([beat(1, minutes=300)])
        up, reason = mp.mac_state(hub, NOW, **NO_SLEEP)
        self.assertFalse(up); self.assertIn('did not finish', reason)

    def test_a_waiting_heartbeat_is_not_asked_for_twice(self):
        hub = FakeHub([beat(2, status='queued', conclusion=None, minutes=3), beat(1, minutes=300)])
        mp.mac_state(hub, NOW, **NO_SLEEP)
        self.assertEqual(hub.posts, [])

    def test_a_slow_heartbeat_is_not_asked_again(self):
        hub = FakeHub([beat(1, minutes=5)], fast=False, answers='success')
        mp.mac_state(hub, NOW, **NO_SLEEP)
        self.assertEqual(hub.posts, [])

    def test_our_job_running_there_means_reachable(self):
        hub = FakeHub([beat(1, minutes=50)], runs=[run(7, status='in_progress')],
                      jobs={7: [mac_job('in_progress', runner='OAMacBook-Pro-moments-photo-memory')]})
        self.assertTrue(mp.mac_state(hub, NOW, **NO_SLEEP)[0])

    def test_heartbeat_freshness_threshold_and_workflow_config(self):
        self.assertEqual(mp.FRESH_MINUTES, 40)
        hub = FakeHub([beat(1, minutes=30)], answers='success')
        self.assertTrue(mp.mac_state(hub, NOW, **NO_SLEEP)[0])
        self.assertEqual(hub.posts, [])
        workflow = (ROOT / '.github/workflows/mac-heartbeat.yml').read_text()
        self.assertIn('\n  mac-health:\n', workflow)
        self.assertNotIn('\n  heartbeat:\n', workflow)
        self.assertIn('$seconds <= 12', workflow)


class Pick(unittest.TestCase):
    def pick(self, hub, lane='build', **env):
        out = io.StringIO()
        code = mp.pick(lane, env, hub, out, **NO_SLEEP)
        return code, dict(l.split('=', 1) for l in out.getvalue().splitlines())

    def test_reachable_goes_to_the_lane(self):
        code, out = self.pick(FakeHub([beat(1)]), lane='window')
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out['runs-on'])[-1], 'moments-photo-memory-mac-window')
        self.assertEqual(out['self'], 'true')

    def test_unreachable_goes_to_github(self):
        _, out = self.pick(FakeHub([beat(1, minutes=90)]))
        self.assertEqual(out, {'runs-on': '"macos-latest"', 'self': 'false'})

    def test_an_unreadable_api_goes_to_github(self):
        _, out = self.pick(FakeHub(fail=True))
        self.assertEqual(out['runs-on'], '"macos-latest"')

    def test_a_fork_never_goes_to_the_mac(self):
        _, out = self.pick(FakeHub([beat(1)]), FORK='true', MANUAL='self')
        self.assertEqual(out['runs-on'], '"macos-latest"')

    def test_manual_and_switch(self):
        self.assertEqual(self.pick(FakeHub(), MANUAL='self')[1]['self'], 'true')
        self.assertEqual(self.pick(FakeHub([beat(1)]), MANUAL='hosted')[1]['runs-on'], '"macos-latest"')
        self.assertEqual(self.pick(FakeHub([beat(1)]), SWITCH='hosted')[1]['runs-on'], '"macos-latest"')
        self.assertEqual(self.pick(FakeHub(), MANUAL='macos-15', ALLOW_IMAGE='true')[1]['runs-on'], '"macos-15"')
        self.assertEqual(self.pick(FakeHub(), MANUAL='macos-15')[0], 1)


def ui_job(conclusion, minutes, runner='OAMacBook-Pro-moments-photo-memory', suite=None):
    suite = suite or ('success' if conclusion == 'success' else 'failure')
    return dict(status='completed', runner_name=runner, completed_at=ago(minutes),
                steps=[dict(name=mp.SUITE_STEP, conclusion=suite), dict(name=mp.SCREEN_STEP, conclusion=conclusion)])


class SilentScreen(unittest.TestCase):
    def pick_window(self, ui_jobs):
        hub = FakeHub([beat(1)], ui_runs=[run(20 + i, status='completed') for i in range(len(ui_jobs))],
                      jobs={20 + i: [j] for i, j in enumerate(ui_jobs)})
        out = io.StringIO()
        mp.pick('window', {}, hub, out, **NO_SLEEP)
        return dict(l.split('=', 1) for l in out.getvalue().splitlines())['runs-on']

    def test_a_silent_screen_sends_ui_tests_to_github_for_two_hours(self):
        self.assertEqual(self.pick_window([ui_job('failure', 30)]), '"macos-latest"')

    def test_after_two_hours_the_mac_is_tried_again(self):
        self.assertIn('mac-window', self.pick_window([ui_job('failure', 130)]))

    def test_the_newest_ui_job_decides(self):
        self.assertIn('mac-window', self.pick_window([ui_job('success', 10), ui_job('failure', 40)]))
        self.assertEqual(self.pick_window([ui_job('failure', 10), ui_job('success', 40)]), '"macos-latest"')

    def test_a_job_that_stopped_early_does_not_end_the_pause(self):
        # Exit 64 or a cancel: the screen step says "no sign" but no test ran.
        self.assertEqual(self.pick_window([ui_job('success', 10, suite='failure'), ui_job('failure', 40)]), '"macos-latest"')
        self.assertEqual(self.pick_window([ui_job('success', 10, suite='cancelled'), ui_job('failure', 40)]), '"macos-latest"')

    def test_finds_a_re_run_below_newer_queued_runs(self):
        # 12-06 night: the 23:17 stop came from an older run's re-run.
        queued = [dict(run(40 + i), status='queued', updated_at=ago(1)) for i in range(12)]
        old_untouched = [dict(run(60 + i, status='completed'), updated_at=ago(300)) for i in range(5)]
        rerun = dict(run(20, status='completed'), updated_at=ago(76))
        hub = FakeHub([beat(1)], ui_runs=queued + old_untouched + [rerun], jobs={20: [ui_job('failure', 76)]})
        out = io.StringIO()
        mp.pick('window', {}, hub, out, **NO_SLEEP)
        self.assertIn('macos-latest', out.getvalue())

    def test_finds_the_stop_in_an_earlier_attempt_of_a_queued_re_run(self):
        # 12-07 02:19: the rescue ran the stopped run again at once; its new
        # attempt was queued and the default job list showed only that one.
        rerun = dict(run(20, status='queued'), updated_at=ago(1))
        busy = [dict(run(40 + i, status='in_progress'), updated_at=ago(30 + i)) for i in range(25)]
        hub = FakeHub([beat(1)], ui_runs=busy + [rerun], jobs={20: [ui_job('failure', 8)]})
        out = io.StringIO()
        mp.pick('window', {}, hub, out, **NO_SLEEP)
        self.assertIn('macos-latest', out.getvalue())
        self.assertIn('actions/runs/20/jobs?filter=all&per_page=100', hub.reads)

    def test_github_jobs_and_the_build_lane_are_not_affected(self):
        self.assertIn('mac-window', self.pick_window([ui_job('failure', 10, runner='GitHub Actions 7')]))
        hub = FakeHub([beat(1)], ui_runs=[run(20)], jobs={20: [ui_job('failure', 10)]})
        out = io.StringIO()
        mp.pick('build', {}, hub, out, **NO_SLEEP)
        self.assertIn('mac-build', out.getvalue())


class Rescue(unittest.TestCase):
    def test_runs_a_ui_run_stopped_by_a_silent_screen_again(self):
        stopped = dict(run(30, status='completed'), conclusion='failure', event='workflow_dispatch',
                       head_branch='main', updated_at=ago(10))
        older = dict(stopped, id=31)
        hub = FakeHub([beat(1)], ui_runs=[stopped, older], jobs={30: [ui_job('failure', 10)], 31: [ui_job('failure', 50)]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, ['actions/runs/30/rerun'])

    def test_leaves_merge_queue_runs_alone(self):
        stopped = dict(run(30, status='completed'), conclusion='failure', event='merge_group',
                       head_branch='gh-readonly-queue/main/pr-1-abc', updated_at=ago(10))
        hub = FakeHub([beat(1)], ui_runs=[stopped], jobs={30: [ui_job('failure', 10)]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, [])
        hub = FakeHub(runs=[dict(run(7), event='merge_group')], jobs={7: [mac_job(minutes=25)]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, [])

    def test_leaves_other_failed_ui_runs(self):
        failed = dict(run(30, status='completed'), conclusion='failure', event='pull_request',
                      head_branch='b', updated_at=ago(10))
        hub = FakeHub([beat(1)], ui_runs=[failed, dict(failed, id=32, head_branch='c', updated_at=ago(90))],
                      jobs={30: [ui_job('success', 10)], 32: [ui_job('failure', 90)]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, [])

    def test_moves_runs_off_a_lane_that_takes_no_jobs(self):
        hub = FakeHub(runs=[run(7)], jobs={7: [mac_job(minutes=25)]})
        out = io.StringIO()
        mp.rescue(hub, sleep=lambda s: None, out=out)
        self.assertEqual(hub.posts, ['actions/runs/7/cancel', 'actions/runs/7/rerun'])
        self.assertEqual(out.getvalue(), 'stuck_build=true\n')

    def test_a_busy_lane_is_not_stuck(self):
        hub = FakeHub(runs=[run(7), run(8, status='in_progress')],
                      jobs={7: [mac_job(minutes=25, lane='window')],
                            8: [mac_job('in_progress', lane='window', runner='OAMacBook-Pro-moments-photo-memory')]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, [])

    def test_a_job_running_far_too_long_does_not_keep_the_lane_busy(self):
        hub = FakeHub(runs=[run(7), run(8, status='in_progress')],
                      jobs={7: [mac_job(minutes=25, lane='window')],
                            8: [mac_job('in_progress', lane='window', ran=120, runner='OAMacBook-Pro-moments-photo-memory')]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, ['actions/runs/7/cancel', 'actions/runs/7/rerun'])

    def test_a_long_ui_part_keeps_the_lane_busy(self):
        # 12-06: part 2 had run 54 minutes on the window lane when a rescue cancelled its run.
        hub = FakeHub(runs=[run(7), run(8, status='in_progress')],
                      jobs={7: [mac_job(minutes=25, lane='window')],
                            8: [mac_job('in_progress', lane='window', ran=54, runner='OAMacBook-Pro-moments-photo-memory')]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, [])

    def test_a_stuck_lane_never_moves_a_run_with_a_job_running_on_the_mac(self):
        # Part 1 waits, part 2 of the same run runs on the Mac far too long:
        # the lane counts as stuck, but that run stays.
        hub = FakeHub(runs=[run(8, status='in_progress')],
                      jobs={8: [mac_job(minutes=331, lane='window'),
                                mac_job('in_progress', lane='window', ran=120, runner='OAMacBook-Pro-moments-photo-memory')]})
        out = io.StringIO()
        mp.rescue(hub, sleep=lambda s: None, out=out)
        self.assertEqual(hub.posts, [])
        self.assertEqual(out.getvalue(), '')  # nothing moved, so the lane is not paused

    def test_leaves_a_run_whose_job_started_on_the_mac_since_the_scan(self):
        class Racing(FakeHub):
            def get(self, path):
                if path == 'actions/runs/7/jobs?per_page=100' and self.scanned:
                    return {'jobs': [mac_job('in_progress', lane='window', runner='OAMacBook-Pro-moments-photo-memory')]}
                if path == 'actions/runs/7/jobs?per_page=100':
                    self.scanned = True
                return super().get(path)
        hub = Racing(runs=[run(7)], jobs={7: [mac_job(minutes=25, lane='window')]})
        hub.scanned = False
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, [])

    def test_a_lane_that_just_finished_one_of_our_jobs_is_not_stuck(self):
        done = dict(mac_job('completed', lane='window', runner='OAMacBook-Pro-moments-photo-memory'), completed_at=ago(6))
        hub = FakeHub(runs=[run(7), run(8, status='in_progress')],
                      jobs={7: [mac_job(minutes=25, lane='window')], 8: [done]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, [])

    def test_the_other_lane_being_busy_does_not_count(self):
        hub = FakeHub(runs=[run(7), run(8, status='in_progress')],
                      jobs={7: [mac_job(minutes=30, lane='window')],
                            8: [mac_job('in_progress', runner='OAMacBook-Pro-moments-photo-memory-build-2')]})
        out = io.StringIO()
        mp.rescue(hub, sleep=lambda s: None, out=out)
        self.assertEqual(hub.posts, ['actions/runs/7/cancel', 'actions/runs/7/rerun'])
        self.assertEqual(out.getvalue(), 'stuck_window=true\n')

    def test_leaves_short_waits_heartbeats_github_jobs_and_twice_moved_runs(self):
        hub = FakeHub(runs=[run(7), run(8, path='.github/workflows/mac-heartbeat.yml'), run(9, attempt=3), run(10)],
                      jobs={7: [mac_job(minutes=5, lane='window')], 8: [mac_job()], 9: [mac_job()],
                            10: [dict(mac_job(), labels=['macos-latest'])]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, [])


    def test_moves_runs_off_a_busy_lane_that_has_fallen_behind(self):
        # A.4 #2: rescue leaves waiting runs on a busy (crowded) lane alone and
        # only moves runs off a stuck lane.
        hub = FakeHub(runs=[run(7), run(9), run(8, status='in_progress')],
                      jobs={7: [mac_job(minutes=45, lane='window')], 9: [mac_job(minutes=31, lane='window')],
                            8: [mac_job('in_progress', lane='window', runner='OAMacBook-Pro-moments-photo-memory')]})
        out = io.StringIO()
        mp.rescue(hub, sleep=lambda s: None, out=out)
        self.assertEqual(hub.posts, [])
        self.assertEqual(out.getvalue(), '')

    def test_moves_stuck_lane_while_leaving_busy_crowded_lane_alone(self):
        hub = FakeHub(runs=[run(7), run(9), run(8, status='in_progress')],
                      jobs={7: [mac_job(minutes=25, lane='build')],
                            9: [mac_job(minutes=45, lane='window')],
                            8: [mac_job('in_progress', lane='window', runner='OAMacBook-Pro-moments-photo-memory')]})
        out = io.StringIO()
        mp.rescue(hub, sleep=lambda s: None, out=out)
        self.assertEqual(hub.posts, ['actions/runs/7/cancel', 'actions/runs/7/rerun'])
        self.assertEqual(out.getvalue(), 'stuck_build=true\n')

    def test_rescue_workflow_triggers_only_on_mac_workflow_completions(self):
        workflow = (ROOT / '.github/workflows/mac-rescue.yml').read_text()
        self.assertNotIn('Linux', workflow)
        self.assertNotIn('requested', workflow)
        self.assertIn('types: [completed]', workflow)
        self.assertIn('schedule:', workflow)
        self.assertIn('workflow_dispatch:', workflow)

    def test_never_moves_a_run_with_a_job_running_on_the_mac(self):
        running = mac_job('in_progress', lane='window', runner='OAMacBook-Pro-moments-photo-memory')
        hub = FakeHub(runs=[run(8, status='in_progress')], jobs={8: [running, mac_job(minutes=90, lane='window')]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, [])


class LanePick(unittest.TestCase):
    def pick(self, hub, lane):
        out = io.StringIO()
        mp.pick(lane, {}, hub, out, **NO_SLEEP)
        return out.getvalue()

    def test_a_stuck_lane_sends_new_jobs_to_github(self):
        hub = FakeHub([beat(1)], runs=[run(7)], jobs={7: [mac_job(minutes=30, lane='window')]})
        self.assertIn('macos-latest', self.pick(hub, 'window'))
        self.assertIn('mac-build', self.pick(hub, 'build'))

    def test_a_lane_stays_off_for_an_hour_after_a_rescue(self):
        hub = FakeHub([beat(1)])
        hub.rescues = [dict(id=50, status='completed', updated_at=ago(30))]
        hub.jobs[50] = [dict(status='completed', steps=[dict(name='Window lane was stuck', conclusion='success')])]
        self.assertIn('macos-latest', self.pick(hub, 'window'))
        self.assertIn('mac-build', self.pick(hub, 'build'))
        hub.rescues[0]['updated_at'] = ago(70)
        self.assertIn('mac-window', self.pick(hub, 'window'))


    def test_a_lane_that_has_fallen_behind_sends_new_jobs_to_github(self):
        running = mac_job('in_progress', lane='window', runner='OAMacBook-Pro-moments-photo-memory')
        hub = FakeHub([beat(1)], runs=[run(8, status='in_progress')], jobs={8: [running, mac_job(minutes=31, lane='window')]})
        self.assertIn('macos-latest', self.pick(hub, 'window'))
        self.assertIn('mac-build', self.pick(hub, 'build'))
        hub.jobs[8][1] = mac_job(minutes=25, lane='window')
        self.assertIn('mac-window', self.pick(hub, 'window'))


class HostedQueue(unittest.TestCase):
    def hosted_job(self, minutes):
        return dict(mac_job(minutes=minutes), labels=['macos-latest'])

    def busy_window(self):
        return run(8, status='in_progress'), [mac_job('in_progress', lane='window', runner='OAMacBook-Pro-moments-photo-memory')]

    def test_a_lane_behind_stays_when_github_is_behind_too(self):
        busy, jobs = self.busy_window()
        hub = FakeHub([beat(1)], runs=[run(7), run(9), busy],
                      jobs={7: [mac_job(minutes=45, lane='window')], 9: [self.hosted_job(50)], 8: jobs})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, [])
        out = io.StringIO()
        mp.pick('window', {}, hub, out, **NO_SLEEP)
        self.assertIn('mac-window', out.getvalue())

    def test_a_short_or_ancient_github_wait_does_not_hold_jobs_back(self):
        for minutes in (10, 300):
            busy, jobs = self.busy_window()
            hub = FakeHub([beat(1)], runs=[run(7), run(9), busy],
                          jobs={7: [mac_job(minutes=45, lane='window')], 9: [self.hosted_job(minutes)], 8: jobs})
            out = io.StringIO()
            mp.pick('window', {}, hub, out, **NO_SLEEP)
            self.assertIn('macos-latest', out.getvalue())
            mp.rescue(hub, sleep=lambda s: None)
            self.assertEqual(hub.posts, [])

    def test_a_dead_lane_moves_even_when_github_is_behind(self):
        hub = FakeHub(runs=[run(7), run(9)], jobs={7: [mac_job(minutes=45, lane='window')], 9: [self.hosted_job(50)]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, ['actions/runs/7/cancel', 'actions/runs/7/rerun'])


class ApiBudget(unittest.TestCase):
    def test_reads_only_mac_workflow_runs_old_enough_to_matter(self):
        linux = run(5, path='.github/workflows/linux.yml')
        young = dict(run(6), run_started_at=ago(10))
        old = dict(run(7), run_started_at=ago(40))
        busy = dict(run(8, status='in_progress'), run_started_at=ago(1))
        hub = FakeHub(runs=[linux, young, old, busy], jobs={5: [mac_job()], 6: [mac_job()], 7: [mac_job()], 8: [mac_job()]})
        self.assertEqual([r['id'] for r, _ in mp.open_jobs(hub)], [7, 8])

    def test_an_iphone_run_waiting_on_a_dead_lane_is_moved_too(self):
        hub = FakeHub(runs=[run(9, path='.github/workflows/ios.yml')], jobs={9: [mac_job(minutes=25)]})
        out = io.StringIO()
        mp.rescue(hub, sleep=lambda s: None, out=out)
        self.assertEqual(hub.posts, ['actions/runs/9/cancel', 'actions/runs/9/rerun'])
        self.assertIn('iPhone', (ROOT / '.github/workflows/mac-rescue.yml').read_text())

    def test_a_rescue_scans_at_most_every_five_minutes(self):
        hub = FakeHub()
        hub.rescues = [dict(id=60, run_started_at=ago(3)), dict(id=59, run_started_at=ago(9))]
        self.assertAlmostEqual(mp.rescued_lately(hub, own_id=61), 3, places=0)
        self.assertIsNone(mp.rescued_lately(hub, own_id=60))
        hub.rescues = [dict(id=60, run_started_at=ago(6))]
        self.assertIsNone(mp.rescued_lately(hub, own_id=61))


    def test_an_api_refusal_says_why_and_when_the_budget_returns(self):
        import email.message, urllib.error
        headers = email.message.Message()
        headers['X-RateLimit-Remaining'] = '0'
        headers['X-RateLimit-Reset'] = str(int(datetime(2026, 12, 6, 7, 47, tzinfo=timezone.utc).timestamp()))
        e = urllib.error.HTTPError('u', 403, 'Forbidden', headers, io.BytesIO(b'{"message": "API rate limit exceeded"}'))
        err = mp.ApiError(e)
        self.assertTrue(err.out_of_budget)
        self.assertEqual(str(err), 'HTTP 403 API rate limit exceeded until 07:47 UTC')

    def test_an_api_refusal_names_the_call(self):
        import email.message, urllib.error
        e = urllib.error.HTTPError('u', 403, 'Forbidden', email.message.Message(),
                                   io.BytesIO(b'{"message": "Resource not accessible by integration"}'))
        err = mp.ApiError(e, 'POST actions/workflows/mac-heartbeat.yml/dispatches')
        self.assertEqual(str(err), 'HTTP 403 Resource not accessible by integration '
                                   '(POST actions/workflows/mac-heartbeat.yml/dispatches)')


class MergeQueue(unittest.TestCase):
    """12-07: the queue prefers the owner's Mac, and GitHub's Macs whenever the
    Mac is not known to work, since a failure throws the PR out of the queue."""

    def pick(self, hub, lane):
        out = io.StringIO()
        mp.pick(lane, {'GITHUB_EVENT_NAME': 'merge_group'}, hub, out, **NO_SLEEP)
        return out.getvalue()

    def test_a_healthy_build_lane_takes_queue_runs(self):
        self.assertIn('mac-build', self.pick(FakeHub([beat(1)]), 'build'))

    def test_a_queue_run_that_failed_on_the_mac_sends_the_queue_to_github_for_an_hour(self):
        failed = dict(run(5, status='completed'), conclusion='failure', event='merge_group', updated_at=ago(20))
        job = dict(status='completed', conclusion='failure', name='native', completed_at=ago(20),
                   runner_name='OAMacBook-Pro-moments-photo-memory-build', steps=[])
        hub = FakeHub([beat(1)], runs=[failed], jobs={5: [job]})
        self.assertIn('macos-latest', self.pick(hub, 'build'))
        job['completed_at'] = failed['updated_at'] = ago(70)
        self.assertIn('mac-build', self.pick(hub, 'build'))

    def test_a_mac_failure_that_passed_again_on_github_still_counts(self):
        passed = dict(run(5, status='completed'), conclusion='success', event='merge_group', updated_at=ago(20))
        mac = dict(status='completed', conclusion='failure', name='native', completed_at=ago(25),
                   runner_name='OAMacBook-Pro-moments-photo-memory-build-2', steps=[])
        again = dict(status='completed', conclusion='success', name="native again on GitHub's Macs",
                     completed_at=ago(20), runner_name='GitHub Actions 1000', steps=[])
        hub = FakeHub([beat(1)], runs=[passed], jobs={5: [mac, again]})
        self.assertIn('macos-latest', self.pick(hub, 'build'))

    def test_a_queue_failure_on_a_github_mac_does_not_count(self):
        failed = dict(run(5, status='completed'), conclusion='failure', event='merge_group', updated_at=ago(20))
        job = dict(status='completed', conclusion='failure', name='native', completed_at=ago(20),
                   runner_name='GitHub Actions 1000', steps=[])
        self.assertIn('mac-build', self.pick(FakeHub([beat(1)], runs=[failed], jobs={5: [job]}), 'build'))

    def test_the_window_lane_takes_queue_runs_only_after_a_ui_job_passed_there(self):
        # A.4 #1: no 2-hour must-have-passed requirement; once no screen-silent
        # pause is active, the window lane lets a probe job try the Mac.
        self.assertIn('mac-window', self.pick(FakeHub([beat(1)]), 'window'))
        passed = FakeHub([beat(1)], ui_runs=[run(20, status='completed')], jobs={20: [ui_job('success', 30)]})
        self.assertIn('mac-window', self.pick(passed, 'window'))
        silent = FakeHub([beat(1)], ui_runs=[run(20, status='completed')], jobs={20: [ui_job('failure', 30)]})
        self.assertIn('macos-latest', self.pick(silent, 'window'))

    def test_window_lane_probes_the_mac_again_after_a_two_hour_screen_silent_pause(self):
        # 12-09 15:01 deadlock scenario: screen-silent pause expired (>120m ago)
        # with no passing UI run in the last 2 hours.
        expired = FakeHub([beat(1)], ui_runs=[run(20, status='completed')], jobs={20: [ui_job('failure', 130)]})
        self.assertIn('mac-window', self.pick(expired, 'window'))

    def test_a_real_test_failure_in_the_queue_does_not_pause_either_lane(self):
        # 12-09 15:11 scenario: native failed a real timing assertion on the Mac
        # and gave a verdict; neither build nor window should be paused.
        failed_native = dict(run(5, status='completed'), conclusion='failure', event='merge_group', updated_at=ago(10))
        native = dict(status='completed', conclusion='failure', name='native', completed_at=ago(10),
                      runner_name='OAMacBook-Pro-moments-photo-memory-build',
                      steps=[dict(name=mp.SETUP_STEP, conclusion='success'),
                             dict(name=mp.NATIVE_STEP, conclusion='failure'),
                             dict(name=mp.RUNNER_STEP, conclusion='success'),
                             dict(name=mp.VERDICT_STEP, conclusion='success')])
        hub = FakeHub([beat(1)], runs=[failed_native], jobs={5: [native]})
        self.assertIn('mac-build', self.pick(hub, 'build'))
        self.assertIn('mac-window', self.pick(hub, 'window'))

        failed_ios = dict(run(6, status='completed', path='.github/workflows/ios.yml'),
                          conclusion='failure', event='merge_group', updated_at=ago(10))
        ios = dict(status='completed', conclusion='failure', name='iphone', completed_at=ago(10),
                   runner_name='OAMacBook-Pro-moments-photo-memory-build-2',
                   steps=[dict(name=mp.SETUP_STEP, conclusion='success'),
                          dict(name=mp.VERDICT_STEP, conclusion='success')])
        hub = FakeHub([beat(1)], runs=[failed_ios], jobs={6: [ios]})
        self.assertIn('mac-build', self.pick(hub, 'build'))

        failed_ui = dict(run(7, status='completed', path='.github/workflows/ui-tests.yml'),
                         conclusion='failure', event='merge_group', updated_at=ago(10))
        ui = dict(status='completed', conclusion='failure', name='UI suite, part 1 of 2', completed_at=ago(10),
                  runner_name='OAMacBook-Pro-moments-photo-memory',
                  steps=[dict(name=mp.SETUP_STEP, conclusion='success'),
                         dict(name=mp.SUITE_STEP, conclusion='failure'),
                         dict(name=mp.SCREEN_STEP, conclusion='success')])
        hub = FakeHub([beat(1)], runs=[failed_ui], jobs={7: [ui]})
        self.assertIn('mac-window', self.pick(hub, 'window'))

    def test_a_hung_runner_in_the_queue_pauses_only_the_affected_lane(self):
        # macos.yml still runs the verdict step (without setting given=true)
        # when runner-hung occurs, so RUNNER_STEP failure must take precedence,
        # and must not pause the unrelated window lane.
        failed = dict(run(5, status='completed'), conclusion='failure', event='merge_group', updated_at=ago(10))
        hung = dict(status='completed', conclusion='failure', name='native', completed_at=ago(10),
                    runner_name='OAMacBook-Pro-moments-photo-memory-build',
                    steps=[dict(name=mp.SETUP_STEP, conclusion='success'),
                           dict(name=mp.NATIVE_STEP, conclusion='failure'),
                           dict(name=mp.RUNNER_STEP, conclusion='failure'),
                           dict(name=mp.VERDICT_STEP, conclusion='success')])
        hub = FakeHub([beat(1)], runs=[failed], jobs={5: [hung]})
        self.assertIn('macos-latest', self.pick(hub, 'build'))
        self.assertIn('mac-window', self.pick(hub, 'window'))

    def test_a_down_mac_still_sends_queue_runs_to_github(self):
        self.assertIn('macos-latest', self.pick(FakeHub([beat(1, minutes=200)]), 'build'))


def native_job(watch, minutes, work='success', runner='OAMacBook-Pro-moments-photo-memory-build'):
    return dict(status='completed', runner_name=runner, completed_at=ago(minutes), name='native',
                steps=[dict(name=mp.NATIVE_STEP, conclusion=work), dict(name=mp.RUNNER_STEP, conclusion=watch)])


class HungRunner(unittest.TestCase):
    """12-07: native's test runner never connected on the Mac, even after the
    test daemon was restarted."""

    def pick(self, jobs, lane='build'):
        hub = FakeHub([beat(1)], jobs={30 + i: [j] for i, j in enumerate(jobs)})
        hub.native_runs = [dict(run(30 + i, status='completed'), updated_at=ago(1)) for i in range(len(jobs))]
        out = io.StringIO()
        mp.pick(lane, {}, hub, out, **NO_SLEEP)
        return out.getvalue()

    def test_a_hung_runner_sends_the_build_lane_to_github_for_two_hours(self):
        self.assertIn('macos-latest', self.pick([native_job('failure', 20, work='failure')]))
        self.assertIn('mac-build', self.pick([native_job('failure', 130, work='failure')]))

    def test_a_later_passing_native_job_ends_the_pause(self):
        self.assertIn('mac-build', self.pick([native_job('success', 5), native_job('failure', 20, work='failure')]))

    def test_an_ordinary_test_failure_does_not_pause(self):
        self.assertIn('mac-build', self.pick([native_job('success', 5, work='failure')]))

    def test_the_rescue_runs_such_a_run_again(self):
        stopped = dict(run(30, status='completed'), conclusion='failure', event='pull_request', updated_at=ago(5))
        hub = FakeHub(jobs={30: [native_job('failure', 5, work='failure')]})
        hub.native_runs = [stopped]
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, ['actions/runs/30/rerun'])


class MovedRun(unittest.TestCase):
    def pick(self, hub, attempt, lane='window'):
        out = io.StringIO()
        mp.pick(lane, {'GITHUB_RUN_ID': '7', 'GITHUB_RUN_ATTEMPT': str(attempt)}, hub, out, **NO_SLEEP)
        return out.getvalue()

    def test_a_run_moved_by_the_rescue_goes_to_github(self):
        hub = FakeHub([beat(1)])
        hub.attempts = {'actions/runs/7/attempts/1': 'cancelled'}
        self.assertIn('macos-latest', self.pick(hub, 2))
        self.assertIn('macos-latest', self.pick(hub, 2, lane='build'))

    def test_a_first_try_or_a_re_run_after_a_failure_goes_to_the_mac(self):
        hub = FakeHub([beat(1)])
        hub.attempts = {'actions/runs/7/attempts/1': 'failure'}
        self.assertIn('mac-window', self.pick(hub, 1))
        self.assertIn('mac-window', self.pick(hub, 2))



def setup_failed(id_, minutes=5, runner='OAMacBook-Pro-moments-photo-memory-build', attempt=1):
    """A failed run whose job failed in "Set up job" on the given runner."""
    r = dict(run(id_, status='completed', attempt=attempt), conclusion='failure', event='pull_request',
             updated_at=ago(minutes))
    job = dict(status='completed', conclusion='failure', name='native', runner_name=runner, completed_at=ago(minutes),
               steps=[dict(name='Set up job', conclusion='failure')])
    return r, job


class SetupFailure(unittest.TestCase):
    """12-06 evening: codeload timed out while jobs on the Mac downloaded actions."""

    def pick(self, hub, lane='build', attempt=1):
        out = io.StringIO()
        mp.pick(lane, {'GITHUB_RUN_ID': '7', 'GITHUB_RUN_ATTEMPT': str(attempt)}, hub, out, **NO_SLEEP)
        return out.getvalue()

    def test_a_recent_setup_failure_on_the_mac_sends_new_jobs_to_github(self):
        r, job = setup_failed(5)
        hub = FakeHub([beat(1)], runs=[r], jobs={5: [job]})
        self.assertIn('macos-latest', self.pick(hub))
        self.assertIn('macos-latest', self.pick(hub, lane='window'))

    def test_an_old_one_or_one_on_a_github_mac_does_not(self):
        old, job = setup_failed(5, minutes=45)
        hosted, hosted_job = setup_failed(6, runner='GitHub Actions 1000027780')
        hub = FakeHub([beat(1)], runs=[old, hosted], jobs={5: [job], 6: [hosted_job]})
        self.assertIn('mac-build', self.pick(hub))

    def test_a_test_failure_is_not_a_setup_failure(self):
        r, job = setup_failed(5)
        job['steps'] = [dict(name='Set up job', conclusion='success'), dict(name='Run tests', conclusion='failure')]
        hub = FakeHub([beat(1)], runs=[r], jobs={5: [job]})
        self.assertIn('mac-build', self.pick(hub))

    def test_the_re_run_of_such_a_run_goes_to_github_even_after_the_pause(self):
        r, job = setup_failed(7, minutes=50)
        hub = FakeHub([beat(1)], jobs={7: [job]})
        hub.attempts = {'actions/runs/7/attempts/1': 'failure'}
        self.assertIn('macos-latest', self.pick(hub, attempt=2))

    def test_the_rescue_runs_it_again_once_or_twice(self):
        r, job = setup_failed(5)
        twice, job2 = setup_failed(6, attempt=3)
        twice['head_branch'] = 'c'
        hub = FakeHub(runs=[r, twice], jobs={5: [job], 6: [job2]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, ['actions/runs/5/rerun'])


    def test_counts_the_jobs_failure_time_not_the_runs_end(self):
        # A long UI run's Mac job failed 50 minutes ago; the run ended now.
        r, job = setup_failed(5, minutes=50)
        r['updated_at'] = ago(1)
        hub = FakeHub([beat(1)], runs=[r], jobs={5: [job]})
        self.assertIn('mac-build', self.pick(hub))

    def test_ordinary_failures_do_not_hide_a_setup_failure(self):
        plain = []
        for i in range(10, 16):
            r, job = setup_failed(i)
            job['steps'] = [dict(name='Set up job', conclusion='success'), dict(name='Run tests', conclusion='failure')]
            plain.append((r, job))
        r, job = setup_failed(5)
        hub = FakeHub([beat(1)], runs=[p[0] for p in plain] + [r], jobs=dict([(p[0]['id'], [p[1]]) for p in plain] + [(5, [job])]))
        self.assertIn('macos-latest', self.pick(hub))

    def test_the_rescue_leaves_older_runs_merge_queue_runs_and_heartbeats(self):
        newer = dict(run(4, status='in_progress'), event='pull_request', updated_at=ago(1))
        older, job = setup_failed(5)
        queue, qjob = setup_failed(6)
        queue['event'], queue['head_branch'] = 'merge_group', 'gh-readonly-queue/main/pr-1'
        beat_run, bjob = setup_failed(8)
        beat_run['path'] = '.github/workflows/mac-heartbeat.yml'
        hub = FakeHub(runs=[newer, older, queue, beat_run], jobs={5: [job], 6: [qjob], 8: [bjob]})
        mp.rescue(hub, sleep=lambda s: None)
        self.assertEqual(hub.posts, [])
        # The pick still counts them.
        self.assertIn('macos-latest', self.pick(FakeHub([beat(1)], runs=[older], jobs={5: [job]})))


if __name__ == '__main__':
    unittest.main()
