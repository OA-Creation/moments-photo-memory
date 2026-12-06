"""Tests for scripts/ios_ci.py and scripts/ios_shared_sources.py: when the
iPhone checks run, which simulator they make, and the generated source list."""
import importlib.util, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def load(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / 'scripts' / f'{name}.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ci = load('ios_ci')
gen = load('ios_shared_sources')

LIST = """# comment
Models.swift
Sharing/SyncModelCoding.swift   # trailing comment

"""


class TouchesIPhoneTests(unittest.TestCase):
    def check(self, files):
        return ci.touches_iphone(files, LIST)

    def test_iphone_sources_shared_files_core_and_project(self):
        for name in ['macos/Sources/MomentsPhone/App/PhoneRootView.swift',
                     'macos/Tests/MomentsPhoneTests/PhoneShellTests.swift',
                     'macos/Sources/Moments/Models.swift',
                     'macos/Sources/Moments/Sharing/SyncModelCoding.swift',
                     'macos/MomentsCore/Sources/MomentsCore/Sync/SyncSchema.swift',
                     'macos/project.yml', 'macos/ios-shared-sources.txt',
                     'macos/Config/MomentsPhone.xcconfig',
                     'macos/Sources/Moments/Resources/Localizable.xcstrings',
                     'demo/sample-data.json',
                     '.github/workflows/ios.yml', 'scripts/ios_ci.py']:
            self.assertTrue(self.check([name]), name)

    def test_mac_only_files_leave_the_mac_free(self):
        for name in ['macos/Sources/Moments/Views.swift',
                     'macos/Sources/Moments/Timeline/TripsScreen.swift',
                     'macos/Tests/MomentsTests/SomeTests.swift',
                     'macos/Tests/MomentsUITests/MomentsUITests.swift',
                     'docs/design/ui.md', 'AGENTS.md', '.github/workflows/macos.yml',
                     'src/app.js']:
            self.assertFalse(self.check([name]), name)

    def test_any_one_relevant_file_is_enough(self):
        self.assertTrue(self.check(['docs/design/ui.md', 'macos/Sources/Moments/Models.swift']))
        self.assertFalse(self.check([]))


class PickDeviceTests(unittest.TestCase):
    DEVICES = {'devices': {
        'com.apple.CoreSimulator.SimRuntime.iOS-18-5': [
            {'name': 'iPhone 16', 'deviceTypeIdentifier': 'iPhone-16', 'isAvailable': True}],
        'com.apple.CoreSimulator.SimRuntime.iOS-26-1': [
            {'name': 'iPad Pro', 'deviceTypeIdentifier': 'iPad', 'isAvailable': True},
            {'name': 'iPhone 17 Pro', 'deviceTypeIdentifier': 'iPhone-17-Pro', 'isAvailable': True}],
        'com.apple.CoreSimulator.SimRuntime.iOS-27-2': [
            {'name': 'iPhone 18 Pro', 'deviceTypeIdentifier': 'iPhone-18-Pro', 'isAvailable': True}],
        'com.apple.CoreSimulator.SimRuntime.watchOS-26-0': [
            {'name': 'Apple Watch', 'deviceTypeIdentifier': 'watch', 'isAvailable': True}],
    }}

    def test_newest_runtime_the_sdk_can_run(self):
        self.assertEqual(ci.pick_device(self.DEVICES, '27.2'),
                         ('com.apple.CoreSimulator.SimRuntime.iOS-27-2', 'iPhone-18-Pro', 'iPhone 18 Pro'))
        self.assertEqual(ci.pick_device(self.DEVICES, '26.1'),
                         ('com.apple.CoreSimulator.SimRuntime.iOS-26-1', 'iPhone-17-Pro', 'iPhone 17 Pro'))

    def test_nothing_older_than_ios_26(self):
        self.assertIsNone(ci.pick_device(self.DEVICES, '18.5'))


class RunningTests(unittest.TestCase):
    def test_a_live_process_counts_even_after_a_finished_launch(self):
        listing = ('PID\tStatus\tLabel\n'
                   '-\t0\tUIKitApplication:com.example.app[a1b2][rb-legacy]\n'
                   '4242\t0\tUIKitApplication:com.example.app[c3d4][rb-legacy]\n')
        self.assertTrue(ci.running_in(listing, 'com.example.app'))

    def test_only_a_listing_without_a_process_is_not_running(self):
        listing = '-\t9\tUIKitApplication:com.example.app[a1b2][rb-legacy]\n4242\t0\tcom.apple.other\n'
        self.assertFalse(ci.running_in(listing, 'com.example.app'))
        self.assertFalse(ci.running_in('', 'com.example.app'))
        self.assertFalse(ci.running_in('77\t0\tUIKitApplication:com.example.app.dev[x][y]\n', 'com.example.app'))


class SharedSourcesTests(unittest.TestCase):
    def test_list_reading_skips_comments_and_blanks(self):
        self.assertEqual(gen.listed(LIST), ['Models.swift', 'Sharing/SyncModelCoding.swift'])
        self.assertEqual(ci.shared_sources(LIST), ['macos/Sources/Moments/Models.swift',
                                                   'macos/Sources/Moments/Sharing/SyncModelCoding.swift'])

    def test_rendered_target_names_every_file(self):
        text = gen.render(['Models.swift', 'Sharing/SyncModelCoding.swift'])
        self.assertIn('  MomentsPhone:\n    sources:\n', text)
        self.assertIn('      - path: Sources/Moments/Models.swift\n', text)
        self.assertIn('      - path: Sources/Moments/Sharing/SyncModelCoding.swift\n', text)

    def test_committed_file_matches_the_list(self):
        self.assertEqual(gen.main(['--check']), 0)


if __name__ == '__main__':
    unittest.main()
