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

    def __init__(self, runs=(), jobs=None, heads=None):
        self._runs = list(runs)
        self._jobs = jobs or {}
        self._heads = heads or {}

    def runs_for(self, sha):
        return self._runs

    def jobs(self, run_id):
        return self._jobs.get(run_id, [])

    def branch_head(self, branch):
        return self._heads.get(branch)


def run(run_id, workflow, status='completed', conclusion='success', created='2026-12-05T10:00:00Z'):
    return {'id': run_id, 'path': f'.github/workflows/{workflow}', 'status': status, 'conclusion': conclusion,
            'created_at': created, 'html_url': f'https://example.invalid/{run_id}'}


def job(name, status='completed', conclusion='success'):
    return {'name': name, 'status': status, 'conclusion': conclusion}


class PreflightTests(unittest.TestCase):
    def test_no_disabled_workflows_are_dispatched_or_polled(self):
        self.assertFalse(hasattr(preflight.GitHub, 'dispatch'))
        self.assertFalse(hasattr(preflight, 'start_missing'))
        self.assertEqual([w for w, _, _ in preflight.ACTIVE_GITHUB_CHECKS], ['linux.yml', 'linux.yml', 'guard.yml'])
        source = (ROOT / 'scripts/preflight.py').read_text()
        self.assertNotIn('/dispatches', source)
        self.assertNotIn('batch-checks', source)

    def test_job_states(self):
        both = (job('MomentsCore tests'), job('Repository checks'))
        names = ('MomentsCore tests', 'Repository checks')
        self.assertEqual(preflight.jobs_state(list(both), names), preflight.PASS)
        self.assertIsNone(preflight.jobs_state([job('MomentsCore tests')], names))
        self.assertEqual(preflight.jobs_state([both[0], job('Repository checks', 'in_progress', None)], names), preflight.RUNNING)
        self.assertEqual(preflight.jobs_state([both[0], job('Repository checks', conclusion='failure')], names), preflight.FAIL)

    def test_reads_all_three_active_github_checks(self):
        runs = [run(1, 'linux.yml'), run(2, 'guard.yml')]
        jobs = {
            1: [job('MomentsCore tests'), job('Repository checks')],
            2: [job('Docs and design guard')],
        }
        github = FakeGitHub(runs=runs, jobs=jobs)
        report = preflight.Report('a' * 40, 'main', echo=False)
        preflight.collect_github(report, github, wait=False)
        states = {r.name: r.state for r in report.results}
        self.assertEqual(states, {
            'MomentsCore 包测试（linux.yml）': preflight.PASS,
            '仓库检查（linux.yml）': preflight.PASS,
            '文档与规范检查（guard.yml）': preflight.PASS,
        })
        self.assertEqual(report.state, preflight.PASS)

    def test_skipped_merge_group_guard_falls_back_to_real_run_but_failure_is_never_masked(self):
        # merge_group skips Docs and design guard; the PR run on the same commit passed.
        runs = [
            run(1, 'linux.yml'),
            run(3, 'guard.yml', created='2026-12-05T12:00:00Z'),
            run(2, 'guard.yml', created='2026-12-05T11:00:00Z'),
        ]
        jobs = {
            1: [job('MomentsCore tests'), job('Repository checks')],
            3: [job('Docs and design guard', conclusion='skipped')],
            2: [job('Docs and design guard', conclusion='success')],
        }
        report = preflight.Report('a' * 40, 'main', echo=False)
        preflight.collect_github(report, FakeGitHub(runs=runs, jobs=jobs), wait=False)
        self.assertEqual(report.state, preflight.PASS)

        # A newer failure must never fall back to an older passing run.
        jobs[3] = [job('Docs and design guard', conclusion='failure')]
        failed_report = preflight.Report('a' * 40, 'main', echo=False)
        preflight.collect_github(failed_report, FakeGitHub(runs=runs, jobs=jobs), wait=False)
        self.assertEqual(failed_report.state, preflight.FAIL)

    def test_missing_github_runs_fail_honestly_and_detect_unpushed_commits(self):
        unpushed = FakeGitHub(runs=[], heads={'main': 'b' * 40})
        with self.assertRaises(RuntimeError) as ctx:
            preflight.collect_github(preflight.Report('a' * 40, 'main', echo=False), unpushed, wait=False)
        self.assertIn('--local-only', str(ctx.exception))

        # Pushed commit with no runs (e.g. feature branch without PR): must not read as PASS.
        pushed_no_runs = FakeGitHub(runs=[], heads={'feat': 'a' * 40})
        report = preflight.Report('a' * 40, 'feat', echo=False)
        preflight.collect_github(report, pushed_no_runs, wait=False)
        self.assertEqual(report.state, preflight.FAIL)
        self.assertEqual(len(report.results), 3)

    def test_one_failed_call_while_waiting_keeps_waiting_and_no_wait_returns_running(self):
        class Flaky(FakeGitHub):
            calls = 0

            def runs_for(self, sha):
                Flaky.calls += 1
                if Flaky.calls == 1:
                    raise RuntimeError('gh api: 502')
                return [run(1, 'linux.yml'), run(2, 'guard.yml')]

            def jobs(self, run_id):
                if run_id == 1:
                    return [job('MomentsCore tests'), job('Repository checks')]
                return [job('Docs and design guard')]

        report = preflight.Report('a' * 40, 'main', echo=False)
        with contextlib.redirect_stdout(io.StringIO()):
            preflight.collect_github(report, Flaky(), wait=True, timeout_minutes=1, interval=0)
        self.assertEqual(report.state, preflight.PASS)

        in_progress = FakeGitHub(
            runs=[run(1, 'linux.yml', status='in_progress', conclusion=None), run(2, 'guard.yml')],
            jobs={1: [job('MomentsCore tests', 'in_progress', None), job('Repository checks')], 2: [job('Docs and design guard')]},
        )
        pending = preflight.Report('a' * 40, 'main', echo=False)
        preflight.collect_github(pending, in_progress, wait=False)
        self.assertEqual(pending.state, preflight.RUNNING)

    def test_local_checks_cover_repo_scripts_and_pyyaml_tests(self):
        checks = preflight.local_checks(python='/usr/bin/python3', test_python='/tmp/venv/bin/python3')
        commands = [c for _, cs, _ in checks if cs for c in cs]
        for script in (
            'scripts/check_docs.py',
            'scripts/check_design.py',
            'scripts/check_privacy.py',
            'scripts/check_ui_core_tests.py',
            'scripts/check_tour.py',
            'scripts/check_mockups.py',
            'scripts/check_high_risk.py',
            'scripts/ios_shared_sources.py',
            'scripts/cloudkit_schema.py',
        ):
            self.assertTrue(any(script in c for c in commands), script)
        self.assertTrue(any(c[:4] == ['/tmp/venv/bin/python3', '-m', 'unittest', 'discover'] for c in commands))
        missing = dict((name, cs) for name, cs, _ in preflight.local_checks(python='/usr/bin/python3', test_python=None))
        self.assertIsNone(missing['脚本的测试'])

    def test_mac_checks_wrap_heavy_steps_with_mac_ci_turn(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            with_turn = preflight.mac_checks(out, have=lambda tool: f'/usr/local/bin/{tool}', python='/usr/bin/python3')
            cmds = [c for _, cs, _ in with_turn if cs for c in cs]
            derived = [c[c.index('-derivedDataPath') + 1] for c in cmds if '-derivedDataPath' in c]
            self.assertEqual(len(derived), 3)
            self.assertTrue(derived[0].endswith('.noindex'))
            self.assertEqual(set(derived), {derived[0]})
            for command in cmds:
                if command[-1].endswith('/Moments.app'):
                    self.assertTrue(command[-1].startswith(derived[0] + '/Build/Products/'))
            self.assertTrue(any(c[:3] == ['mac-ci-turn', 'swift', 'test'] for c in cmds))
            self.assertTrue(any(c[:2] == ['mac-ci-turn', 'xcodebuild'] and 'build' in c and 'test' in c for c in cmds))
            self.assertTrue(any(c[:2] == ['mac-ci-turn', 'xcodebuild'] and 'Release' in c for c in cmds))
            self.assertTrue(any(c[:2] == ['mac-ci-turn', 'xcodebuild'] and 'build-for-testing' in c for c in cmds))
            self.assertTrue(any(c[:2] == ['mac-ci-turn', 'xcodebuild'] and '-exportLocalizations' in c for c in cmds))
            self.assertTrue(any('scripts/check_app_archs.sh' in c for c in cmds))
            self.assertTrue(any('scripts/check_date_symbols.sh' in c for c in cmds))
            self.assertTrue(any('scripts/check_localization.py' in c for c in cmds))

            without_turn = preflight.mac_checks(
                out,
                have=lambda tool: None if tool == 'mac-ci-turn' else f'/usr/bin/{tool}',
                python='/usr/bin/python3',
            )
            plain_cmds = [c for _, cs, _ in without_turn if cs for c in cs]
            self.assertFalse(any(c[0] == 'mac-ci-turn' for c in plain_cmds))
            self.assertTrue(any(c[:2] == ['swift', 'test'] for c in plain_cmds))

            no_xcode = dict((name, cs) for name, cs, _ in preflight.mac_checks(out, have=lambda tool: None))
            self.assertTrue(all(cs is None for cs in no_xcode.values()))

    def test_resolve_test_python_handles_pyyaml_present_cached_created_and_failed(self):
        # Current Python already has PyYAML.
        py, note = preflight.resolve_test_python(base_python='/usr/bin/python3', has_yaml=lambda p: True)
        self.assertEqual((py, note), ('/usr/bin/python3', ''))

        # Explicit Python missing PyYAML fails with actionable hint.
        py, note = preflight.resolve_test_python(explicit='/usr/bin/python3', has_yaml=lambda p: False)
        self.assertIsNone(py)
        self.assertIn('pip install pyyaml', note)

        with tempfile.TemporaryDirectory() as tmp:
            venv_dir = Path(tmp) / 'venv'
            venv_py = venv_dir / 'bin' / 'python3'

            # Auto-provisions venv when missing.
            calls = []
            def fake_run(cmd, **kwargs):
                calls.append(cmd)
                if cmd[1:3] == ['-m', 'venv']:
                    venv_py.parent.mkdir(parents=True, exist_ok=True)
                    venv_py.write_text('#!/bin/sh\n')
                return types.SimpleNamespace(returncode=0, stdout='', stderr='')

            py, note = preflight.resolve_test_python(
                venv_dir=venv_dir,
                base_python='/usr/bin/python3',
                has_yaml=lambda p: p == str(venv_py) and len(calls) >= 2,
                runner=fake_run,
            )
            self.assertEqual(py, str(venv_py))
            self.assertIn('PyYAML', note)
            self.assertEqual(len(calls), 2)

            # Reuses cached venv on second call without invoking pip.
            py2, note2 = preflight.resolve_test_python(
                venv_dir=venv_dir,
                base_python='/usr/bin/python3',
                has_yaml=lambda p: p == str(venv_py),
                runner=lambda *a, **k: self.fail('should reuse existing venv'),
            )
            self.assertEqual(py2, str(venv_py))
            self.assertIn('PyYAML', note2)

            # Failed pip install gives clear setup hint.
            fail_venv = Path(tmp) / 'fail-venv'
            def failing_pip(cmd, **kwargs):
                if 'pip' in cmd:
                    return types.SimpleNamespace(returncode=1, stdout='', stderr='offline')
                return types.SimpleNamespace(returncode=0, stdout='', stderr='')

            py3, note3 = preflight.resolve_test_python(
                venv_dir=fail_venv,
                base_python='/usr/bin/python3',
                has_yaml=lambda p: False,
                runner=failing_pip,
            )
            self.assertIsNone(py3)
            self.assertIn('offline', note3)
            self.assertIn('pip install pyyaml', note3)

    def test_xcstrings_snapshot_restores_in_place_export_mutations(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            catalog = root / 'macos' / 'Sources' / 'Moments' / 'Resources' / 'Localizable.xcstrings'
            catalog.parent.mkdir(parents=True)
            original = b'{"sourceLanguage":"en","strings":{}}\n'
            catalog.write_bytes(original)
            snap = preflight._snapshot_xcstrings(root)
            catalog.write_bytes(b'{"mutated":true}')
            preflight._restore_xcstrings(snap)
            self.assertEqual(catalog.read_bytes(), original)

    def test_report_in_chinese(self):
        report = preflight.Report('d' * 40, 'main', echo=False)
        report.results.append(preflight.Result(preflight.PART_LOCAL, '隐私（check_privacy）', preflight.PASS, seconds=0.4))
        report.results.append(preflight.Result(preflight.PART_MAC, 'Mac Debug 编译与无头单元测试（MomentsTests）', preflight.PASS, seconds=12.2))
        report.results.append(preflight.Result(preflight.PART_GITHUB, '仓库检查（linux.yml）', preflight.FAIL, '没通过', 'https://example.invalid/9'))
        text = report.markdown()
        self.assertTrue(text.startswith('# 发版前巡检：有没通过的项'))
        self.assertIn('✓ 隐私（check_privacy）（不到 1 秒）', text)
        self.assertIn('## 本机 Mac 编译与单测', text)
        self.assertIn('[看运行](https://example.invalid/9)', text)

    def test_result_json_names_the_commit_its_parts_and_the_verdict(self):
        # What scripts/release_mac.sh goes by (tests/test_release_config.py).
        report = preflight.Report('d' * 40, 'main', echo=False)
        report.results.append(preflight.Result(preflight.PART_LOCAL, '隐私（check_privacy）', preflight.PASS))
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
        # skips the tour, so that alone must not pick the whole suite. The
        # plan's own test line runs here on a few change lists.
        line = next(l.strip() for l in UI.splitlines() if 'grep -Ev' in l and 'MomentsUITests/' in l)
        test = line[len('if '):line.rindex('; then')]
        def mode(*changed):
            done = subprocess.run(['bash', '-c', f'set -f; {test}'], env={'changed': '\n'.join(changed), 'PATH': os.environ['PATH']})
            return 'full' if done.returncode == 0 else 'core'
        tour = 'macos/Tests/MomentsUITests/MomentsVisualTourUITests.swift'
        probe = 'macos/Tests/MomentsUITests/MomentsPageProbeUITests.swift'
        self.assertEqual(mode(tour), 'core')
        self.assertEqual(mode(probe, tour), 'core')
        self.assertEqual(mode('macos/Sources/Moments/Views.swift', tour), 'core')
        self.assertEqual(mode(tour, 'macos/Tests/MomentsUITests/MomentsUITests.swift'), 'full')
        self.assertEqual(mode(tour, '.github/workflows/ui-tests.yml'), 'full')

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
