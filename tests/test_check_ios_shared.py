"""Tests for check_ios_shared.sh's diff classifier."""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'scripts' / 'check_ios_shared.sh'


class NeededBuildTests(unittest.TestCase):
    def classify(self, path):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'scripts').mkdir()
            (root / 'macos').mkdir()
            shutil.copy2(SCRIPT, root / 'scripts' / SCRIPT.name)
            (root / 'macos' / 'ios-shared-sources.txt').write_text(
                '# Shared app files\nModels.swift\nSharing/SharedEndpoint.swift # trailing comment\n',
                encoding='utf-8')

            def git(*args):
                return subprocess.run(['git', *args], cwd=root, check=True,
                                      capture_output=True, text=True)

            git('init', '-b', 'main')
            git('config', 'user.name', 'Check')
            git('config', 'user.email', 'check@example.invalid')
            git('add', '.')
            git('commit', '-m', 'baseline')
            git('update-ref', 'refs/remotes/origin/main', 'HEAD')
            git('switch', '-c', 'change')
            target = root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text('changed\n', encoding='utf-8')
            git('add', '.')
            git('commit', '-m', 'change')
            result = subprocess.run([str(root / 'scripts' / SCRIPT.name), '--needed'],
                                    cwd=root, check=True, capture_output=True, text=True)
            return result.stdout.strip()

    def test_relevant_paths_print_needed(self):
        for path in (
                'macos/MomentsCore/Sources/MomentsCore/Sync/Rule.swift',
                'macos/Sources/Moments/Models.swift',
                'macos/Sources/Moments/Sharing/SharedEndpoint.swift',
                'macos/Sources/MomentsPhone/App/PhoneAction.swift',
                'macos/ios-shared-sources.txt'):
            with self.subTest(path=path):
                self.assertEqual(self.classify(path), 'needed')

    def test_unrelated_path_prints_not_needed(self):
        self.assertEqual(self.classify('docs/design/ui.md'), 'not needed')


if __name__ == '__main__':
    unittest.main()
