#!/usr/bin/env python3
"""The commit messages that belong to a pull request.

The guard checks let a pull request through on a line in its description
or in a commit message, such as "Docs-not-needed: <reason>". `git log
base..HEAD` is not enough to find those commit messages: when a branch is
used again after its pull request was squash-merged, the old commits are
still not ancestors of main (main holds their change under one squash
commit), so their reasons would let a later, different change through.

A commit counts here only while its change is still part of the pull
request: a line it added or removed is still added or removed in the whole
diff, `base...HEAD`. Lines with fewer than three letters or digits (a lone
brace, a blank line) don't decide it, since any change may repeat them.
A commit that changes nothing telling (`git commit --allow-empty`, say)
counts when it comes after a commit that counts, so a reason added later
that way still holds. A merge commit never counts. The pull request's
description always does, so that is the best place for a reason.
"""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

DIFF = ('--no-color', '--no-ext-diff', '--no-renames', '--src-prefix=a/', '--dst-prefix=b/', '-U0')
WORD = re.compile(r'\w')


def git(root: Path, *args: str) -> str:
    return subprocess.run(['git', *args], cwd=root, capture_output=True, text=True, check=True).stdout


def changed_lines(diff: str) -> set[tuple[str, str]]:
    """(file, "+line" or "-line") for each telling line a diff adds or
    removes, and (file, "binary") for a binary file it changes."""
    lines, path, header = set(), None, False
    for line in diff.split('\n'):
        if line.startswith('diff --git '):
            path, header = line.rsplit(' b/', 1)[-1], True
        elif header and line.startswith(('--- ', '+++ ')):
            name = line[4:]
            if name != '/dev/null':
                path = name[2:]
        elif line.startswith('@@'):
            header = False
        elif header and line.startswith('Binary files '):
            lines.add((path, 'binary'))
        elif not header and path and line[:1] in ('+', '-') and len(WORD.findall(line[1:])) >= 3:
            lines.add((path, line[0] + line[1:].strip()))
    return lines


def own_messages(root: Path, base: str) -> str:
    """The messages of the commits in base..HEAD whose change is still in
    base...HEAD, newest first."""
    whole = changed_lines(git(root, 'diff', *DIFF, f'{base}...HEAD'))
    if not whole:
        return ''
    kept = []
    for commit in git(root, 'rev-list', '--no-merges', '--topo-order', '--reverse', f'{base}..HEAD').split():
        lines = changed_lines(git(root, 'show', '--format=', *DIFF, commit))
        if lines & whole or (not lines and set(kept) & set(git(root, 'rev-list', f'{base}..{commit}').split())):
            kept.append(commit)
    return '\n'.join(git(root, 'show', '-s', '--format=%B', commit) for commit in reversed(kept))
