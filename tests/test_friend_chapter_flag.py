"""Chapters shared with friends: what must be in place before the switch goes on."""
import plistlib
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FLAG = ROOT / 'macos/MomentsCore/Sources/MomentsCore/Sync/FriendChapterFlag.swift'
KEY = 'com.apple.developer.icloud-extended-share-access'
VALUE = 'InProcessShareAccessRequests'


def is_on(source):
    return re.search(r'static let defaultEnabled = (true|false)', source).group(1) == 'true'


def lacking(entitlements):
    return [name for name, data in entitlements.items() if VALUE not in plistlib.loads(data).get(KEY, [])]


class FriendChapterFlagTests(unittest.TestCase):
    def test_the_switch_needs_the_right_to_take_requests(self):
        """CloudKit ends the app when a share is told to take requests without it."""
        config = ROOT / 'macos/Config'
        files = {name: (config / name).read_bytes()
                 for name in ('Moments.entitlements', 'MomentsPhone.entitlements', 'MomentsPhoneDev.entitlements')}
        if is_on(FLAG.read_text()):
            self.assertEqual(lacking(files), [], f'Add {VALUE} to {KEY} before the switch goes on')

    def test_the_check_notices_both(self):
        self.assertTrue(is_on('public static let defaultEnabled = true'))
        self.assertFalse(is_on('public static let defaultEnabled = false'))
        files = {'a': plistlib.dumps({KEY: [VALUE]}), 'b': plistlib.dumps({KEY: ['InProcessOneTimeLinks']}), 'c': plistlib.dumps({})}
        self.assertEqual(lacking(files), ['b', 'c'])

    def test_every_use_of_requests_asks_the_switch(self):
        """In the files that touch requests to join, no system check stands without the switch."""
        folder = ROOT / 'macos/Sources/Moments/Sharing'
        for name in ('FriendChapterCloudHost', 'FriendDoorCloudKit', 'FriendLinkCloudKit'):
            source = (folder / f'{name}.swift').read_text()
            checks = re.findall(r'.*#available\(macOS 26.*', source)
            self.assertTrue(checks, name)
            for line in checks:
                self.assertIn('FriendChapterFlag.isEnabled', line, name)

    def test_a_zone_is_named_in_one_place(self):
        """iCloud splits a request that spells the owner of one zone in two ways."""
        folder = ROOT / 'macos/Sources/Moments/Sharing'
        found = [path.name for path in sorted(folder.glob('Friend*.swift'))
                 for _ in re.findall(r'CKRecordZone\.ID\(', path.read_text())]
        self.assertEqual(found, ['FriendChapterCloudSink.swift'], 'Use FriendChapterZone.cloudID')

    def test_the_iphone_cannot_make_or_delete_a_chapter(self):
        self.assertNotIn('FriendChapterCloudHost', (ROOT / 'macos/ios-shared-sources.txt').read_text())


if __name__ == '__main__':
    unittest.main()
