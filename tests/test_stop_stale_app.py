"""Tests for scripts/stop_stale_app.py: which leftover copies of the app it stops."""
import importlib.util, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('stop_stale_app', ROOT / 'scripts' / 'stop_stale_app.py')
app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(app)

PS = """  101 1-02:03:04 /build/ci/DerivedData/Build/Products/Debug/Moments.app/Contents/MacOS/Moments -MomentsUITesting
  102    05:10 /build/ci/DerivedData/Build/Products/Debug/Moments.app/Contents/MacOS/Moments
  103 02:00:00 /build/ci/Build/MomentsUITests-Runner.app/Contents/MacOS/MomentsUITests-Runner
  104 09:00:00 /Applications/Lantern.app/Contents/MacOS/Lantern
  105 09:00:00 /bin/zsh -c echo Moments.app/Contents/MacOS/Moments
"""


class Stale(unittest.TestCase):
    def test_minutes(self):
        self.assertEqual(app.minutes('05:10'), 5 + 10 / 60)
        self.assertEqual(app.minutes('02:00:00'), 120)
        self.assertEqual(app.minutes('1-02:03:04'), 1440 + 123 + 4 / 60)

    def test_stops_only_old_copies_of_the_app_and_its_runner(self):
        self.assertEqual([pid for pid, _ in app.stale(PS)], [101, 103])

    def test_a_copy_a_job_just_started_is_left(self):
        self.assertNotIn(102, [pid for pid, _ in app.stale(PS)])


if __name__ == '__main__':
    unittest.main()
