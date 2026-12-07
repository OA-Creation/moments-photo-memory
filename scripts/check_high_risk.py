#!/usr/bin/env python3
"""High-risk files: a pull request that changes one runs the whole UI suite
itself instead of waiting for main's batch (ui-tests.yml, "Choose the UI
tests"). The list lives in the files, so it moves and grows with them.

A file is high-risk when a comment line of its own says so:
`// high-risk: <what it keeps>` in Swift and .xcconfig files,
`# high-risk: <what it keeps>` in shell scripts, and
`<!-- high-risk: <what it keeps> -->` in plists and entitlements.

These are where people's data lives and what carries it: stored data and its
migrations, sharing and the sync format, backups and the stores they carry,
the app's identity and signing. Three kinds count without a line: a Swift
file declaring a SwiftData `@Model` (before or after the change), a change to
the app's version in macos/project.yml, and the few files that cannot hold a
comment (UNMARKABLE below: the two CloudKit schema files, which the CloudKit
Console imports and scripts/cloudkit_schema.py writes whole). A line in a
Markdown file is not a mark (`# high-risk:`
there is a heading), nor is one that still reads `<what it keeps>`, as in
the examples.

  python3 scripts/check_high_risk.py changes BASE HEAD    # ui-tests.yml
  python3 scripts/check_high_risk.py list                 # every high-risk file
  python3 scripts/check_high_risk.py check [--base origin/main]   # guard.yml

`changes` prints why the pull request from BASE to HEAD is high-risk, or
nothing. `check` keeps the marks honest:
- every marked file starts the UI workflow (it is in .github/ci-paths/ui-tests.txt,
  the files ui-tests.yml uses);
- an app file that writes encoded data to a file, or opens a SwiftData store,
  says which it is: `// high-risk: …`, or `// not-high-risk: <why>` for a
  cache that is rebuilt when lost, a test's own files and the like;
- with --base, a Swift file added to a folder whose Swift files are all
  high-risk (such as Sharing/, Sync/, Backup/, Decisions/) says which it is
  too; a file in a new folder counts as joining the folder around it;
- a mark says what the file keeps, in its own words;
- every file in UNMARKABLE is still there and starts the UI workflow.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))

UI_PATHS = '.github/ci-paths/ui-tests.txt'   # the files ui-tests.yml uses
PROJECT = 'macos/project.yml'
APP_SOURCES = ('macos/Sources/', 'macos/MomentsCore/Sources/')
# A comment line of its own: `// high-risk: …`, `# not-high-risk: …`, `<!-- high-risk: … -->`.
MARK = re.compile(r'^[ \t]*(?://|#|<!--)[ \t]*(not-)?high-risk:[ \t]*(.*?)[ \t]*(?:-->)?[ \t]*$', re.MULTILINE)
GREP_MARK = r'^[[:space:]]*(//|#|<!--)[[:space:]]*(not-)?high-risk:'
# The examples (this docstring, AGENTS.md, the messages below), not reasons.
PLACEHOLDERS = {'<what it keeps>', '<why>', '<存的是什么>', '<原因>'}
# High-risk files that cannot hold a comment line.
UNMARKABLE = {
    'macos/Config/CloudKitSchema.ckdb': 'the CloudKit schema the code needs (generated from SyncSchema.swift)',
    'macos/Config/CloudKitSchema.deployed.ckdb': 'what the container\'s Production environment holds (cloudkit_schema.py --mark-deployed)',
}
MODEL = re.compile(r'^[ \t]*@Model([^\w]|$)', re.MULTILINE)
VERSION = re.compile(r'^[+-][ \t]*(MARKETING_VERSION|CURRENT_PROJECT_VERSION):', re.MULTILINE)
OPENS_STORE = re.compile(r'\bModel(?:Container|Configuration)\s*\(')
ENCODES = re.compile(r'\b(?:JSONEncoder|PropertyListEncoder|NSKeyedArchiver)\b')
WRITES = re.compile(r'\.write\s*\(\s*to:|\bcreateFile\s*\(|\bFileHandle\s*\(\s*forWritingTo')


def run_git(*args: str, root: Path = ROOT) -> subprocess.CompletedProcess:
    # Paths as they are (not "\346\227\245…"), and any bytes read as text:
    # a binary file in a diff is no reason to stop.
    return subprocess.run(['git', '-c', 'core.quotepath=off', *args], cwd=root, capture_output=True,
                          encoding='utf-8', errors='replace')


def git(*args: str, root: Path = ROOT) -> str:
    done = run_git(*args, root=root)
    if done.returncode != 0:
        raise RuntimeError(f'git {" ".join(args)}: {done.stderr.strip()}')
    return done.stdout


def file_at(ref: str, path: str, root: Path = ROOT) -> str:
    done = run_git('show', f'{ref}:{path}', root=root)
    return done.stdout if done.returncode == 0 else ''


def every_mark(text: str) -> list[tuple[bool, str, int]]:
    """(high-risk?, reason, line) for each mark, the examples' `<…>` too."""
    return [(match.group(1) is None, match.group(2), text.count('\n', 0, match.start()) + 1)
            for match in MARK.finditer(text)]


def marks(text: str) -> list[tuple[bool, str, int]]:
    """(high-risk?, reason, line) for each mark that is not an example."""
    return [mark for mark in every_mark(text) if mark[1] not in PLACEHOLDERS]


def can_mark(path: str) -> bool:
    return not path.endswith('.md')


def high_risk_reason(text: str) -> str | None:
    return next((reason for high, reason, _ in marks(text) if high), None)


def changes(base: str, head: str, root: Path = ROOT) -> str:
    """Why the pull request from base to head is high-risk, or ''."""
    point = git('merge-base', base, head, root=root).strip()
    changed = git('diff', '--name-only', '--no-renames', point, head, root=root).splitlines()
    for path in changed:
        if path in UNMARKABLE:
            return f'pull request changes {path} (high-risk: {UNMARKABLE[path]})'
        if not can_mark(path):
            continue
        for ref in (head, point):
            reason = high_risk_reason(file_at(ref, path, root))
            if reason is not None:
                return f'pull request changes {path} (high-risk: {reason})'
    for path in changed:
        if path.startswith('macos/') and path.endswith('.swift'):
            if any(MODEL.search(file_at(ref, path, root)) for ref in (head, point)):
                return f'pull request changes {path}, which declares stored data (@Model)'
    if PROJECT in changed and VERSION.search(git('diff', point, head, '--', PROJECT, root=root)):
        return 'pull request changes the app version'
    return ''


def with_marks(root: Path = ROOT) -> list[str]:
    """Every tracked file with a mark line of either kind."""
    done = run_git('grep', '-l', '-I', '-E', GREP_MARK, '--', '.', ':(exclude)*.md', root=root)
    if done.returncode not in (0, 1):
        raise RuntimeError(done.stderr.strip())
    return done.stdout.splitlines()


def read(path: str, root: Path = ROOT) -> str:
    return (root / path).read_text(encoding='utf-8', errors='replace')


def marked(root: Path = ROOT) -> dict[str, str]:
    """Every tracked file marked high-risk, with what it keeps."""
    found = {}
    for path in with_marks(root):
        reason = high_risk_reason(read(path, root))
        if reason is not None:
            found[path] = reason
    return found


def high_risk_files(root: Path = ROOT) -> dict[str, str]:
    """The marked files and UNMARKABLE, with what they keep."""
    return {**marked(root), **UNMARKABLE}


class Problem:
    def __init__(self, file: str, line: int, message: str):
        self.file, self.line, self.message = file, line, message

    def show(self) -> str:
        if os.environ.get('GITHUB_ACTIONS'):
            return f'::error file={self.file},line={self.line}::{self.message}'
        return f'{self.file}:{self.line}: {self.message}'


SAY_WHICH = ('存用户数据、备份、同步格式或 App 身份的，加一行 `// high-risk: <存的是什么>`，'
             '改它的 PR 会自己跑完整的界面测试；丢了能重建的缓存、测试自己的文件这类，'
             '加一行 `// not-high-risk: <原因>`。')


def writes_stored_data(text: str) -> bool:
    from check_tour import without_comments  # beside this script, see check()
    code = without_comments(text)
    return bool(OPENS_STORE.search(code)) or bool(ENCODES.search(code) and WRITES.search(code))


def joins_high_risk_folder(point: str, path: str, root: Path = ROOT) -> str | None:
    """The folder a new Swift file joins when every Swift file there is
    high-risk; a new folder counts as the folder around it."""
    top = PurePosixPath(next(source for source in APP_SOURCES if path.startswith(source)))
    folder = PurePosixPath(path).parent
    while folder != top and folder != folder.parent:
        listing = run_git('ls-tree', '--name-only', f'{point}:{folder}', root=root)
        siblings = [name for name in listing.stdout.splitlines() if name.endswith('.swift')] if listing.returncode == 0 else []
        if siblings:
            if all(high_risk_reason(file_at(point, f'{folder}/{name}', root)) is not None for name in siblings):
                return str(folder)
            return None
        folder = folder.parent
    return None


def check(base: str | None = None, root: Path = ROOT) -> list[Problem]:
    # Imported here, as only the guard needs it: ui-tests.yml runs
    # `changes`, and its list of files names this script alone.
    from main_batch_gate import triggers
    problems = []
    kind, patterns = 'paths', [line.strip() for line in (root / UI_PATHS).read_text(encoding='utf-8').splitlines()
                               if line.strip() and not line.strip().startswith('#')]
    tracked = set(git('ls-files', root=root).splitlines())
    for path in sorted(UNMARKABLE):
        if path not in tracked:
            problems.append(Problem('scripts/check_high_risk.py', 1, (
                f'UNMARKABLE 里的 `{path}` 已经不在仓库里了：从名单里删掉它，或者改成它的新路径。')))
    for path in sorted(high_risk_files(root)):
        if path in tracked and not triggers([path], kind, patterns):
            problems.append(Problem(path, 1, (
                f'它算高风险，可改它不会让界面测试跑起来：`{UI_PATHS}`（ui-tests.yml 用到的文件）里没有它。'
                '把它的路径加进去，或者去掉这行标记。')))
    said = set()
    for path in with_marks(root):
        said.add(path)
        for _, reason, line in every_mark(read(path, root)):
            if not reason or reason in PLACEHOLDERS:
                problems.append(Problem(path, line, (
                    '这行 high-risk 标记没写原因（`<…>` 是示例）：冒号后面写一句它存的是什么，或为什么不算。')))
    for path in sorted(tracked):
        if path.endswith('.swift') and path.startswith(APP_SOURCES) and path not in said:
            if writes_stored_data(read(path, root)):
                problems.append(Problem(path, 1, '它把编码后的数据写进文件（或打开了 SwiftData 存储），但没写算不算高风险。' + SAY_WHICH))
    if base:
        point = git('merge-base', base, 'HEAD', root=root).strip()
        added = git('diff', '--name-only', '--no-renames', '--diff-filter=A', point, 'HEAD', root=root).splitlines()
        for path in added:
            if not path.endswith('.swift') or not path.startswith(APP_SOURCES) or path in said:
                continue
            if path not in tracked:
                continue
            folder = joins_high_risk_folder(point, path, root)
            if folder is not None:
                problems.append(Problem(path, 1, (
                    f'新文件所在的 `{folder}/` 里，Swift 文件都标了 high-risk（共享、同步、备份这类），它也要写明。'
                    + SAY_WHICH)))
    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    sub = parser.add_subparsers(dest='command', required=True)
    pick = sub.add_parser('changes', help='why a pull request is high-risk (prints nothing when it is not)')
    pick.add_argument('base')
    pick.add_argument('head')
    sub.add_parser('list', help='every file marked high-risk, with what it keeps')
    guard = sub.add_parser('check', help='every file that should say whether it is high-risk does')
    guard.add_argument('--base', help='the branch a pull request merges into, e.g. origin/main')
    args = parser.parse_args(argv)
    if args.command == 'changes':
        reason = changes(args.base, args.head)
        if reason:
            print(reason)
        return 0
    if args.command == 'list':
        for path, reason in sorted(high_risk_files().items()):
            print(f'{path}: {reason}')
        return 0
    problems = check(args.base)
    for problem in problems:
        print(problem.show())
    if problems:
        return 1
    print(f'高风险标记检查通过（{len(marked())} 个文件标了 high-risk，另有 {len(UNMARKABLE)} 个写不了标记的在名单里）。')
    return 0


if __name__ == '__main__':
    sys.exit(main())
