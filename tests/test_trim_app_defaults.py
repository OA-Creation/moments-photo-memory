"""Tests for scripts/trim_app_defaults.py: only window-size keys go."""
import importlib.util, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('trim_app_defaults', ROOT / 'scripts' / 'trim_app_defaults.py')
trim = importlib.util.module_from_spec(spec)
spec.loader.exec_module(trim)


class Trim(unittest.TestCase):
    def test_drops_window_sizes_and_keeps_everything_else(self):
        values = {
            'NSSplitView Subview Frames SwiftUI.WindowGroup<Moments>-1-AppWindow-1, SidebarNavigationSplitView': ['0, 0, 220, 700'],
            'NSWindow Frame SwiftUI.ModifiedContent<Moments>-1-AppWindow-1': '10 10 1200 800',
            'MomentsPhotoReplica': False,
            'AppleLanguages': ['zh-Hans'],
            'NSWindow Frame': 'a key that only looks alike stays',
        }
        keep, gone = trim.trimmed(values)
        self.assertEqual(gone, 2)
        self.assertEqual(sorted(keep), ['AppleLanguages', 'MomentsPhotoReplica', 'NSWindow Frame'])


if __name__ == '__main__':
    unittest.main()
