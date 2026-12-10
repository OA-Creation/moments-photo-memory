#!/usr/bin/env python3
"""Send Mac jobs to the owner's Mac while it is reachable, and to GitHub's
Macs while it is not (maple, 12-05: "如果本机连接不上了，就把测试都改到
github 的云端上执行").

A lane that works but has fallen behind (one of our jobs has waited 30
minutes for it) also sends our jobs to GitHub's Macs until it catches up.

UI tests (the window lane) also go to GitHub's Macs for two hours after a
UI run on the Mac found its session silent (the runner
account's own background session, scripts/ui_screen_watch.py).

Reachable means the newest finished heartbeat (mac-heartbeat.yml, a
few-second job on the Mac that downloads 256 KB from the host every job's
"Set up job" uses) passed less than 40 minutes ago, and no heartbeat has
waited for the Mac 20 minutes or more. When the newest heartbeat is older
(GitHub fires the 15-minute schedule rarely), the pick asks for one and
waits up to 4 minutes for it. A Mac busy with one of
this repository's own jobs counts as reachable either way.

  mac_pick.py pick --lane build|window   writes runs-on and self to $GITHUB_OUTPUT
      (env: FORK=true|false, MANUAL=<runner input>, SWITCH=<MAC_RUNNER or
      MAC_UI_RUNNER>, ALLOW_IMAGE=true|false)
  mac_pick.py rescue                     cancels runs waiting on a lane that
      started none of ours while one waited 20 minutes (never a run with a job
      running on the Mac, and never a busy lane that is still making progress),
      and runs them again, so their pick job sends them to GitHub's Macs;
      also runs again a UI run that a silent screen stopped in the last hour,
      and a run whose job could not set up (download its actions) on the Mac in
      the last hour

Needs GH_TOKEN (actions: write, to ask for a heartbeat) and GITHUB_REPOSITORY.
"""
import json, os, re, sys, time, urllib.error, urllib.request
from datetime import datetime, timezone

RUNNER_PREFIX = 'OAMacBook-Pro-moments-photo-memory'
LANE_LABEL = 'moments-photo-memory-mac-'
HEARTBEAT = 'mac-heartbeat.yml'
FRESH_MINUTES = 40
WAIT_MINUTES = 20
HOSTED = '"macos-latest"'
UI_WORKFLOW = 'ui-tests.yml'
RESCUE = 'mac-rescue.yml'
LANE_PAUSE_MINUTES = 60
# A lane that works but has fallen this far behind sends our jobs to GitHub's
# Macs too (12-06: the window lane, shared with two other repositories, ran
# one UI job about every 50 minutes while 15 of ours waited up to 5 hours).
BACKLOG_MINUTES = 30
# ...unless GitHub's Macs are behind too (12-06: a UI part sent there waited
# 110 minutes; the account runs 5 macOS jobs at a time). A job queued longer
# than STRAGGLER_MINUTES is left out of both measures: it is waiting for
# something else (a run moved twice, or a lost job).
STRAGGLER_MINUTES = 240
# Jobs of these workflows can run on the Mac; only their runs are read, and a
# rescue scans at most every RESCUE_EVERY_MINUTES. The workflows' token may
# make 1,000 API calls an hour for the whole repository (12-06: a rescue on
# every workflow start and end, reading every open run, used them all up).
MAC_WORKFLOWS = ('macos.yml', 'ui-tests.yml', 'ios.yml', HEARTBEAT)
RESCUE_EVERY_MINUTES = 5
# Longer than any of our jobs should run on that lane: native takes 15 to
# 35 minutes; a UI part is meant to stay under about 30 but ran 54 and 67 on
# 12-06, and its timeout is 90.
RUN_LIMIT_MINUTES = {'build': 60, 'window': 90}
LANE_STEP = {'build': 'Parallel lane was stuck', 'window': 'Window lane was stuck'}
HEARTBEAT_REF = 'main'
REFRESH_SECONDS = 240
SCREEN_STEP = "Check that the Mac's screen answered UI tests"
SCREEN_PAUSE_MINUTES = 120
SUITE_STEP = 'Run UI smoke suite and import check'
# native's test runner never connected on the Mac, even after the step
# restarted the account's test daemon (12-07): the build lane goes to
# GitHub's Macs for SCREEN_PAUSE_MINUTES, like a silent session.
NATIVE_WORKFLOW = 'macos.yml'
NATIVE_STEP = 'Build and test native app'
RUNNER_STEP = "Check that the Mac's test runner connected"
VERDICT_STEP = 'Note that the tests gave a verdict'
SCREEN_RUNS_READ = 20
# After a queue run's job fails on the Mac without giving a test verdict
# (runner lost contact, setup failure, hung runner, silent screen), that lane's
# queue runs use GitHub's Macs this long.
QUEUE_PAUSE_MINUTES = 60
# A job on the Mac that failed in "Set up job" could not download its
# actions (12-06 evening: codeload.github.com timed out after 100 s three
# times on both lanes, so every job sent there failed before a test ran).
# New jobs then go to GitHub's Macs for a while, and the rescue runs such
# failed jobs again.
SETUP_STEP = 'Set up job'
SETUP_PAUSE_MINUTES = 30
SETUP_RUNS_READ = 8


def labels(lane):
    return json.dumps(['self-hosted', 'macOS', 'ARM64', LANE_LABEL + lane])


class ApiError(Exception):
    """An API refusal, with GitHub's reason and, when the token's hourly
    budget is spent, when it comes back."""
    def __init__(self, e, call=''):
        try:
            message = json.loads(e.read() or b'{}').get('message', '')
        except ValueError:
            message = ''
        reset = e.headers.get('X-RateLimit-Reset') if e.headers else None
        self.out_of_budget = (e.headers.get('X-RateLimit-Remaining') == '0') if e.headers else False
        when = (' until ' + datetime.fromtimestamp(int(reset), timezone.utc).strftime('%H:%M UTC')
                if self.out_of_budget and reset else '')
        # Which call: a 403 "not accessible by integration" (12-07, after the
        # move to the organization) could be any of several reads or the
        # heartbeat request.
        super().__init__(f'HTTP {e.code} {message}{when}'.strip() + (f' ({call})' if call else ''))


class GitHub:
    def __init__(self):
        self.repo = os.environ['GITHUB_REPOSITORY']
        self.base = os.environ.get('GITHUB_API_URL', 'https://api.github.com')
        self.token = os.environ['GH_TOKEN']

    def call(self, path, method='GET', data=None):
        req = urllib.request.Request(f'{self.base}/repos/{self.repo}/{path}', method=method,
                                     data=None if data is None else json.dumps(data).encode(), headers={
            'Authorization': f'Bearer {self.token}', 'Accept': 'application/vnd.github+json'})
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                body = r.read()
        except urllib.error.HTTPError as e:
            raise ApiError(e, f'{method} {path.split("?")[0]}') from None
        return json.loads(body) if body else {}

    def get(self, path):
        return self.call(path)

    def post(self, path, data=None):
        return self.call(path, 'POST', data)


def minutes_since(stamp, now):
    return (now - datetime.fromisoformat(stamp.replace('Z', '+00:00'))).total_seconds() / 60


def mac_workflow(run):
    return run.get('path', '').split('/')[-1] in MAC_WORKFLOWS


def busy_with_our_job(hub):
    """True when one of this repository's jobs is running on the Mac now."""
    for run in hub.get('actions/runs?status=in_progress&per_page=30').get('workflow_runs', []):
        if not mac_workflow(run):
            continue
        for job in hub.get(f"actions/runs/{run['id']}/jobs?per_page=100").get('jobs', []):
            if job['status'] == 'in_progress' and (job.get('runner_name') or '').startswith(RUNNER_PREFIX):
                return True
    return False


def heartbeat_verdict(hub, now=None):
    """(reachable, reason, stale): stale when only an old or missing
    heartbeat stands in the way, so a fresh one could settle it."""
    now = now or datetime.now(timezone.utc)
    runs = hub.get(f'actions/workflows/{HEARTBEAT}/runs?per_page=20').get('workflow_runs', [])
    waiting = [r for r in runs if r['status'] != 'completed']
    finished = [r for r in runs if r['status'] == 'completed' and r.get('conclusion') not in ('cancelled', 'skipped')]
    longest = max((minutes_since(r['created_at'], now) for r in waiting), default=0)
    if longest >= WAIT_MINUTES:
        return False, f'a heartbeat has waited {longest:.0f} minutes for the Mac', False
    if not finished:
        return False, 'no finished heartbeat yet', True
    last = finished[0]
    age = minutes_since(last['updated_at'], now)
    if age > FRESH_MINUTES:
        return False, f'the newest heartbeat finished {age:.0f} minutes ago', True
    if last['conclusion'] != 'success':
        return False, f"the newest heartbeat ended in {last['conclusion']} {age:.0f} minutes ago", False
    steps = [s for j in hub.get(f"actions/runs/{last['id']}/jobs").get('jobs', [])
             for s in j.get('steps', []) if s['name'] == 'Fast enough for jobs']
    if not steps or steps[0].get('conclusion') != 'success':
        return False, f'the newest heartbeat, {age:.0f} minutes ago, downloaded too slowly', False
    return True, f'its heartbeat passed {age:.0f} minutes ago', False


def mac_state(hub, now=None, sleep=time.sleep, refresh=True):
    """(reachable, reason). GitHub runs scheduled heartbeats rarely (12-05:
    none in five hours), so an old or missing heartbeat is settled by asking
    for one now and waiting up to REFRESH_SECONDS for it."""
    up, reason, stale = heartbeat_verdict(hub, now)
    if not up and stale and refresh:
        runs = hub.get(f'actions/workflows/{HEARTBEAT}/runs?per_page=5').get('workflow_runs', [])
        if not any(r['status'] != 'completed' for r in runs):
            hub.post(f'actions/workflows/{HEARTBEAT}/dispatches', {'ref': HEARTBEAT_REF})
        for _ in range(REFRESH_SECONDS // 10):
            sleep(10)
            up, reason, stale = heartbeat_verdict(hub)
            if up or not stale:
                break
        else:
            reason = f'a fresh heartbeat did not finish within {REFRESH_SECONDS // 60} minutes ({reason})'
    if up:
        return True, reason
    if busy_with_our_job(hub):
        return True, f'one of our jobs is running there ({reason})'
    return False, reason


def newest_ui_verdict(hub, now=None):
    """(completed_at, 'success' or 'failure') for the newest UI job on the
    Mac in the last two hours that says whether its session answered, or None."""
    return newest_verdict(hub, UI_WORKFLOW, SCREEN_STEP, SUITE_STEP, now)


def newest_verdict(hub, workflow, watch_step, work_step, now=None):
    """(completed_at, 'success' or 'failure') for the newest job of the
    workflow on the Mac in the last two hours whose watch step failed (the
    Mac failed it) or whose watch and work steps both passed, or None.

    Reads the UI runs that changed in those two hours, newest change first,
    not the newest few by creation: a re-run of an older run (12-06 night:
    23:17) sits below newer queued runs, and the pause was missed. Only a Mac job whose tests ran and
    passed shows the session answered; one that stopped early or was
    cancelled says nothing either way."""
    now = now or datetime.now(timezone.utc)
    runs = [run for run in hub.get(f'actions/workflows/{workflow}/runs?per_page=100').get('workflow_runs', [])
            if not run.get('updated_at') or minutes_since(run['updated_at'], now) <= SCREEN_PAUSE_MINUTES]
    # Newest change first; a run's jobs all ended before its last change, so
    # once a verdict is newer than the next run's change, nothing later can
    # be newer.
    runs.sort(key=lambda run: run.get('updated_at') or '', reverse=True)
    newest, read = None, 0
    for run in runs:
        if newest and run.get('updated_at') and run['updated_at'] < newest[0]:
            break
        if read >= SCREEN_RUNS_READ:
            break
        read += 1
        # All attempts: the rescue runs a stopped run again at once, and its
        # new attempt (queued, 12-07 02:19) hides the stop from the default list.
        for job in hub.get(f"actions/runs/{run['id']}/jobs?filter=all&per_page=100").get('jobs', []):
            if not (job.get('runner_name') or '').startswith(RUNNER_PREFIX) or not job.get('completed_at'):
                continue
            steps = {step['name']: step.get('conclusion') for step in job.get('steps', [])}
            if steps.get(watch_step) == 'failure':
                verdict = 'failure'
            elif steps.get(watch_step) == 'success' and steps.get(work_step) == 'success':
                verdict = 'success'
            else:
                continue
            if newest is None or job['completed_at'] > newest[0]:
                newest = (job['completed_at'], verdict)
    return newest


def runner_hung(hub, now=None):
    """A reason when the newest native job on the Mac ended because its test
    runner never connected, even after the account's test daemon was
    restarted, less than two hours ago (12-07: the daemon stayed silent)."""
    now = now or datetime.now(timezone.utc)
    newest = newest_verdict(hub, NATIVE_WORKFLOW, RUNNER_STEP, NATIVE_STEP, now)
    if newest and newest[1] == 'failure':
        age = minutes_since(newest[0], now)
        if age < SCREEN_PAUSE_MINUTES:
            return f"the Mac's test runner did not connect {age:.0f} minutes ago"
    return None


def screen_silent(hub, now=None):
    """A reason when the newest UI job on the Mac found the runner account's
    own session silent (scripts/ui_screen_watch.py) less than two hours ago;
    else None. After two hours UI tests try the Mac again."""
    now = now or datetime.now(timezone.utc)
    newest = newest_ui_verdict(hub, now)
    if newest and newest[1] == 'failure':
        age = minutes_since(newest[0], now)
        if age < SCREEN_PAUSE_MINUTES:
            return f"the runner account's session on the Mac did not answer UI tests {age:.0f} minutes ago"
    return None


def setup_failures(hub, within, now=None, newest_only=False):
    """(run, job, minutes ago) for finished, failed Mac-workflow runs with a
    job that failed in "Set up job" on the owner's Mac in the last `within`
    minutes. Only finished runs are seen, so a set-up failure in a run whose
    other jobs still run counts once that run ends. newest_only keeps the
    newest run per workflow, event and branch, and leaves out merge-queue
    runs and heartbeats: the runs worth running again (an older run, re-run,
    would cancel the newer one through the workflow's concurrency group).
    Reads the jobs of at most SETUP_RUNS_READ runs."""
    now = now or datetime.now(timezone.utc)
    found, seen, read = [], set(), 0
    for run in hub.get('actions/runs?per_page=30').get('workflow_runs', []):
        if not mac_workflow(run):
            continue
        key = (run.get('path'), run.get('event'), run.get('head_branch'))
        newer = key in seen
        seen.add(key)
        if newest_only and (newer or run.get('event') == 'merge_group' or run.get('path', '').endswith(HEARTBEAT)
                            or run.get('run_attempt', 1) >= 3):
            continue
        if (run.get('status') != 'completed' or run.get('conclusion') != 'failure'
                or minutes_since(run['updated_at'], now) > within):
            continue
        if read >= SETUP_RUNS_READ:
            break
        read += 1
        job = setup_failed_job(hub.get(f"actions/runs/{run['id']}/jobs?per_page=100").get('jobs', []))
        if job:
            age = minutes_since(job.get('completed_at') or run['updated_at'], now)
            if age <= within:
                found.append((run, job, age))
    return found


def setup_failed_job(jobs):
    """The first job that failed in "Set up job" on the owner's Mac, or None."""
    for job in jobs:
        if lane_of_runner(job.get('runner_name')) and any(
                st['name'] == SETUP_STEP and st.get('conclusion') == 'failure' for st in job.get('steps', [])):
            return job
    return None


def setup_failed(hub, now=None):
    """A reason when a job on the Mac could not set up (download its
    actions) in the last SETUP_PAUSE_MINUTES."""
    failures = setup_failures(hub, SETUP_PAUSE_MINUTES, now)
    if not failures:
        return None
    age = min(age for _, _, age in failures)
    return f'a job on the Mac could not download its actions {age:.0f} minutes ago'


def gave_verdict(job):
    """True when a Mac job's own tests ran and gave a verdict rather than
    ending in an infrastructure failure (Set up job failure, hung test runner,
    silent screen, or a runner that dropped before tests finished)."""
    steps = {step['name']: step.get('conclusion') for step in job.get('steps', [])}
    if (steps.get(SETUP_STEP) == 'failure'
            or steps.get(RUNNER_STEP) == 'failure'
            or steps.get(SCREEN_STEP) == 'failure'):
        return False
    if steps.get(VERDICT_STEP) == 'success':
        return True
    if steps.get(SCREEN_STEP) == 'success' and steps.get(SUITE_STEP) in ('success', 'failure'):
        return True
    return False


def queue_trouble(hub, lane, now=None):
    """A reason to keep a merge-queue run off the Mac: a queue run's job on
    this lane failed on the Mac without giving a test verdict in the last
    QUEUE_PAUSE_MINUTES. Real test failures do not pause the queue, and the
    window lane tries the Mac again once any screen-silent pause expires.
    Finished runs that passed count too: their job on the Mac may have failed
    without a verdict and passed again on GitHub's Macs (native-again,
    iphone-again)."""
    now = now or datetime.now(timezone.utc)
    read = 0
    for run in hub.get('actions/runs?event=merge_group&status=completed&per_page=30').get('workflow_runs', []):
        if not mac_workflow(run) or minutes_since(run['updated_at'], now) > QUEUE_PAUSE_MINUTES:
            continue
        if read >= 3:
            break
        read += 1
        for job in hub.get(f"actions/runs/{run['id']}/jobs?filter=all&per_page=100").get('jobs', []):
            if (lane_of_runner(job.get('runner_name')) == lane and job.get('conclusion') == 'failure'
                    and not gave_verdict(job)
                    and minutes_since(job.get('completed_at') or run['updated_at'], now) <= QUEUE_PAUSE_MINUTES):
                return f"a queue run's {job.get('name')} failed on the Mac without a verdict lately"
    return None


def moved_off_mac(hub, env):
    """A reason when this run is a re-run of a try that was stopped (a rescue
    cancels a waiting run and runs it again, and by then the queue it waited
    in may look empty, 12-06), or of a try whose job could not set up on the
    Mac (by now that failure may be older than the pause)."""
    run_id, attempt = env.get('GITHUB_RUN_ID'), int(env.get('GITHUB_RUN_ATTEMPT') or 1)
    if not run_id or attempt < 2:
        return None
    conclusion = hub.get(f'actions/runs/{run_id}/attempts/{attempt - 1}').get('conclusion')
    if conclusion == 'cancelled':
        return 'the previous try of this run was stopped while it waited, so this try goes elsewhere'
    if conclusion == 'failure' and setup_failed_job(
            hub.get(f'actions/runs/{run_id}/attempts/{attempt - 1}/jobs?per_page=100').get('jobs', [])):
        return 'the previous try of this run could not download its actions on the Mac'
    return None


def pick(lane, env, hub, out, sleep=time.sleep):
    def choose(runs_on, self_, reason):
        where = "the owner's Mac" if self_ else runs_on.strip('"')
        print(f'PICK {where}: {reason}')
        out.write(f'runs-on={runs_on}\nself={str(self_).lower()}\n')
        summary = env.get('GITHUB_STEP_SUMMARY')
        if summary:
            with open(summary, 'a') as f:
                f.write(f'Mac for this run: {where} ({reason})\n')
        return 0

    manual, switch = env.get('MANUAL', ''), env.get('SWITCH', '')
    if env.get('FORK') == 'true':
        return choose(HOSTED, False, "a fork's pull request never goes to the owner's Mac")
    queue = env.get('GITHUB_EVENT_NAME') == 'merge_group'
    if queue:
        # A failure in the queue throws the pull request out of it (12-07: two
        # PRs thrown out by a test runner that hung on the Mac), so the queue
        # uses the Mac only while it is known to work, and GitHub's Macs
        # otherwise. maple prefers the Mac: GitHub's took 40 to 60 minutes a PR.
        try:
            trouble = queue_trouble(hub, lane)
        except Exception as e:
            trouble = f'the queue could not check the Mac ({e})'
        if trouble:
            return choose(HOSTED, False, f'merge queue: {trouble}')
    if manual == 'self':
        return choose(labels(lane), True, 'the manual run asked for it')
    if manual == 'hosted':
        return choose(HOSTED, False, 'the manual run asked for a GitHub Mac')
    if manual:
        if env.get('ALLOW_IMAGE') == 'true' and re.fullmatch(r'macos-[a-z0-9.-]+', manual):
            return choose(json.dumps(manual), False, 'the manual run asked for this image')
        print(f'::error::Unknown runner input: {manual}')
        return 1
    if switch == 'hosted':
        return choose(HOSTED, False, 'maple set the switch to "hosted"')
    try:
        moved = moved_off_mac(hub, env)
        if moved:
            return choose(HOSTED, False, moved)
        up, reason = mac_state(hub, sleep=sleep)
        if up:
            pairs = open_jobs(hub)
            stuck, crowded = stuck_lanes(pairs).get(lane), crowded_lanes(pairs).get(lane)
            problem = (f'its {lane} lane has started none of our jobs while one waited {stuck[0]:.0f} minutes' if stuck
                       else f'one of our jobs has waited {crowded[0]:.0f} minutes for its {lane} lane' if crowded
                       else lane_paused(hub, lane) or setup_failed(hub)
                       or (screen_silent(hub) if lane == 'window' else runner_hung(hub)))
            if problem:
                up, reason = False, problem
    except Exception as e:  # an unreadable API never strands a job
        up, reason = False, f'the heartbeat could not be read ({e})'
    return choose(labels(lane), True, reason) if up else choose(HOSTED, False, reason)


def lane_of_job(job):
    """The Mac lane a job asks for, or None (a GitHub Mac or Linux)."""
    for label in job.get('labels', []):
        if label == LANE_LABEL + 'build':
            return 'build'
        if label in (LANE_LABEL + 'window', 'moments-photo-memory-mac'):
            return 'window'
    return None


def lane_of_runner(name):
    if not (name or '').startswith(RUNNER_PREFIX):
        return None
    return 'build' if name.startswith(RUNNER_PREFIX + '-build') else 'window'


def open_jobs(hub, now=None):
    """(run, job) for every job of this repository's running Mac-workflow
    runs, and of its queued ones that started long enough ago for a job to
    have waited WAIT_MINUTES."""
    now = now or datetime.now(timezone.utc)
    pairs = []
    for status in ('queued', 'in_progress'):
        for run in hub.get(f'actions/runs?status={status}&per_page=50').get('workflow_runs', []):
            started = run.get('run_started_at') or run.get('created_at')
            if not mac_workflow(run) or (status == 'queued' and started
                                         and minutes_since(started, now) < min(WAIT_MINUTES, BACKLOG_MINUTES)):
                continue
            for job in hub.get(f"actions/runs/{run['id']}/jobs?per_page=100").get('jobs', []):
                pairs.append((run, job))
    return pairs


def stuck_lanes(pairs, now=None):
    """{lane: (minutes, runs)} for each Mac lane that has taken none of our
    jobs while one waited WAIT_MINUTES, and runs none of ours that started in
    the last RUN_LIMIT_MINUTES (a job waiting in the Mac's guard counts as
    running). So its runner is gone (the Mac off or asleep, its account
    logged out, the runner stopped) or hangs on one job."""
    now = now or datetime.now(timezone.utc)
    # A lane is busy while one of our jobs runs on it, but not one that has
    # run far longer than a job there should (12-06: a UI job ran over an hour
    # on a screen that did not answer while 13 waited behind it).
    busy = {lane_of_runner(job.get('runner_name')) for _, job in pairs
            if job['status'] == 'in_progress' and job.get('started_at')
            and minutes_since(job['started_at'], now) < RUN_LIMIT_MINUTES.get(lane_of_runner(job.get('runner_name')), 0)}
    # A lane that finished one of our jobs lately is working too.
    busy |= {lane_of_runner(job.get('runner_name')) for _, job in pairs
             if job['status'] == 'completed' and job.get('completed_at')
             and minutes_since(job['completed_at'], now) < WAIT_MINUTES}
    on_mac = runs_on_mac(pairs)
    stuck = {}
    for run, job in pairs:
        lane = lane_of_job(job)
        if job['status'] != 'queued' or not lane or lane in busy:
            continue
        waited = minutes_since(job['created_at'], now)
        if waited >= WAIT_MINUTES:
            longest, runs = stuck.get(lane, (0, []))
            # Never a run with a job running on the Mac: cancelling it stops
            # that job too (12-06: a UI part 54 minutes in).
            if run['id'] not in on_mac and all(r['id'] != run['id'] for r in runs):
                runs.append(run)
            stuck[lane] = (max(longest, waited), runs)
    return stuck


def runs_on_mac(pairs):
    """Ids of the runs with a job running on the owner's Mac now."""
    return {run['id'] for run, job in pairs
            if job['status'] == 'in_progress' and lane_of_runner(job.get('runner_name'))}


def hosted_behind(pairs, now=None):
    """Minutes our oldest job has waited for GitHub's Macs, if
    BACKLOG_MINUTES or more."""
    now = now or datetime.now(timezone.utc)
    waits = [minutes_since(job['created_at'], now) for _, job in pairs
             if job['status'] == 'queued' and any(l.startswith('macos-') for l in job.get('labels', []))]
    waits = [w for w in waits if w < STRAGGLER_MINUTES]
    longest = max(waits, default=0)
    return longest if longest >= BACKLOG_MINUTES else None


def crowded_lanes(pairs, now=None):
    """{lane: (minutes, runs)} for each Mac lane where one of our jobs has
    waited BACKLOG_MINUTES, even while the lane runs our jobs. runs leaves out
    every run with a job running on the Mac, so moving one never stops work
    in progress. Empty while GitHub's Macs are behind too: then the Mac,
    which maple prefers, keeps its queue."""
    now = now or datetime.now(timezone.utc)
    if hosted_behind(pairs, now):
        return {}
    on_mac = runs_on_mac(pairs)
    crowded = {}
    for run, job in pairs:
        lane = lane_of_job(job)
        if job['status'] != 'queued' or not lane:
            continue
        waited = minutes_since(job['created_at'], now)
        if BACKLOG_MINUTES <= waited < STRAGGLER_MINUTES:
            longest, runs = crowded.get(lane, (0, []))
            if run['id'] not in on_mac and all(r['id'] != run['id'] for r in runs):
                runs.append(run)
            crowded[lane] = (max(longest, waited), runs)
    return crowded


def lane_paused(hub, lane, now=None):
    """A reason when a rescue moved jobs off this lane in the last hour."""
    now = now or datetime.now(timezone.utc)
    for run in hub.get(f'actions/workflows/{RESCUE}/runs?status=success&per_page=10').get('workflow_runs', []):
        age = minutes_since(run['updated_at'], now)
        if age >= LANE_PAUSE_MINUTES:
            break
        for job in hub.get(f"actions/runs/{run['id']}/jobs").get('jobs', []):
            if any(st['name'] == LANE_STEP[lane] and st.get('conclusion') == 'success' for st in job.get('steps', [])):
                return f'jobs were moved off its {lane} lane {age:.0f} minutes ago'
    return None


def silent_screen_runs(hub, now=None, workflow=UI_WORKFLOW, step=SCREEN_STEP):
    """The newest run of the workflow per branch and event, finished in the
    last hour, whose Mac job the Mac failed (by default: UI runs stopped
    because the session was silent)."""
    now = now or datetime.now(timezone.utc)
    found, seen = [], set()
    for run in hub.get(f'actions/workflows/{workflow}/runs?per_page=20').get('workflow_runs', []):
        key = (run.get('event'), run.get('head_branch'))
        if key in seen:
            continue
        seen.add(key)
        if (run['status'] != 'completed' or run.get('conclusion') != 'failure' or run.get('run_attempt', 1) >= 3
                or run.get('event') == 'merge_group' or minutes_since(run['updated_at'], now) > 60):
            continue
        jobs = hub.get(f"actions/runs/{run['id']}/jobs?per_page=100").get('jobs', [])
        if any(st['name'] == step and st.get('conclusion') == 'failure' for j in jobs for st in j.get('steps', [])):
            found.append(run)
    return found


def rescued_lately(hub, own_id, now=None):
    """Minutes since the last rescue that scanned, if under
    RESCUE_EVERY_MINUTES (a rescue that found it too soon cancels itself, so
    only scans end in success)."""
    now = now or datetime.now(timezone.utc)
    for run in hub.get(f'actions/workflows/{RESCUE}/runs?status=success&per_page=3').get('workflow_runs', []):
        if str(run['id']) == str(own_id):
            continue
        age = minutes_since(run.get('run_started_at') or run['created_at'], now)
        return age if age < RESCUE_EVERY_MINUTES else None
    return None


def rescue(hub, sleep=time.sleep, out=None):
    """Moves runs off a stuck lane, and runs again UI runs a silent screen
    stopped (plus hung native runners and Mac Set up job failures). Never
    cancels runs waiting on a busy (crowded) lane that is still making
    progress. Needs no heartbeat: it only looks at our own waiting jobs."""
    for run in silent_screen_runs(hub):
        print(f"Running UI run {run['id']} ({run.get('head_branch')}) again on GitHub's Macs: the Mac's screen was silent")
        hub.post(f"actions/runs/{run['id']}/rerun")
    for run in silent_screen_runs(hub, workflow=NATIVE_WORKFLOW, step=RUNNER_STEP):
        print(f"Running run {run['id']} ({run.get('head_branch')}) again on GitHub's Macs: the Mac's test runner did not connect")
        hub.post(f"actions/runs/{run['id']}/rerun")
    for run, job, _ in setup_failures(hub, LANE_PAUSE_MINUTES, newest_only=True):
        print(f"Running run {run['id']} ({run.get('head_branch')}) again on GitHub's Macs: "
              f"{job.get('name')} could not download its actions on the Mac")
        try:  # all jobs, so the pick runs again
            hub.post(f"actions/runs/{run['id']}/rerun")
        except ApiError as e:  # already running again (someone re-ran it)
            print(f'::warning::Could not run it again: {e}')
    pairs = open_jobs(hub)
    stuck = stuck_lanes(pairs)
    if not stuck:
        print("No Mac lane is stuck.")
    moving = []
    for lane, (waited, runs) in stuck.items():
        print(f"The owner's Mac has started none of our jobs on its {lane} lane while one waited {waited:.0f} minutes")
        if not runs:
            print(f"Every run waiting for it has a job running on the Mac, so none is moved")
            continue
        if out:
            out.write(f'stuck_{lane}=true\n')
        moving += runs
    cancelled, seen = [], set()
    for run in moving:
        # A merge-queue run is never cancelled: the queue would drop its pull
        # requests. Its pick already chose the lane when it started.
        if (run['id'] in seen or run.get('path', '').endswith(HEARTBEAT) or run.get('run_attempt', 1) >= 3
                or run.get('event') == 'merge_group'):
            continue
        seen.add(run['id'])
        # Read its jobs again: one may have started on the Mac since the scan.
        jobs = hub.get(f"actions/runs/{run['id']}/jobs?per_page=100").get('jobs', [])
        if runs_on_mac([(run, job) for job in jobs]):
            print(f"Leaving run {run['id']}: a job of it started on the Mac meanwhile")
            continue
        print(f"Moving run {run['id']} ({run['name']}, {run.get('head_branch')}) to GitHub's Macs")
        hub.post(f"actions/runs/{run['id']}/cancel")
        cancelled.append(run)
    # Cancel them all first, then run each again once it has stopped, so
    # many waiting runs move in one go.
    for run in cancelled:
        for _ in range(36):
            if hub.get(f"actions/runs/{run['id']}")['status'] == 'completed':
                hub.post(f"actions/runs/{run['id']}/rerun")
                break
            sleep(5)
        else:
            print(f"::warning::Run {run['id']} did not finish cancelling; the next rescue tries again")
    return 0


def rescue_once(hub, env):
    """A rescue, unless one scanned in the last RESCUE_EVERY_MINUTES (a
    manual run always scans)."""
    own = env.get('GITHUB_RUN_ID')
    lately = None if env.get('GITHUB_EVENT_NAME') == 'workflow_dispatch' else rescued_lately(hub, own)
    if lately is not None and own:
        print(f'A rescue scanned {lately:.0f} minutes ago; this one stops.')
        hub.post(f'actions/runs/{own}/cancel')
        time.sleep(60)
        return 0
    with open(env.get('GITHUB_OUTPUT', os.devnull), 'a') as out:
        return rescue(hub, out=out)


def main(argv):
    hub = GitHub()
    if argv[1:2] == ['pick'] and len(argv) == 4 and argv[2] == '--lane' and argv[3] in ('build', 'window'):
        with open(os.environ['GITHUB_OUTPUT'], 'a') as out:
            return pick(argv[3], os.environ, hub, out)
    if argv[1:] == ['rescue']:
        try:
            return rescue_once(hub, os.environ)
        except ApiError as e:
            if not e.out_of_budget:
                raise
            # The picks send jobs to GitHub's Macs meanwhile.
            print(f"::warning::The workflows' API budget is spent ({e}); the next rescue tries again")
            return 0
    print(__doc__)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv))
