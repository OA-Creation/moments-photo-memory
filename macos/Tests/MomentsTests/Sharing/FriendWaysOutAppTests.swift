import CloudKit
import ImageIO
@testable import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// A made-up library full of marks goes through all that lies between it and
/// iCloud, and the marks are looked for in the finished records and their
/// files. The rest of the ways out: `FriendWaysOutTests` in MomentsCore and
/// `tests/test_friend_ways_out.py`.
@MainActor
final class FriendWaysOutAppTests: XCTestCase {
    private let taken = Date(timeIntervalSince1970: 1_777_912_200)
    private var folder: URL!
    private var container: ModelContainer!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "FriendWaysOutAppTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        container = nil
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: The own library, on its way to friends

    /// Keeps what CloudKit would get. Nothing is sent.
    @MainActor
    private final class Cloud: FriendChapterSource, FriendChapterSink {
        let zone: FriendChapterZone, me: String, pictures: FriendStepPictures
        private(set) var records: [CKRecord] = []
        /// By the name of the record: the files are gone after the step.
        private(set) var files: [String: Data] = [:]

        init(zone: FriendChapterZone, me: String, pictures: FriendStepPictures) {
            self.zone = zone
            self.me = me
            self.pictures = pictures
        }

        func account() async throws -> String { me }

        func page(after token: Int?, withPictures: Bool, check: () throws -> Void) async throws -> FriendReadPage<Int> {
            let name = FriendRecordName.writer(account: me, zoneName: zone.zoneName)
            let record = CKRecord(recordType: "Trip", recordID: CKRecord.ID(recordName: name, zoneID: zone.cloudID))
            let stored = FriendStoredRecord(
                type: "Trip", name: name, creator: me, modifier: me, created: Date(), fields: ["name": .string(FriendWriting.admitted().stored)]
            )
            return FriendReadPage(
                items: [.init(record: stored, systemFields: CloudKitRecordCoding.encodeSystemFields(record))], deleted: [], members: nil, token: 1, moreComing: false
            )
        }

        func request(_ saves: [FriendSave], deleting names: [String]) throws -> [CKRecord] {
            FriendRequestCheck.check(saves)
            let pictures: FriendStepPictures = pictures
            return try FriendChapterCloudSink.records(saves, in: zone.cloudID, account: me, pictureFile: { pictures.file(for: $0) })
        }

        func send(_ request: [CKRecord]) async -> FriendAnswer {
            records += request
            for record in request {
                guard let asset = record["preview"] as? CKAsset, let file = asset.fileURL else { continue }
                files[record.recordID.recordName] = try? Data(contentsOf: file)
            }
            let saved: [(String, FriendAnswer.Record)] = request.map { ($0.recordID.recordName, .saved) }
            return FriendAnswer(records: Dictionary(uniqueKeysWithValues: saved), whole: nil)
        }
    }

    /// A picture with a place, a camera and words in its file.
    private func picture() throws -> URL {
        let space: CGColorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context: CGContext = try XCTUnwrap(CGContext(
            data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        let image: CGImage = try XCTUnwrap(context.makeImage())
        let properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 0.5, kCGImagePropertyGPSLatitudeRef: "N"] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "MARKcamera"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "MARKcomment"],
        ]
        let url: URL = folder.appending(path: "MARKfile.jpg")
        let target: CGImageDestination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        XCTAssertNotNil(try Data(contentsOf: url).range(of: Data("MARKcamera".utf8)), "The made-up file must hold what has to go")
        return url
    }

    private func makeLibrary() throws {
        container = try MomentsPersistence.makeContainer(inMemory: true)
        let context: ModelContext = container.mainContext
        let file: URL = try picture()
        let place = Place(id: "MARKplaceid", name: "MARKplace", latitude: 0.5, longitude: 0.5)
        let trip = Trip(id: "MARKchapter", name: "MARKchaptername", updatedAt: taken)
        let photo = MediaItem(
            id: "MARKphoto", captureDate: taken, latitude: 0.5, longitude: 0.5, width: 640, height: 480, title: "MARKtitle",
            place: place, trip: trip, updatedAt: taken, originalFileName: "MARKfile.jpg", localTimeZoneOffsetMinutes: 120
        )
        photo.originalBookmarkData = Data((OriginalMediaBookmark.pathFallbackPrefix + file.path).utf8)
        photo.ownerAccountID = MomentsAccount.localID
        context.insert(place)
        context.insert(trip)
        context.insert(photo)
        for (id, text, author) in [("a", "Ticked", MomentsAccount.localID), ("b", "MARKnotticked", MomentsAccount.localID), ("c", "MARKpartner", "_partner")] {
            context.insert(Memory(
                id: "MARK\(id)", text: text, author: author == "_partner" ? .partner : .me, authorAccountID: author, createdAt: taken, updatedAt: taken,
                mediaID: "MARKphoto"
            ))
        }
        try context.save()
    }

    /// Every name, value and file name in which a mark stands.
    private func marks(in records: [CKRecord]) throws -> [String] {
        var found: [String] = []
        for record in records {
            let name: String = record.recordID.recordName
            if name.contains("MARK") { found.append("\(record.recordType) name \(name)") }
            for key in record.allKeys() {
                let value: String
                if let asset = record[key] as? CKAsset {
                    value = try XCTUnwrap(asset.fileURL).lastPathComponent
                } else {
                    // Any other kind of value would have to be looked at first.
                    value = try XCTUnwrap(record[key] as? String, "\(record.recordType) \(key)")
                }
                if value.contains("MARK") { found.append("\(record.recordType) \(key) \(value)") }
            }
        }
        return found.sorted()
    }

    func testOnlyThePictureItsTimeAndTheTickedWordsReachFriends() async throws {
        try makeLibrary()
        let texts: [String: String] = ["MARKa": "Ticked", "MARKb": "MARKnotticked", "MARKc": "MARKpartner"]
        let words = FriendWordsOffer(container: container, chapterID: "MARKchapter", photoIDs: ["MARKphoto"], history: { .yes }) { (keys: Set<SyncRecordKey>) in
            let answers: [(SyncRecordKey, FriendWordsRead.Answer)] = keys.map { ($0, .same) }
            let known: [(SyncRecordKey, String)] = keys.compactMap { (key: SyncRecordKey) in texts[key.id].map { (key, $0) } }
            // The person shares with a partner, so both zones were read; the
            // partner's words are only in the shared one.
            let shared = FriendWordsRead.Zone(
                isOwn: false, isComplete: true, records: Dictionary(uniqueKeysWithValues: answers), texts: Dictionary(uniqueKeysWithValues: known)
            )
            var own = FriendWordsRead.Zone(isOwn: true, isComplete: true, records: shared.records, texts: shared.texts)
            for key in keys where key.id == "MARKc" {
                own.records[key] = nil
                own.texts[key] = nil
            }
            return FriendWordsRead(zones: [own, shared], isSharing: true)
        }
        let made: FriendChapterWords? = await words.make()
        let offer: FriendChapterWords = try XCTUnwrap(made)
        let offered: [String] = offer.photos.flatMap(\.words).map(\.text)
        XCTAssertEqual(Set(offered), ["Ticked", "MARKnotticked"])

        let copies = FriendStartCopies(container: container)
        _ = try await copies.prepare(["MARKphoto"], progress: { _ in })
        let zone: FriendChapterZone = try XCTUnwrap(FriendChapterZone(
            zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", zoneOwnerName: "_anna", database: .privateDatabase
        ))
        let pictures = FriendStepPictures(folder: folder.appending(path: "step", directoryHint: .isDirectory))
        /// What iCloud gets when the person ticked these.
        func sent(_ ticked: Set<String>, _ name: String) async throws -> Cloud {
            let cloud = Cloud(zone: zone, me: "_anna", pictures: pictures)
            let sender = FriendSender(
                zone: zone, account: "_anna", journal: FriendJournal(root: folder.appending(path: "journal-\(name)"), accountID: "_anna"),
                writing: MyWriting(root: folder.appending(path: "words-\(name)"), accountID: "_anna", memory: MyWritingMemory()), source: cloud, sink: cloud
            )
            let seen: FriendWholeChapter = try await sender.read()
            let outcome: FriendPostOutcome = try await pictures.lend(copies.made(of: ["MARKphoto"])) { (photos: [FriendStep.Photo]) async throws -> FriendPostOutcome in
                let step = FriendStep(photos: photos, offer: offer, ticked: ticked)
                return try await sender.send(step, seen: seen) { (offer: FriendChapterWords) async -> Bool in await copies.isStill(offer, of: words) }
            }
            XCTAssertEqual(outcome, .added(notThereNow: []), name)
            return cloud
        }
        // The same search finds words that weren't to go, once they go.
        let both: Cloud = try await sent(["MARKa", "MARKb"], "both")
        XCTAssertEqual(try marks(in: both.records), ["Memory text MARKnotticked"])

        let cloud: Cloud = try await sent(["MARKa"], "one")
        XCTAssertEqual(try marks(in: cloud.records), [])
        XCTAssertEqual(cloud.records.map(\.recordType).sorted(), ["Memory", "PreviewAsset", "Trip"])
        XCTAssertEqual(cloud.records.compactMap { $0["text"] as? String }, ["Ticked"])
        let photo: CKRecord = try XCTUnwrap(cloud.records.first { $0.recordType == "PreviewAsset" })
        XCTAssertTrue(photo.recordID.recordName.hasSuffix("_20260504T183000"), "The clock time at the place, no zone: \(photo.recordID.recordName)")
        let jpeg: Data = try XCTUnwrap(cloud.files[photo.recordID.recordName])
        for mark in ["MARK", "Exif", "http://ns.adobe.com"] { XCTAssertNil(jpeg.range(of: Data(mark.utf8)), mark) }
        let source: CGImageSource = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let found: [CFString: Any] = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        XCTAssertNil(found[kCGImagePropertyGPSDictionary])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "step").path), [], "The copy is gone")
    }

    // MARK: Chapters of friends, in a backup of the library

    func testABackupOfTheLibraryHoldsNothingOfChaptersWithFriends() throws {
        let library: URL = folder.appending(path: "Moments", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let location = LibraryLocation(storeURL: library.appending(path: "Moments.store"), correctionLogURL: library.appending(path: "trip-corrections.jsonl"))
        let store: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        store.mainContext.insert(Memory(text: "qxj7Known", authorAccountID: MomentsAccount.localID, mediaItem: nil))
        try store.mainContext.save()
        let zone: FriendChapterZone = try XCTUnwrap(FriendChapterZone(zoneOwnerName: "_starter"))
        let writing = MyWriting(root: MyWriting.root(besideLibrary: library), accountID: "_anna", memory: MyWritingMemory())
        try writing.keepDraft("qxj7Friends draft", id: "a", place: .init(chapterID: zone.zoneName))
        let journalRoot: URL = FriendJournal.root(besideLibrary: library)
        try FriendJournal(root: journalRoot, accountID: "_anna").begin(FriendAction(.enter, in: zone, person: "qxj7FriendsPerson"))

        let defaults: UserDefaults = try XCTUnwrap(temporaryDefaults("friend-ways-out-\(UUID().uuidString)"))
        let backup: URL = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        // None of them can be part of a name in the store itself, as "MARK"
        // is of its columns.
        func files(with mark: String, in folder: URL) throws -> [String] {
            try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { (path: String) -> Bool in
                (try? Data(contentsOf: folder.appending(path: path)))?.range(of: Data(mark.utf8)) != nil
            }.sorted()
        }
        for mark in ["qxj7Friends draft", "qxj7FriendsPerson", zone.zoneName] {
            XCTAssertNotEqual(try files(with: mark, in: folder), [], "\(mark) is on this Mac, so the search can find it")
            XCTAssertEqual(try files(with: mark, in: backup), [], mark)
        }
        XCTAssertNotEqual(try files(with: "qxj7Known", in: backup), [], "The backup holds the library")
        // Nor in Time Machine or the iPhone's backup.
        let account: URL = SyncStateStore.accountFolder(root: journalRoot, accountID: "_anna")
        XCTAssertEqual(try account.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    // MARK: Who is signed in

    /// The pictures of friends go only once iCloud said so for certain.
    func testOnlyACertainAnswerAboutTheAccountIsPassedOn() async throws {
        let library: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        container = library
        let root: URL = folder.appending(path: "sync", directoryHint: .isDirectory)
        let store = try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: "account-A"))
        let cases: [([SharingAccountAnswer], [String?])] = [
            ([.signedOut], [nil]), ([.signedIn("account-B")], ["account-B"]), ([.signedOut, .signedIn("account-A")], [nil, "account-A"]),
            ([.needsSignInAgain], []), ([.restricted], []), ([.couldNotTell(.offline)], [])
        ]
        for (answers, expected) in cases {
            let controller = SharingController(phonePushOnly: true)
            var told: [String?] = []
            controller.friendAccountSettled = { (id: String?) in
                told.append(id)
                let now: String? = controller.testCurrentAccountID
                XCTAssertTrue(now == nil || now == id, "It is over for the account before")
            }
            controller.testConfigureAccountSwitchState(
                container: library, accountID: "account-A", settingsStore: store, ownZoneKey: Data(repeating: 1, count: 32)
            )
            for answer in answers { await controller.testApplyAccountAnswer(answer, root: root) }
            XCTAssertEqual(told, expected, "\(answers)")
            controller.friendAccountSettled = nil
        }
    }

    /// On the Mac the library stays with its account: whoever else signs in
    /// has no friends' chapters here, and the earlier account's pictures go.
    func testAnotherAccountOnTheMacIsNobodyForFriends() async throws {
        let library: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        container = library
        library.mainContext.insert(Memory(text: "Mine", mediaID: "photo"))
        try library.mainContext.save()
        let root: URL = folder.appending(path: "sync", directoryHint: .isDirectory)
        let store = try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: "account-A"))
        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(container: library, accountID: "account-A", settingsStore: store)
        controller.testOnRebuildEngines = { (_: URL) in }
        controller.testRoleDiscoverySnapshot = { (account: String) in ShareRoleDiscovery.Snapshot(currentAccountID: account) }
        var told: [String?] = []
        controller.friendAccountSettled = { (id: String?) in
            told.append(id)
            let now: String? = controller.testCurrentAccountID
            XCTAssertTrue(now == nil || now == id, "It is over for the account before")
        }
        await controller.testApplyAccountAnswer(.signedOut, root: root)
        await controller.testApplyAccountAnswer(.signedIn("account-A"), root: root)
        await controller.testApplyAccountAnswer(.signedIn("account-B"), root: root)
        XCTAssertNotNil(controller.libraryOfAnother)
        XCTAssertEqual(told, [nil, "account-A", nil])
        controller.friendAccountSettled = nil
    }
}
