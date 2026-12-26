"""build_name.py names test builds and lets no test name into a release."""
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))

import build_name  # noqa: E402

INFO = {'CFBundleIdentifier': 'com.momentsphotomemory.Moments', 'CFBundleName': 'Moments',
        'CFBundleShortVersionString': '1.3.0', 'CFBundleVersion': '1', 'CFBundleDisplayName': 'Moments'}


class BuildName(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.app = Path(folder.name) / 'Moments.app'
        self.contents = self.app / 'Contents'
        for language in ('en', 'zh-Hans'):
            self.put(f'Resources/{language}.lproj/InfoPlist.strings', {'NSMicrophoneUsageDescription': language})
        self.put('Info.plist', INFO)

    def put(self, path, values):
        target = self.contents / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(plistlib.dumps(values))

    def get(self, path='Info.plist'):
        return plistlib.loads((self.contents / path).read_bytes())

    def stamp(self, name='Moments 测试版', platform='macosx', build='1071'):
        return build_name.stamp({
            'MOMENTS_BUILD_NAME': name, 'PLATFORM_NAME': platform, 'TARGET_BUILD_DIR': str(self.app.parent),
            'INFOPLIST_PATH': 'Moments.app/Contents/Info.plist',
            'UNLOCALIZED_RESOURCES_FOLDER_PATH': 'Moments.app/Contents/Resources'}, build)

    def release(self):
        self.put('Info.plist', {**INFO, 'CFBundleDisplayName': 'Moments', 'CFBundleVersion': '1071'})

    def test_the_mac_test_build_says_version_and_commit_count(self):
        for _ in range(2):  # an incremental build stamps again
            self.assertEqual(self.stamp(), 'Moments 测试版 1.3.0 (1071)')
        for language in ('en', 'zh-Hans'):
            self.assertEqual(self.get(f'Resources/{language}.lproj/InfoPlist.strings'), {
                'CFBundleDisplayName': 'Moments 测试版 1.3.0 (1071)', 'NSMicrophoneUsageDescription': language})
        self.assertEqual(self.get()['MomentsTestBuildNumber'], '1071')
        # Finder shows the translated name only while this matches Moments.app.
        self.assertEqual(self.get()['CFBundleDisplayName'], 'Moments')
        # The updater stays off only while this is 1; the identity never moves.
        for key in ('CFBundleVersion', 'CFBundleIdentifier', 'CFBundleName'):
            self.assertEqual(self.get()[key], INFO[key])
        self.assertTrue(build_name.release_problems(self.app))

    def test_the_iphone_keeps_its_short_name(self):
        self.stamp(platform='iphonesimulator')
        self.assertNotIn('CFBundleDisplayName', self.get('Resources/en.lproj/InfoPlist.strings'))
        self.assertEqual(self.get()['MomentsTestBuildNumber'], '1071')

    def test_a_shallow_clone_claims_no_number(self):
        self.assertEqual(self.stamp(build=None), 'Moments 测试版 1.3.0 (?)')
        self.assertNotIn('MomentsTestBuildNumber', self.get())

    def test_an_unnamed_test_build_stops(self):
        with self.assertRaises(SystemExit):
            self.stamp(name='')

    def test_a_release_is_left_alone_and_passes(self):
        self.release()
        before = (self.contents / 'Info.plist').read_bytes()
        self.assertIsNone(self.stamp(name='Moments'))
        self.assertEqual((self.contents / 'Info.plist').read_bytes(), before)
        self.assertEqual(build_name.release_problems(self.app), [])

    def test_a_test_name_anywhere_stops_a_release(self):
        cases = {
            'Info.plist': {**INFO, 'CFBundleDisplayName': 'Moments 测试版'},
            'Resources/zh-Hans.lproj/InfoPlist.strings': {'CFBundleDisplayName': 'Moments 测试版 1.3.0 (1071)'},
            'PlugIns/W.appex/Contents/Info.plist': {'CFBundleDisplayName': 'Moments 测试版'},
        }
        for path, values in cases.items():
            with self.subTest(path):
                self.release()
                self.put(path, values)
                self.assertEqual(build_name.main(['check-release', str(self.app)]), 1)
                shutil.rmtree(self.contents / path.split('/')[0]) if '/' in path else None

    def test_an_ascii_locale_does_not_stop_the_build(self):
        done = subprocess.run([sys.executable, str(ROOT / 'scripts/build_name.py'), 'stamp'], capture_output=True, env={
            **os.environ, 'PYTHONIOENCODING': 'ascii', 'MOMENTS_BUILD_NAME': 'Moments 测试版', 'PLATFORM_NAME': 'macosx',
            'TARGET_BUILD_DIR': str(self.app.parent), 'INFOPLIST_PATH': 'Moments.app/Contents/Info.plist',
            'UNLOCALIZED_RESOURCES_FOLDER_PATH': 'Moments.app/Contents/Resources'})
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_every_release_path_sets_the_plain_name_and_checks_it(self):
        for path, setting in (
            ('scripts/release_mac.sh', 'MOMENTS_APP_NAME=Moments '),
            ('.github/workflows/release-mac.yml', 'MOMENTS_APP_NAME=Moments\n'),
            ('scripts/release_ios.sh', 'MOMENTS_PHONE_DISPLAY_NAME=$display_name'),
            ('.github/workflows/release-ios-testflight.yml', '"MOMENTS_PHONE_DISPLAY_NAME=Moments"'),
        ):
            text = (ROOT / path).read_text(encoding='utf-8')
            self.assertIn(setting, text, path)
            self.assertRegex(text, r'build_name\.py"? check-release "\$app"', path)

    def test_every_build_is_a_test_build_by_default(self):
        project = (ROOT / 'macos/project.yml').read_text(encoding='utf-8')
        self.assertIn('    MOMENTS_APP_NAME: Moments 测试版\n', project.split('\ntargets:\n')[0])
        self.assertEqual(project.count('/../scripts/build_name.py" stamp'), 2)
        phone = (ROOT / 'macos/Config/MomentsPhone.xcconfig').read_text(encoding='utf-8')
        self.assertIn('MOMENTS_PHONE_DISPLAY_NAME = Moments 测试版\n', phone)


if __name__ == '__main__':
    unittest.main()
