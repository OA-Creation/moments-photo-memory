"""Chapters with friends: every way their content could take out of the app is listed here.

Two tables. `WAYS` names what code can do to put something on the disk, on a server, into another app or
onto the screen of the system; `USED` says which file that touches chapters with friends does which of
these, and why that is all right. `DOORS` lists the files outside the friend code that get at it at all,
with what they ask it for. `HELPERS` are the types of the rest of the app that friend code uses, since a
helper may write or send, too. Something new in any of them fails until somebody has looked at it and
written it down here. What this can't see: a door that passes content on under a name of its own, such as
`let page = FriendChaptersHost.shared.reading` and a line later `page?.title`. Tests with marked content: `FriendWaysOutTests` in MomentsCore and in the app.
"""
import re
import unittest
from pathlib import Path

from test_sync_engine_calls import _code_only

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ('macos/Sources', 'macos/MomentsCore/Sources')
FRIEND_CODE = re.compile(r'(^|/)(Friend|MyWriting|MyWords)[^/]*\.swift$|/FriendChapters/|/MomentsCore/Friends/|ChapterPictureCopies\.swift$')
FRIEND_NAME = re.compile(r'\b(?:Friend[A-Z]\w*|MyWriting\w*|MyWords\w*|friend(?:Reading|Chapter|Library|Account|Link)\w*)\b(?:\??\.\w+)*')

WAYS = {
    'file': r'\.write\(to|createFile\(|createDirectory\(|\bcopyItem\(|\bmoveItem\(|FileHandle\(|replaceItem|CGImageDestination|disk\.write',
    'folder': r'temporaryDirectory|cachesDirectory|CachesDirectory|applicationSupportDirectory|documentDirectory|documentsDirectory|libraryDirectory'
              r'|homeDirectory|NSHomeDirectory|NSTemporaryDirectory'
              r'|desktopDirectory|downloadsDirectory'
              r'|containerURL|storageURL|StorageURL|appDataFolder|defaultStoreFolder|besideLibrary',
    'defaults': r'UserDefaults|AppStorage|SceneStorage|NSUbiquitousKeyValueStore|LocalDecision|\.store\.set\(',
    'library': r'\.insert\(\s*(?:Memory|Comment|Trip|MediaItem|CollectionMemory|PhotoNote|Person)\(|[cC]ontext\.save\(|modelContext|mainContext|ModelContext\(',
    'cloud save': r'CKModifyRecords|\.modifyRecords\(|[dD]atabase(?:\(of: \w+\))?\.(?:save|modify|delete)\w*\(|modifyRecordZones'
                  r'|deleteRecordZone|CKSyncEngine|encryptedValues',
    'network': r'URLSession|URLRequest|DirectSession|NWConnection|WKWebView',
    'AI': r'\bAIService|\bAIProvider|NoteOrganizer|LanguageModelSession|FilmRelay|DiagnosticsUpload|DiagnosticsReport',
    'log': r'MomentsLog|\bprint\(|\bNSLog\(|\bos_log|\bLogger\(|OSSignposter|debugPrint|\bdump\(',
    'clipboard': r'Pasteboard|\.copyable\(',
    'to other apps': r'ShareLink|fileExporter|fileMover|UIActivityViewController|NSSharingService|onDrag\b|\.draggable\(|Transferable|NSItemProvider'
                     r'|NSWorkspace|openURL|UIApplication\.shared\.open\(|NSSavePanel|UIPrint|NSPrint|\.printing',
    'system': r'NSUserActivity|userActivity|CSSearchable|CoreSpotlight|AppIntent|AppEntity|\bUN[A-Z]\w+|WidgetCenter'
              r'|WidgetSnapshot|ActivityKit|MPNowPlaying|IndexedEntity',
    'Photos': r'PHPhotoLibrary|PHAsset|performChanges|UIImageWriteToSavedPhotos',
    'faces': r'\bVN[A-Z]\w+|FaceIndex|FaceEmbedding|SFace',
    'window title': r'navigationTitle\(\s*(?:Text\(\s*)?(?:verbatim:\s*)?[a-z]|[wW]indow\??\.(?:title|subtitle)\b|navigationSubtitle',
}
DEMO = 'made-up chapters, debug builds only'
TITLE = 'a heading on the iPhone, which has no window titles'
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
    S + 'FriendSavedPictures.swift': {
        'folder': 'the IDs of photos it saved, beside the list of the same kind for the partner',
        'defaults': 'the iCloud ID of a photo the person saved themselves; no chapter, no person'},
    'Sources/Moments/FriendChapters/FriendAddSheet.swift': {'defaults': 'reads the own name'},
    'Sources/Moments/FriendChapters/FriendStartPages.swift': {'defaults': 'reads the own name'},
    'Sources/MomentsPhone/FriendChapters/FriendAddSheet.swift': {'defaults': 'reads the own name', 'window title': TITLE},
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
    'Sources/MomentsPhone/FriendChapters/FriendJoinSheet.swift': {'window title': TITLE},
    'Sources/MomentsPhone/FriendChapters/FriendWriteSheet.swift': {'window title': TITLE},
    'Sources/MomentsPhone/FriendChapters/FriendBringSheet.swift': {'window title': TITLE},
    'Sources/MomentsPhone/FriendChapters/FriendMyWordsSheet.swift': {'window title': TITLE},
    S + 'FriendChaptersDemo.swift': {'file': DEMO, 'folder': DEMO},
    S + 'FriendMyWordsDemo.swift': {'file': DEMO},
    S + 'FriendWritingDemo.swift': {'folder': DEMO},
}
A, P = 'Sources/Moments/', 'Sources/MomentsPhone/'
DOORS = {
    # Pages: they only show it.
    'Sources/Moments/Timeline/TripsScreen.swift': {
        'FriendChapterReadView', 'FriendChaptersHost.shared.isShown', 'FriendChaptersHost.shared.reading',
        'FriendChaptersShelfSection', 'FriendReadingModel', 'FriendStartButton', 'FriendStarting.shared.isOffered',
        'friendChaptersJoining', 'friendReading'},
    'Sources/MomentsPhone/Chapters/ChaptersPage.swift': {
        'FriendChaptersHost.shared.isShown', 'FriendChaptersSection', 'friendChaptersJoining'},
    'Sources/MomentsPhone/Welcome/WelcomePage.swift': {
        'FriendChaptersHost.shared.isShown', 'FriendChaptersSection'},
    'Sources/MomentsPhone/App/PhoneRootView.swift': {
        'FriendChapterCardRow.zoomID', 'FriendChapterLink', 'FriendChapterReadPage', 'FriendChaptersHost.shared.openedLink',
        'friendChapter', 'friendLibrary'},
    # Only whether, or which, chapter is open; in memory. `MomentsApp` asks it for the menus, and hands over the link that
    # the app was opened with.
    'Sources/MomentsPhone/App/PhoneRouter.swift': {
        'FriendChapterZone', 'FriendChaptersHost.shared.reading', 'friendChapter'},
    'Sources/Moments/SelectionModel.swift': {
        'FriendChaptersHost.shared.reading'},
    'Sources/Moments/Views.swift': {
        'FriendChaptersHost.shared.reading'},
    'Sources/Moments/MomentsApp.swift': {
        'FriendChapterLink', 'FriendChaptersDemo.startIfAsked', 'FriendChaptersHost.shared.attach',
        'FriendChaptersHost.shared.openedLink', 'FriendChaptersHost.shared.reading?.card.zone.zoneName',
        'FriendStartDemo.startIfAsked'},
    'Sources/MomentsPhone/App/PhoneSession.swift': {
        'FriendChaptersDemo.startIfAsked', 'FriendChaptersHost.shared.attach', 'friendAccountSettled'},
    # Who is signed in, the link, and reading the own zones for `FriendWordsOffer`. The zones of friends are refused.
    'Sources/Moments/Sharing/SharingController.swift': {
        'FriendChapterFlag.isEnabled', 'FriendChapterLink', 'FriendLinkCloudKit.meaning', 'FriendLinkMeaning',
        'FriendWordsRead', 'FriendWordsRead.Zone', 'friendAccount', 'friendAccountSettled', 'friendChapter'},
    'Sources/Moments/Sharing/CloudSyncEngine+FriendWords.swift': {
        'FriendWordsRead.Answer', 'FriendWordsRead.Zone'},
    'Sources/Moments/Sharing/CloudSyncEngine+FriendZones.swift': {
        'FriendChapterFlag.isEnabled'},
    'Sources/Moments/Sharing/CloudSyncZoneRegistration.swift': {
        'FriendChapterZone.classify'},
    'MomentsCore/Sources/MomentsCore/Sync/CircleZoneDiscovery.swift': {
        'FriendChapterZone.classify', 'friendChapter'},
    # Debug builds: searches these places for what should be gone.
    'Sources/Moments/Sharing/SharingLabChapterProbe.swift': {
        'FriendCoverFiles.root', 'FriendJournal.root', 'FriendPictureFiles.root', 'FriendRequestNotes.root', 'MyWriting.root'},
    # The mark of a saved photo goes between this person's own devices.
    'Sources/Moments/Sharing/SyncModelApplying.swift': {
        'FriendSavedPictures.entryValue', 'FriendSavedPictures.isKey'},
    'Sources/Moments/Sharing/SyncModelCoding.swift': {
        'FriendSavedPictures.entryValue', 'FriendSavedPictures.isKey'},
}
DECLARED = re.compile(r'\b(?:class|struct|enum|actor|protocol|typealias)\s+([A-Z]\w+)')
# Names that Swift or Apple have, too, and generic parameters.
COMMON = set('Code Configuration Context Coordinator Environment Group Host Label Observation Participant Rect Result Section Share Size Source '
             'Token Value'.split())
HELPERS = set('''
    ChapterCardButtonStyle ChapterReadCoverMetrics ChapterReadWindowMetrics CoverCrop CoverFocus FlowLayout Motion PhoneActionButton PhoneGlassButton
    PhoneMediaViewerGesturePolicy PhoneMetrics PhoneNativeZoomScrollView PhoneNavigationSheet PhoneRadius PhoneRecapThumbnail PhoneSheetPage
    PhoneStampFlowLayout PhoneZoomingScrollView PhotoZoomController PhotoZoomState PhotoZoomView ThumbnailView WaitingIndicator PhoneRouter
    AuthorNames ChapterCoverStore ChapterDays ChapterDisplayTitleResolver ChapterTitleTarget CollectionMemory Comment MediaItem Memory MomentsAccount
    OriginalMediaBookmark PhotoKitAssetSource PhotoNote PhotoNoteDay PhotoNoteUndoRecord RecentlyDeleted SourceNotes TextChange Trip
    TripAssignmentLocks TripCoverChoice DemoSeeder CrossSourceDuplicateMatcher ImageDecoding MediaMetadataReader MemoryBookImages PerceptualHash
    SharedPreview FilmHash InvitationPage MomentsPersistence TestDataIsolationGuard LibraryDecisions LocalDecision PartnerPhotosWriteGuard
    CloudKitRecordCoding LiveCircleSharingCloud SharingController SyncAssetRef SyncCoordinator SyncDatabaseScope SyncModelCoding SyncRecordKey
    SyncStateStore SyncValue ZoneDirectRead
'''.split())  # Views and measures; what is read from the own library; pictures, hashes, links; where things lie; iCloud.

def ways(source):
    code = _code_only(source)
    return {name for name, pattern in WAYS.items() if re.search(pattern, code)}


def swift(root=ROOT):
    for folder in SOURCES:
        for path in sorted((root / folder).rglob('*.swift')):
            yield str(path.relative_to(root / 'macos')), path.read_text(encoding='utf-8')


def look(files):
    """(ways by friend file, what each door asks for)"""
    used, doors = {}, {}
    for path, source in files:
        names = set(FRIEND_NAME.findall(_code_only(source)))
        is_own = is_friend_code(path)
        if not is_own and names:
            doors[path] = names
        if is_own and ways(source):
            used[path] = ways(source)
    return used, doors


def is_friend_code(path):
    # `CloudSyncEngine+Friend…` belongs to the library's sync.
    return bool(FRIEND_CODE.search(path)) and '+' not in path


def helpers(files):
    """Types that only the rest of the app declares and friend code names."""
    inside, outside, named = set(), set(), set()
    for path, source in files:
        code = _code_only(source)
        is_own = is_friend_code(path)
        (inside if is_own else outside).update(DECLARED.findall(code))
        if is_own:
            named.update(re.findall(r'\b[A-Z]\w+', code))
    return {name for name in named & (outside - inside) if not name.startswith('Paper')} - COMMON


class FriendWaysOutTests(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.files = list(swift())
        cls.used, cls.doors = look(cls.files)

    def test_every_way_out_of_the_friend_code_is_known(self):
        known = {path: set(reasons) for path, reasons in USED.items()}
        self.assertEqual(self.used, known, 'What does it take out, who sees it, and what clears it away? Then add it to USED with the reason')

    def test_only_these_files_get_at_friend_content(self):
        self.assertEqual(self.doors, DOORS, 'Can content of friends get on from there? Then add it to DOORS')

    def test_friend_code_uses_only_these_helpers(self):
        self.assertEqual(helpers(self.files), HELPERS, 'Does it keep, send or log what it is given? If not, add it to HELPERS')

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
            ('.navigationTitle(model.title)', 'window title'), ('.navigationTitle(Text(model.title))', 'window title'),
            ('NSApp.mainWindow?.title = text', 'window title'), ('UNNotificationRequest(a)', 'system'), ('try await database.save(item)', 'cloud save'),
            ('UIApplication.shared.open(url)', 'to other apps'), ('let u = URL.homeDirectory', 'folder'),
        ):
            self.assertIn(way, look([(path, page + line)])[0].get(path, set()), line)
        self.assertEqual(look([(path, page + '// UserDefaults')]), ({}, {}), 'A comment is no way out')
        other = 'Sources/Moments/Memories/MemoryBook.swift'
        asks = 'FriendChaptersHost.shared.reading?.title'
        self.assertEqual(look([(other, f'let title = {asks}')])[1], {other: {asks}})
        index = ('Sources/Moments/Library/SpotlightIndex.swift', 'final class SpotlightIndex {}')
        self.assertEqual(helpers([index, (path, page + 'SpotlightIndex.shared.add(title)')]), {'SpotlightIndex'})


if __name__ == '__main__':
    unittest.main()
