#!/usr/bin/env python3
"""Keep the documents agents read true to the repository.

The current documents are AGENTS.md, the area rules in .claude/rules/ and the
Markdown files in docs/, except docs/archive/ (history, never a reason to
change code). In about a second:

paths        every repository path, source file name or test a current
             document names exists (gitignored local files count as existing);
ci-table     AGENTS.md's CI table lists exactly the workflows in
             .github/workflows;
tables       the checked tables in docs/architecture.md list exactly what
             they describe: the directories that hold Swift sources, the
             top-level folders, and the scripts/check_* checks;
motion       the two checked tables in docs/design/motion.md hold the
             numbers in the code: every tempo of MotionTempo.swift with
             its phone and Mac spring and its name in Paper.swift's
             `Motion`, and the fixed motion numbers (MotionTiming,
             RemovalMotion, ViewerZoomPath, the paper plane);
ui           the checked tables in docs/design/ui.md hold Paper.swift's
             colours (day and night, as #RRGGBB), PaperType sizes (and the
             iPhone's text style for each), PaperRadius corners, the
             iPhone's PhoneRadius corners, and every rule of
             check_design.py about the look; its spacing steps and named
             insets match PaperMetrics and PhoneMetrics;
doc-coupling with --base, on a pull request: a change to code that a
             document describes changes that document too, unless the pull
             request says why not with a line "Docs-not-needed: <reason>"
             in its description or in a commit message whose change is
             still in the pull request (pr_commits.py).

Usage: check_docs.py [--base REF] [--pr-body-file FILE]
The pull request's description may also come in the PR_BODY variable.
"""
from __future__ import annotations

import argparse
import fnmatch
import importlib.util
import urllib.parse
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pr_commits  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
ARCHITECTURE = 'docs/architecture.md'

# Code that a document describes: when a pull request changes any of `code`
# (a path, or a folder ending in "/") it changes `doc` too, or says why not.
COUPLINGS = (
    {
        'code': ('.github/workflows/',),
        'doc': 'AGENTS.md',
        'why': 'AGENTS.md 的 CI 一节写着每个工作流什么时候跑、跑什么',
    },
    {
        'code': (
            'scripts/sharing_lab.py',
            'scripts/sharing_lab_helper.sh',
            'macos/Sources/Moments/Sharing/SharingLab.swift',
            'macos/MomentsCore/Sources/MomentsCore/SharingLab/',
        ),
        'doc': 'docs/sharing-lab.md',
        'why': 'docs/sharing-lab.md 写着共享实测的命令、文件和流程',
    },
    {
        'code': ('macos/MomentsCore/Sources/MomentsCore/Design/MotionTempo.swift',),
        'doc': 'docs/design/motion.md',
        'why': 'docs/design/motion.md 写着每一档节奏用在哪、怎么用',
    },
    {
        'code': ('macos/Sources/Moments/Design/Paper.swift',),
        'doc': 'docs/design/ui.md',
        'why': 'docs/design/ui.md 写着每个颜色、字号、圆角、间距档和共用件用在哪',
    },
    {
        'code': ('macos/Sources/MomentsPhone/Design/',),
        'doc': 'docs/design/ui.md',
        'why': 'docs/design/ui.md 的 iPhone 一节写着 iPhone 的圆角、距离和每个共用件用在哪',
    },
)

# File names that count as source files when a document names one bare,
# without its folder. Other names (report.json, summary.md, app.log) are
# things a tool writes at run time, not files in the repository; a path with
# a folder is always checked.
SOURCE_SUFFIXES = {
    '.swift', '.py', '.sh', '.yml', '.yaml', '.xcstrings', '.xcconfig',
    '.plist', '.ckdb', '.mjs', '.entitlements',
}
# Bare names that mean Apple's generic file, not one in this repository.
GENERIC_NAMES = {'Info.plist'}
# Folder names that only this repository uses. A short path that starts
# with one of them (`MomentsCore/Sync`) is checked against the tree; one
# that starts with a common word (`Library/Caches`, `actions/cache`) is
# checked only when it names a source file.
REPO_ROOTS = {
    'macos', 'MomentsCore', 'Moments', 'Sources', 'Tests', 'MomentsTests',
    'MomentsUITests', 'MomentsCoreTests', 'workflows',
    'MomentsPhone', 'MomentsPhoneTests', 'MomentsPhoneUITests',
}
# The reason must be on the same line, and not the placeholder itself.
OVERRIDE = re.compile(r'^[ \t]*(?:Docs-not-needed|文档无需更新)[ \t]*[:：][ \t]*([^\s<].{2,}?)\s*$', re.I | re.M)
TEST_ID = re.compile(r'^(MomentsUITests|MomentsTests|MomentsCoreTests|MomentsPhoneTests|MomentsPhoneUITests)'
                     r'/(\w+)(?:/(\w+))?$')
TABLE_ROW = re.compile(r'^\|\s*`([^`]+)`\s*\|(.*)\|\s*$')


class Problem:
    def __init__(self, file: str, line: int, message: str):
        self.file, self.line, self.message = file, line, message

    def show(self) -> str:
        if os.environ.get('GITHUB_ACTIONS'):
            text = self.message.replace('%', '%25').replace('\n', '%0A')
            return f'::error file={self.file},line={self.line}::{text}'
        return f'{self.file}:{self.line}: {self.message}'


class Repo:
    """The tracked files of a checkout, and what it ignores."""

    def __init__(self, root: Path):
        self.root = root
        # Tracked files and new ones not ignored yet, as long as they are on
        # disk, so a check before `git add` sees new files too.
        def listed(*extra: str) -> set[str]:
            out = subprocess.run(['git', 'ls-files', '-z', '--cached', *extra],
                                 cwd=root, capture_output=True, check=True).stdout
            return {name for name in out.decode().split('\0') if name and (root / name).exists()}
        tracked = listed()
        self.files = tracked | listed('--others', '--exclude-standard')
        self.dirs = set()
        for name in self.files:
            parts = name.split('/')
            for i in range(1, len(parts)):
                self.dirs.add('/'.join(parts[:i]))
        # Top-level folders from tracked files only: a local tool's folder
        # (.claude, .vscode) is not part of the repository.
        self.top = {name.split('/')[0] for name in tracked if '/' in name}
        self.dir_names = {d.rsplit('/', 1)[-1] for d in self.dirs}
        self.basenames = {name.rsplit('/', 1)[-1] for name in self.files}
        self.ignored_names = set()
        gitignore = root / '.gitignore'
        if gitignore.exists():
            for line in gitignore.read_text().splitlines():
                line = line.strip()
                if line and not line.startswith(('#', '!')):
                    self.ignored_names.add(line.strip('/').rsplit('/', 1)[-1])

    def exists(self, path: str) -> bool:
        path = path.strip('/')
        return path in self.files or path in self.dirs

    def ignored(self, paths: list[str]) -> set[str]:
        """Which of `paths` git ignores, as a file or as a folder."""
        if not paths:
            return set()
        asked = [p for path in paths for p in (path.strip('/'), path.strip('/') + '/')]
        result = subprocess.run(
            ['git', 'check-ignore', '--no-index', '--stdin'],
            cwd=self.root, input='\n'.join(asked) + '\n', capture_output=True, text=True,
        )
        return {line.rstrip('/') for line in result.stdout.splitlines()}

    def ends_with(self, suffix: str) -> bool:
        suffix = suffix.strip('/')
        return any(p == suffix or p.endswith('/' + suffix) for p in self.files | self.dirs)

    def text(self, path: str) -> str:
        return (self.root / path).read_text(encoding='utf-8')


def current_docs(repo: Repo) -> list[str]:
    docs = ['AGENTS.md'] if 'AGENTS.md' in repo.files else []
    docs += sorted(
        name for name in repo.files
        if name.endswith('.md') and not name.startswith('docs/archive/')
        and name.startswith(('docs/', '.claude/rules/'))
    )
    return docs


def mentions(text: str):
    """(line, token) for every backticked span, link target and code word."""
    fenced = False
    for number, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith('```'):
            fenced = not fenced
            continue
        if fenced:
            for word in line.split():
                yield number, word, True
            continue
        for span in re.findall(r'`([^`]+)`', line):
            for word in span.split():
                yield number, word, False
        for angled, plain in re.findall(r'\]\((?:<([^>]+)>|([^)\s]+))\)', re.sub(r'`[^`]*`', '', line)):
            yield number, 'link:' + urllib.parse.unquote(angled or plain), False


def classify(token: str, repo: Repo) -> tuple[str, str] | None:
    """What a token claims to be: ('link', p), ('path', p), ('suffix', p),
    ('name', n), ('test', id), or None when it is not a claim about the
    repository."""
    if token.startswith('link:'):
        target = token[5:].split('#', 1)[0]
        if not target or ':' in target or target.startswith('/'):
            return None  # an anchor, a URL, mailto: or an absolute path
        return ('link', target)
    token = token.lstrip('("\'').rstrip('.,;:)"\'')
    token = token.split('#', 1)[0]  # docs/x.md#heading, a.py#L3
    token = re.sub(r'(?::\d+(?:-\d+)?)+$', '', token)  # file.swift:120 or :120:5
    if token.startswith('./'):
        token = token[2:]
    if not token or any(c in token for c in '<>*{}$~%=@') or '://' in token:
        return None
    if token.startswith('../'):
        return ('relative', token)
    if token.startswith(('/', '-')) or token in {'.', '..'}:
        return None
    if '/' in token:
        first = token.split('/', 1)[0]
        if first in repo.top:
            return ('path', token)
        if first in REPO_ROOTS or Path(token).suffix in SOURCE_SUFFIXES:
            if repo.ends_with(token):
                return None  # a folder or file the tree has, e.g. MomentsTests/Sharing
            if TEST_ID.match(token):
                return ('test', token)
            return ('suffix', token)
        return None
    if (Path(token).suffix in SOURCE_SUFFIXES and token not in GENERIC_NAMES
            and re.fullmatch(r'[\w.+-]+', token)):
        return ('name', token)
    return None


def test_exists(test_id: str, repo: Repo) -> bool:
    target, cls, method = TEST_ID.match(test_id).groups()
    for name in repo.files:
        if not name.endswith('.swift') or f'/{target}/' not in f'/{name}':
            continue
        text = repo.text(name)
        if not re.search(rf'\bclass\s+{re.escape(cls)}\b', text):
            continue
        if method is None or re.search(rf'\bfunc\s+{re.escape(method)}\s*\(', text):
            return True
    return False


def check_paths(repo: Repo, doc: str, text: str, docs_dir: str, skip=frozenset()) -> list[Problem]:
    """`skip`: (line, token) pairs another check already reports on."""
    problems, unresolved = [], []
    for line, raw, in_code in mentions(text):
        if (line, raw) in skip:
            continue
        claim = classify(raw, repo)
        if claim is None:
            continue
        kind, value = claim
        if kind in ('link', 'relative'):
            # Relative to the document, like a link.
            target = os.path.normpath(f'{docs_dir}/{value}')
            if target == '.' or target == '..' or target.startswith('../'):
                continue  # the repository itself, or outside it (`cd ../..`)
            if kind == 'relative':
                first = target.split('/', 1)[0]
                root_file = '/' not in target and Path(target).suffix in SOURCE_SUFFIXES | {'.md'}
                if first not in repo.top and not root_file:
                    continue  # `../moments-wt`: relative to a shell, not to the document
            if not repo.exists(target):
                if kind == 'relative' and '/' not in target and target in repo.basenames:
                    continue  # `../project.yml` after a `cd` in a shell block
                unresolved.append((line, target, in_code))
        elif kind == 'test':
            if not test_exists(value, repo):
                problems.append(Problem(doc, line, (
                    f'文档里点名的测试 `{value}` 找不到了。测试改了名就把这里一起改掉；'
                    '测试删掉了就换一个还在的例子。')))
        elif kind == 'path':
            # A relative link may point next to the document.
            if not (repo.exists(value) or repo.exists(os.path.normpath(f'{docs_dir}/{value}'))):
                unresolved.append((line, value, in_code))
        elif kind == 'suffix':
            if not repo.ends_with(value):
                unresolved.append((line, value, in_code))
        elif kind == 'name':
            if value not in repo.basenames and value not in repo.ignored_names:
                problems.append(Problem(doc, line, (
                    f'文档提到的文件 `{value}` 在仓库里找不到。改了名或删了，就把文档一起改；'
                    '它是运行时生成的文件，就写出它所在的目录，或用 `<占位>` 写法。')))
    ignored = repo.ignored([value for _, value, _ in unresolved])
    for line, value, _ in unresolved:
        if value.strip('/') in ignored:
            continue
        problems.append(Problem(doc, line, (
            f'文档提到的路径 `{value}` 不存在。文件或目录改名、搬家、删掉时，把文档里的路径一起改；'
            '只是举例的话，用 `<占位>` 写法（比如 `scripts/<name>.py`）。')))
    return problems


def section(text: str, heading: str) -> list[tuple[int, str]]:
    lines, inside = [], False
    for number, line in enumerate(text.splitlines(), 1):
        if line.startswith('## '):
            inside = line[3:].strip() == heading
            continue
        if inside:
            lines.append((number, line))
    return lines


def ci_rows(repo: Repo) -> dict[str, int]:
    """The workflows AGENTS.md's CI table lists, with their lines."""
    if 'AGENTS.md' not in repo.files:
        return {}
    listed = {}
    for number, line in section(repo.text('AGENTS.md'), 'CI'):
        match = TABLE_ROW.match(line)
        if match and match.group(1).endswith(('.yml', '.yaml')):
            listed[match.group(1)] = number
    return listed


def check_ci_table(repo: Repo) -> list[Problem]:
    if 'AGENTS.md' not in repo.files:
        return []
    text = repo.text('AGENTS.md')
    listed = ci_rows(repo)
    actual = {name.rsplit('/', 1)[-1] for name in repo.files
              if name.startswith('.github/workflows/') and name.endswith(('.yml', '.yaml'))}
    heading = next((n for n, line in enumerate(text.splitlines(), 1) if line.strip() == '## CI'), 1)
    problems = []
    for name in sorted(actual - set(listed)):
        problems.append(Problem('AGENTS.md', heading, (
            f'新工作流 `{name}` 不在 CI 表里。在 AGENTS.md 的 CI 表加一行：它在哪跑、什么时候跑、跑什么。')))
    for name in sorted(set(listed) - actual):
        problems.append(Problem('AGENTS.md', listed[name], (
            f'CI 表里的 `{name}` 已经没有这个工作流了。删掉这一行，或改成它的新名字。')))
    return problems


def table_blocks(text: str, names=('directories', 'checks')):
    """Each `<!-- NAME: ARG -->` … `<!-- end NAME -->` block: name, arg, the
    line it starts on, rows by key, and (line, key) of each repeated key."""
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        start = re.match(r'^<!--\s*(\w+):\s*(\S+)\s*-->$', lines[i].strip())
        if not start or start.group(1) not in names:
            i += 1
            continue
        name, arg, begin = start.group(1), start.group(2), i + 1
        rows, duplicates, i, started = {}, [], i + 1, False
        while i < len(lines) and not re.match(rf'^<!--\s*end {name}\s*-->$', lines[i].strip()):
            if re.match(rf'^<!--\s*{name}:', lines[i].strip()) or (
                    started and not lines[i].lstrip().startswith('|')):
                i -= 1  # the end marker is missing: the table ended on the line above
                break
            started = started or lines[i].lstrip().startswith('|')
            match = TABLE_ROW.match(lines[i])
            if match:
                cells = [c.strip() for c in match.group(2).split('|')]
                if match.group(1) in rows:
                    duplicates.append((i + 1, match.group(1)))
                else:
                    rows[match.group(1)] = (i + 1, cells)
            i += 1
        yield name, arg, begin, rows, duplicates
        i += 1


def swift_dirs(repo: Repo, root: str) -> set[str]:
    found = set()
    for name in repo.files:
        if name.endswith('.swift') and (name.startswith(root + '/')):
            found.add(name.rsplit('/', 1)[0])
    return found


def check_tables(repo: Repo) -> list[Problem]:
    if ARCHITECTURE not in repo.files:
        return [Problem(ARCHITECTURE, 1, '架构地图不见了。它是后来的人找文件的入口，请恢复。')]
    text = repo.text(ARCHITECTURE)
    problems, seen = [], set()
    for name, arg, begin, rows, duplicates in table_blocks(text):
        seen.add((name, arg))
        for line, key in duplicates:
            problems.append(Problem(ARCHITECTURE, line, f'`{key}` 在这张表里写了两次，只留一行。'))
        if name == 'directories':
            expected = repo.top if arg == '.' else swift_dirs(repo, arg)
            what = '顶层目录' if arg == '.' else '放 Swift 源码的目录'
        else:
            expected = {f for f in repo.files if fnmatch.fnmatch(f, arg)}
            what = '检查脚本'
        for missing in sorted(expected - set(rows)):
            problems.append(Problem(ARCHITECTURE, begin, (
                f'{what} `{missing}` 还没写进架构地图。在这张表里加一行，用一句话说清它管什么，'
                '让后来的人不用读代码就知道去哪改。')))
        for stale in sorted(set(rows) - expected):
            problems.append(Problem(ARCHITECTURE, rows[stale][0], (
                f'表里的 `{stale}` 已经不存在了。删掉这一行，或改成它的新位置。')))
        for key, (line, cells) in rows.items():
            if key in expected and not any(cells):
                problems.append(Problem(ARCHITECTURE, line, f'`{key}` 这一行还没写它管什么。'))
    for needed in (('directories', 'macos/Sources/Moments'),
                   ('directories', 'macos/Sources/MomentsPhone'),
                   ('directories', 'macos/MomentsCore/Sources/MomentsCore'),
                   ('directories', '.'), ('checks', 'scripts/check_*')):
        if needed not in seen:
            problems.append(Problem(ARCHITECTURE, 1, (
                f'架构地图里少了受检查的表 `<!-- {needed[0]}: {needed[1]} -->`。')))
    return problems


# --- Motion: docs/design/motion.md against the code -------------------------

MOTION_DOC = 'docs/design/motion.md'
MOTION_TEMPO = 'macos/MomentsCore/Sources/MomentsCore/Design/MotionTempo.swift'
MOTION_APP = 'macos/Sources/Moments/Design/Paper.swift'
# The types whose numbers the motion guide's numbers table holds, and the
# file each lives in. For a type marked True every stored constant needs a
# row (they are all motion numbers); for the others only listed rows are
# checked (the paper plane also has the icon's geometry).
MOTION_NUMBERS = {
    'MotionTiming': (MOTION_TEMPO, True),
    'RemovalMotion': ('macos/MomentsCore/Sources/MomentsCore/Design/RemovalMotion.swift', True),
    'ViewerZoomPath': ('macos/MomentsCore/Sources/MomentsCore/Design/ViewerZoomPath.swift', True),
    'PaperPlaneIntro': ('macos/MomentsCore/Sources/MomentsCore/Media/PaperPlaneIntro.swift', False),
    'View': (MOTION_APP, False),
}
MOTION_PLATFORMS = (('phone', 'iPhone'), ('mac', 'Mac'))
NUMBER = re.compile(r'(?<![A-Za-z0-9_.])-?\d[\d_]*(?:\.\d[\d_]*)?(?![A-Za-z0-9_.])')
# A declaration at the top of a file, attributes and modifiers allowed.
SWIFT_DECL = (r'^(?:[ \t]+(?=(?:@[\w.]+(?:\([^)]*\))?\s+)*(?:\w+\s+)*?extension\b))?'
              r'(?:@[\w.]+(?:\([^)]*\))?\s+)*(?:\w+(?:\([^)]*\))?\s+)*?(?:enum|struct|class|actor|extension)\s+(?:\w+\.)?{}\b(?![.\w])')
# Attributes and modifiers before a declaration: `@available(macOS 14, *)`,
# `public`, `nonisolated(unsafe)`, `private(set)`.
SWIFT_PREFIX = r'(?:@[\w.]+(?:\([^)]*\))?\s+)*(?:\w+(?:\([^)]*\))?\s+)*?'
# A stored type constant written on one line: `static let name: Type = value`.
STATIC_STORED = re.compile(
    r'^\s*' + SWIFT_PREFIX + r'static\s+(?:let|var)\s+(\w+)\s*(?::\s*[^={]+?)?\s*=\s*(\S.*?)\s*$')
STATIC_ANY = re.compile(r'\bstatic\s+(?:let|var)\s+(\w+)')
PLAIN_NUMBER = re.compile(r'-?\d[\d_]*(?:\.\d[\d_]*)?')
TEMPO_CASE = re.compile(
    r'^\s*case\s*\(\s*\.(\w+)\s*,\s*(\.phone|\.mac|_)\s*\)\s*:\s*return\s+'
    r'(nil|MotionTempo\(\s*duration:\s*(\d[\d_]*(?:\.\d+)?)\s*,\s*bounce:\s*(\d[\d_]*(?:\.\d+)?)\s*\))\s*$')


class Unreadable(Exception):
    """The check can no longer read the code it compares the guide with."""

    def __init__(self, what: str, path: str | None = None):
        super().__init__(what)
        self.path = path


def unreadable(what: str, path: str) -> Problem:
    return Problem(MOTION_DOC, 1, (
        f'动效规范的检查读不懂 `{path}` 里的 {what}：代码的写法变了，或文件搬了家。不要为此删规范里的行；'
        '把 `scripts/check_docs.py` 里读它的部分（`MOTION_TEMPO`、`MOTION_NUMBERS` 和下面几个函数）跟着改，'
        '让检查重新读得到。'))


def number(text: str) -> float:
    return float(text.replace('_', ''))


def numbers(text: str) -> list[float]:
    return [number(n) for n in NUMBER.findall(text)]


def tuning(values: list[float]) -> list[float]:
    """The numbers that tune something: no signs, and no 0 or 1 (bounds and steps)."""
    return [abs(v) for v in values if abs(v) not in (0, 1)]


def same(a: list[float], b: list[float]) -> bool:
    return len(a) == len(b) and all(abs(x - y) < 1e-9 for x, y in zip(a, b))


def shown(values) -> str:
    return '、'.join(f'{v:g}' for v in values) or '（没有数）'


def swift_types(text: str, name: str) -> list[list[tuple[int, str]]]:
    """The bodies of every top-level declaration of `name` (enum, struct,
    class, actor or extension): each a list of (depth, line), depth 1 being
    the type's own members."""
    text = re.sub(r'/\*.*?\*/', '', text, flags=re.S)
    lines = re.sub(r'//[^\n]*', '', text).splitlines()
    bodies, i = [], 0
    while i < len(lines):
        if not re.match(SWIFT_DECL.format(re.escape(name)), lines[i]):
            i += 1
            continue
        body, depth, opened = [], 0, False
        while i < len(lines):
            line = lines[i]
            if not opened and '{' in line:
                # `extension X { static let a = 1 }`: the members after the
                # brace on the declaration's own line count too.
                line = line[line.index('{') + 1:]
                depth, opened = 1, True
            before = depth
            depth += line.count('{') - line.count('}')
            if opened and depth <= 0:
                line = line[:line.rindex('}')] if '}' in line else line
            if opened and line.strip():
                body.append((before, line))
            i += 1
            if opened and depth <= 0:
                break
        bodies.append(body)
    return bodies


DECLARES = re.compile(r'\b(?:let|var|func|case|init|subscript|typealias|enum|struct|class|actor)\b')


def continues(line: str) -> bool:
    """Whether a member-level line carries on the declaration above it
    (`.speed(0.5)` or `* 2` on a line of its own) rather than starting one."""
    stripped = line.strip()
    return bool(stripped) and not (
        DECLARES.search(stripped) or stripped in ('{', '}') or stripped.startswith('#')
        or stripped.startswith('@'))


def swift_constants(bodies, type_name: str = '') -> dict[str, float | None]:
    """Each stored type constant of the type itself: its number (also when
    it equals another constant of the type, `= settle`, through any chain),
    or None when it is not one plain number on its declaration's line (an
    expression, a value carried on to the next line, written once per
    platform). Computed properties are functions, not constants."""
    plain, aliases, invalid, order = {}, {}, set(), []
    for body in bodies:
        last = None
        for depth, line in body:
            if depth != 1:
                continue
            if continues(line):
                if last:
                    invalid.add(last)  # its value goes on over more lines
                continue
            named = STATIC_ANY.search(line)
            last = named.group(1) if named else None
            if not named:
                continue
            match = STATIC_STORED.match(line)
            if not match and re.search(r'\bvar\b[^=]*\{', line):
                last = None  # a computed property: compared like a function
                continue
            name = named.group(1)
            if name in order:
                invalid.add(name)  # once per platform under `#if`: which one counts?
                continue
            order.append(name)
            value = match.group(2) if match and match.group(1) == name else ''
            alias = re.fullmatch(rf'(?:Self\.|{re.escape(type_name)}\.)?([A-Za-z_]\w*)', value) if type_name else None
            if alias:
                aliases[name] = alias.group(1)
            elif PLAIN_NUMBER.fullmatch(value):
                plain[name] = number(value)

    def resolve(name: str, seen: frozenset) -> float | None:
        if name in invalid or name in seen:
            return None
        if name in plain:
            return plain[name]
        if name in aliases:
            return resolve(aliases[name], seen | {name})
        return None

    return {name: resolve(name, frozenset()) for name in order}


def swift_function(bodies, name: str) -> list[str] | None:
    """The lines of function `name`, its signature included."""
    return member_lines(bodies, rf'\bfunc\s+{re.escape(name)}\s*[(<]|\bvar\s+{re.escape(name)}\b[^=]*\{{')


def member_lines(bodies, pattern: str) -> list[str] | None:
    """The lines of the first member whose declaration matches `pattern`."""
    for body in bodies:
        for index, (depth, line) in enumerate(body):
            if depth == 1 and re.search(pattern, line):
                text, level = [], 0
                for _, part in body[index:]:
                    text.append(part)
                    level += part.count('{') - part.count('}')
                    if '{' in ''.join(text) and level <= 0:
                        break
                return text
    return None


def type_bodies(repo: Repo, type_name: str, home: str) -> list[list[tuple[int, str]]]:
    """Every top-level declaration of `type_name`: in its home file first,
    then in any other Swift file under macos/ (an extension moved or added
    elsewhere still counts)."""
    if not hasattr(repo, 'swift_texts'):
        repo.swift_texts = {name: repo.text(name) for name in sorted(repo.files)
                            if name.startswith('macos/') and name.endswith('.swift')}
    pattern = re.compile(r'\b(?:enum|struct|class|actor|extension)[ \t]+(?:\w+\.)?' + re.escape(type_name) + r'\b(?![.\w])')
    bodies = []
    for path in [home] + [other for other in repo.swift_texts if other != home]:
        if path not in repo.files:
            continue
        text = repo.swift_texts.get(path) or repo.text(path)
        if type_name not in text:
            continue
        code = re.sub(r'//[^\n]*', '', re.sub(r'/\*.*?\*/', '', text, flags=re.S))
        found = swift_types(text, type_name)
        declared = [m for m in re.finditer(r'(?m)^([ \t]*)[^\n]*', code)
                    if pattern.search(m.group(0)) and (not m.group(1) or re.search(r'\bextension\b', m.group(0)))]
        if len(found) != len(declared):
            raise Unreadable(f'`{type_name}` 的声明（这个文件里有，但没读出来）', path)
        bodies += found
    return bodies


def mentioned(bodies, pattern: str) -> bool:
    """Whether any line of the type, at any depth, matches `pattern`."""
    return any(re.search(pattern, '\n'.join(line for _, line in body)) for body in bodies)


def loose_rows(text: str, name: str = 'motion') -> list[int]:
    """Lines inside a `motion` (or `name`) block that look like table rows
    but have no backticked key, so the check would skip them."""
    found, inside, header = [], False, False
    for number_, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if re.match(rf'^<!--\s*{name}:', stripped):
            inside, header = True, True
            continue
        if re.match(rf'^<!--\s*end {name}\s*-->$', stripped):
            inside = False
            continue
        if not inside:
            continue
        if not stripped.startswith('|'):
            if not header:
                inside = False  # the table is over even if its end marker is missing
            continue
        if header:
            header = False
            continue
        if re.fullmatch(r'\|[\s:|-]+\|', stripped) or TABLE_ROW.match(line):
            continue
        found.append(number_)
    return found


def read_steps(text: str) -> list[str]:
    bodies = swift_types(text, 'MotionStep')
    steps = []
    for body in bodies:
        for depth, line in body:
            if depth != 1 or not re.search(r'\bcase\b', line):
                continue
            match = re.match(r'^\s*(?:@[\w.]+(?:\([^)]*\))?\s+)*(?:indirect\s+)?case\s+(.+?)\s*$', line)
            if not match:
                raise Unreadable(f'`MotionStep` 的这一行「{line.strip()}」')
            for part in match.group(1).split(','):
                step = re.match(r'^\s*(\w+)\s*(?:=\s*\S.*)?$', part)
                if not step:
                    raise Unreadable('`MotionStep` 的 `case`')
                steps.append(step.group(1))
    if not steps:
        raise Unreadable('`MotionStep` 的各档')
    return steps


def read_tempos(text: str) -> dict[tuple[str, str], tuple[float, float] | None]:
    lines = next((found for body in swift_types(text, 'MotionStep')
                  if (found := swift_function([body], 'tempo'))), None)
    if not lines:
        raise Unreadable('`MotionStep.tempo(on:)`')
    tempos = {}
    for line in lines[1:]:
        if re.fullmatch(r'\s*(?:switch\b[^{}]*\{|[{}])?\s*', line):
            continue
        if not re.match(r'^\s*(?:case\b|default\s*:)', line):
            raise Unreadable(f'`tempo(on:)` 的这一行「{line.strip()}」')
        match = TEMPO_CASE.match(line)
        if not match:
            raise Unreadable(f'`tempo(on:)` 的这一行「{line.strip()}」')
        step, platform, result, duration, bounce = match.groups()
        value = None if result == 'nil' else (number(duration), number(bounce))
        for key in (('phone', 'mac') if platform == '_' else (platform[1:],)):
            tempos.setdefault((step, key), value)  # Swift takes the first case that matches
    return tempos


# How Paper.swift turns a tempo into a SwiftUI spring. The tempos table
# holds only if the Mac plays the numbers as they are.
MAC_TEMPO_BODY = (
    'guard let tempo = step.tempo(on: MotionPlatform.current) else { return .default }',
    'return .spring(duration: tempo.duration, bounce: tempo.bounce)',
)


# Which column of the tempos table a build plays.
PLATFORM_BODY = ('#if os(macOS)', 'return .mac', '#else', 'return .phone', '#endif')


# How a spring's numbers are kept.
TEMPO_INIT_BODY = ('self.duration = duration', 'self.bounce = bounce')


def pinned(lines: list[str] | None) -> tuple[str, ...] | None:
    """A member's body, one statement per line, signature and braces left out."""
    if lines is None:
        return None
    body = (re.sub(r'\s+', ' ', line).strip() for line in lines[1:])
    return tuple(line for line in body if line and line != '}')


def check_mac_tempo(repo: Repo) -> list[Problem]:
    """What turns a tempo row into what each platform plays."""
    problems = []
    for type_name, home, pattern, expected, name, label, what in (
        ('MotionPlatform', MOTION_TEMPO, r'\bstatic\s+var\s+current\b', PLATFORM_BODY, 'PLATFORM_BODY',
         '`MotionPlatform.current`', '不再是「Mac 用 Mac 那一列、iPhone 用 iPhone 那一列」'),
        ('MotionTempo', MOTION_TEMPO, r'\binit\s*\(', TEMPO_INIT_BODY, 'TEMPO_INIT_BODY',
         '`MotionTempo.init`', '不再原样记下时长和回弹'),
        ('Animation', MOTION_APP, r'\bfunc\s+tempo\s*\(', MAC_TEMPO_BODY, 'MAC_TEMPO_BODY',
         '`Animation.tempo(_:)`', '不再原样把档位变成弹簧'),
    ):
        body = pinned(member_lines(type_bodies(repo, type_name, home), pattern))
        if body is None:
            problems.append(unreadable(label, home))
        elif body != expected:
            problems.append(Problem(MOTION_DOC, 1, (
                f'{label} {what}，节奏表就对不上真正播放的时长了。改回原样；确实要改（比如 Mac 统一再快一点），'
                f'先给 maple 看动图，改代码的同时改规范，再把 `scripts/check_docs.py` 的 `{name}` 改成新的写法。')))
    return problems


def read_motion_names(repo: Repo) -> tuple[dict[str, str], set[str], list[Problem]]:
    """Which `Motion.name` plays each tempo, every member `Motion` has, and
    problems with members the guide cannot vouch for. A member is a tempo
    (`Animation.tempo(.step)`), a fade or wait read from the `MotionTiming`
    number of the same name, or the Reduce Motion helper; anything else
    could play numbers the guide does not show."""
    bodies = type_bodies(repo, 'Motion', MOTION_APP)
    if not bodies:
        raise Unreadable('`Motion`')
    names, members, problems = {}, set(), []
    for body in bodies:
        last_stored = None
        for index, (depth, line) in enumerate(body):
            if re.match(r'^\s*#\s*if\b', line):
                raise Unreadable(f'`Motion` 里按平台分开写的部分（这一行「{line.strip()}」）')
            nested = re.search(r'\b(?:enum|struct|class|actor)\s+(\w+)', line)
            if nested:
                problems.append(Problem(MOTION_DOC, 1, (
                    f'`Motion` 里多了一个类型 `{nested.group(1)}`，动效规范的检查读不到它里面的数。'
                    '把它挪出 `Motion`，或改成 `Motion` 认得的成员。')))
                continue
            if depth != 1:
                continue
            if continues(line):
                if last_stored:
                    problems.append(Problem(MOTION_DOC, 1, (
                        f'`{last_stored}` 在下一行接着写了「{line.strip()}」，动效规范的检查对不上它真正播的节奏。'
                        '把它写回一行、只用认得的写法（见下一条要求）；确实要加修饰，先给 maple 看动图，'
                        '再同时改规范和 `scripts/check_docs.py`。')))
                continue
            declared = re.search(r'\b(?:let|var|func|case)\s+(\w+)|\b(init|subscript)\b', line)
            last_stored = None
            if not declared:
                continue
            name = declared.group(1) or declared.group(2)
            if re.search(r'\b(?:let|var)\s', line):
                last_stored = f'Motion.{name}'
            if f'Motion.{name}' in members:
                raise Unreadable(f'`Motion.{name}`（写了不止一次）')
            members.add(f'Motion.{name}')
            member = STATIC_STORED.match(line)
            value = re.sub(r'\s+', ' ', member.group(2)) if member and member.group(1) == name else ''
            value = re.sub(r'^Animation(?=\.)', '', value)
            if value == f'.tempo(.{name})':
                names[name] = f'Motion.{name}'  # a tempo is called after its step
                continue
            if value in (f'.easeOut(duration: MotionTiming.{name})', f'.seconds(MotionTiming.{name})'):
                continue
            if name == 'animation' and re.search(r'\bfunc\s+animation\b', line):
                lines = swift_function([body], 'animation') or []
                inner = [re.sub(r'\s+', ' ', part).strip() for part in lines[1:]]
                if [part for part in inner if part and part != '}'] == ['reduceMotion ? nil : animation']:
                    continue
            problems.append(Problem(MOTION_DOC, 1, (
                f'`Motion.{name}` 的写法动效规范的检查不认得（这一行「{line.strip()}」）。`Motion` 里只放档位'
                '（`static let 档位名 = Animation.tempo(.档位名)`，名字和档位一样）、取 `MotionTiming` 同名数的淡入淡出'
                '（`Animation.easeOut(duration: MotionTiming.同名)`、`.seconds(MotionTiming.同名)`），'
                '和 `animation(_:reduceMotion:)`。改回这几种写法；确实要加新的，先给 maple 看动图，'
                '再同时改规范和 `scripts/check_docs.py`。')))
    if not names:
        raise Unreadable('`Motion` 里用 `Animation.tempo(...)` 的档位')
    return names, members, problems


def code_cell(cell: str) -> set[str]:
    return set(re.findall(r'`(Motion\.\w+)`', cell))


def check_motion_tempos(repo: Repo, begin: int, rows) -> list[Problem]:
    text = repo.text(MOTION_TEMPO)
    try:
        steps = read_steps(text)
        tempos = read_tempos(text)
    except Unreadable as error:
        return [unreadable(str(error), MOTION_TEMPO)]
    try:
        names, members, problems = read_motion_names(repo)
        # Until every member of Motion is one the check knows, the
        # "Mac 里写" cells cannot be judged: say only what to fix in code.
        judge_names = not problems
        problems += check_mac_tempo(repo)
    except Unreadable as error:
        return [unreadable(str(error), error.path or MOTION_APP)]
    for step in sorted({step for step, _ in tempos} - set(steps)):
        problems.append(unreadable(f'`tempo(on:)` 里的 `.{step}`（`MotionStep` 里没读到这一档）', MOTION_TEMPO))
    for step in steps:
        if step not in rows:
            problems.append(Problem(MOTION_DOC, begin, (
                f'`MotionStep` 有一档 `{step}`，第 3 节的节奏表里没有。加一行：用在哪、iPhone 和 Mac 的时长、回弹、'
                'Mac 里怎么写。新的一档先给 maple 看动图（见第 12 节）。')))
            continue
        line, cells = rows[step]
        if len(cells) < 5:
            problems.append(Problem(MOTION_DOC, line, (
                f'`{step}` 这一行要有五格：用在哪、iPhone、Mac、回弹、Mac 里写。')))
            continue
        use, phone, mac, bounce, code = cells[:5]
        if not use:
            problems.append(Problem(MOTION_DOC, line, f'`{step}` 这一行还没写用在哪。'))
        bounces = []
        for (key, label), cell in zip(MOTION_PLATFORMS, (phone, mac)):
            if (step, key) not in tempos:
                problems.append(unreadable(f'`{step}` 在 {label} 上的节奏', MOTION_TEMPO))
                continue
            value = tempos[(step, key)]
            if value is None:
                if numbers(cell) or not cell:
                    problems.append(Problem(MOTION_DOC, line, (
                        f'表里写 `{step}` 在 {label} 上是「{cell}」，代码里这一档在 {label} 上用系统自己的动画。'
                        '把这一格改成「系统」，或改代码。')))
                continue
            bounces.append(value[1])
            if not same(numbers(cell), [value[0]]):
                problems.append(Problem(MOTION_DOC, line, (
                    f'表里写 `{step}` 在 {label} 上 {shown(numbers(cell))} 秒，代码（`{MOTION_TEMPO}`）里是 '
                    f'{value[0]:g} 秒。两边要一样：改了节奏就把表一起改，改之前先给 maple 看动图。')))
        expected = list(dict.fromkeys(bounces))
        if expected and not same(numbers(bounce), expected):
            problems.append(Problem(MOTION_DOC, line, (
                f'表里写 `{step}` 的回弹是 {shown(numbers(bounce))}，代码里是 {shown(expected)}。'
                '两边要一样（iPhone 和 Mac 不同时写成「iPhone / Mac」）。')))
        want = {names[step]} if step in names else set()
        written = code_cell(code)
        if judge_names and written != want:
            drifted = sorted((written & members) - want)
            if drifted and not want:
                message = (f'`{drifted[0]}` 在 `{MOTION_APP}` 里没有用 `Animation.tempo(.{step})`，'
                           'Mac 上就不是规范里的这一档了。把它改回用档位；确实要换掉这一档，先给 maple 看动图，再改这一格。')
            elif want:
                message = f'「Mac 里写」一格应为 `{names[step]}`（`{MOTION_APP}` 的 `Motion`）。'
            else:
                message = (f'`Motion` 里没有 `Motion.{step}`（`static let {step} = Animation.tempo(.{step})`）。'
                           'Mac 上要用这一档就把它加回去；Mac 确实不用它，「Mac 里写」一格就不要写 `Motion.…`，'
                           '写清 Mac 上用什么（比如系统自己的动画）。')
            problems.append(Problem(MOTION_DOC, line, message))
    for stale in sorted(set(rows) - set(steps) - {step for step, _ in tempos}):
        problems.append(Problem(MOTION_DOC, rows[stale][0], (
            f'节奏表里的 `{stale}` 在 `MotionStep` 里已经没有了。删掉这一行，或改成它的新名字。')))
    return problems


def check_motion_numbers(repo: Repo, begin: int, rows) -> list[Problem]:
    problems, bodies, unread = [], {}, set()
    for type_name, (path, complete) in MOTION_NUMBERS.items():
        bodies[type_name] = type_bodies(repo, type_name, path)
        if complete:
            for body in bodies[type_name]:
                for _, line in body:
                    nested = re.search(r'\b(?:enum|struct|class|actor)\s+(\w+)', line)
                    if nested:
                        problems.append(unreadable(
                            f'`{type_name}` 里的类型 `{nested.group(1)}`（它里面的数没有一行能对上；'
                            f'动画的数留在 `{type_name}` 本身）', path))
                        unread.add(type_name)
        listed = any(key.split('.')[0] == type_name for key in rows)
        if type_name in unread:
            continue
        if not bodies[type_name] and (complete or listed):
            problems.append(unreadable(f'`{type_name}` 的声明', path))
            unread.add(type_name)
        elif complete and not swift_constants(bodies[type_name], type_name):
            problems.append(unreadable(f'`{type_name}` 里的 `static let`', path))
            unread.add(type_name)
    for key, (line, cells) in rows.items():
        match = re.fullmatch(r'(\w+)\.(\w+)(\(\))?', key)
        if not match or match.group(1) not in MOTION_NUMBERS:
            problems.append(Problem(MOTION_DOC, line, (
                f'数值表里的 `{key}` 不是检查认得的写法。写成 `类型.名字`（函数写 `类型.名字()`），类型是 '
                f'{"、".join(f"`{t}`" for t in MOTION_NUMBERS)} 之一；动画的数放进了新的类型，就把它加进 '
                '`scripts/check_docs.py` 的 `MOTION_NUMBERS`。')))
            continue
        type_name, name, call = match.groups()
        if type_name in unread:
            continue
        path = MOTION_NUMBERS[type_name][0]
        value_cell = cells[0] if cells else ''
        if len(cells) < 2 or not cells[1]:
            problems.append(Problem(MOTION_DOC, line, f'`{key}` 这一行还没写用在哪。'))
        if call:
            lines = swift_function(bodies[type_name], name)
            if lines is None and name in swift_constants(bodies[type_name], type_name):
                problems.append(Problem(MOTION_DOC, line, (
                    f'`{type_name}.{name}` 是常量，不是函数：表里这一行写成 `{type_name}.{name}`（去掉括号）。')))
                continue
            if lines is None and mentioned(bodies[type_name], rf'\bfunc\s+{re.escape(name)}\b'):
                problems.append(unreadable(f'函数 `{type_name}.{name}`', path))
                continue
            if lines is None:
                problems.append(Problem(MOTION_DOC, line, (
                    f'代码里的 `{type_name}`（`{path}` 和别处的 extension）找不到函数 `{name}`。删掉这一行，或改成它的新名字。')))
                continue
            found = tuning(numbers(' '.join(lines)))
            written = tuning(numbers(value_cell))
            if not found:
                problems.append(Problem(MOTION_DOC, line, (
                    f'函数 `{key}` 里已经没有写死的数了（大概搬进了常量）。把这一行换成那个常量的一行。')))
            elif not same(written, found):
                problems.append(Problem(MOTION_DOC, line, (
                    f'表里 `{key}` 写的数是 {shown(written)}，代码里这个函数按顺序用的是 {shown(found)}'
                    '（不算 0 和 1）。把表改成和代码一样。')))
            continue
        constants = swift_constants(bodies[type_name], type_name)
        if name not in constants and swift_function(bodies[type_name], name) is not None:
            problems.append(Problem(MOTION_DOC, line, (
                f'`{type_name}.{name}` 在代码里是算出来的（计算属性或函数），不是常量：'
                f'表里这一行写成 `{type_name}.{name}()`，数值格写它用到的数。')))
        elif name not in constants and mentioned(bodies[type_name], rf'\b(?:let|var)\b[^\n]*\b{re.escape(name)}\s*[:=]'):
            problems.append(unreadable(f'`{type_name}.{name}`', path))
        elif name not in constants:
            problems.append(Problem(MOTION_DOC, line, (
                f'代码里的 `{type_name}`（`{path}` 和别处的 extension）没有 `static let {name}` 了。删掉这一行，或改成它的新名字。')))
        elif constants[name] is None:
            problems.append(Problem(MOTION_DOC, line, (
                f'`{type_name}.{name}` 在代码里不是只写一次、直接写在声明那一行的一个数（可能是算式、换了行，'
                '或按平台写了两次），检查对不上表。这一行留着，改代码：写成一个数，或等于同一类型里的另一个常量'
                '（`= settle`）；按平台不同就拆成两个常量，各占表里一行；本来就要算出来的，改成 `static func` '
                '或计算属性，表里这一行写成 `类型.名字()`。')))
        elif not same(numbers(value_cell), [constants[name]]):
            problems.append(Problem(MOTION_DOC, line, (
                f'表里写 `{key}` 是 {shown(numbers(value_cell))}，代码里是 {constants[name]:g}。'
                '两边要一样：改了数就把表一起改。')))
    for type_name, (path, complete) in MOTION_NUMBERS.items():
        if not complete or type_name in unread:
            continue
        for name in sorted(swift_constants(bodies[type_name], type_name)):
            if f'{type_name}.{name}' not in rows:
                problems.append(Problem(MOTION_DOC, begin, (
                    f'代码里有动画的数 `{type_name}.{name}`，第 4 节的数值表里没有。加一行：数值和用在哪。')))
    return problems


def check_motion(repo: Repo) -> list[Problem]:
    if MOTION_DOC not in repo.files:
        if MOTION_TEMPO in repo.files:
            return [Problem(MOTION_DOC, 1, '动效规范不见了。它是改动画前要读的规范，请恢复。')]
        return []
    if MOTION_TEMPO not in repo.files:
        return [unreadable('八档节奏（文件不见了）', MOTION_TEMPO)]
    problems, seen = [], set()
    open_at = None
    for number_, line in enumerate(repo.text(MOTION_DOC).splitlines(), 1):
        if re.match(r'^<!--\s*motion:', line.strip()):
            if open_at:
                problems.append(Problem(MOTION_DOC, open_at, (
                    '这张受检查的表少了结束的 `<!-- end motion -->`，加在表的最后一行后面。')))
            open_at = number_
        elif re.match(r'^<!--\s*end motion\s*-->$', line.strip()):
            open_at = None
    if open_at:
        problems.append(Problem(MOTION_DOC, open_at, '这张受检查的表少了结束的 `<!-- end motion -->`，加在表的最后一行后面。'))
    for line in loose_rows(repo.text(MOTION_DOC)):
        problems.append(Problem(MOTION_DOC, line, (
            '这一行的第一格没有用反引号包起来（比如 `press`、`MotionTiming.fadeIn`），检查会跳过它。加上反引号。')))
    for _, arg, begin, rows, duplicates in table_blocks(repo.text(MOTION_DOC), ('motion',)):
        if arg in seen or arg not in ('tempos', 'numbers'):
            problems.append(Problem(MOTION_DOC, begin, (
                f'`<!-- motion: {arg} -->` 不是受检查的表（只有 tempos 和 numbers 两张，各一次）。')))
            continue
        seen.add(arg)
        for line, key in duplicates:
            problems.append(Problem(MOTION_DOC, line, f'`{key}` 在这张表里写了两次，只留一行。'))
        check = check_motion_tempos if arg == 'tempos' else check_motion_numbers
        try:
            problems += check(repo, begin, rows)
        except Unreadable as error:
            problems.append(unreadable(str(error), error.path or MOTION_DOC))
    for needed in ('tempos', 'numbers'):
        if needed not in seen:
            problems.append(Problem(MOTION_DOC, 1, (
                f'动效规范里少了受检查的表 `<!-- motion: {needed} -->` … `<!-- end motion -->`。')))
    return problems


# --- Look: docs/design/ui.md against Paper.swift ----------------------------

UI_DOC = 'docs/design/ui.md'
UI_CODE = 'macos/Sources/Moments/Design/Paper.swift'
# The iPhone's own corners and distances (its Design/ folder).
PHONE_UI_CODE = 'macos/Sources/MomentsPhone/Design/PhoneMetrics.swift'
UI_RULES_CODE = 'scripts/check_design.py'
UI_TABLES = ('colours', 'type', 'corners', 'phone-corners', 'rules')
RGB = re.compile(r'^Color\(\s*red:\s*([\d.]+)\s*,\s*green:\s*([\d.]+)\s*,\s*blue:\s*([\d.]+)\s*\)$')
# A colour with a day and a night value: `pair(light: Color(…), dark: Color(…))`.
PAIRED = re.compile(r'^pair\(\s*light:\s*(Color\([^()]*\))\s*,\s*dark:\s*(Color\([^()]*\))\s*\)$')
# A tier written once per platform: `platform(mac: Font…, phone: Font…)`.
PLATFORMED = re.compile(r'^platform\(\s*mac:\s*(.+?)\s*,\s*phone:\s*(.+)\)$')
HEX = re.compile(r'#[0-9A-Fa-f]{6}\b')
SIZED_FONT = re.compile(r'^Font\.system\(\s*size:\s*(\d+(?:\.\d+)?)\s*[,)]')
STYLED_FONT = re.compile(r'^Font\.system\(\s*\.(\w+)\s*[,)]')
# What each text style measures on the Mac, for a row such as "正文 13 衬线".
MAC_TEXT_SIZES = {'largeTitle': 26, 'title': 22, 'title2': 17, 'title3': 15, 'headline': 13, 'body': 13,
                  'callout': 12, 'subheadline': 11, 'footnote': 10, 'caption': 10, 'caption2': 10}
STEPS_LINE = re.compile(r'`PaperMetrics\.steps`[^：:\n]*[：:]([^。\n]*)')
NAMED_METRIC = re.compile(r'`(PaperMetrics|PhoneMetrics)\.(\w+)`[（(]\s*(\d+(?:\.\d+)?)\s*[）)]')


def ui_unreadable(what: str, path: str = UI_CODE) -> Problem:
    return Problem(UI_DOC, 1, (
        f'界面规范的检查读不懂 `{path}` 里的 {what}：代码的写法变了，或文件搬了家。不要为此删规范里的行；'
        '把 `scripts/check_docs.py` 里读它的部分（`UI_CODE` 和 `check_ui_*` 几个函数）跟着改，让检查重新读得到。'))


def stored_values(repo: Repo, type_name: str) -> dict[str, str]:
    """Each stored constant of a type, written on one line: its value as written."""
    values = {}
    for body in type_bodies(repo, type_name, UI_CODE):
        for depth, line in body:
            match = STATIC_STORED.match(line) if depth == 1 else None
            if match:
                values[match.group(1)] = match.group(2)
    return values


def first_number(cells: list[str]) -> float | None:
    found = numbers(cells[0]) if cells else []
    return found[0] if found else None


def stale_rows(rows, prefix: str, names, what: str) -> list[Problem]:
    return [Problem(UI_DOC, line, (
        f'表里的 `{key}` 在 {what} 里找不到。删掉这一行，或改成它现在的名字。'))
        for key, (line, _) in rows.items()
        if not key.startswith(prefix) or key[len(prefix):] not in names]


def rgb_hex(value: str) -> str | None:
    match = RGB.match(value)
    return '#' + ''.join(f'{round(float(part) * 255):02X}' for part in match.groups()) if match else None


def check_ui_colours(repo: Repo, begin: int, rows) -> list[Problem]:
    values = stored_values(repo, 'Paper')
    colours, problems = {}, []
    for name, value in values.items():
        target, seen = value, {name}
        while target in values and target not in seen:  # `static let content = canvas`
            seen.add(target)
            target = values[target]
        paired = PAIRED.match(target) or (re.match(r'^pair\(', target) and target)
        alias = value in values
        if paired is target:  # `pair(` written some way this check cannot read
            if not alias:
                problems.append(ui_unreadable(f'`Paper.{name}` 的色值（要写成 `pair(light: Color(red:green:blue:), dark: Color(…))`）'))
            colours[name] = (None, None, alias)
            continue
        light, dark = (rgb_hex(paired.group(1)), rgb_hex(paired.group(2))) if paired else (rgb_hex(target), None)
        if paired and not (light and dark):
            if not alias:
                problems.append(ui_unreadable(f'`Paper.{name}` 的色值（`Color(red:green:blue:)`，一个浅色一个深色）'))
            colours[name] = (None, None, alias)
        elif light:
            colours[name] = (light, dark, alias)
    if not colours:
        raise Unreadable('`Paper` 的颜色（`static let 名字 = pair(light: Color(red:green:blue:), dark: Color(…))`）')
    for name, (light, dark, alias) in colours.items():
        key = f'Paper.{name}'
        if light is None:
            continue  # reported above as unreadable; its row is not stale
        if key not in rows:
            if not alias:
                shown_ = f'{light}，深色 {dark}' if dark else light
                problems.append(Problem(UI_DOC, begin, (
                    f'`{key}`（{shown_}）还没写进颜色表。加一行：色值、深色值和用在哪。新颜色要先带图问 maple（第 1 节）。')))
            continue
        line, cells = rows[key]
        for column, (hex_, what) in enumerate(((light, '色值'), (dark, '深色值'))):
            if hex_ is None:
                continue
            written = HEX.search(cells[column]) if len(cells) > column else None
            if not written:
                problems.append(Problem(UI_DOC, line, (
                    f'`{key}` 这一行第 {column + 2} 格的{what}要写成 #RRGGBB，代码里是 {hex_}。')))
            elif written.group(0).upper() != hex_:
                problems.append(Problem(UI_DOC, line, (
                    f'`{key}` 的{what}在 `Paper.swift` 里是 {hex_}，表里写的是 {written.group(0)}。按代码改表；'
                    '要改颜色本身，先带图问 maple。')))
    return problems + stale_rows(rows, 'Paper.', colours, '`Paper.swift` 的 `Paper`')


def check_ui_type(repo: Repo, begin: int, rows) -> list[Problem]:
    values = stored_values(repo, 'PaperType')
    if not values:
        raise Unreadable('`PaperType` 的字')
    problems = []
    for name, value in values.items():
        key = f'PaperType.{name}'
        platformed = PLATFORMED.match(value)
        phone = None
        if platformed:
            value = platformed.group(1)
            phone = STYLED_FONT.match(platformed.group(2))
            if not phone:
                problems.append(ui_unreadable(
                    f'`{key}` 在 iPhone 上的字（要写成 `Font.system(.文字档, …)`，跟着系统的字号设置走）'))
            phone = phone.group(1) if phone else None
        sized, styled = SIZED_FONT.match(value), STYLED_FONT.match(value)
        size = number(sized.group(1)) if sized else MAC_TEXT_SIZES.get(styled.group(1)) if styled else None
        if size is None:
            problems.append(ui_unreadable(f'`{key}` 的字号（要写成 `Font.system(size: …)` 或 `Font.system(.文字档, …)`）'))
            continue
        if key not in rows:
            problems.append(Problem(UI_DOC, begin, (
                f'`{key}`（{size:g} 点）还没写进字号表。加一行：字号和用在哪。新字号要先带图问 maple（第 1 节）。')))
            continue
        line, cells = rows[key]
        written = first_number(cells)
        if written != size:
            problems.append(Problem(UI_DOC, line, (
                f'`{key}` 在 `Paper.swift` 里是 {size:g} 点，表里写的是 {shown([written] if written is not None else [])}。'
                '按代码改表；要改字号本身，先带图问 maple。')))
        if phone and not (len(cells) > 1 and re.search(rf'(?<![\w.])\.{phone}\b', cells[1])):
            problems.append(Problem(UI_DOC, line, (
                f'`{key}` 在 iPhone 上是系统文字档 `.{phone}`，表里第 3 格（iPhone）没写它。按代码改表；'
                '要改字本身，先带图问 maple。')))
    return problems + stale_rows(rows, 'PaperType.', values, '`Paper.swift` 的 `PaperType`')


def check_ui_corners(repo: Repo, begin: int, rows, type_name: str = 'PaperRadius', home: str = UI_CODE) -> list[Problem]:
    values = swift_constants(type_bodies(repo, type_name, home), type_name)
    if not values:
        raise Unreadable(f'`{type_name}` 的圆角', home)
    file_ = f'`{home.rsplit("/", 1)[-1]}`'
    problems = []
    for name, value in values.items():
        key = f'{type_name}.{name}'
        if value is None:
            problems.append(ui_unreadable(f'`{key}`（要写成一个数）', home))
        elif key not in rows:
            problems.append(Problem(UI_DOC, begin, (
                f'`{key}`（{value:g}）还没写进圆角表。加一行：圆角和用在哪。新圆角要先带图问 maple（第 1 节）。')))
        elif first_number(rows[key][1]) != value:
            written = first_number(rows[key][1])
            problems.append(Problem(UI_DOC, rows[key][0], (
                f'`{key}` 在 {file_} 里是 {value:g}，表里写的是 {shown([written] if written is not None else [])}。'
                '按代码改表；要改圆角本身，先带图问 maple。')))
    return problems + stale_rows(rows, f'{type_name}.', values, f'{file_} 的 `{type_name}`')


def check_ui_phone_corners(repo: Repo, begin: int, rows) -> list[Problem]:
    if PHONE_UI_CODE not in repo.files:
        return [Problem(UI_DOC, begin, (
            f'iPhone 的圆角表对着 `{PHONE_UI_CODE}` 的 `PhoneRadius` 查，但这个文件不见了。恢复它，或把表跟着它搬家。'))]
    return check_ui_corners(repo, begin, rows, 'PhoneRadius', PHONE_UI_CODE)


def check_ui_rules(repo: Repo, begin: int, rows) -> list[Problem]:
    if UI_RULES_CODE not in repo.files:
        return []
    spec = importlib.util.spec_from_file_location('check_design_rules', repo.root / UI_RULES_CODE)
    module = importlib.util.module_from_spec(spec)
    try:
        spec.loader.exec_module(module)
        known, ui = set(module.known_rules()), set(module.ui_rules())
    except Exception as error:  # noqa: BLE001 - any failure means the reader is out of date
        return [ui_unreadable(f'规则名单（{type(error).__name__}）', UI_RULES_CODE)]
    problems = [Problem(UI_DOC, begin, (
        f'规范检查的规则 `{rule}` 还没写进第 9 节的表。加一行：它拦什么、改成什么。'))
        for rule in sorted(ui - set(rows))]
    problems += [Problem(UI_DOC, line, (
        f'表里的 `{rule}` 不是 `scripts/check_design.py` 的规则（`--list` 前的名字）。删掉这一行，或改成它现在的名字。'))
        for rule, (line, _) in rows.items() if rule not in known]
    return problems


def check_ui_spacing(repo: Repo, text: str) -> list[Problem]:
    try:
        metrics = {'PaperMetrics': swift_constants(type_bodies(repo, 'PaperMetrics', UI_CODE), 'PaperMetrics')}
        steps_value = stored_values(repo, 'PaperMetrics').get('steps')
        if PHONE_UI_CODE in repo.files:
            metrics['PhoneMetrics'] = swift_constants(type_bodies(repo, 'PhoneMetrics', PHONE_UI_CODE), 'PhoneMetrics')
    except Unreadable as error:
        return [ui_unreadable(str(error), error.path or UI_CODE)]
    if steps_value is None:
        return [ui_unreadable('`PaperMetrics.steps`（要写成一行 `static let steps: [CGFloat] = [...]`）')]
    steps, problems, lines = numbers(steps_value), [], text.splitlines()
    found = False
    for index, line in enumerate(lines, 1):
        for match in STEPS_LINE.finditer(line):
            found = True
            written = numbers(match.group(1))
            if not same(written, steps):
                problems.append(Problem(UI_DOC, index, (
                    f'间距档在 `Paper.swift` 里是 {shown(steps)}，这里写的是 {shown(written)}。按代码改；'
                    '要改档位本身，先带图问 maple。')))
        for match in NAMED_METRIC.finditer(line):
            owner, name, written = match.group(1), match.group(2), number(match.group(3))
            file_ = '`Paper.swift`' if owner == 'PaperMetrics' else f'`{PHONE_UI_CODE}`'
            known = metrics.get(owner, {})
            value = known.get(name)
            if name not in known:
                problems.append(Problem(UI_DOC, index, (
                    f'`{owner}.{name}` 在 {file_} 里找不到。改成它现在的名字。')))
            elif value is not None and value != written:
                problems.append(Problem(UI_DOC, index, (
                    f'`{owner}.{name}` 在 {file_} 里是 {value:g}，这里写的是 {written:g}。按代码改。')))
    if not found:
        problems.append(Problem(UI_DOC, 1, (
            '间距一节要写出档位：「只用 `PaperMetrics.steps` 里的档：10、12…」，检查对着代码查这一句。')))
    return problems


def check_ui(repo: Repo) -> list[Problem]:
    if UI_DOC not in repo.files:
        if UI_CODE in repo.files and 'enum PaperRadius' in repo.text(UI_CODE):
            return [Problem(UI_DOC, 1, '界面规范不见了。它是改界面前要读的规范，请恢复。')]
        return []
    if UI_CODE not in repo.files:
        return [ui_unreadable('共用的样子（文件不见了）')]
    text = repo.text(UI_DOC)
    problems, seen, open_at = [], set(), None
    for number_, line in enumerate(text.splitlines(), 1):
        if re.match(r'^<!--\s*ui:', line.strip()):
            if open_at:
                problems.append(Problem(UI_DOC, open_at, '这张受检查的表少了结束的 `<!-- end ui -->`，加在表的最后一行后面。'))
            open_at = number_
        elif re.match(r'^<!--\s*end ui\s*-->$', line.strip()):
            open_at = None
    if open_at:
        problems.append(Problem(UI_DOC, open_at, '这张受检查的表少了结束的 `<!-- end ui -->`，加在表的最后一行后面。'))
    for line in loose_rows(text, 'ui'):
        problems.append(Problem(UI_DOC, line, (
            '这一行的第一格没有用反引号包起来（比如 `Paper.ink`、`PaperRadius.card`），检查会跳过它。加上反引号。')))
    checks = {'colours': check_ui_colours, 'type': check_ui_type, 'corners': check_ui_corners,
              'phone-corners': check_ui_phone_corners, 'rules': check_ui_rules}
    for _, arg, begin, rows, duplicates in table_blocks(text, ('ui',)):
        if arg in seen or arg not in checks:
            problems.append(Problem(UI_DOC, begin, (
                f'`<!-- ui: {arg} -->` 不是受检查的表（只有 {"、".join(UI_TABLES)} 这几张，各一次）。')))
            continue
        seen.add(arg)
        for line, key in duplicates:
            problems.append(Problem(UI_DOC, line, f'`{key}` 在这张表里写了两次，只留一行。'))
        try:
            problems += checks[arg](repo, begin, rows)
        except Unreadable as error:
            problems.append(ui_unreadable(str(error), error.path or UI_CODE))
    for needed in UI_TABLES:
        if needed == 'phone-corners' and PHONE_UI_CODE not in repo.files:
            continue  # only once the iPhone has corners of its own
        if needed not in seen:
            problems.append(Problem(UI_DOC, 1, f'界面规范里少了受检查的表 `<!-- ui: {needed} -->` … `<!-- end ui -->`。'))
    return problems + check_ui_spacing(repo, text)


def changed_files(root: Path, base: str) -> list[str]:
    out = subprocess.run(['git', 'diff', '--name-only', f'{base}...HEAD'],
                         cwd=root, capture_output=True, text=True, check=True).stdout
    return [line for line in out.splitlines() if line]


def override_reason(root: Path, base: str, body: str) -> str | None:
    for text in (body, pr_commits.own_messages(root, base)):
        for match in OVERRIDE.finditer(text or ''):
            reason = match.group(1).strip()
            if not reason.strip('"\'“”「」`').startswith('<'):
                return reason
    return None


def check_coupling(changed: list[str], reason: str | None) -> list[Problem]:
    if reason:
        print(f'文档同步检查：按 PR 里写的原因放行（{reason}）')
        return []
    problems = []
    touched = set(changed)
    for rule in COUPLINGS:
        hits = [f for f in changed if any(f == c or (c.endswith('/') and f.startswith(c)) for c in rule['code'])]
        if hits and rule['doc'] not in touched:
            problems.append(Problem(hits[0], 1, (
                f'改了 {", ".join(f"`{h}`" for h in hits[:3])}{" 等" if len(hits) > 3 else ""}，'
                f'但没改 `{rule["doc"]}`（{rule["why"]}）。把文档里受影响的地方一起改掉；'
                '确实不需要改的话，在 PR 描述或提交说明里加一行 '
                '`Docs-not-needed: <原因>` 再推一次或编辑一下 PR 描述。')))
    return problems


def run(repo: Repo, base: str | None = None, body: str = '') -> list[Problem]:
    problems = []
    docs = current_docs(repo)
    ci = {(line, name) for name, line in ci_rows(repo).items()}
    for doc in docs:
        skip = ci if doc == 'AGENTS.md' else frozenset()
        problems += check_paths(repo, doc, repo.text(doc), str(Path(doc).parent), skip)
    problems += check_ci_table(repo)
    problems += check_tables(repo)
    problems += check_motion(repo)
    problems += check_ui(repo)
    if base:
        problems += check_coupling(changed_files(repo.root, base), override_reason(repo.root, base, body))
    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--base', help='the branch a pull request merges into, e.g. origin/main')
    parser.add_argument('--pr-body-file', help="a file holding the pull request's description")
    args = parser.parse_args(argv)
    body = os.environ.get('PR_BODY', '')
    if args.pr_body_file:
        body = Path(args.pr_body_file).read_text(encoding='utf-8')
    repo = Repo(ROOT)
    try:
        problems = run(repo, args.base, body)
    except subprocess.CalledProcessError as error:
        print(f'文档检查没能读到 git 历史（{" ".join(error.cmd)}）：{error.stderr or ""}'.strip())
        print('--base 要写成一个存在的分支，例如先 `git fetch origin main` 再用 `--base origin/main`。')
        return 2
    for problem in problems:
        print(problem.show())
    if problems:
        print(f'文档检查：{len(problems)} 处要改（规则见 `.claude/rules/docs.md`）。')
        return 1
    print(f'文档检查通过：{len(current_docs(repo))} 份现行文档。')
    return 0


if __name__ == '__main__':
    sys.exit(main())
