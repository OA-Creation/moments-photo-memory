#!/usr/bin/env python3
"""Check main's Mac workflows in batches of merges.

main no longer runs the Mac workflows on every merge. This runs on Linux
(.github/workflows/main-batch.yml) on every merge, when a batch's Mac run
ends, and hourly, and does three things:

1. Closes the last batch: once the runs it started have finished, the batch
   commit's status `batch-checks` turns from pending to success or failure,
   so a red batch shows on main's commit list. A red batch also fails this
   job. A red batch is read again on each run, so re-running its failed run
   (once, for a runner loss or a flaky test) turns it green.
2. Starts the next batch on main once 3 merges since the last batch touch
   the Mac workflows' files, or once the oldest of them has waited 3 hours.
   Each workflow starts only when its own path filter (read from its
   `pull_request` trigger) matches a waiting merge; ui-tests.yml runs its
   whole suite. Only one batch runs at a time.
3. Once a day, a batch that starts ui-tests.yml also runs it on GitHub's
   image of the oldest macOS the app supports (macOS 15) with
   `daily_check`: the core list with the app keeping the Release build's
   defaults. The batch waits for this run too, and turns red when it
   fails. Daily runs are told from the regular ones by their title
   ("Daily check on macos-15: ..."). A daily run that could not be started
   never holds up or fails a batch: the batch closes on its other runs,
   and the next batch tries again. macos.yml takes `daily_check` as well
   (the app's unit tests and the MomentsCore tests on macOS 15); it joins
   DAILY_STARTED once every unit test passes there, and until then runs
   only by hand.

Usage: main_batch_gate.py [--dry-run] [--force]   (needs gh; GH_TOKEN in CI)
"""
import fnmatch, json, os, re, subprocess, sys
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONTEXT = 'batch-checks'
BOT = 'github-actions[bot]'
WORKFLOWS = {'macos.yml': [], 'ui-tests.yml': ['-f', 'suite=smoke']}
MIN_MERGES = 3
MAX_WAIT_HOURS = 3
LOOKBACK = 50
# The daily check: macOS 15 is the oldest macOS the app supports (and the
# partner's Mac runs 15 or later), while every other Mac check runs on the
# newest. A batch includes it when the workflow's last one started this
# many hours ago or more (about once a day, as batches come every few hours).
DAILY_IMAGE = 'macos-15'
DAILY_HOURS = 20
DAILY = {w: [*args, '-f', f'runner={DAILY_IMAGE}', '-f', 'daily_check=true'] for w, args in WORKFLOWS.items()}
# The workflows whose daily check a batch starts. macos.yml's joins once
# every unit test passes on macOS 15 (a batch would turn red every day
# before that); until then it runs only by hand.
DAILY_STARTED = ['ui-tests.yml']
# The title the workflows give a daily check's run (their run-name).
DAILY_TITLE = 'Daily check'
# How a batch's pending status names the daily runs it started.
DAILY_LABEL = f'daily check on {DAILY_IMAGE}'


def repo_from_url(url):
    match = re.search(r'github\.com[:/]+([^/]+/[^/]+?)(\.git)?/?$', url)
    return match.group(1) if match else None


def started_workflows(description):
    """The workflows a batch started, as its pending status names them."""
    return [w for w in WORKFLOWS if w in (description or '')] or list(WORKFLOWS)


def daily_workflows(description):
    """The workflows whose daily check a batch also started."""
    _, found, tail = (description or '').partition(DAILY_LABEL)
    return [w for w in WORKFLOWS if found and w in tail]


def is_daily(run):
    """A daily check's run, by the title its workflow gives it."""
    return (run.get('display_title') or '').startswith(DAILY_TITLE)


def run_label(run):
    """A run's workflow, and the image of a daily check's run. A run's
    `name` is its title when the workflow sets run-name, so a daily run's
    reads "Daily check on macos-15: macOS UI tests"."""
    if is_daily(run):
        return f"{run['display_title'].split(': ', 1)[-1]} on {DAILY_IMAGE}"
    return run['name']


def started_by_bot(run):
    # `actor` stays the bot when someone re-runs one of its runs (only
    # `triggering_actor` becomes that person), so a re-run still counts.
    return (run.get('actor') or {}).get('login') == BOT


def daily_due(hub, workflow):
    """hub.daily_due, but a failed look counts as not due: the batch starts
    without its daily check, and a later batch tries again."""
    try:
        return hub.daily_due(workflow)
    except subprocess.CalledProcessError as e:
        print(f'::warning::Could not tell whether the {DAILY_LABEL} of {workflow} is due '
              f'({(e.stderr or "").strip()[:100]}); this batch starts without it')
        return False


def hours_since(stamp, now=None):
    now = now or datetime.now(timezone.utc)
    return (now - datetime.fromisoformat(stamp.replace('Z', '+00:00'))).total_seconds() / 3600


def repo():
    if os.environ.get('GITHUB_REPOSITORY'):
        return os.environ['GITHUB_REPOSITORY']
    url = subprocess.run(['git', '-C', str(ROOT), 'remote', 'get-url', 'origin'],
                         capture_output=True, text=True, check=True).stdout.strip()
    name = repo_from_url(url)
    if not name:
        sys.exit(f'cannot tell the repository from {url!r}; set GITHUB_REPOSITORY')
    return name


def trigger_paths(text):
    """The pull_request trigger's path filter of a workflow: ('paths' or
    'paths-ignore', [patterns]). A small reader for this repo's layout."""
    lines = text.splitlines()
    start = next(i for i, l in enumerate(lines) if l.strip() == 'pull_request:')
    kind, patterns = None, []
    for line in lines[start + 1:]:
        if line and not line.startswith('    '):
            break
        stripped = line.strip()
        key = re.match(r'(paths|paths-ignore):(\s+&\S+)?$', stripped)
        if key:
            kind = key.group(1)
        elif kind and stripped.startswith('- '):
            patterns.append(stripped[2:].strip().strip('\'"'))
        elif kind and stripped and not stripped.startswith('#'):
            break
    return kind, patterns


def matches(path, pattern):
    if pattern.endswith('/**'):
        return path.startswith(pattern[:-2])
    if pattern.startswith('**'):
        return fnmatch.fnmatch(path, '*' + pattern[2:])
    return fnmatch.fnmatch(path, pattern)


def triggers(files, kind, patterns):
    if kind == 'paths':
        return any(matches(f, p) for f in files for p in patterns)
    if kind == 'paths-ignore':
        return any(not any(matches(f, p) for p in patterns) for f in files)
    return bool(files)


def is_due(app_merges, waited_hours, force=False):
    return app_merges > 0 and (force or app_merges >= MIN_MERGES or waited_hours >= MAX_WAIT_HOURS)


def batch_result(runs, workflows=()):
    """None while any run is unfinished; else (state, description). The
    description keeps the workflow file names, so a red batch can be read
    again after a re-run."""
    if any(r['status'] != 'completed' for r in runs):
        return None
    head = f"Mac batch ({', '.join(workflows)})" if workflows else 'Mac batch'
    bad = [r for r in runs if r['conclusion'] not in ('success', 'skipped')]
    if not bad:
        daily = f' and {DAILY_LABEL}' if any(is_daily(r) for r in runs) else ''
        return 'success', f'{head}{daily} passed'
    # A daily run's label already ends "on macos-15", which keeps four runs
    # that ended in failure within the 140 characters GitHub keeps (longer
    # conclusions, such as timed_out, may lose the end of the last name).
    names = ', '.join(f"{run_label(r)} {r['conclusion']}" for r in bad)
    return 'failure', f'{head}: {names}'[:140]


class GitHub:
    def __init__(self, name, dry):
        self.repo, self.dry = name, dry

    def gh(self, *args):
        return subprocess.run(['gh', *args], capture_output=True, text=True, check=True).stdout

    def api(self, path):
        return json.loads(self.gh('api', f'repos/{self.repo}/{path}'))

    def status(self, sha, state, desc, url=None):
        print(f'status {CONTEXT}={state} on {sha[:7]}: {desc}')
        if self.dry:
            return
        args = ['api', '-X', 'POST', f'repos/{self.repo}/statuses/{sha}', '-f', f'state={state}',
                '-f', f'context={CONTEXT}', '-f', f'description={desc[:140]}']
        if url:
            args += ['-f', f'target_url={url}']
        self.gh(*args)

    def dispatch(self, workflow, extra):
        print(f'start {workflow} on main')
        if not self.dry:
            self.gh('workflow', 'run', workflow, '--repo', self.repo, '--ref', 'main', *extra)

    def batch_runs(self, since, workflows, daily=()):
        """The newest run the bot started since the batch began, per
        workflow, and per workflow in `daily` also its daily check's."""
        runs = []
        for workflow in workflows:
            data = self.api(f'actions/workflows/{workflow}/runs?event=workflow_dispatch&branch=main'
                            f'&created=>={since}&per_page=20')
            mine = [r for r in data.get('workflow_runs', []) if started_by_bot(r)]
            for daily_run in ((False, True) if workflow in daily else (False,)):
                found = [r for r in mine if is_daily(r) == daily_run]
                if found:
                    runs.append(max(found, key=lambda r: r['created_at']))
        return runs

    def daily_due(self, workflow):
        """True when the bot started no daily check of `workflow` on main
        in the last DAILY_HOURS."""
        data = self.api(f'actions/workflows/{workflow}/runs?event=workflow_dispatch&branch=main&per_page=50')
        last = [r['created_at'] for r in data.get('workflow_runs', []) if started_by_bot(r) and is_daily(r)]
        return not last or hours_since(max(last)) >= DAILY_HOURS


def main(argv=None, hub=None):
    argv = sys.argv[1:] if argv is None else argv
    dry = '--dry-run' in argv
    force = '--force' in argv or os.environ.get('FORCE') == 'true'
    hub = hub or GitHub(repo(), dry)
    filters = {w: trigger_paths((ROOT / '.github/workflows' / w).read_text()) for w in WORKFLOWS}
    commits = hub.api(f'commits?sha=main&per_page={LOOKBACK}')
    head = commits[0]['sha']
    failed = False

    # Walk back to the last batch: the newest commit whose latest
    # batch-checks status is pending, success or failure.
    pending, marker = [], None
    for c in commits:
        mine = [s for s in hub.api(f"commits/{c['sha']}/statuses?per_page=100") if s['context'] == CONTEXT]
        if mine and mine[0]['state'] in ('pending', 'success', 'failure'):
            # Statuses come newest first; the batch started with its newest
            # pending one, and its runs were created after that (a re-run
            # keeps its run's creation time).
            start = next((x for x in mine if x['state'] == 'pending'), mine[0])
            marker = (c, mine[0], start)
            break
        pending.append(c)

    if marker and marker[1]['state'] in ('pending', 'failure'):
        c, s, start = marker
        workflows = started_workflows(start.get('description'))
        daily = daily_workflows(start.get('description'))
        runs = hub.batch_runs(start['created_at'], workflows, daily)
        regular = [r for r in runs if not is_daily(r)]
        age = hours_since(start['created_at'])
        result = None
        if len(runs) == len(workflows) + len(daily):
            result = batch_result(runs, workflows)
        elif len(regular) == len(workflows) and age > 0.5:
            # A daily run that never appeared could not be started (the
            # gate warned when it tried): the batch closes on the rest, and
            # the next batch starts the daily check again.
            result = batch_result(runs, workflows)
        if result is None and s['state'] == 'pending' and len(regular) < len(workflows) and age > 0.5:
            result = ('error', f"Mac batch ({', '.join(workflows)}): its runs were not found")
        if result is None:
            if s['state'] == 'pending':
                print(f"the batch on {c['sha'][:7]} is still running; one batch at a time")
                return 0
            print(f"the red batch on {c['sha'][:7]} is being run again")
            failed = True
        elif (result[0], result[1]) != (s['state'], s.get('description')):
            # The link goes to the first failed run, else the first run.
            bad = [r for r in runs if r.get('status') == 'completed' and r.get('conclusion') not in ('success', 'skipped')]
            hub.status(c['sha'], *result, url=((bad or runs)[0]['html_url'] if runs else None))
            failed = result[0] != 'success'
        else:
            print(f"the last batch, on {c['sha'][:7]}, is still red: {s.get('description')}")
            failed = True

    want, app = {}, []
    for c in pending:
        files = [f['filename'] for f in hub.api(f"commits/{c['sha']}").get('files', [])]
        hit = [w for w, (kind, pats) in filters.items() if triggers(files, kind, pats)]
        for w in hit:
            want[w] = True
        if hit:
            app.append(c)
    now = datetime.now(timezone.utc)
    oldest = min((datetime.fromisoformat(c['commit']['committer']['date'].replace('Z', '+00:00')) for c in app),
                 default=None)
    waited = (now - oldest).total_seconds() / 3600 if oldest else 0.0
    print(f'main {head[:7]}: {len(pending)} merges since the last batch, {len(app)} touch the Mac '
          f'workflows, oldest waiting {waited:.1f} h')
    for c in pending:
        print(f"  {'*' if c in app else ' '} {c['sha'][:7]} {c['commit']['message'].splitlines()[0][:72]}")

    if is_due(len(app), waited, force):
        started = [w for w in WORKFLOWS if want.get(w)]
        daily = [w for w in started if w in DAILY_STARTED and daily_due(hub, w)]
        description = f"Mac batch started for {len(app)} merge(s): {', '.join(started)}"
        if daily:
            description += f"; {DAILY_LABEL}: {', '.join(daily)}"
        # The pending mark goes first, so a failed start is never repeated
        # every hour; a failed start turns it into an error and the next
        # run tries again.
        hub.status(head, 'pending', description)
        try:
            for w in started:
                hub.dispatch(w, WORKFLOWS[w])
        except subprocess.CalledProcessError as e:
            hub.status(head, 'error', f'Mac batch could not start: {e.stderr.strip()[:100]}')
            return 1
        # A daily run that cannot start must not undo the batch: an errored
        # batch is started again on the next run, which would start its
        # regular runs a second time while the first ones still run.
        failed_daily = []
        for w in daily:
            try:
                hub.dispatch(w, DAILY[w])
            except subprocess.CalledProcessError as e:
                failed_daily.append(w)
                print(f'::warning::The {DAILY_LABEL} of {w} could not start ({e.stderr.strip()[:100]}); '
                      'the batch closes without it and the next batch tries again')
        line = f"Started {', '.join(started)} on `{head[:7]}` for {len(app)} merge(s)"
        if daily:
            line += f", with the {DAILY_LABEL} of {', '.join(w for w in daily if w not in failed_daily) or 'none'}"
    elif app:
        line = f'Not due: {len(app)} merge(s) waiting, {waited:.1f} h; starts at {MIN_MERGES} or {MAX_WAIT_HOURS} h'
    else:
        line = 'Nothing for the Mac workflows since the last batch'
    print(line)
    summary = os.environ.get('GITHUB_STEP_SUMMARY')
    if summary:
        with open(summary, 'a') as f:
            f.write(line + '\n')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
