import importlib.util
import io
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('release_entitlements', ROOT / 'scripts/release_entitlements.py')
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

LINKS = {check.KEY: ['InProcessOneTimeLinks']}


class ReleaseEntitlements(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)

    def plist(self, name, value):
        path = self.folder / name
        path.write_bytes(plistlib.dumps(value))
        return path

    def run_check(self, mode, wanted, actual):
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(io.StringIO()):
            code = check.main([mode, str(self.plist('App.entitlements', wanted)), str(actual)])
        return code, out.getvalue()

    def signed(self, wanted, actual):
        return self.run_check('signed', wanted, self.plist('signed.plist', actual))

    def test_a_signed_app_without_the_right_stops_the_release(self):
        self.assertEqual(self.signed(LINKS, LINKS)[0], 0)
        for actual in ({}, {check.KEY: []}, {check.KEY: ['Other']}, {check.KEY: ['*']}):
            with self.subTest(actual=actual):
                code, out = self.signed(LINKS, actual)
                self.assertEqual(code, 1)
                self.assertIn('::error::', out)

    def test_an_app_that_does_not_ask_needs_nothing(self):
        self.assertEqual(self.signed({}, {})[0], 0)

    @unittest.skipIf(sys.platform == 'darwin' or not shutil.which('openssl'), 'reads a made-up profile with openssl, on Linux')
    def test_a_profile_without_the_right_stops_the_release(self):
        key, cert = self.folder / 'key.pem', self.folder / 'cert.pem'
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=Made up',
                        '-keyout', key, '-out', cert], check=True, capture_output=True)
        for allowed, code in ((LINKS, 0), ({check.KEY: '*'}, 0), ({check.KEY: ['*']}, 0),
                              ({check.KEY: ['Other']}, 1), ({}, 1)):
            with self.subTest(allowed=allowed):
                source = self.plist('profile.plist', {'Entitlements': allowed})
                profile = self.folder / 'made-up.provisionprofile'
                subprocess.run(['openssl', 'smime', '-sign', '-binary', '-nodetach', '-outform', 'DER', '-in', source,
                                '-signer', cert, '-inkey', key, '-out', profile], check=True, capture_output=True)
                self.assertEqual(self.run_check('profile', LINKS, profile)[0], code)
        # A file that is no profile stops the release as well.
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_check('profile', LINKS, source)

    def test_wrong_use_never_passes(self):
        with redirect_stderr(io.StringIO()):
            self.assertEqual(check.main([]), 2)
            self.assertEqual(check.main(['other', 'a', 'b']), 2)


class Workflows(unittest.TestCase):
    def test_both_releases_check_the_profile_before_the_build_and_the_app_before_publishing(self):
        for name, entitlements, profile, build, published in (
            ('release-mac.yml', 'Moments', 'moments-developer-id.provisionprofile',
             '- name: Archive and export Developer ID app', '- name: Build and sign DMG'),
            ('release-ios-testflight.yml', 'MomentsPhone', 'ios-signing/PHONE.mobileprovision',
             '- name: Archive and export iPhone app', '- name: Install temporary App Store Connect API key'),
        ):
            with self.subTest(name):
                text = (ROOT / '.github/workflows' / name).read_text()
                script = f'python3 scripts/release_entitlements.py %s macos/Config/{entitlements}.entitlements "$%s"'
                first = text.index(script % ('profile', f'RUNNER_TEMP/{profile}'))
                last = text.index(script % ('signed', 'RELEASE_OUT/entitlements.plist'))
                self.assertLess(first, text.index(build))
                self.assertLess(text.index('--entitlements - --xml "$app" > "$RELEASE_OUT/entitlements.plist"'), last)
                self.assertLess(last, text.index(published))

    def test_the_mac_profile_can_be_checked_before_a_tag_without_building(self):
        text = (ROOT / '.github/workflows/release-mac.yml').read_text()
        job = text.split('\n  verify-profile:\n', 1)[1]
        self.assertIn('runs-on: ubuntu-latest', job)
        self.assertIn("github.event_name == 'workflow_dispatch'", job)
        self.assertEqual(set(re.findall(r'secrets\.(\w+)', job)), {'APPLE_PROVISIONING_PROFILE'})
        self.assertIn('!inputs.verify_profile', text.split('\n  unsigned:\n', 1)[1].split('\n', 1)[0])


if __name__ == '__main__':
    unittest.main()
