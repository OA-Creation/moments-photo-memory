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
                     'macos/Sources/Moments/Resources/Recent.xcstrings',
                     'macos/Sources/Moments/Resources/Review.xcstrings',
                     'macos/Sources/Moments/Resources/Settings.xcstrings',
                     'macos/Sources/Moments/Resources/Translation.xcstrings',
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


class TourTestsTests(unittest.TestCase):
    """ios.yml's tour job runs the classes `tour-tests` lists."""

    def test_every_page_tour_class_and_nothing_else(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / ci.TOUR_FOLDER
            folder.mkdir(parents=True)
            (folder / 'PhoneTourCase.swift').write_text('class PhoneTourCase: PhoneUITestCase {}\n')
            (folder / 'ChaptersTourUITests.swift').write_text('final class ChaptersTourUITests: PhoneTourCase {\n}\n')
            (folder / 'ChaptersUITests.swift').write_text('final class ChaptersUITests: PhoneTourCase {}\n')
            (folder / 'WelcomeTourUITests.swift').write_text('// class Old: PhoneTourCase\nclass WelcomeTourUITests : PhoneTourCase {}\n')
            self.assertEqual(ci.tour_tests(root), ['MomentsPhoneUITests/ChaptersTourUITests',
                                                   'MomentsPhoneUITests/WelcomeTourUITests'])

    def test_the_repository_has_one_tour_class_per_page_file(self):
        tests = ci.tour_tests()
        files = [p for p in (ROOT / ci.TOUR_FOLDER).glob('*TourUITests.swift')]
        self.assertEqual(len(tests), len(files))
        self.assertTrue(all(t.startswith('MomentsPhoneUITests/') for t in tests))


class TourJobTests(unittest.TestCase):
    WORKFLOW = (ROOT / '.github/workflows/ios.yml').read_text()

    def job(self, name):
        start = self.WORKFLOW.index(f'\n  {name}:\n')
        rest = self.WORKFLOW[start + 1:]
        end = rest.find('\n  ', 1)
        while end != -1 and rest[end + 3] == ' ':
            end = rest.find('\n  ', end + 1)
        return rest if end == -1 else rest[:end]

    def test_the_tour_runs_only_by_hand_and_only_on_a_github_mac(self):
        tour = self.job('tour')
        self.assertIn("if: github.event_name == 'workflow_dispatch' && inputs.suite == 'tour'", tour)
        self.assertIn('runs-on: macos-latest', tour)
        self.assertIn('TEST_RUNNER_MOMENTS_TOUR_LANGUAGE', tour)
        self.assertIn('TEST_RUNNER_MOMENTS_TOUR_APPEARANCE', tour)
        self.assertIn('ios_ci.py tour-tests', tour)
        self.assertIn('cache-dependency-path: scripts/tour-requirements.txt', tour)
        steps = [line.strip()[len('- name: '):] for line in tour.splitlines() if line.strip().startswith('- name: ')]
        self.assertEqual(steps[-1], 'Print the overviews')
        # The tour reads the build cache but never saves it.
        self.assertNotIn('actions/cache/save', tour)

    def test_a_tour_run_skips_the_regular_check(self):
        for name in ('changes', 'result'):
            self.assertIn("inputs.suite != 'tour'", self.job(name), name)

    def test_only_the_tour_job_takes_tour_shots(self):
        self.assertNotIn('MOMENTS_TOUR', self.job('iphone'))
        self.assertEqual(self.WORKFLOW.count('TEST_RUNNER_MOMENTS_TOUR_LANGUAGE'), 1)

    def test_each_runner_on_the_owners_mac_keeps_its_own_build_folder(self):
        # Two jobs on the parallel lane sharing one DerivedData lock its
        # build database (12-06).
        self.assertIn('keep="$HOME/ci/moments-photo-memory/$RUNNER_NAME/DerivedData-ios"', self.job('iphone'))

    def test_the_tour_fails_without_all_four_overviews(self):
        self.assertIn('[ "$made" = 4 ]', self.job('tour'))


class BatchListTests(unittest.TestCase):
    """main's batch starts ios.yml from .github/ci-paths/ios.txt; that list
    must cover every file scripts/ios_ci.py counts as the iPhone app's."""

    def test_the_batch_list_covers_what_the_workflow_counts(self):
        gate = load('main_batch_gate')
        kind, patterns = gate.ci_paths('ios.yml')
        self.assertEqual(kind, 'paths')
        samples = [prefix + ('x' if prefix.endswith('/') else '') for prefix in ci.IPHONE_PATHS]
        samples = [s.replace('macos/Tests/MomentsPhone', 'macos/Tests/MomentsPhoneUITests/X.swift') if s == 'macos/Tests/MomentsPhone' else s
                   for s in samples]
        samples = [s + 'X.xcconfig' if s == 'macos/Config/MomentsPhone' else s for s in samples]
        samples += ci.shared_sources((ROOT / ci.SHARED_LIST).read_text())
        samples += ['macos/Tests/MomentsPhoneTests/X.swift', 'macos/Tests/MomentsPhoneSnapshots/X.swift']
        for sample in samples:
            self.assertTrue(any(gate.matches(sample, p) for p in patterns), sample)
        self.assertIn('ios.yml', gate.WORKFLOWS)

    def test_runs_by_hand_and_from_mains_batch_never_on_a_pull_request(self):
        # A pull request's Mac checks run on the owner's Mac (AGENTS.md,
        # "Threads and work split"), so no pull request or queue group waits
        # for a GitHub Mac here.
        import yaml
        triggers = yaml.safe_load((ROOT / '.github/workflows/ios.yml').read_text())[True]
        self.assertEqual(list(triggers), ['workflow_dispatch'])
        self.assertIn("'iPhone'", (ROOT / '.github/workflows/main-batch.yml').read_text())


if __name__ == '__main__':
    unittest.main()
