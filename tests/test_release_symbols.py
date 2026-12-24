import importlib.util
import io
import plistlib
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('release_symbols', ROOT / 'scripts/release_symbols.py')
symbols = importlib.util.module_from_spec(spec)
spec.loader.exec_module(symbols)


class ReleaseSymbols(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.archive = Path(folder.name) / 'Moments.xcarchive'
        self.app = Path(folder.name) / 'Moments.app'

    def bundle(self, path, name, mac):
        root = path / 'Contents' if mac else path
        programs = root / 'MacOS' if mac else root
        programs.mkdir(parents=True)
        (root / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': name}))
        (programs / name).write_text(f'{name}-built')

    def build(self, mac=True, symbols_of=('Moments', 'Widgets')):
        self.bundle(self.app, 'Moments', mac)
        plugins = self.app / 'Contents/PlugIns' if mac else self.app / 'PlugIns'
        self.bundle(plugins / 'Widgets.appex', 'Widgets', mac)
        for name in symbols_of:
            (self.archive / f'dSYMs/{name}.dSYM').mkdir(parents=True)

    def run_check(self, ids):
        """`ids`: the UUIDs `dwarfdump` would print for each file name."""
        def dwarfdump(command, **_):
            name = Path(command[-1]).name
            text = ''.join(f'UUID: {i} (arm64) {name}\n' for i in ids.get(name, ()))
            return mock.Mock(stdout=text)
        out = io.StringIO()
        with mock.patch.object(symbols.subprocess, 'run', dwarfdump), redirect_stdout(out):
            code = symbols.main([str(self.archive), str(self.app)])
        return code, out.getvalue()

    same = {'Moments': ['AA-1'], 'Moments.dSYM': ['AA-1'], 'Widgets': ['BB-2'], 'Widgets.dSYM': ['BB-2']}

    def test_the_symbols_of_this_build_pass_on_the_mac_and_the_iphone(self):
        for mac in (True, False):
            with self.subTest(mac=mac):
                self.setUp()
                self.build(mac)
                self.assertEqual(self.run_check(self.same)[0], 0)

    def test_symbols_of_another_build_fail(self):
        self.build()
        code, out = self.run_check({**self.same, 'Moments.dSYM': ['CC-3']})
        self.assertEqual(code, 1)
        self.assertIn('for Moments;', out)
        self.assertNotIn('for Widgets;', out)

    def test_an_extension_without_symbols_fails(self):
        self.build(symbols_of=('Moments',))
        code, out = self.run_check(self.same)
        self.assertEqual(code, 1)
        self.assertIn('for Widgets;', out)

    def test_no_symbols_at_all_and_an_unreadable_program_fail(self):
        self.build(symbols_of=())
        self.assertEqual(self.run_check(self.same)[0], 1)
        self.assertEqual(self.run_check({})[0], 1)


class Workflows(unittest.TestCase):
    def test_both_releases_keep_their_symbols_before_publishing(self):
        for name, archive, published in (
            ('release-mac.yml', 'Moments.xcarchive', '- name: Create or update GitHub Release'),
            ('release-ios-testflight.yml', 'MomentsPhone.xcarchive', '- name: Validate and upload IPA to TestFlight'),
        ):
            with self.subTest(name):
                text = (ROOT / '.github/workflows' / name).read_text()
                check = text.index('python3 scripts/release_symbols.py')
                keep = text.index(f'path: ${{{{ env.RELEASE_OUT }}}}/{archive}/dSYMs')
                self.assertLess(check, keep)
                self.assertLess(keep, text.index(published))
                self.assertIn('if-no-files-found: error', text[keep:keep + 200])
                step = text[text.index('- name: Keep the debug symbols'):keep + 200]
                self.assertIn('-symbols-${{ github.run_attempt }}', step)
                self.assertNotIn('overwrite', step)


if __name__ == '__main__':
    unittest.main()
