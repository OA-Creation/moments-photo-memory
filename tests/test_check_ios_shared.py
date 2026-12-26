"""Exercise the iPhone check without requiring Xcode."""
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / 'scripts' / 'check_ios_shared.sh'


class ScriptFixture:
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve() / 'test worktree'
        (self.root / 'scripts').mkdir(parents=True)
        (self.root / 'macos').mkdir()
        self.script = self.root / 'scripts' / SCRIPT.name
        shutil.copy2(SCRIPT, self.script)

    def check(self, *args):
        return subprocess.run([str(self.script), *args], cwd=self.root,
                              capture_output=True, text=True)


class ArgumentTests(ScriptFixture, unittest.TestCase):
    def test_bad_arguments(self):
        for args in (('--needed', 'extra'), ('--build', 'extra'), ('--unknown',)):
            with self.subTest(args=args):
                result = self.check(*args)
                self.assertEqual(result.returncode, 2)
                self.assertIn('usage:', result.stderr)
                self.assertEqual(result.stdout, '')


class NeededBuildTests(ScriptFixture, unittest.TestCase):
    classified = (
        'macos/MomentsCore/Sources/MomentsCore/Sync/Rule.swift',
        'macos/Sources/Moments/Models.swift',
        'macos/Sources/MomentsPhone/App/PhoneAction.swift',
    )

    def git(self, *args):
        subprocess.run(['git', *args], cwd=self.root, check=True, capture_output=True)

    def commit(self):
        self.git('add', '-A')
        self.git('commit', '-m', 'fixture')

    def setUp(self):
        super().setUp()
        (self.root / 'macos/ios-shared-sources.txt').write_text(
            '# Shared app files\nModels.swift\n  Sharing/SharedEndpoint.swift  # comment\n'
            '\tFolder with spaces/Photo 名.swift  \n', encoding='utf-8')
        self.git('init', '-b', 'main')
        self.git('config', 'user.name', 'Check')
        self.git('config', 'user.email', 'check@example.invalid')
        self.git('config', 'diff.renames', 'true')
        self.commit()
        self.git('update-ref', 'refs/remotes/origin/main', 'HEAD')

    def add_path(self, path):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text('changed\n', encoding='utf-8')
        self.commit()

    def assert_classification(self, expected):
        result = self.check('--needed')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, expected + '\n')

    def test_relevant_paths_print_needed(self):
        for path in (*self.classified,
                     'macos/Sources/Moments/Sharing/SharedEndpoint.swift',
                     'macos/Sources/Moments/Folder with spaces/Photo 名.swift',
                     'macos/ios-shared-sources.txt'):
            with self.subTest(path=path):
                self.add_path(path)
                self.assert_classification('needed')
                self.git('update-ref', 'refs/remotes/origin/main', 'HEAD')

    def test_rename_out_of_classified_path(self):
        for index, path in enumerate(self.classified):
            with self.subTest(path=path):
                self.add_path(path)
                self.git('update-ref', 'refs/remotes/origin/main', 'HEAD')
                (self.root / path).rename(self.root / f'Unlisted {index}.swift')
                self.commit()
                self.assert_classification('needed')

    def test_deletion(self):
        for path in self.classified:
            with self.subTest(path=path):
                self.add_path(path)
                self.git('update-ref', 'refs/remotes/origin/main', 'HEAD')
                (self.root / path).unlink()
                self.commit()
                self.assert_classification('needed')

    def test_unrelated_path_prints_not_needed(self):
        self.add_path('docs/design/ui.md')
        self.assert_classification('not needed')

    def test_missing_base_fails(self):
        self.git('update-ref', '-d', 'refs/remotes/origin/main')
        result = self.check('--needed')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Fetch origin/main', result.stderr)
        self.assertEqual(result.stdout, '')


class LinkTests(ScriptFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        # Stop immediately after link setup, before XcodeGen or xcodebuild.
        (self.root / 'scripts/ios_shared_sources.py').write_text('raise SystemExit(42)\n')
        self.output = self.root / 'macos/DerivedData/MomentsPhone-Debug.noindex'
        self.links = ((self.output / 'project/Config', self.root / 'macos/Config'),
                      (self.output / 'demo', self.root / 'demo'),
                      (self.output / 'scripts', self.root / 'scripts'))
        for _, target in self.links:
            target.mkdir(exist_ok=True)

    def test_create_reuse_and_repair(self):
        for step in ('create', 'reuse', 'repair'):
            with self.subTest(step=step):
                if step == 'repair':
                    for link, _ in self.links:
                        link.unlink()
                        link.symlink_to('missing')
                result = self.check('--build')
                self.assertEqual(result.returncode, 42, result.stderr)
                for link, target in self.links:
                    self.assertTrue(link.is_symlink())
                    self.assertEqual(link.resolve(), target)

    def test_every_folder_a_build_phase_uses_is_reachable(self):
        # The phases run from a project generated in the output folder, not in macos/.
        project = (SCRIPT.parents[1] / 'macos/project.yml').read_text(encoding='utf-8')
        folders = set(re.findall(r'\$\{?SRCROOT\}?/\.\./([^/"]+)', project))
        self.assertLessEqual({'demo', 'scripts'}, folders)
        self.assertEqual(self.check('--build').returncode, 42)
        for folder in folders:
            self.assertTrue((self.output / 'project' / '..' / folder).samefile(self.root / folder), folder)

    def test_wrong_links_are_rejected(self):
        (self.output / 'project').mkdir(parents=True)
        for link, _ in self.links:
            for wrong in (self.root.parent, self.root / 'macos'):
                with self.subTest(link=link, wrong=wrong):
                    link.symlink_to(wrong)
                    result = self.check('--build')
                    self.assertEqual(result.returncode, 1)
                    self.assertIn('Unexpected link', result.stderr)
                    self.assertEqual(link.resolve(), wrong)
                    link.unlink()

    def test_redirected_output_is_rejected(self):
        self.output.parent.symlink_to(self.root.parent)
        result = self.check('--build')
        self.assertEqual(result.returncode, 1)
        self.assertIn('Refusing symlink', result.stderr)
        self.assertFalse((self.root.parent / self.output.name).exists())


if __name__ == '__main__':
    unittest.main()
