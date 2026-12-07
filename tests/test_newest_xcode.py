"""The newest-xcode action (.github/actions/newest-xcode): which Xcode a job
on GitHub's macOS 15 image builds with, and that only there it leaves the
app icon out of the build and its tests out of the test run. Runs the action's own script against a folder of
fake Xcodes and fake sw_vers/xcodebuild commands."""
from pathlib import Path
import os
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]
ACTION = (ROOT / '.github/actions/newest-xcode/action.yml').read_text()
MAC = (ROOT / '.github/workflows/macos.yml').read_text()
UI = (ROOT / '.github/workflows/ui-tests.yml').read_text()
STEP = "Use the newest Xcode on GitHub's macOS 15 image"


def step_script(text, name):
    lines = text.splitlines()
    i = next(n for n, l in enumerate(lines) if l.strip() == f'- name: {name}')
    i = next(n for n in range(i, len(lines)) if lines[n].strip() == 'run: |')
    indent = len(lines[i]) - len(lines[i].lstrip())
    body = []
    for line in lines[i + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        body.append(line)
    return textwrap.dedent('\n'.join(body))


def run_action(macos, xcodes, runner='github-hosted'):
    """(what the action adds to GITHUB_ENV, the build settings file it
    wrote or None, its output) on a Mac with `macos` and these Xcodes."""
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        apps, bin_, temp = tmp / 'Applications', tmp / 'bin', tmp / 'runner-temp'
        for d in (apps, bin_, temp):
            d.mkdir()
        for name in xcodes:
            (apps / name / 'Contents' / 'Developer').mkdir(parents=True)
        (bin_ / 'sw_vers').write_text(f'#!/bin/sh\necho {macos}\n')
        (bin_ / 'xcodebuild').write_text('#!/bin/sh\necho "Xcode (fake) in $DEVELOPER_DIR"\n')
        for tool in bin_.iterdir():
            tool.chmod(0o755)
        github_env = tmp / 'github_env'
        github_env.write_text('')
        env = dict(os.environ, PATH=f"{bin_}:{os.environ['PATH']}", RUNNER_ENVIRONMENT=runner,
                   XCODE_APPS=str(apps), GITHUB_ENV=str(github_env), RUNNER_TEMP=str(temp))
        result = subprocess.run(['bash', '-c', step_script(ACTION, STEP)], env=env, capture_output=True, text=True)
        if result.returncode:
            raise AssertionError(result.stdout + result.stderr)
        added = dict(line.split('=', 1) for line in github_env.read_text().splitlines())
        added = {k: v.replace(str(tmp), '<tmp>') for k, v in added.items()}
        settings = temp / 'macos-15-build.xcconfig'
        return added, (settings.read_text() if settings.exists() else None), result.stdout


class NewestXcode(unittest.TestCase):
    XCODES = ['Xcode_9.4.app', 'Xcode_16.4.app', 'Xcode_26.1.1.app', 'Xcode_26.3.0.app',
              'Xcode_26.4_beta.app', 'Xcode_26.4_beta_2.app', 'Xcode_26.5_Release_Candidate.app', 'Xcode_26.5_RC.app']

    def test_github_macos_15_builds_with_the_newest_released_xcode(self):
        added, settings, out = run_action('15.7.2', self.XCODES)
        self.assertEqual(added, {'DEVELOPER_DIR': '<tmp>/Applications/Xcode_26.3.0.app/Contents/Developer',
                                 'XCODE_XCCONFIG_FILE': '<tmp>/runner-temp/macos-15-build.xcconfig',
                                 'SKIP_ICON_TESTS': '-skip-testing:MomentsTests/AppIconTests'})
        self.assertIn('building with', out)

    def test_github_macos_15_leaves_the_app_icon_out(self):
        _, settings, _ = run_action('15.7.2', self.XCODES)
        lines = [l for l in settings.splitlines() if l and not l.startswith('//')]
        self.assertEqual(lines, ['EXCLUDED_SOURCE_FILE_NAMES = $(inherited) AppIcon.icon',
                                 'ASSETCATALOG_COMPILER_APPICON_NAME ='])
        # The file it leaves out is the app's Icon Composer icon.
        self.assertTrue((ROOT / 'macos/Sources/Moments/AppIcon.icon').is_dir())
        self.assertIn('ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon', (ROOT / 'macos/project.yml').read_text())

    def test_other_macs_keep_their_xcode_and_icon(self):
        for macos, runner in (('26.1', 'github-hosted'), ('15.7.2', 'self-hosted'), ('27.0', 'self-hosted')):
            with self.subTest(macos=macos, runner=runner):
                added, settings, out = run_action(macos, self.XCODES, runner)
                self.assertEqual((added, settings), ({}, None))
                self.assertIn('Xcode stays as it is', out)

    def test_an_image_without_xcode_apps_keeps_its_default(self):
        added, settings, out = run_action('15.7.2', [])
        self.assertEqual((added, settings), ({}, None))
        self.assertIn('::warning::', out)

    def test_it_runs_before_anything_reads_or_uses_xcode(self):
        uses = '- name: Use the newest Xcode on GitHub\'s macOS 15 image\n        uses: ./.github/actions/newest-xcode'
        # macos.yml: the Xcode version is part of the build cache keys.
        self.assertLess(MAC.index(uses), MAC.index('- name: Read the Xcode version'))
        self.assertLess(MAC.index(uses), MAC.index('xcodebuild'))
        ui = UI[UI.index('\n  ui:'):]
        self.assertLess(ui.index(uses), ui.index('xcodebuild'))
        self.assertLess(ui.index(uses), ui.index('cache'))


if __name__ == '__main__':
    unittest.main()
