"""Tests of the release check (scripts/preflight.py), the tour's overview
(scripts/contact_sheet.py) and the tour job in ui-tests.yml."""
from pathlib import Path
import contextlib
import io
import json
import os
import re
import sys
import tempfile
import types
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))


import check_tour  # noqa: E402
import contact_sheet as sheet  # noqa: E402
import preflight  # noqa: E402
import subprocess  # noqa: E402

UI = (ROOT / '.github/workflows/ui-tests.yml').read_text()
TOUR = (ROOT / 'macos/Tests/MomentsUITests/MomentsVisualTourUITests.swift').read_text()
UUID = '6E0A1B2C-3D4E-5F60-7182-93A4B5C6D7E8'

try:
    import PIL  # noqa: F401
    HAVE_PIL = True
except ImportError:
    HAVE_PIL = False


def export_folder(folder, groups, write_images=True):
    """An xcresulttool export: one manifest JSON per group and a file per
    captured shot. `groups` is [(group, title, [(n, status), ...])]."""
    tests = []
    for group, title, shots in groups:
        attachments, entries = [], []
        for number, status in shots:
            shot_id = f'{group}-{number:02d}'
            name = f'tour.zh-Hans.{shot_id}'
            entry = {'id': shot_id, 'group': title, 'title': f'第 {number} 张', 'status': status}
            if status == 'ok':
                entry['name'] = name
                exported = f'{group}{number}.png'
                if write_images:
                    if HAVE_PIL:
                        from PIL import Image
                        Image.new('RGB', (1024, 700 if number % 2 else 400), (200, 210, 220)).save(folder / exported)
                    else:
                        (folder / exported).write_bytes(b'png')
                # What xcresulttool on the GitHub Mac really suggests: the
                # index and UUID go in front of the last dot of the name.
                stem, last = name.rsplit('.', 1)
                attachments.append({'exportedFileName': exported, 'suggestedHumanReadableName': f'{stem}_0_{UUID}.{last}'})
            else:
                entry['note'] = '没有找到按钮'
            entries.append(entry)
        manifest = f'{group}.json'
        (folder / manifest).write_text(json.dumps({'language': 'zh-Hans', 'group': group, 'groupTitle': title, 'shots': entries}, ensure_ascii=False))
        attachments.append({'exportedFileName': manifest, 'suggestedHumanReadableName': f'tour.zh-Hans.manifest_3_{UUID}.{group}'})
        tests.append({'testIdentifier': f'MomentsVisualTourUITests/test{group}()', 'attachments': attachments})
    (folder / 'manifest.json').write_text(json.dumps(tests))


class ContactSheetTests(unittest.TestCase):
    def test_attachment_names_lose_what_the_export_adds(self):
        self.assertEqual(sheet.attachment_base(f'tour.zh-Hans.01-03_0_{UUID}.png'), 'tour.zh-Hans.01-03')
        self.assertEqual(sheet.attachment_base(f'tour.en.manifest.12_4_{UUID}.json'), 'tour.en.manifest.12')
        self.assertEqual(sheet.attachment_base('tour.en.01-01.png'), 'tour.en.01-01')
        # As the GitHub Mac exported them on 12-05: the index and UUID go in
        # front of the last dot, so the shot id looks like the extension.
        self.assertEqual(sheet.attachment_base(f'tour.en_0_{UUID}.10-01'), 'tour.en.10-01')
        self.assertEqual(sheet.attachment_base(f'tour.zh-Hans.manifest_0_{UUID}.07'), 'tour.zh-Hans.manifest.07')

    def test_reads_shots_and_marks_the_ones_not_reached(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            export_folder(folder, [('02', '大图', [(1, 'ok'), (2, 'missing')]), ('01', '时刻', [(1, 'ok'), (2, 'ok')])])
            # A shot whose file the export lost counts as missing.
            (folder / '012.png').unlink()
            tours = sheet.read_exports([folder])
        tour = tours['zh-Hans']
        self.assertEqual([s.id for s in tour.shots if s.ok], ['01-01', '02-01'])
        self.assertEqual(sorted(s.id for s in tour.missing), ['01-02', '02-02'])
        self.assertEqual([g for g, _ in tour.groups()], ['时刻', '大图'])
        summary = sheet.summary(tours)['zh-Hans']
        self.assertEqual((summary['shots'], summary['captured']), (4, 2))
        self.assertIn('截图文件没有导出', [m['note'] for m in summary['missing']])

    def test_layout_puts_three_in_a_row_and_scales_wide_shots(self):
        tour = sheet.Tour('en', [sheet.Shot(f'01-0{n}', 'Library', 't', 'ok', path=Path('x')) for n in range(1, 5)])
        width, height, items = sheet.layout(tour, {f'01-0{n}': (1280, 800) for n in range(1, 5)})
        shots = [item for item in items if item[0] == 'shot']
        self.assertEqual(len({item[3] for item in shots}), 2, 'four shots should take two rows')
        self.assertTrue(all(item[4] == sheet.TILE_WIDTH and item[5] == 400 for item in shots))
        self.assertGreater(height, 2 * 400)
        self.assertEqual(width, 2 * sheet.MARGIN + 3 * sheet.TILE_WIDTH + 2 * sheet.GAP)

    def test_iphone_overviews_are_named_and_laid_out_for_tall_shots(self):
        self.assertEqual(sheet.variant_name('zh-Hans'), '中文界面')
        self.assertEqual(sheet.variant_name('iphone-zh-Hans-dark'), 'iPhone · 中文界面 · 深色')
        self.assertEqual(sheet.variant_name('iphone-en-light'), 'iPhone · English 界面 · 浅色')
        tour = sheet.Tour('iphone-en-light', [sheet.Shot(f'03-0{n}', '篇章', 't', 'ok', path=Path('x')) for n in range(1, 8)])
        width, _, items = sheet.layout(tour, {f'03-0{n}': (1206, 2622) for n in range(1, 8)})
        shots = [item for item in items if item[0] == 'shot']
        self.assertEqual(len({item[3] for item in shots}), 2, 'seven phone shots take two rows of six')
        self.assertTrue(all(item[4] == sheet.PHONE_TILE_WIDTH for item in shots))
        self.assertEqual(width, 2 * sheet.MARGIN + sheet.PHONE_COLUMNS * sheet.PHONE_TILE_WIDTH + (sheet.PHONE_COLUMNS - 1) * sheet.GAP)
        # The names the iPhone tour prints come back from a log.
        for name in ('overview-iphone-zh-Hans-dark.jpg', 'shots/iphone-en-light/03-01.jpg', 'shots/zh-Hans/09e-02.jpg'):
            self.assertTrue(sheet.PRINTED_NAME.fullmatch(name), name)
        self.assertEqual(sheet.attachment_base(f'tour.iphone-en-dark_0_{UUID}.03-01'), 'tour.iphone-en-dark.03-01')

    def test_printed_files_come_back_from_a_job_log(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / 'shots' / 'en').mkdir(parents=True)
            (folder / 'overview-en.jpg').write_bytes(bytes(range(256)) * 40)
            (folder / 'shots' / 'en' / '01-01.jpg').write_bytes(b'one shot')
            (folder / 'summary.json').write_text(json.dumps({'en': {'shots': 1, 'captured': 1, 'missing': []}}))
            printed = io.StringIO()
            self.assertEqual(sheet.print_folder(folder, printed), 0)
        # GitHub puts a time in front of each line, and a mark before the first.
        log = '﻿' + '\n'.join(f'2026-12-05T14:46:43.5829850Z {line}' for line in printed.getvalue().splitlines())
        # Names print_folder never writes, and a block cut off half-way, are left out.
        for name, data in (('../escape.jpg', 'AAAA'), ('.', 'AAAA'), ('shots/en/../../x.jpg', 'AAAA'), ('overview-zh-Hans.jpg', 'AAA')):
            log += f'\n2026-12-05T14:46:44.0Z TOUR-FILE-BEGIN {name}\n2026-12-05T14:46:44.0Z {data}\n2026-12-05T14:46:44.0Z TOUR-FILE-END {name}'
        with contextlib.redirect_stderr(io.StringIO()):
            summary, files = sheet.read_printed(log)
        self.assertEqual(summary['en']['captured'], 1)
        self.assertEqual(files['overview-en.jpg'], bytes(range(256)) * 40)
        self.assertEqual(files['shots/en/01-01.jpg'], b'one shot')
        self.assertEqual(sorted(files), ['overview-en.jpg', 'shots/en/01-01.jpg'])

    @unittest.skipUnless(HAVE_PIL, 'Pillow draws the overview on the tour job; not installed here')
    def test_draws_one_overview_per_language(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder, out = Path(tmp) / 'export', Path(tmp) / 'out'
            folder.mkdir()
            export_folder(folder, [('01', '时刻', [(1, 'ok'), (2, 'missing'), (3, 'ok')])])
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(sheet.main(['--out', str(out), '--label', 'abc1234', str(folder)]), 0)
            from PIL import Image
            with Image.open(out / 'overview-zh-Hans.jpg') as image:
                self.assertGreater(image.height, 400)
            self.assertTrue((out / 'shots' / 'zh-Hans' / '01-01.jpg').exists())
            self.assertEqual(json.loads((out / 'summary.json').read_text())['zh-Hans']['captured'], 2)


class FakeGitHub:
    repo = 'owner/repo'

    def __init__(self, runs=(), jobs=None, statuses=()):
        self._runs, self._jobs, self._statuses = list(runs), jobs or {}, list(statuses)

    def runs_for(self, sha):
        return self._runs

    def jobs(self, run_id):
        return self._jobs.get(run_id, [])

    def statuses(self, sha):
        return self._statuses


def run(run_id, workflow, status='completed', conclusion='success', created='2026-12-05T10:00:00Z'):
    return {'id': run_id, 'path': f'.github/workflows/{workflow}', 'status': status, 'conclusion': conclusion,
            'created_at': created, 'html_url': f'https://example.invalid/{run_id}'}


def job(name, status='completed', conclusion='success'):
    return {'name': name, 'status': status, 'conclusion': conclusion}


def options(**kw):
    values = {'no_mac_checks': False, 'no_tour': False, 'fresh_tour': False}
    values.update(kw)
    return types.SimpleNamespace(**values)


class PreflightTests(unittest.TestCase):
    def test_job_states(self):
        both = (job('UI suite, part 1 of 2'), job('UI suite, part 2 of 2'))
        self.assertEqual(preflight.jobs_state(list(both), preflight.UI_PARTS), preflight.PASS)
        self.assertIsNone(preflight.jobs_state([job('UI smoke suite')], preflight.UI_PARTS))
        self.assertEqual(preflight.jobs_state([both[0], job('UI suite, part 2 of 2', 'in_progress', None)], preflight.UI_PARTS), preflight.RUNNING)
        self.assertEqual(preflight.jobs_state([both[0], job('UI suite, part 2 of 2', conclusion='failure')], preflight.UI_PARTS), preflight.FAIL)

    def test_a_passed_batch_covers_the_mac_checks(self):
        github = FakeGitHub(runs=[run(1, 'linux.yml'), run(2, 'guard.yml', conclusion='failure')],
                            statuses=[{'context': 'batch-checks', 'state': 'success', 'description': 'Mac batch passed', 'updated_at': '1'}])
        report = preflight.Report('a' * 40, 'main', echo=False)
        watched = preflight.collect_remote(report, github, options(no_tour=True), {})
        self.assertEqual(watched, [])
        states = {r.name: r.state for r in report.results}
        self.assertEqual(states['Linux 检查（linux.yml）'], preflight.PASS)
        self.assertEqual(states['文档和规范检查（guard.yml）'], preflight.FAIL)
        self.assertIn(preflight.PASS, [r.state for r in report.results if 'Mac' in r.name])

    def test_without_a_batch_the_mac_checks_are_reused_or_started(self):
        # Run 4 is a draft pull request's: every Mac job skipped, yet it reads as passed.
        runs = [run(4, 'macos.yml', created='2026-12-05T12:00:00Z'), run(5, 'macos.yml'),
                run(6, 'ui-tests.yml', created='2026-12-05T11:00:00Z'), run(7, 'ui-tests.yml')]
        jobs = {4: [job('Build and test', conclusion='skipped')], 5: [job('Build and test')],
                6: [job('UI smoke suite')], 7: [job('UI suite, part 1 of 2'), job('UI suite, part 2 of 2')]}
        github = FakeGitHub(runs=runs, jobs=jobs)
        report = preflight.Report('b' * 40, 'claude/x', echo=False)
        watched = {w.key: w for w in preflight.collect_remote(report, github, options(), {})}
        self.assertEqual(watched['macos'].run_id, 5, 'a run whose jobs were skipped is not a pass')
        self.assertEqual(watched['ui'].run_id, 7, 'a pull request run of the core list is not the whole suite')
        self.assertIsNone(watched['tour'].run_id, 'no tour ran on this commit yet')

    def test_the_daily_check_is_not_the_mac_check(self):
        # main's daily check on macOS 15 skips the Release build and the
        # translations, so preflight starts the full Mac check instead.
        daily = dict(run(9, 'macos.yml', created='2026-12-05T13:00:00Z'), display_title='Daily check on macos-15: macOS')
        github = FakeGitHub(runs=[daily], jobs={9: [job('Pick the Mac'), job('native')]})
        report = preflight.Report('c' * 40, 'main', echo=False)
        watched = {w.key: w for w in preflight.collect_remote(report, github, options(no_tour=True), {})}
        self.assertIsNone(watched['macos'].run_id)

    def test_an_earlier_tour_on_the_same_commit_is_read_again(self):
        runs = [run(8, 'ui-tests.yml')]
        github = FakeGitHub(runs=runs, jobs={8: [job(preflight.TOUR_JOB)]})
        watched = preflight.collect_remote(preflight.Report('c' * 40, 'main', echo=False), github, options(no_mac_checks=True), {})
        self.assertEqual([(w.key, w.run_id) for w in watched], [('tour', 8), ('phone-tour', None)])
        fresh = preflight.collect_remote(preflight.Report('c' * 40, 'main', echo=False), github, options(no_mac_checks=True, fresh_tour=True), {})
        self.assertIsNone(fresh[0].run_id)
        # Also when the state file of an earlier preflight holds that tour.
        again = preflight.collect_remote(preflight.Report('c' * 40, 'main', echo=False), github, options(no_mac_checks=True, fresh_tour=True), {'tour': 8})
        self.assertIsNone(again[0].run_id)

    def test_the_iphone_tour_is_found_and_started_beside_the_macs(self):
        runs = [run(8, 'ui-tests.yml'), run(9, 'ios.yml', created='2026-12-05T09:00:00Z'), run(10, 'ios.yml')]
        jobs = {8: [job(preflight.TOUR_JOB)], 9: [job(preflight.PHONE_TOUR_JOB)], 10: [job('iPhone app')]}
        github = FakeGitHub(runs=runs, jobs=jobs)
        watched = {w.key: w for w in preflight.collect_remote(preflight.Report('c' * 40, 'main', echo=False), github, options(no_mac_checks=True), {})}
        self.assertEqual(watched['phone-tour'].run_id, 9, 'a pull request run of ios.yml is not the tour')
        self.assertEqual((watched['phone-tour'].workflow, watched['phone-tour'].jobs), ('ios.yml', (preflight.PHONE_TOUR_JOB,)))
        self.assertEqual(preflight.INPUTS['phone-tour'], {'suite': 'tour'})
        self.assertEqual(preflight.part_of(watched['phone-tour']), '全部页面和弹窗巡检')
        none = preflight.collect_remote(preflight.Report('c' * 40, 'main', echo=False), github, options(no_mac_checks=True, no_tour=True), {})
        self.assertEqual(none, [])

    def test_both_tours_land_in_one_summary(self):
        log_mac = 'TOUR-SUMMARY-BEGIN\n' + json.dumps({'zh-Hans': {'shots': 1, 'captured': 1, 'missing': [], 'list': []}}) + '\nTOUR-SUMMARY-END\n'
        log_phone = 'TOUR-SUMMARY-BEGIN\n' + json.dumps({'iphone-en-dark': {'shots': 2, 'captured': 2, 'missing': [], 'list': []}}) + '\nTOUR-SUMMARY-END\n'

        class Logs(FakeGitHub):
            def text(self, path):
                return log_mac if '/1/' in path else log_phone

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            preflight.save_tour(Logs(), {'id': 1}, out)
            preflight.save_tour(Logs(), {'id': 2}, out)
            saved = json.loads((out / 'tour-summary.json').read_text())
        self.assertEqual(sorted(saved), ['iphone-en-dark', 'zh-Hans'])

    def test_an_iphone_list_is_compared_with_the_iphone_shots(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            for variant in ('zh-Hans', 'iphone-zh-Hans-light', 'iphone-zh-Hans-dark'):
                (out / 'shots' / variant).mkdir(parents=True)
                (out / 'shots' / variant / '03-01 篇章.jpg').write_bytes(b'x')
            rows = [{'id': 'P1', 'page': '篇章', 'approved': 'a', 'date': '12-03', 'mockup': 'nowhere.html', 'stops': ['03-01'], 'test': '', 'phone': True},
                    {'id': 'M1', 'page': '时刻', 'approved': 'b', 'date': '12-03', 'mockup': 'nowhere.html', 'stops': ['03-01'], 'test': '', 'phone': False}]
            preflight.compare_mockups(out, rows)
            page = (out / 'mockups.md').read_text()
        phone_part, mac_part = page.split('## M1')
        self.assertIn('iphone-zh-Hans-light', phone_part)
        self.assertIn('iphone-zh-Hans-dark', phone_part)
        self.assertNotIn('iphone-', mac_part)

    def test_one_failed_call_while_waiting_keeps_waiting(self):
        class Flaky(FakeGitHub):
            calls = 0

            def run(self, run_id):
                Flaky.calls += 1
                if Flaky.calls == 1:
                    raise RuntimeError('gh api: 502')
                return run(run_id, 'macos.yml')

        item = preflight.Watched('macos', 'Mac', 'macos.yml', 5)
        with contextlib.redirect_stdout(io.StringIO()):
            states = preflight.wait_for(Flaky(), [item], timeout_minutes=1, interval=0)
        self.assertEqual(states['macos'][0], preflight.PASS)

    def test_a_dispatch_error_is_not_sent_twice(self):
        calls = []

        class Refusing(preflight.GitHub):
            def api(self, path, *fields, method='GET'):
                calls.append(fields)
                raise RuntimeError('gh api: 500 server error')

        with self.assertRaises(RuntimeError):
            Refusing('owner/repo').dispatch('ui-tests.yml', 'main', {'suite': 'tour'})
        self.assertEqual(len(calls), 1)

    def test_local_checks_say_what_is_left_to_github(self):
        checks = {name: (commands, why) for name, commands, why in preflight.local_checks(have=lambda tool: None)}
        self.assertIsNone(checks['MomentsCore 包测试'][0])
        self.assertIn('linux.yml', checks['MomentsCore 包测试'][1])
        self.assertNotIn('Node 检查', checks)
        everything = preflight.local_checks(have=lambda tool: '/usr/bin/' + tool)
        commands = [c for _, cs, _ in everything for c in cs]
        for script in ('scripts/check_docs.py', 'scripts/check_design.py', 'scripts/check_privacy.py'):
            self.assertTrue(any(script in c for c in commands), script)
        self.assertTrue(any(c[:2] == ['swift', 'test'] for c in commands))

    def test_report_in_chinese(self):
        report = preflight.Report('d' * 40, 'main', echo=False)
        report.results.append(preflight.Result('本机检查', '隐私（check_privacy）', preflight.PASS, seconds=0.4))
        report.results.append(preflight.Result('全部页面和弹窗巡检', '巡检', preflight.FAIL, '有 1 个页面或弹窗没截到', 'https://example.invalid/9'))
        report.tour = {'zh-Hans': {'shots': 2, 'captured': 1, 'missing': [{'id': '01-02', 'group': '时刻', 'title': '筛选', 'note': '没有按钮'}]}}
        text = report.markdown()
        self.assertTrue(text.startswith('# 发版前巡检：有没通过的项'))
        self.assertIn('✓ 隐私（check_privacy）（不到 1 秒）', text)
        self.assertIn('没截到 01-02 时刻 · 筛选：没有按钮', text)
        self.assertIn('[看运行](https://example.invalid/9)', text)

    def test_result_json_names_the_commit_its_parts_and_the_verdict(self):
        # What scripts/release_mac.sh goes by (tests/test_release_config.py).
        report = preflight.Report('d' * 40, 'main', echo=False)
        report.results.append(preflight.Result('本机检查', '隐私（check_privacy）', preflight.PASS))
        with tempfile.TemporaryDirectory() as folder:
            preflight.write_report(Path(folder), report, complete=False)
            result = json.loads((Path(folder) / 'result.json').read_text())
            self.assertEqual(result, {'commit': 'd' * 40, 'ref': 'main', 'complete': False, 'state': 'pass'})
            self.assertTrue((Path(folder) / 'report.md').read_text().startswith('# 发版前巡检：全部通过'))


class TourWorkflowTests(unittest.TestCase):
    def tour_job(self):
        start = UI.index('\n  tour:\n')
        return UI[start:]

    def test_tour_runs_only_by_hand_and_only_on_a_github_mac(self):
        body = self.tour_job()
        self.assertIn("if: github.event_name == 'workflow_dispatch' && inputs.suite == 'tour'", body)
        self.assertIn('runs-on: macos-latest', body)
        self.assertNotIn('self-hosted', body.split('steps:')[0])
        self.assertIn('options: [smoke, probe, both, tour]', UI)

    def test_the_suite_and_pull_requests_leave_the_tour_out(self):
        self.assertIn('-skip-testing:MomentsUITests/MomentsVisualTourUITests', UI)
        self.assertNotIn('MomentsVisualTourUITests', (ROOT / 'scripts/ui_core_tests.txt').read_text())
        self.assertEqual(UI.count("inputs.suite == 'smoke' || inputs.suite == 'both'"), 2)
        self.assertIn("inputs.suite == 'probe' || inputs.suite == 'both'", UI, 'the page probe must not start with the tour')

    def test_the_empty_stop_is_a_new_persons_first_launch(self):
        # The test Mac keeps the app's "first launch completed" flag from
        # earlier runs; the empty stop says it is not, with the app's key.
        library = (ROOT / 'macos/Sources/Moments/Library/LibraryModel.swift').read_text()
        key = re.search(r'static let appStorageKey = "([^"]+)"', library).group(1)
        empty = TOUR[TOUR.index('func test12Empty()'):]
        begin = empty[:empty.index('\n', empty.index('begin("12"'))]
        self.assertIn(f'"-{key}", "NO"', begin)

    def test_a_new_tour_stop_keeps_the_core_list(self):
        # check_tour asks every PR with a new sheet for a tour stop; the suite
        # skips the tour, and PRs editing UI test files keep the core smoke
        # list (the full 2-part suite runs post-merge in main's batches).
        # Only changes to the UI workflow or test-list/helper files escalate on PR.
        line = next(l.strip() for l in UI.splitlines() if 'grep -Eq' in l and 'ui_core_tests' in l)
        test = line[len('if '):line.rindex('; then')]
        def mode(*changed):
            done = subprocess.run(['bash', '-c', f'set -f; {test}'], env={'changed': '\n'.join(changed), 'PATH': os.environ['PATH']})
            return 'full' if done.returncode == 0 else 'core'
        tour = 'macos/Tests/MomentsUITests/MomentsVisualTourUITests.swift'
        probe = 'macos/Tests/MomentsUITests/MomentsPageProbeUITests.swift'
        self.assertEqual(mode(tour), 'core')
        self.assertEqual(mode(probe, tour), 'core')
        self.assertEqual(mode('macos/Sources/Moments/Views.swift', tour), 'core')
        self.assertEqual(mode(tour, 'macos/Tests/MomentsUITests/MomentsUITests.swift'), 'core')
        self.assertEqual(mode(tour, '.github/workflows/ui-tests.yml'), 'full')
        self.assertEqual(mode('scripts/ui_quarantine_tests.txt'), 'full')

    def test_tour_job_caches_pillow_and_prints_the_overview_last(self):
        body = self.tour_job()
        self.assertIn('cache-dependency-path: scripts/tour-requirements.txt', body)
        steps = [line.strip()[len('- name: '):] for line in body.splitlines() if line.strip().startswith('- name: ')]
        self.assertEqual(steps[-1], 'Print the overview')

    def test_the_tour_names_its_shots_the_way_the_sheet_reads_them(self):
        self.assertIn('"tour.\\(language).\\(group)-\\(id)"', TOUR)
        self.assertIn('"tour.\\(language).manifest.\\(group)"', TOUR)
        self.assertIn('MOMENTS_TOUR_LANGUAGE', TOUR)
        self.assertIn('TEST_RUNNER_MOMENTS_TOUR_LANGUAGE', UI)


class PhoneTourTests(unittest.TestCase):
    FOLDER = ROOT / 'macos/Tests/MomentsPhoneUITests'

    def test_the_iphone_tour_names_its_shots_the_way_the_sheet_reads_them(self):
        base = (self.FOLDER / 'PhoneTourCase.swift').read_text()
        self.assertIn('"tour.\\(variant).\\(group)-\\(id)"', base)
        self.assertIn('"tour.\\(variant).manifest.\\(group)"', base)
        self.assertIn('"iphone-\\(language)-\\(appearance)"', base)
        self.assertIn('MOMENTS_TOUR_LANGUAGE', base)
        self.assertIn('MOMENTS_TOUR_APPEARANCE', base)

    def test_one_group_per_page_file(self):
        self.assertEqual(check_tour.phone_tour_groups(ROOT), [])
        pages = {p.name for p in (ROOT / 'macos/Sources/MomentsPhone').iterdir() if p.is_dir()} - {'App', 'Design', 'Debug'}
        tours = {p.name.split('Tour', 1)[0] for p in self.FOLDER.glob('*TourUITests.swift')}
        self.assertEqual(pages - tours, set(), 'every iPhone page folder has its tour file')


class CheckTourTests(unittest.TestCase):
    def repo(self, tmp):
        root = Path(tmp)
        def git(*args):
            subprocess.run(['git', *args], cwd=root, check=True, capture_output=True)
        git('init', '-q', '-b', 'main')
        git('config', 'user.email', 'test@example.invalid')
        git('config', 'user.name', 'Test')
        app = root / check_tour.APP
        app.mkdir(parents=True)
        (app / 'Screen.swift').write_text('Text("a")\n    .sheet(isPresented: $a) { A() }\n')
        git('add', '.')
        git('commit', '-q', '-m', 'base')
        git('checkout', '-q', '-b', 'pr')
        return root, git

    def test_a_new_sheet_is_found_and_a_moved_one_is_not(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, git = self.repo(tmp)
            screen = root / check_tour.APP / 'Screen.swift'
            screen.write_text('// .alert( in a comment\nText("a")\n.sheet(isPresented: $b) { B() }\n')
            git('commit', '-qam', 'move the sheet')
            self.assertEqual(check_tour.new_surfaces('main', root), [])
            screen.write_text(screen.read_text() + '.confirmationDialog("x", isPresented: $c) {}\n.contextMenu { Button("y") {} }\n')
            git('commit', '-qam', 'add two')
            found = {(kind, more) for _, kind, more in check_tour.new_surfaces('main', root)}
            self.assertEqual(found, {('confirmationDialog', 1), ('contextMenu', 1)})

    def test_a_written_reason_lets_it_through(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, git = self.repo(tmp)
            self.assertIsNone(check_tour.override_reason('main', 'Tour-not-needed: <原因>', root))
            self.assertEqual(check_tour.override_reason('main', 'text\nTour-not-needed: 换了写法', root), '换了写法')
            git('commit', '-q', '--allow-empty', '-m', 'x\n\nTour-not-needed: same sheet')
            self.assertIsNone(check_tour.override_reason('main', '', root), 'a branch with no change of its own')
            screen = root / check_tour.APP / 'Screen.swift'
            screen.write_text(screen.read_text() + '.sheet(isPresented: $c) { C() }\n')
            git('commit', '-qam', 'swap the sheet\n\nTour-not-needed: same sheet')
            self.assertEqual(check_tour.override_reason('main', '', root), 'same sheet')

    def test_counts_and_groups(self):
        self.assertEqual(check_tour.count('x.popover(isPresented: $p) {}\n  // .popover(\nContentUnavailableView("a")')['popover'], 1)
        self.assertEqual(check_tour.tour_groups(TOUR), sorted(set(check_tour.tour_groups(TOUR))), 'tour groups are used once and in order')

    def test_menus_pages_and_panels_count_and_comments_do_not(self):
        code = (
            'struct TripsScreen: View {\n'
            '  Menu { Button("a") {} } label: { Text("m") }  // .sheet(isPresented: $x)\n'
            '  /* .alert("x", isPresented: $y)\n     .popover(isPresented: $z) */\n'
            '  ContentUnavailableView { Text("none") }\n'
            '  .fileImporter(isPresented: $i, allowedContentTypes: [.folder]) { _ in }\n'
            '  .contextMenu { Button("b") {} }\n'
            '  Link("x", destination: URL(string: "https://example.invalid/a//b")!)\n'
            '}\n'
            'struct PageNumber { }\n'
        )
        counts = check_tour.count(code)
        self.assertEqual({kind: n for kind, n in counts.items() if n},
                         {'page': 1, 'Menu': 1, 'ContentUnavailableView': 1, 'fileImporter': 1, 'contextMenu': 1})


if __name__ == '__main__':
    unittest.main()
