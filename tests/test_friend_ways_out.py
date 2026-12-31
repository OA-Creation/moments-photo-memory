"""Chapters with friends: every way their content could take out of the app is listed here.

Two tables. `WAYS` names what code can do to put something on the disk, on a server, into another app or
onto the screen of the system; `USED` says which file that touches chapters with friends does which of
these, and why that is all right. `DOORS` lists the files outside the friend code that get at it at all,
with the names they use. A new way out, or a new door, fails until somebody has looked at it and written
it down here with its reason. Tests with marked content: `FriendWaysOutTests` in MomentsCore and in the app.
"""
import re
import unittest
from pathlib import Path

from test_sync_engine_calls import _code_only

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ('macos/Sources', 'macos/MomentsCore/Sources')
FRIEND_CODE = re.compile(r'(^|/)(Friend|MyWriting|MyWords)[^/]*\.swift$|/FriendChapters/|/MomentsCore/Friends/|ChapterPictureCopies\.swift$')
FRIEND_NAME = re.compile(r'\b(?:Friend[A-Z]\w*|MyWriting\w*|MyWords\w*|friend(?:Reading|Chapter|Library|Account|Link)\w*)\b')

WAYS = {
    'file': r'\.write\(to|createFile\(|createDirectory\(|\bcopyItem\(|\bmoveItem\(|FileHandle\(|replaceItem|CGImageDestination|disk\.write',
    'folder': r'temporaryDirectory|cachesDirectory|CachesDirectory|applicationSupportDirectory|documentsDirectory|libraryDirectory'
              r'|containerURL|appDataFolder|defaultStoreFolder|besideLibrary',
    'defaults': r'UserDefaults|AppStorage|SceneStorage|NSUbiquitousKeyValueStore|LocalDecision|\.store\.set\(',
    'library': r'\.insert\(\s*(?:Memory|Comment|Trip|MediaItem|CollectionMemory|PhotoNote|Person)\(|[cC]ontext\.save\(|modelContext|mainContext|ModelContext\(',
    'cloud save': r'CKModifyRecords|\.modifyRecords\(|\.save\(\w*(?:record|share|zone)|modifyRecordZones|deleteRecordZone|CKSyncEngine|encryptedValues',
    'network': r'URLSession|URLRequest|DirectSession|NWConnection|WKWebView',
    'AI': r'\bAIService|\bAIProvider|NoteOrganizer|LanguageModelSession|FilmRelay|DiagnosticsUpload|DiagnosticsReport',
    'log': r'MomentsLog|\bprint\(|\bNSLog\(|\bos_log|\bLogger\(|OSSignposter|debugPrint|\bdump\(',
    'clipboard': r'Pasteboard|\.copyable\(',
    'to other apps': r'ShareLink|fileExporter|fileMover|UIActivityViewController|NSSharingService|onDrag\b|\.draggable\(|Transferable|NSItemProvider'
                     r'|NSWorkspace|openURL|NSSavePanel|UIPrint|NSPrint|\.printing',
    'system': r'NSUserActivity|userActivity|CSSearchable|CoreSpotlight|AppIntent|AppEntity|UNUserNotification|UNMutableNotification|WidgetCenter'
              r'|WidgetSnapshot|ActivityKit|MPNowPlaying|IndexedEntity',
    'Photos': r'PHPhotoLibrary|PHAsset|performChanges|UIImageWriteToSavedPhotos',
    'faces': r'\bVN[A-Z]\w+|FaceIndex|FaceEmbedding|SFace',
    'window title': r'navigationTitle\(\s*(?!Text)[a-z]',
}
DEMO = 'made-up chapters, debug builds only'
READS = 'only reads the own library'
S, C = 'Sources/Moments/Sharing/', 'MomentsCore/Sources/MomentsCore/'
USED = {
    # What stays on this device.
    C + 'Friends/MyWriting.swift': {'file': 'own words, per account', 'folder': 'beside the library, so in none of its backups'},
    C + 'Friends/FriendJournal.swift': {'file': 'names of records, no words', 'folder': 'beside the library, out of all backups'},
    C + 'Friends/FriendAsking.swift': {'file': 'when the person asked, and a fingerprint', 'folder': 'beside the library, out of all backups'},
    S + 'FriendShelfCloudKit.swift': {'file': 'pictures of friends, gone with the account', 'folder': 'an own temporary folder, emptied at the start'},
    S + 'FriendChaptersHost.swift': {'folder': 'hands the four places above to their owners'},
    S + 'FriendStepPictures.swift': {'file': 'clean copies while they are sent', 'folder': 'an own temporary folder, emptied at the start'},
    S + 'ChapterPictureCopies.swift': {'folder': 'only compares: a loaded original is removed if it lies there'},
    C + 'Friends/FriendWordsRead.swift': {'file': 'whether the library is one account\'s own: marks of accounts, no words'},
    C + 'Sync/FriendChapterFlag.swift': {'defaults': 'the switch itself'},
    S + 'FriendSavedPictures.swift': {'defaults': 'the iCloud ID of a photo the person saved themselves; no chapter, no person'},
    'Sources/Moments/FriendChapters/FriendAddSheet.swift': {'defaults': 'reads the own name'},
    'Sources/Moments/FriendChapters/FriendStartPages.swift': {'defaults': 'reads the own name'},
    'Sources/MomentsPhone/FriendChapters/FriendAddSheet.swift': {'defaults': 'reads the own name'},
    S + 'FriendBringList.swift': {'defaults': 'reads the own name'},
    # The way to the friends.
    S + 'FriendChapterCloudHost.swift': {'cloud save': 'makes and deletes a chapter with friends'},
    S + 'FriendChapterCloudSink.swift': {'cloud save': 'the one place that sends to one; `FriendRequestCheck` knows all it may send'},
    # The own library.
    S + 'FriendBringDemo.swift': {'library': DEMO},
    S + 'FriendBringViews.swift': {'library': READS},
    S + 'FriendOwnLibrary.swift': {'library': READS},
    S + 'FriendPhotoLooks.swift': {'library': READS},
    S + 'FriendStartCopies.swift': {'library': READS},
    S + 'FriendWordsOffer.swift': {'library': READS},
    # What the person hands on by hand.
    'Sources/Moments/FriendChapters/FriendStartSheet.swift': {
        'library': READS, 'clipboard': 'the link, on "Copy"', 'to other apps': 'the link, on "Share"'},
    S + 'FriendPeopleViews.swift': {'to other apps': 'the link, on "Share"'},
    S + 'FriendMyWordsViews.swift': {'clipboard': 'own words, on "Copy"', 'to other apps': 'own words, into a file the person names'},
    S + 'FriendAddCopies.swift': {'to other apps': 'takes a picked photo in; gives nothing out'},
    # The system may note the title of a window that is open when the app ends, as with every chapter.
    'Sources/Moments/FriendChapters/FriendChapterReadView.swift': {'window title': 'the chapter is named there while it is open'},
    'Sources/MomentsPhone/FriendChapters/FriendJoinSheet.swift': {'window title': 'a fixed text'},
    S + 'FriendChaptersDemo.swift': {'file': DEMO, 'folder': DEMO},
    S + 'FriendMyWordsDemo.swift': {'file': DEMO},
    S + 'FriendWritingDemo.swift': {'folder': DEMO},
}
A, P = 'Sources/Moments/', 'Sources/MomentsPhone/'
DOORS = {
    # Pages: they only show it.
    A + 'Timeline/TripsScreen.swift': {'FriendChapterReadView', 'FriendChaptersHost', 'FriendChaptersShelfSection', 'FriendReadingModel',
                                       'FriendStartButton', 'FriendStarting', 'friendChaptersJoining', 'friendReading'},
    P + 'Chapters/ChaptersPage.swift': {'FriendChaptersHost', 'FriendChaptersSection', 'friendChaptersJoining'},
    P + 'Welcome/WelcomePage.swift': {'FriendChaptersHost', 'FriendChaptersSection'},
    P + 'App/PhoneRootView.swift': {'FriendChapterCardRow', 'FriendChapterLink', 'FriendChapterReadPage', 'FriendChaptersHost', 'friendChapter',
                                    'friendLibrary'},
    # Only whether, or which, chapter is open; in memory.
    P + 'App/PhoneRouter.swift': {'FriendChapterZone', 'FriendChaptersHost', 'friendChapter'},
    A + 'SelectionModel.swift': {'FriendChaptersHost'},
    A + 'Views.swift': {'FriendChaptersHost'},
    # The start of the app: hands over the link it was opened with.
    A + 'MomentsApp.swift': {'FriendChapterLink', 'FriendChaptersDemo', 'FriendChaptersHost', 'FriendStartDemo'},
    P + 'App/PhoneSession.swift': {'FriendChaptersDemo', 'FriendChaptersHost'},
    # Who is signed in, the link, and reading the own zones for `FriendWordsOffer`. The zones of friends are refused.
    S + 'SharingController.swift': {'FriendChapterFlag', 'FriendChapterLink', 'FriendLinkCloudKit', 'FriendLinkMeaning', 'FriendWordsRead',
                                    'friendAccount', 'friendAccountSettled', 'friendChapter'},
    S + 'CloudSyncEngine+FriendWords.swift': {'FriendWordsRead'},
    S + 'CloudSyncEngine+FriendZones.swift': {'FriendChapterFlag'},
    S + 'CloudSyncZoneRegistration.swift': {'FriendChapterZone'},
    C + 'Sync/CircleZoneDiscovery.swift': {'FriendChapterZone', 'friendChapter'},
    # Debug builds: searches these places for what should be gone.
    S + 'SharingLabChapterProbe.swift': {'FriendCoverFiles', 'FriendJournal', 'FriendPictureFiles', 'FriendRequestNotes', 'MyWriting'},
    # The mark of a saved photo goes between this person's own devices.
    S + 'SyncModelApplying.swift': {'FriendSavedPictures'},
    S + 'SyncModelCoding.swift': {'FriendSavedPictures'},
}


def ways(source):
    code = _code_only(source)
    return {name for name, pattern in WAYS.items() if re.search(pattern, code)}


def swift(root=ROOT):
    for folder in SOURCES:
        for path in sorted((root / folder).rglob('*.swift')):
            yield str(path.relative_to(root / 'macos')), path.read_text(encoding='utf-8')


def look(files):
    """(ways by friend file or door, friend names by door)"""
    used, doors = {}, {}
    for path, source in files:
        names = set(FRIEND_NAME.findall(_code_only(source)))
        # `CloudSyncEngine+Friend…` belongs to the library's sync.
        is_own = bool(FRIEND_CODE.search(path)) and '+' not in path
        if not is_own and names:
            doors[path] = names
        if is_own and ways(source):
            used[path] = ways(source)
    return used, doors


class FriendWaysOutTests(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.used, cls.doors = look(swift())

    def test_every_way_out_of_the_friend_code_is_known(self):
        known = {path: set(reasons) for path, reasons in USED.items()}
        self.assertEqual(self.used, known, 'What does it take out, who sees it, and what clears it away? Then add it to USED with the reason')

    def test_only_these_files_get_at_friend_content(self):
        self.assertEqual(self.doors, DOORS, 'Can content of friends get on from there? Then add it to DOORS')

    def test_the_sharing_lab_looks_into_every_place(self):
        """Its look at what is left on the disk must know each place of the friend code."""
        probe = (ROOT / 'macos/Sources/Moments/Sharing/SharingLabChapterProbe.swift').read_text()
        for owner in ('MyWriting', 'FriendJournal', 'FriendRequestNotes'):
            self.assertIn(f'{owner}.root(besideLibrary: library.folder)', probe)
        for owner in ('FriendCoverFiles', 'FriendPictureFiles'):
            self.assertIn(f'{owner}.root(caches)', probe)

    def test_the_check_notices(self):
        page = 'struct FriendPage { let model: FriendReadingModel }\n'
        path = 'Sources/Moments/FriendChapters/FriendPage.swift'
        self.assertEqual(look([(path, page)]), ({}, {}))
        for line, way in (
            ('try data.write(to: file)', 'file'), ('let u = URL.temporaryDirectory', 'folder'), ('UserDefaults.standard.set(a, forKey: b)', 'defaults'),
            ('context.insert(Memory(id: a))', 'library'), ('try await database.save(record)', 'cloud save'), ('URLSession.shared', 'network'),
            ('MomentsLog.error(.sharing, "a", error: e)', 'log'), ('UIPasteboard.general.string = text', 'clipboard'),
            ('ShareLink(item: text)', 'to other apps'), ('let c = UNMutableNotificationContent()', 'system'), ('.userActivity("a") { _ in }', 'system'),
            ('PHPhotoLibrary.shared().performChanges {}', 'Photos'), ('AIService.shared.ask(text)', 'AI'), ('VNDetectFaceRectanglesRequest()', 'faces'),
            ('.navigationTitle(model.title)', 'window title'),
        ):
            self.assertIn(way, look([(path, page + line)])[0].get(path, set()), line)
        self.assertEqual(look([(path, page + '// UserDefaults')]), ({}, {}), 'A comment is no way out')
        other = 'Sources/Moments/Memories/MemoryBook.swift'
        self.assertEqual(look([(other, 'let title = FriendChaptersHost.shared.reading?.title')])[1], {other: {'FriendChaptersHost'}})


if __name__ == '__main__':
    unittest.main()
