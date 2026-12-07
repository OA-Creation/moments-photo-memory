#!/usr/bin/env python3
"""Skip a pull request's Mac checks when they already passed for the same
change.

Many threads work at once, so a pull request often takes in main again
(to settle a conflict, often in AGENTS.md, docs or scripts/design_baseline.json)
and every push started the Mac checks over: on 12-06, 115 UI runs on the
owner's Mac were stopped by a newer push, and a UI job waited 100 minutes
there on the median. GitHub's merge queue, the usual answer, is not offered
for a repository owned by a personal account.

So, as a merge queue with "require branches to be up to date" turned off
would: when the pull request's own change to the files this workflow uses
(its `paths` filter) is the same as in an earlier run of this workflow on
this pull request that passed, the Mac jobs are skipped. What came in from
main was checked on main, and main's batch runs the whole suite after
merges. "The same change" is the pull request's diff against where it left
main, without context lines, as `git patch-id` sees it.

  already_passed.py <workflow file>
      env: GH_TOKEN, GITHUB_REPOSITORY, GITHUB_OUTPUT, HEAD_SHA, BASE_SHA,
      HEAD_REF; writes skip=true|false and prints why
"""
import json, os, re, subprocess, sys, urllib.request


def git(*args):
    return subprocess.run(['git', *args], capture_output=True, text=True, check=True).stdout


def workflow_paths(path):
    """The pull_request paths filter of a workflow file (its quoted items)."""
    out, inside = [], False
    with open(path) as f:
        lines = f.readlines()
    for line in lines:
        if re.match(r'\s+paths:', line):
            inside = True
            continue
        if inside:
            m = re.match(r"\s+- '([^']+)'", line)
            if m:
                out.append(m.group(1))
            elif line.strip() and not line.strip().startswith('#'):
                break
    return out


def own_change(head, base, paths):
    """A fingerprint of what the pull request at head changes in paths,
    measured from where it last took in main."""
    start = git('merge-base', base, head).strip()
    diff = subprocess.run(['git', 'diff', '-U0', '--no-color', start, head, '--', *[f':(glob){p}' for p in paths]],
                          capture_output=True, check=True).stdout
    if not diff.strip():
        return 'empty'
    pid = subprocess.run(['git', 'patch-id', '--stable'], input=diff, capture_output=True, check=True).stdout.split()
    return pid[0].decode() if pid else 'empty'


def passed_runs(workflow, head_ref, head_sha):
    """Head commits of earlier runs of this workflow on this branch that
    passed, newest first."""
    url = (f"{os.environ.get('GITHUB_API_URL', 'https://api.github.com')}/repos/{os.environ['GITHUB_REPOSITORY']}"
           f"/actions/workflows/{workflow}/runs?event=pull_request&status=success&per_page=10&branch={head_ref}")
    req = urllib.request.Request(url, headers={'Authorization': f"Bearer {os.environ['GH_TOKEN']}",
                                               'Accept': 'application/vnd.github+json'})
    with urllib.request.urlopen(req, timeout=30) as r:
        runs = json.load(r).get('workflow_runs', [])
    return [(r['id'], r['head_sha']) for r in runs if r['head_sha'] != head_sha]


def decide(workflow, head, base, paths, earlier):
    """(skip, reason)."""
    now = own_change(head, base, paths)
    for run_id, sha in earlier:
        try:
            before = own_change(sha, base, paths)
        except subprocess.CalledProcessError:
            continue  # that commit is not in this checkout
        if before == now:
            return True, (f'this change to the files {workflow} checks already passed in run {run_id} '
                          f'({sha[:7]}); since then only main or other files changed')
    return False, 'no earlier passing run of this exact change'


def main(argv):
    workflow = argv[1]
    try:
        paths = workflow_paths(f'.github/workflows/{workflow}')
        earlier = passed_runs(workflow, os.environ['HEAD_REF'], os.environ['HEAD_SHA'])
        skip, reason = decide(workflow, os.environ['HEAD_SHA'], os.environ['BASE_SHA'], paths, earlier)
    except Exception as e:  # never skip on doubt
        skip, reason = False, f'could not compare with earlier runs ({e})'
    print(f"{'SKIP' if skip else 'RUN'}: {reason}")
    with open(os.environ['GITHUB_OUTPUT'], 'a') as out:
        out.write(f'skip={str(skip).lower()}\n')
    summary = os.environ.get('GITHUB_STEP_SUMMARY')
    if summary:
        with open(summary, 'a') as f:
            f.write(('Mac checks skipped: ' if skip else 'Mac checks run: ') + reason + '\n')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
