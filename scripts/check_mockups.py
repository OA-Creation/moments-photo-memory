#!/usr/bin/env python3
"""Keep what the owner approved in a mock-up from going missing in the app.

When the owner approves a mock-up, the design thread writes it down in
docs/design/approved/<name>.md: one row per state of a page ("first launch,
importing: the progress line sits where the buttons were"), with the day it
was approved, where the mock-up is, the tour stop that shows it and the UI
test that holds it. See docs/design/approved/README.md.

  check_mockups.py                    the lists themselves (guard.yml on main)
  check_mockups.py --base origin/main a pull request (guard.yml): a PR that
                                      changes a file a list covers has a
                                      comparison table in its description,
                                      one row per list row
  check_mockups.py --pairs            print each row with its tour stop and
                                      mock-up as JSON (scripts/preflight.py)

The PR description gets this table (rows of every list the PR touches):

  | 编号 | 结果 | 截图或原因 | maple 确认 |
  |---|---|---|---|
  | first-launch.importing | 做了 | ![](https://…screenshot.png) | |
  | first-launch.empty | 没碰 | why this PR leaves it alone | |
  | first-launch.done | 没做 | why | https://… link to his answer |

结果 is 做了 (with a screenshot from the virtual machine or the simulator), 没碰 (a row whose look
this PR leaves alone, with the reason: a list covers whole files, so a PR
that changes one state of a page still answers for the page's other
states), 改了 or 没做 (with the reason and the link to the owner's answer on
the decision card). A PR that touches those files without changing anything
the owner approved says so in one line instead:
`Mockups-not-affected: <reason>`. A PR that drops a row
from a list or rewrites what the owner approved in it carries
`Approved-list-change: <link to the owner's answer>`. Lists change only
through a pull request, never by a push straight to main.
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pr_commits  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
LISTS = 'docs/design/approved/'
TOUR = 'macos/Tests/MomentsUITests/MomentsVisualTourUITests.swift'
# iPhone lists are named iphone-<page>.md; their stops are in the iPhone tour,
# one file per page in this folder with "Tour" in its name.
PHONE_LIST = 'iphone-'
PHONE_TOURS = 'macos/Tests/MomentsPhoneUITests/'
PHONE_APP = 'macos/Sources/MomentsPhone/'
COLUMNS = ['编号', '页面 · 状态', '样稿上有的', '定稿', '样稿', '巡检站', '测试']
MARKER = re.compile(r'<!--\s*approved:\s*(.*?)\s*-->', re.S)
ROW_ID = re.compile(r'[a-z0-9]+(?:-[a-z0-9]+)*(?:\.[a-z0-9]+(?:-[a-z0-9]+)*)+')
DATE = re.compile(r'20\d\d-\d\d-\d\d')
TOUR_ID = re.compile(r'\d\d[a-z]?-\d\d')
TEST_ID = re.compile(r'`?(\w+)/(\w+)/(test\w*)`?')
DONE, UNTOUCHED, CHANGED, NOT_DONE = '做了', '没碰', '改了', '没做'
RESULTS = {DONE, UNTOUCHED, CHANGED, NOT_DONE, 'done', 'untouched', 'changed', 'not done'}
NOT_AFFECTED = re.compile(r'^[ \t]*(?:Mockups-not-affected|样稿不受影响)[ \t]*[:：][ \t]*([^\s<].{2,}?)\s*$',
                          re.I | re.M)
LIST_CHANGE = re.compile(r'^[ \t]*(?:Approved-list-change|样稿清单改动)[ \t]*[:：][ \t]*(\S.{2,}?)\s*$',
                         re.I | re.M)
LINK = re.compile(r'https?://[^\s<>)]+|cmsg_\w+')
SCREENSHOT = re.compile(r'https?://[^\s<>)]+')
COMMENT = re.compile(r'<!--.*?-->', re.S)


class Problem:
    def __init__(self, path: str, line: int, message: str):
        self.path, self.line, self.message = path, line, message

    def show(self) -> str:
        if os.environ.get('GITHUB_ACTIONS'):
            return f'::error file={self.path},line={self.line}::' + self.message.replace('\n', '%0A')
        return f'{self.path}:{self.line}: {self.message}'


class Row:
    def __init__(self, cells: list[str], path: str, line: int):
        self.cells, self.path, self.line = cells, path, line
        self.id = cells[0].strip('` ')
        self.page, self.approved, self.date, self.mockup, self.tour, self.test = (
            cells[1], cells[2], cells[3], cells[4], cells[5], cells[6])

    def stops(self) -> list[str]:
        return TOUR_ID.findall(self.tour)


class ApprovedList:
    def __init__(self, path: str, text: str):
        self.path, self.text = path, text
        self.name = Path(path).stem
        marker = MARKER.search(text)
        self.globs = marker.group(1).split() if marker else None
        self.rows: list[Row] = []
        self.header: list[str] | None = None
        self.header_line = 0
        for number, line in enumerate(text.split('\n'), 1):
            cells = table_cells(line)
            if cells is None or set(''.join(cells)) <= set('-: '):
                continue
            if self.header is None:
                self.header, self.header_line = cells, number
            elif len(cells) == len(COLUMNS):
                self.rows.append(Row(cells, path, number))
            else:
                self.rows.append(Row((cells + [''] * len(COLUMNS))[:len(COLUMNS)], path, number))

    def covers(self, path: str) -> bool:
        return any(fnmatch.fnmatchcase(path, pattern) for pattern in self.globs or ())


def table_cells(line: str) -> list[str] | None:
    line = line.strip()
    if not (line.startswith('|') and line.endswith('|')) or len(line) < 2:
        return None
    return [cell.strip() for cell in re.split(r'(?<!\\)\|', line[1:-1])]


# ---------------------------------------------------------------- the repository

def git(root: Path, *args: str) -> str:
    return subprocess.run(['git', *args], cwd=root, capture_output=True, text=True, check=True).stdout


def tracked(root: Path) -> list[str]:
    out = git(root, 'ls-files', '-z', '--cached', '--others', '--exclude-standard')
    return sorted(name for name in out.split('\0') if name and (root / name).exists())


def read_lists(root: Path, files: list[str]) -> list[ApprovedList]:
    return [ApprovedList(name, (root / name).read_text(encoding='utf-8')) for name in files
            if name.startswith(LISTS) and name.endswith('.md') and Path(name).name != 'README.md'
            and '/' not in name[len(LISTS):]]


def tour_files(root: Path, files: list[str], phone: bool) -> list[str]:
    if not phone:
        return [TOUR] if (root / TOUR).exists() else []
    return [name for name in files if name.startswith(PHONE_TOURS) and name.endswith('.swift')
            and 'Tour' in name.rsplit('/', 1)[-1]]


def tour_stops(root: Path, files: list[str] | None = None, phone: bool = False) -> set[str]:
    """`<group>-<shot>` for every stop the Mac's release tour shoots, or with
    `phone` the iPhone's."""
    stops = set()
    for name in tour_files(root, files or [], phone):
        stops |= stops_in((root / name).read_text(encoding='utf-8'))
    return stops


def stops_in(text: str) -> set[str]:
    stops, group = set(), None
    for line in text.split('\n'):
        begun = re.search(r'\bbegin\(\s*"(\d\d[a-z]?)"', line)
        if begun:
            group = begun.group(1)
        shot = re.search(r'\bshot\(\s*"(\d\d)"', line)
        if shot and group:
            stops.add(f'{group}-{shot.group(1)}')
    return stops


def test_exists(test_id: str, files: list[str], root: Path) -> bool:
    target, cls, method = TEST_ID.fullmatch(test_id).groups()
    for name in files:
        if name.endswith('.swift') and f'/{target}/' in f'/{name}':
            text = (root / name).read_text(encoding='utf-8')
            if re.search(rf'\bclass\s+{cls}\b', text) and re.search(rf'\bfunc\s+{method}\s*\(', text):
                return True
    return False


# ---------------------------------------------------------------- the lists

def check_lists(root: Path, files: list[str], lists: list[ApprovedList]) -> list[Problem]:
    problems, seen = [], {}
    mac_stops, phone_stops = tour_stops(root), tour_stops(root, files, phone=True)
    for approved in lists:
        p = approved.path
        phone = approved.name.startswith(PHONE_LIST)
        stops, tour = (phone_stops, f'{PHONE_TOURS} 的 …Tour… 文件') if phone else (mac_stops, TOUR)
        if approved.globs is None:
            problems.append(Problem(p, 1, '清单开头少了它管哪些文件：加一行 `<!-- approved: macos/Sources/Moments/某目录/某文件.swift … -->`'
                                         '（可以用 *），改了这些文件的 PR 就要逐条对照这份清单。'))
        else:
            for pattern in approved.globs:
                # iPhone mock-ups are approved before their page exists: a
                # pattern in a page folder nobody has created yet waits for it.
                if pattern.startswith(PHONE_APP) and not any(
                        name.startswith(pattern[:len(PHONE_APP)] + pattern[len(PHONE_APP):].split('/', 1)[0] + '/')
                        for name in files):
                    continue
                if not any(fnmatch.fnmatchcase(name, pattern) for name in files):
                    problems.append(Problem(p, 1, f'清单管的文件 `{pattern}` 在仓库里找不到了。文件改名或搬走时，把清单开头那行一起改。'))
        if approved.header != COLUMNS:
            problems.append(Problem(p, approved.header_line or 1,
                                    '清单的表头要是：| ' + ' | '.join(COLUMNS) + ' |（见 docs/design/approved/README.md）。'))
            continue
        if not approved.rows:
            problems.append(Problem(p, approved.header_line, '清单里一行也没有。一个页面的一个状态写一行。'))
        for row in approved.rows:
            where = f'第 {row.line} 行（{row.id or "没有编号"}）'
            if not ROW_ID.fullmatch(row.id) or not row.id.startswith(approved.name + '.'):
                problems.append(Problem(p, row.line, f'{where}：编号要以文件名开头、用点隔开，只用小写字母、数字和 -，比如 `{approved.name}.importing`。'))
            elif row.id in seen:
                problems.append(Problem(p, row.line, f'{where}：编号和 {seen[row.id]} 重复了。'))
            else:
                seen[row.id] = f'{row.path}:{row.line}'
            if not row.page or not row.approved:
                problems.append(Problem(p, row.line, f'{where}：「页面 · 状态」和「样稿上有的」都要写，写成一个人看截图能判断有没有的样子。'))
            if not DATE.fullmatch(row.date):
                problems.append(Problem(p, row.line, f'{where}：「定稿」写 maple 定下它的日期，格式 2026-12-05。'))
            if not row.mockup:
                problems.append(Problem(p, row.line, f'{where}：「样稿」写样稿图在哪（项目文件夹里的路径或链接）。'))
            for stop in row.stops():
                if (stops or phone) and stop not in stops:
                    problems.append(Problem(p, row.line, f'{where}：巡检站 {stop} 在 {tour} 里没有。用巡检里截这个状态的那一站（组号-站号），没有就先加一站。'))
            if not row.stops() and (not row.tour.startswith('—') or len(row.tour.strip('— ')) < 2):
                problems.append(Problem(p, row.line, f'{where}：「巡检站」写截这个状态的那一站（如 04-02），巡检截不到就写「— 原因」。'))
            tests = TEST_ID.findall(row.test)
            if tests:
                for target, cls, method in tests:
                    if not test_exists(f'{target}/{cls}/{method}', files, root):
                        problems.append(Problem(p, row.line, f'{where}：测试 {target}/{cls}/{method} 找不到。改名了就把清单一起改。'))
            elif not row.test.startswith('—') or len(row.test.strip('— ')) < 2:
                problems.append(Problem(p, row.line, f'{where}：「测试」写钉住这一行的界面测试（`MomentsUITests/类名/testXxx`）；'
                                                     '自动测不了就写「— 原因」，发版巡检时人看。'))
    return problems


# ---------------------------------------------------------------- a pull request

def changed(root: Path, base: str) -> list[str]:
    # --no-renames: a covered file moved elsewhere still counts as changed.
    out = git(root, 'diff', '--name-only', '--no-color', '--no-renames', f'{base}...HEAD')
    return [line for line in out.split('\n') if line]


def commit_messages(root: Path, base: str) -> str:
    return pr_commits.own_messages(root, base)


def base_lists(root: Path, base: str) -> dict[str, ApprovedList]:
    fork = git(root, 'merge-base', base, 'HEAD').strip()
    names = git(root, 'ls-tree', '-r', '--name-only', fork, LISTS).split('\n')
    lists = {}
    for name in names:
        if name.endswith('.md') and Path(name).name != 'README.md' and '/' not in name[len(LISTS):]:
            lists[name] = ApprovedList(name, git(root, 'show', f'{fork}:{name}'))
    return lists


def comparison(body: str) -> dict[str, list[str]]:
    """Rows of the PR description's comparison table, by list row id."""
    rows = {}
    for line in body.split('\n'):
        cells = table_cells(line)
        if cells and len(cells) >= 2 and ROW_ID.fullmatch(cells[0].strip('` ')):
            rows[cells[0].strip('` ')] = cells
    return rows


def check_pull_request(root: Path, base: str, body: str, lists: list[ApprovedList]) -> tuple[list[Problem], list[str]]:
    problems, notes = [], []
    touched_files = changed(root, base)
    body = COMMENT.sub('', body)  # a template's hints are not the author's answer
    text = body + '\n' + commit_messages(root, base)
    before = base_lists(root, base)

    # Rows the owner approved that this branch drops or rewrites.
    now = {row.id: row for approved in lists for row in approved.rows}
    dropped = []
    for old in before.values():
        for row in old.rows:
            mine = now.get(row.id)
            if mine is None or (mine.page, mine.approved) != (row.page, row.approved):
                dropped.append(row)
    answer = next((m.group(1) for m in LIST_CHANGE.finditer(text) if LINK.search(m.group(1))), None)
    if dropped and not answer:
        for row in dropped:
            problems.append(Problem(row.path, row.line, (
                f'这个 PR 删掉或改写了 maple 定过的一行（{row.id}：{row.approved}）。只有他同意才能改：先发决定卡问他，'
                '再在 PR 描述里加一行 `Approved-list-change: <他回答的链接>`（要有链接）。')))

    # Files a list covers, before or after this PR (narrowing a list's files
    # does not take a changed page out of it): one comparison row per list row.
    def covers(approved: ApprovedList, name: str) -> bool:
        old = before.get(approved.path)
        return approved.covers(name) or bool(old and old.covers(name))

    touched = [approved for approved in lists
               if any(covers(approved, name) for name in touched_files if not name.startswith(LISTS))]
    if not touched:
        return problems, notes
    reason = NOT_AFFECTED.search(text)
    if reason:
        notes.append(f'样稿对照：这个 PR 说没有改到定过的样子（{reason.group(1)}），'
                     f'跳过 {"、".join(a.name for a in touched)} 的逐条对照。')
        return problems, notes
    table = comparison(body)
    for approved in touched:
        files = sorted(name for name in touched_files if covers(approved, name) and not name.startswith(LISTS))
        for row in approved.rows:
            cells = table.get(row.id)
            head = f'{row.id}（{row.page}：{row.approved}）'
            if cells is None:
                problems.append(Problem(approved.path, row.line, (
                    f'这个 PR 改了 {files[0]}{" 等" if len(files) > 1 else ""}，它在 maple 定过的样稿清单 '
                    f'{approved.path} 里。PR 描述里要有逐条对照表，这一行没有：{head}。'
                    '表的写法见 docs/design/approved/README.md；这个 PR 没改到的行写「没碰」和原因；'
                    '整个 PR 都没改到定过的样子，写一行 `Mockups-not-affected: <原因>`。')))
                continue
            result = cells[1].strip().lower() if len(cells) > 1 else ''
            rest = ' '.join(cells[2:])
            if result not in RESULTS:
                problems.append(Problem(approved.path, row.line, f'对照表里 {row.id} 的「结果」写 做了、没碰、改了 或 没做。'))
            elif result in (UNTOUCHED, 'untouched'):
                if len((cells[2] if len(cells) > 2 else '').strip()) < 2:
                    problems.append(Problem(approved.path, row.line, (
                        f'对照表里 {row.id} 写了「没碰」，要写原因：这个 PR 为什么没改到这一行的样子。')))
            elif result in (DONE, 'done'):
                if not SCREENSHOT.search(rest):
                    problems.append(Problem(approved.path, row.line, (
                        f'对照表里 {head} 写了「做了」，要附虚拟机或模拟器里的截图（图片或链接），'
                        '让人能对着样稿看：截图要是 https:// 开头的图片或链接。')))
            else:
                reason_cell = cells[2] if len(cells) > 2 else ''
                confirm = cells[3] if len(cells) > 3 else ''
                if len(reason_cell.strip()) < 2:
                    problems.append(Problem(approved.path, row.line, f'对照表里 {row.id} 写了「{cells[1]}」，要写原因。'))
                if not LINK.search(confirm):
                    problems.append(Problem(approved.path, row.line, (
                        f'对照表里 {head} 是「{cells[1]}」：先发决定卡问 maple，他点了以后把他回答的链接填进'
                        '「maple 确认」那一格再合并。')))
    return problems, notes


# ---------------------------------------------------------------- for the release check

def pairs(root: Path) -> list[dict]:
    files = tracked(root)
    return [{'id': row.id, 'list': approved.path, 'page': row.page, 'approved': row.approved, 'date': row.date,
             'mockup': row.mockup.strip('` '), 'stops': row.stops(), 'test': row.test,
             'phone': approved.name.startswith(PHONE_LIST)}
            for approved in read_lists(root, files) for row in approved.rows]


def main(argv=None, root: Path = ROOT) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--base', help='the branch a pull request merges into, e.g. origin/main')
    parser.add_argument('--pr-body-file', type=Path, help='the PR description (default: $PR_BODY)')
    parser.add_argument('--pairs', action='store_true', help='print every row with its tour stops, as JSON')
    args = parser.parse_args(argv)
    if args.pairs:
        print(json.dumps(pairs(root), ensure_ascii=False, indent=1))
        return 0
    files = tracked(root)
    lists = read_lists(root, files)
    problems = check_lists(root, files, lists)
    notes = []
    if args.base:
        body = args.pr_body_file.read_text(encoding='utf-8') if args.pr_body_file else os.environ.get('PR_BODY', '')
        try:
            more, notes = check_pull_request(root, args.base, body, lists)
        except subprocess.CalledProcessError:
            print(f'读不到 {args.base} 的历史（先 `git fetch origin main`）。')
            return 2
        problems += more
    for problem in problems:
        print(problem.show())
    for note in notes:
        print(note)
    if problems:
        print(f'样稿对照：{len(problems)} 处要改。maple 定过的样子不能悄悄做丢：清单在 {LISTS}，写法见 {LISTS}README.md。')
        return 1
    rows = sum(len(a.rows) for a in lists)
    print(f'样稿对照通过：{len(lists)} 份定稿清单，{rows} 行。')
    return 0


if __name__ == '__main__':
    sys.exit(main())
