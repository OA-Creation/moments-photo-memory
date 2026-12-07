"""Tests of the approved mock-up lists check (scripts/check_mockups.py) and
the release check's mock-up comparison (scripts/preflight.py)."""
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))

import check_mockups  # noqa: E402
import preflight  # noqa: E402

try:
    import PIL  # noqa: F401
    HAVE_PIL = True
except ImportError:
    HAVE_PIL = False

_ACTIONS = None


def setUpModule():
    # Problems print as Actions annotations under GITHUB_ACTIONS; these tests
    # read the plain form.
    global _ACTIONS
    _ACTIONS = os.environ.pop('GITHUB_ACTIONS', None)


def tearDownModule():
    if _ACTIONS is not None:
        os.environ['GITHUB_ACTIONS'] = _ACTIONS


APP = 'macos/Sources/Moments/'
LIST = 'docs/design/approved/first-launch.md'
HEADER = '| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |\n|---|---|---|---|---|---|---|\n'
ROWS = (
    '| first-launch.importing | 第一次打开 · 导入中 | 按钮的位置显示进度行，两个按钮变灰 | 2026-12-05 | /mnt/project-files/design/x/01.png | 12-02 | `MomentsUITests/MomentsImportUITests/testFirstImportShowsProgress` |\n'
    '| first-launch.empty | 第一次打开 · 空 | 两个导入按钮并排，中间一句说明 | 2026-12-05 | https://example.invalid/mock | 12-01 | — 只能人看：说明的语气 |\n'
)
APPROVED = f'# 第一次打开\n\n<!-- approved: {APP}Library/First*.swift -->\n\n' + HEADER + ROWS
TOUR = '''
    func testTour() {
        begin("12", "空的时候", arguments: [])
        shot("01", "空图库")
        shot("02", "导入中")
    }
'''
IMPORT_TESTS = '''
final class MomentsImportUITests: XCTestCase {
    func testFirstImportShowsProgress() {}
}
'''


def table(*rows):
    return '| 编号 | 结果 | 截图或原因 | maple 确认 |\n|---|---|---|---|\n' + ''.join(f'| {" | ".join(r)} |\n' for r in rows)


class Fixture:
    def __init__(self, directory):
        self.root = Path(directory)
        self.git('init', '-q', '-b', 'main')
        self.git('config', 'user.email', 'test@example.invalid')
        self.git('config', 'user.name', 'Test')
        self.write(APP + 'Library/FirstLaunch.swift', 'struct FirstLaunch {}\n')
        self.write(APP + 'Library/Other.swift', 'struct Other {}\n')
        self.write(check_mockups.TOUR, TOUR)
        self.write('macos/Tests/MomentsUITests/MomentsImportUITests.swift', IMPORT_TESTS)
        self.write(LIST, APPROVED)
        self.write('docs/design/approved/README.md', '# how\n\n| 编号 | x |\n|---|---|\n| not.a-row | y |\n')
        self.commit('start')
        self.git('checkout', '-q', '-b', 'work')

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding='utf-8')

    def git(self, *args):
        subprocess.run(['git', *args], cwd=self.root, check=True, capture_output=True)

    def commit(self, message):
        self.git('add', '-A')
        self.git('-c', 'commit.gpgsign=false', 'commit', '-q', '-m', message)

    def run(self, *argv, body=None):
        args = list(argv)
        if body is not None:
            path = self.root.parent / f'{self.root.name}-body.md'
            path.write_text(body, encoding='utf-8')
            args += ['--pr-body-file', str(path)]
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = check_mockups.main(args, root=self.root)
        return code, out.getvalue()


class ListTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.fixture = Fixture(self.directory.name)

    def tearDown(self):
        self.directory.cleanup()

    def check(self, text):
        self.fixture.write(LIST, text)
        return self.fixture.run()

    def test_a_good_list_passes_and_the_readme_is_not_a_list(self):
        code, out = self.fixture.run()
        self.assertEqual(code, 0, out)
        self.assertIn('1 份定稿清单，2 行', out)

    def test_each_malformed_part_says_what_to_write(self):
        cases = {
            'approved: ': APPROVED.replace(f'<!-- approved: {APP}Library/First*.swift -->', ''),
            '找不到了': APPROVED.replace('Library/First*.swift', 'Gone/*.swift'),
            '表头': APPROVED.replace('| 样稿 |', '| 图 |'),
            '编号要以文件名开头': APPROVED.replace('first-launch.empty', 'launch.empty'),
            '重复': APPROVED.replace('first-launch.empty', 'first-launch.importing'),
            '格式 2026-12-05': APPROVED.replace('| 2026-12-05 | https', '| 12-05 | https'),
            '样稿图在哪': APPROVED.replace('https://example.invalid/mock', ''),
            '巡检站 12-09': APPROVED.replace('| 12-02 |', '| 12-09 |'),
            '巡检截不到就写': APPROVED.replace('| 12-01 |', '| |'),
            '巡检截不到就写「': APPROVED.replace('| 12-01 |', '| — |'),
            'testGone 找不到': APPROVED.replace('testFirstImportShowsProgress', 'testGone'),
            '自动测不了就写': APPROVED.replace('— 只能人看：说明的语气', ''),
            '都要写': APPROVED.replace('两个导入按钮并排，中间一句说明', ''),
        }
        for expected, text in cases.items():
            with self.subTest(expected=expected):
                code, out = self.check(text)
                self.assertEqual(code, 1, out)
                self.assertIn(expected, out)

    def test_an_empty_list_fails(self):
        code, out = self.check(f'# x\n\n<!-- approved: {APP}Library/First*.swift -->\n\n' + HEADER)
        self.assertEqual(code, 1)
        self.assertIn('一行也没有', out)

    def test_pairs_for_the_release_check(self):
        code_out = io.StringIO()
        with contextlib.redirect_stdout(code_out):
            check_mockups.main(['--pairs'], root=self.fixture.root)
        rows = json.loads(code_out.getvalue())
        self.assertEqual([r['id'] for r in rows], ['first-launch.importing', 'first-launch.empty'])
        self.assertEqual(rows[0]['stops'], ['12-02'])
        self.assertEqual(rows[0]['mockup'], '/mnt/project-files/design/x/01.png')


class PhoneListTests(unittest.TestCase):
    PHONE_APPROVED = (
        f'# 篇章列表\n\n<!-- approved: macos/Sources/MomentsPhone/Chapters/*.swift -->\n\n' + HEADER +
        '| iphone-chapters.list | 篇章列表 · 有篇章 | 大封面卡片一列 | 2026-12-03 | /mnt/project-files/x.png | 03-01 | — 人看 |\n')

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.fixture = Fixture(self.directory.name)
        self.fixture.write('macos/Sources/MomentsPhone/Chapters/ChaptersList.swift', 'struct ChaptersList {}\n')
        self.fixture.write('docs/design/approved/iphone-chapters.md', self.PHONE_APPROVED)

    def tearDown(self):
        self.directory.cleanup()

    def test_an_iphone_list_reads_the_iphone_tour(self):
        # The Mac tour has 12-01 and 12-02 only; 03-01 is the iPhone's.
        self.fixture.write('macos/Tests/MomentsPhoneUITests/ChaptersTourUITests.swift',
                           'func testTour() {\n    begin("03", "篇章")\n    shot("01", "列表")\n}\n')
        code, out = self.fixture.run()
        self.assertEqual(code, 0, out)

    def test_a_missing_iphone_stop_names_the_iphone_tour(self):
        self.fixture.write('macos/Tests/MomentsPhoneUITests/ChaptersTourUITests.swift',
                           'func testTour() {\n    begin("03", "篇章")\n    shot("02", "列表")\n}\n')
        code, out = self.fixture.run()
        self.assertEqual(code, 1, out)
        self.assertIn('巡检站 03-01', out)
        self.assertIn('MomentsPhoneUITests', out)

    def test_an_iphone_stop_before_the_iphone_tour_exists_fails(self):
        code, out = self.fixture.run()
        self.assertEqual(code, 1, out)
        self.assertIn('巡检站 03-01', out)
        self.fixture.write('docs/design/approved/iphone-chapters.md',
                           self.PHONE_APPROVED.replace('| 03-01 |', '| — iPhone 巡检还没建 |'))
        code, out = self.fixture.run()
        self.assertEqual(code, 0, out)

    def test_a_changed_iphone_page_needs_the_comparison(self):
        self.fixture.write('macos/Tests/MomentsPhoneUITests/ChaptersTourUITests.swift',
                           'func testTour() {\n    begin("03", "篇章")\n    shot("01", "列表")\n}\n')
        self.fixture.commit('the iPhone list')
        self.fixture.git('checkout', '-q', 'main')
        self.fixture.git('merge', '-q', 'work')
        self.fixture.git('checkout', '-q', '-b', 'page')
        self.fixture.write('macos/Sources/MomentsPhone/Chapters/ChaptersList.swift', 'struct ChaptersList { let x = 1 }\n')
        self.fixture.commit('change the iPhone page')
        code, out = self.fixture.run('--base', 'main', body='Fixes the page.')
        self.assertEqual(code, 1, out)
        self.assertIn('iphone-chapters.list', out)
        body = table(('iphone-chapters.list', '做了', '![浅色](https://example.invalid/l.png) ![深色](https://example.invalid/d.png)', ''))
        code, out = self.fixture.run('--base', 'main', body=body)
        self.assertEqual(code, 0, out)

    def test_the_release_check_compares_iphone_rows_with_the_iphone_tour(self):
        rows = check_mockups.pairs(self.fixture.root)
        self.assertEqual({r['id']: r['phone'] for r in rows},
                         {'first-launch.importing': False, 'first-launch.empty': False, 'iphone-chapters.list': True})
        with tempfile.TemporaryDirectory() as tmp:
            # Only the Mac tour's shots: an iPhone row finds none of them.
            (Path(tmp) / 'shots' / 'zh-Hans').mkdir(parents=True)
            (Path(tmp) / 'shots' / 'zh-Hans' / '03-01.jpg').write_bytes(b'x')
            lines = preflight.compare_mockups(Path(tmp), [r for r in rows if r['phone']])
            page = (Path(tmp) / 'mockups.md').read_text()
        self.assertEqual(len(lines), 1)
        self.assertIn('巡检没截到这一站', page)

    def test_an_iphone_list_may_name_a_page_folder_not_built_yet(self):
        stub = self.PHONE_APPROVED.replace('| 03-01 |', '| — iPhone 巡检还没建 |')
        self.fixture.write('docs/design/approved/iphone-chapters.md', stub)
        self.fixture.write('docs/design/approved/iphone-recent.md',
                           stub.replace('Chapters/*.swift', 'Recent/*.swift').replace('iphone-chapters.list', 'iphone-recent.list'))
        code, out = self.fixture.run()
        self.assertEqual(code, 0, out)
        # Once the folder exists, its pattern is checked as usual.
        self.fixture.write('macos/Sources/MomentsPhone/Recent/Other.txt', 'x\n')
        self.fixture.write('docs/design/approved/iphone-recent.md',
                           stub.replace('Chapters/*.swift', 'Recent/*.swift').replace('iphone-chapters.list', 'iphone-recent.list'))
        code, out = self.fixture.run()
        self.assertEqual(code, 1, out)
        self.assertIn('Recent/*.swift', out)

    def test_a_mac_list_does_not_see_iphone_stops(self):
        self.fixture.write(LIST, APPROVED.replace('| 12-02 |', '| 12-09 |'))
        self.fixture.write('macos/Tests/MomentsPhoneUITests/ChaptersTourUITests.swift',
                           'func testTour() {\n    begin("03", "篇章")\n    shot("01", "列表")\n    begin("12", "x")\n    shot("09", "y")\n}\n')
        code, out = self.fixture.run()
        self.assertEqual(code, 1, out)
        self.assertIn('巡检站 12-09', out)


class PullRequestTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.fixture = Fixture(self.directory.name)

    def tearDown(self):
        self.directory.cleanup()

    def change_page(self):
        self.fixture.write(APP + 'Library/FirstLaunch.swift', 'struct FirstLaunch { let x = 1 }\n')
        self.fixture.commit('change the page')

    def test_a_change_elsewhere_needs_no_table(self):
        self.fixture.write(APP + 'Library/Other.swift', 'struct Other { let y = 2 }\n')
        self.fixture.commit('other')
        code, out = self.fixture.run('--base', 'main', body='')
        self.assertEqual(code, 0, out)

    def test_a_changed_page_without_a_table_fails_for_every_row(self):
        self.change_page()
        code, out = self.fixture.run('--base', 'main', body='Fixes the page.')
        self.assertEqual(code, 1)
        self.assertIn('first-launch.importing', out)
        self.assertIn('first-launch.empty', out)
        self.assertIn('没碰', out)
        self.assertIn('Mockups-not-affected', out)

    def test_every_row_done_with_a_screenshot_passes(self):
        self.change_page()
        body = table(('first-launch.importing', '做了', '![导入中](https://example.invalid/a.png)', ''),
                     ('`first-launch.empty`', '做了', 'https://example.invalid/b.png', ''))
        code, out = self.fixture.run('--base', 'main', body=body)
        self.assertEqual(code, 0, out)

    def test_done_without_a_screenshot_fails(self):
        self.change_page()
        body = table(('first-launch.importing', '做了', '看起来一样', ''),
                     ('first-launch.empty', '做了', 'https://example.invalid/b.png', ''))
        code, out = self.fixture.run('--base', 'main', body=body)
        self.assertEqual(code, 1)
        self.assertIn('要附 GitHub 托管 Mac 上的截图', out)

    def test_not_done_needs_a_reason_and_the_owners_answer(self):
        self.change_page()
        done = ('first-launch.importing', '做了', 'https://example.invalid/a.png', '')
        code, out = self.fixture.run('--base', 'main', body=table(done, ('first-launch.empty', '没做', '下个 PR 做', '待确认')))
        self.assertEqual(code, 1)
        self.assertIn('先发决定卡问 maple', out)
        code, out = self.fixture.run('--base', 'main', body=table(done, ('first-launch.empty', '改了', '', 'cmsg_0123abc')))
        self.assertEqual(code, 1)
        self.assertIn('要写原因', out)
        code, out = self.fixture.run('--base', 'main', body=table(done, ('first-launch.empty', '没做', '下个 PR 做', 'https://claude.ai/x')))
        self.assertEqual(code, 0, out)

    def test_an_unknown_result_fails(self):
        self.change_page()
        body = table(('first-launch.importing', '差不多', 'https://example.invalid/a.png', ''),
                     ('first-launch.empty', '做了', 'https://example.invalid/b.png', ''))
        code, out = self.fixture.run('--base', 'main', body=body)
        self.assertEqual(code, 1)
        self.assertIn('做了、没碰、改了 或 没做', out)

    def test_a_row_the_change_leaves_alone_needs_only_a_reason(self):
        self.change_page()
        done = ('first-launch.importing', '做了', 'https://example.invalid/a.png', '')
        code, out = self.fixture.run('--base', 'main', body=table(done, ('first-launch.empty', '没碰', '只改了导入中那一状态', '')))
        self.assertEqual(code, 0, out)
        code, out = self.fixture.run('--base', 'main', body=table(done, ('first-launch.empty', 'untouched', 'only the importing state', '')))
        self.assertEqual(code, 0, out)
        code, out = self.fixture.run('--base', 'main', body=table(done, ('first-launch.empty', '没碰', '', '')))
        self.assertEqual(code, 1)
        self.assertIn('first-launch.empty 写了「没碰」，要写原因', out)

    def test_a_written_reason_lets_an_unrelated_change_through(self):
        self.change_page()
        code, out = self.fixture.run('--base', 'main', body='Mockups-not-affected: only renames a private helper\n')
        self.assertEqual(code, 0, out)
        self.assertIn('跳过', out)
        code, out = self.fixture.run('--base', 'main', body='Mockups-not-affected: <reason>\n')
        self.assertEqual(code, 1)

    def test_the_reason_may_sit_in_a_commit_message(self):
        self.fixture.write(APP + 'Library/FirstLaunch.swift', 'struct FirstLaunch { let x = 1 }\n')
        self.fixture.commit('Rename a helper\n\n样稿不受影响：只改内部写法')
        code, out = self.fixture.run('--base', 'main', body='')
        self.assertEqual(code, 0, out)

    def test_dropping_or_rewriting_an_approved_row_needs_the_owner(self):
        self.fixture.write(LIST, APPROVED.replace(ROWS.split('\n')[1] + '\n', ''))
        self.fixture.commit('drop a row')
        code, out = self.fixture.run('--base', 'main', body='')
        self.assertEqual(code, 1)
        self.assertIn('first-launch.empty', out)
        self.assertIn('Approved-list-change', out)
        code, out = self.fixture.run('--base', 'main', body='Approved-list-change: https://claude.ai/answer\n')
        self.assertEqual(code, 0, out)

    def test_rewriting_what_was_approved_counts_as_dropping(self):
        self.fixture.write(LIST, APPROVED.replace('两个按钮变灰', '一个按钮变灰'))
        self.fixture.commit('rewrite')
        code, out = self.fixture.run('--base', 'main', body='')
        self.assertEqual(code, 1)
        self.assertIn('first-launch.importing', out)

    def test_adding_a_row_or_a_test_needs_nothing(self):
        extra = '| first-launch.done | 第一次打开 · 导入完 | 直接进入时刻页 | 2026-12-06 | /mnt/project-files/design/x/03.png | 12-01 | — 人看 |\n'
        self.fixture.write(LIST, APPROVED + extra)
        self.fixture.commit('add a row')
        code, out = self.fixture.run('--base', 'main', body='')
        self.assertEqual(code, 0, out)

    def test_a_new_list_needs_no_table(self):
        self.fixture.git('checkout', '-q', 'main')
        self.fixture.git('rm', '-q', LIST)
        self.fixture.commit('no list yet')
        self.fixture.git('checkout', '-q', '-b', 'new-list')
        self.fixture.write(LIST, APPROVED)
        self.fixture.commit('write the list')
        code, out = self.fixture.run('--base', 'main', body='')
        self.assertEqual(code, 0, out)

    def test_narrowing_the_files_does_not_hide_a_changed_page(self):
        self.fixture.write(LIST, APPROVED.replace('Library/First*.swift', 'Library/Other.swift'))
        self.fixture.write(APP + 'Library/FirstLaunch.swift', 'struct FirstLaunch { let x = 1 }\n')
        self.fixture.commit('narrow and change')
        code, out = self.fixture.run('--base', 'main', body='')
        self.assertEqual(code, 1)
        self.assertIn('FirstLaunch.swift', out)

    def test_a_page_moved_out_of_the_list_still_counts(self):
        page = ''.join(f'    let line{n} = {n}\n' for n in range(20))
        self.fixture.git('checkout', '-q', 'main')
        self.fixture.write(APP + 'Library/FirstRun.swift', 'struct FirstRun {}\n')
        self.fixture.write(APP + 'Library/FirstLaunch.swift', 'struct FirstLaunch {\n' + page + '}\n')
        self.fixture.commit('second page')
        self.fixture.git('checkout', '-q', '-B', 'work', 'main')
        self.fixture.git('mv', APP + 'Library/FirstLaunch.swift', APP + 'Onboarding.swift')
        self.fixture.write(APP + 'Onboarding.swift', 'struct FirstLaunch {\n' + page + '    let more = 1\n}\n')
        self.fixture.commit('move the page')
        self.assertIn('R0', subprocess.run(['git', 'diff', '--name-status', 'main...HEAD'], cwd=self.fixture.root,
                                          capture_output=True, text=True).stdout)  # git sees a rename
        code, out = self.fixture.run('--base', 'main', body='')
        self.assertEqual(code, 1)
        self.assertIn('FirstLaunch.swift', out)

    def test_the_list_change_needs_a_link_to_the_answer(self):
        self.fixture.write(LIST, APPROVED.replace(ROWS.split('\n')[1] + '\n', ''))
        self.fixture.commit('drop a row')
        for body in ('Approved-list-change: <link to the owner\'s answer>\n', 'Approved-list-change: I think it is fine\n',
                     '<!--\nApproved-list-change: https://claude.ai/answer\n-->\n'):
            with self.subTest(body=body):
                code, out = self.fixture.run('--base', 'main', body=body)
                self.assertEqual(code, 1, out)
        code, out = self.fixture.run('--base', 'main', body='样稿清单改动：他同意了 cmsg_0123abc\n')
        self.assertEqual(code, 0, out)

    def test_a_template_screenshot_is_not_a_screenshot(self):
        self.change_page()
        done = ('first-launch.empty', '做了', 'https://example.invalid/b.png', '')
        for shot in ('![导入中](截图链接)', '![](screenshot link)', '![](https://<截图>.png)'):
            with self.subTest(shot=shot):
                code, out = self.fixture.run('--base', 'main', body=table(('first-launch.importing', '做了', shot, ''), done))
                self.assertEqual(code, 1, out)
                self.assertIn('https://', out)

    def test_english_results_and_the_description_from_the_environment(self):
        self.change_page()
        body = table(('first-launch.importing', 'Done', '<img src="https://example.invalid/a.png">', ''),
                     ('first-launch.empty', 'not done', 'next PR', 'https://claude.ai/answer'))
        with mock.patch.dict(os.environ, {'PR_BODY': body}):
            code, out = self.fixture.run('--base', 'main')
        self.assertEqual(code, 0, out)

    def test_a_commented_out_reason_does_not_count(self):
        self.change_page()
        code, out = self.fixture.run('--base', 'main', body='<!--\nMockups-not-affected: only renames a helper\n-->\n')
        self.assertEqual(code, 1, out)

    def test_every_list_the_change_touches_needs_its_rows(self):
        self.fixture.git('checkout', '-q', 'main')
        self.fixture.write('docs/design/approved/library.md',
                           APPROVED.replace('first-launch.', 'library.').replace('Library/First*.swift', 'Library/*.swift'))
        self.fixture.commit('second list')
        self.fixture.git('checkout', '-q', '-B', 'work', 'main')
        self.change_page()
        body = table(('first-launch.importing', '做了', 'https://example.invalid/a.png', ''),
                     ('first-launch.empty', '做了', 'https://example.invalid/b.png', ''))
        code, out = self.fixture.run('--base', 'main', body=body)
        self.assertEqual(code, 1)
        self.assertIn('library.importing', out)
        self.assertNotIn('first-launch.empty（', out)

    def test_unknown_base(self):
        code, out = self.fixture.run('--base', 'origin/nowhere', body='')
        self.assertEqual(code, 2)
        self.assertIn('git fetch', out)


class ReleaseCheckTests(unittest.TestCase):
    def rows(self, mockup):
        return [{'id': 'first-launch.importing', 'list': LIST, 'page': '第一次打开 · 导入中', 'approved': '进度行',
                 'date': '2026-12-05', 'mockup': str(mockup), 'stops': ['12-02'], 'test': ''},
                {'id': 'first-launch.empty', 'list': LIST, 'page': '第一次打开 · 空', 'approved': '两个按钮',
                 'date': '2026-12-05', 'mockup': 'https://example.invalid/mock', 'stops': ['12-01'], 'test': ''},
                {'id': 'first-launch.later', 'list': LIST, 'page': '以后', 'approved': '提示', 'date': '2026-12-05',
                 'mockup': 'https://example.invalid/m2', 'stops': [], 'test': ''}]

    @unittest.skipUnless(HAVE_PIL, 'Pillow lays the images side by side; the release check installs it')
    def test_each_mockup_beside_its_shot(self):
        from PIL import Image
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out / 'shots' / 'zh-Hans').mkdir(parents=True)
            Image.new('RGB', (300, 200), (200, 180, 160)).save(out / 'shots' / 'zh-Hans' / '12-02 空的时候 · 导入中.jpg')
            mockup = out / 'mock.png'
            Image.new('RGB', (400, 300), (120, 100, 80)).save(mockup)
            lines = preflight.compare_mockups(out, self.rows(mockup))
            self.assertIn('拼好 1 张对照图', lines[0])
            with Image.open(out / 'mockups' / 'first-launch.importing.jpg') as image:
                self.assertGreater(image.width, image.height)
            text = (out / 'mockups.md').read_text()
            self.assertIn('https://example.invalid/mock', text)
            self.assertIn('巡检没截到这一站', text)
            self.assertIn('巡检里没有这一站，要人看', text)

    def test_without_pillow_it_lists_the_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out / 'shots' / 'zh-Hans').mkdir(parents=True)
            (out / 'shots' / 'zh-Hans' / '12-02 空的时候 · 导入中.jpg').write_bytes(b'jpg')
            mockup = out / 'mock.png'
            mockup.write_bytes(b'png')
            with mock.patch.dict(sys.modules, {'PIL': None}):
                lines = preflight.compare_mockups(out, self.rows(mockup))
            self.assertIn('拼好 0 张对照图', lines[0])
            text = (out / 'mockups.md').read_text()
            self.assertIn('没装 Pillow', text)
            self.assertIn(str(mockup), text)
            self.assertIn('12-02 空的时候 · 导入中.jpg', text)

    @unittest.skipUnless(HAVE_PIL, 'Pillow lays the images side by side; the release check installs it')
    def test_a_broken_image_costs_only_its_own_pair(self):
        from PIL import Image
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out / 'shots' / 'zh-Hans').mkdir(parents=True)
            Image.new('RGB', (300, 200)).save(out / 'shots' / 'zh-Hans' / '12-02 导入中.jpg')
            Image.new('RGB', (300, 200)).save(out / 'shots' / 'zh-Hans' / '12-01 空图库.jpg')
            broken, good = out / 'broken.png', out / 'good.png'
            broken.write_bytes(b'not an image')
            Image.new('RGB', (400, 300)).save(good)
            rows = self.rows(broken)
            rows[1]['mockup'] = str(good)
            lines = preflight.compare_mockups(out, rows)
            self.assertIn('拼好 1 张对照图', lines[0])
            self.assertIn('没能拼这张', (out / 'mockups.md').read_text())
            self.assertTrue((out / 'mockups' / 'first-launch.empty.jpg').exists())

    def test_no_lists_no_section(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(preflight.compare_mockups(Path(tmp), []), [])

    def test_the_report_carries_the_section(self):
        report = preflight.Report('d' * 40, 'main', echo=False)
        report.mockups = ['- 2 行定稿']
        self.assertIn('## 定过的样稿\n\n- 2 行定稿', report.markdown())


class ThisRepositoryTests(unittest.TestCase):
    def test_this_repository_passes(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = check_mockups.main([])
        self.assertEqual(code, 0, out.getvalue())

    def test_guard_runs_it_with_the_description(self):
        guard = (ROOT / '.github/workflows/guard.yml').read_text()
        self.assertIn('python3 scripts/check_mockups.py --base "origin/$BASE_REF"', guard)
        step = guard[guard.index('Approved mock-ups are kept'):]
        self.assertIn('PR_BODY: ${{ github.event.pull_request.body }}', step)



class TourGroupLetterTests(unittest.TestCase):
    def test_a_group_with_a_letter_is_a_stop(self):
        text = 'begin("09c", "做动画", arguments: [])\n        shot("05", "做动画：进度")\n'
        self.assertEqual(check_mockups.stops_in(text), {'09c-05'})
        self.assertEqual(check_mockups.TOUR_ID.findall('09c-05、12-02'), ['09c-05', '12-02'])

if __name__ == '__main__':
    unittest.main()
