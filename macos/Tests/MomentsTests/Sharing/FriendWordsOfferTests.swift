import CloudKit
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// The library's side of "your own words may come along": what is read right
/// before, and what of it is offered. The rules themselves are in
/// `FriendWordsReadTests` and `FriendChapterWordsTests` (MomentsCore).
@MainActor
final class FriendWordsOfferTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var container: ModelContainer!
    private var context: ModelContext { container.mainContext }
    private var photo: MediaItem!
    private var memory: Memory!
    private var folder: URL!

    override func setUp() async throws {
        try makeLibrary()
        folder = FileManager.default.temporaryDirectory
            .appending(path: "FriendWordsOfferTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func makeLibrary() throws {
        container = try MomentsPersistence.makeContainer(inMemory: true)
        let trip = Trip(id: "chapter", name: "Synthetic", updatedAt: t0)
        photo = MediaItem(id: "photo", captureDate: t0, width: 100, height: 100, title: "", trip: trip, updatedAt: t0)
        photo.ownerAccountID = MomentsAccount.localID
        memory = Memory(id: "words", text: "mine", authorAccountID: MomentsAccount.localID,
                        createdAt: t0, updatedAt: t0, mediaID: "photo")
        context.insert(trip)
        context.insert(photo)
        context.insert(memory)
        context.insert(Memory(id: "partner", text: "theirs", author: .partner, authorAccountID: "_partner",
                              createdAt: t0, updatedAt: t0, mediaID: "photo"))
        context.insert(Comment(id: "comment", memoryID: "words", text: "a comment",
                               createdAt: t0.addingTimeInterval(1), updatedAt: t0))
        context.insert(CollectionMemory(id: "about", scope: .trip, scopeKey: "chapter", text: "about it", createdAt: t0))
        context.insert(CollectionMemory(id: "other", scope: .trip, scopeKey: "other", text: "elsewhere", createdAt: t0))
        try context.save()
    }

    override func tearDown() async throws {
        memory = nil
        photo = nil
        container = nil
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: The offer

    private func offer(
        history: FriendChapterWords.AccountHistory = .yes,
        read: @escaping @MainActor (Set<SyncRecordKey>) async -> FriendWordsRead?
    ) -> FriendWordsOffer {
        FriendWordsOffer(container: container, chapterID: "chapter", photoIDs: ["photo"], history: { history }, read: read)
    }

    /// iCloud has everything as the library had it at the start.
    private static func clear(
        _ keys: Set<SyncRecordKey>, texts: [String: String] = [:], except: [SyncRecordKey: FriendWordsRead.Answer] = [:]
    ) -> FriendWordsRead {
        var records: [SyncRecordKey: FriendWordsRead.Answer] = [:]
        for key in keys { records[key] = except[key] ?? .same }
        let words = ["words": "mine", "partner": "theirs", "comment": "a comment", "about": "about it"].merging(texts) { $1 }
        var known: [SyncRecordKey: String] = [:]
        for key in keys { known[key] = words[key.id] }
        return FriendWordsRead(zones: [.init(isOwn: true, isComplete: true, records: records, texts: known)], isSharing: false)
    }

    private func texts(_ words: FriendChapterWords?) -> [String]? {
        words.map { $0.photos.flatMap(\.words).map(\.text) + $0.chapter.map(\.text) }
    }

    func testOnlyOnesOwnWordsOfThisChapter() async throws {
        let words = await offer { Self.clear($0) }.make()
        XCTAssertEqual(texts(words), ["mine", "a comment", "about it"])
        let reasons = try XCTUnwrap(words).omissions
        XCTAssertEqual(reasons.map(\.id), ["partner"])
        XCTAssertEqual(reasons.map(\.reason), [.notOwn])
    }

    /// The partner's photo may stand in the chapter that the words go to.
    func testWordsUnderThePartnersPhotoAreOfferedOnlyForBringing() async throws {
        photo.ownerAccountID = "_partner"
        try context.save()
        let ordinary = await offer { Self.clear($0) }.make()
        XCTAssertEqual(texts(ordinary), ["about it"])
        var bringing: FriendWordsOffer = offer { Self.clear($0) }
        bringing.isBringing = true
        let words = await bringing.make()
        XCTAssertEqual(texts(words), ["mine", "a comment", "about it"])
        XCTAssertEqual(words?.photos.map(\.photo.isOwn), [false])
    }

    func testWithoutACompleteReadNothingIsOffered() async {
        let none = await offer { _ in nil }.make()
        XCTAssertNil(none)
        let half = await offer { _ in FriendWordsRead(zones: [.init(isOwn: true, isComplete: false)], isSharing: false) }.make()
        XCTAssertNil(half)
    }

    func testALibraryOfSomebodyElseOffersNothing() async {
        for history in [FriendChapterWords.AccountHistory.no, .unknown] {
            let words = await offer(history: history) { Self.clear($0) }.make()
            XCTAssertEqual(texts(words), [])
        }
    }

    func testOnlyWhatICloudHasTheSameIsOffered() async {
        for (answer, reason) in [
            (FriendWordsRead.Answer.changed, FriendChapterWords.Reason.unresolved), (.gone, .pendingDeletion), (.unread, .unread)
        ] {
            let words = await offer { Self.clear($0, except: [SyncRecordKey(.memory, "words"): answer]) }.make()
            XCTAssertEqual(texts(words), ["about it"], "Nor the comment on it")
            XCTAssertEqual(words?.omissions.first { $0.id == "words" }?.reason, reason)
        }
        let photoGone = await offer { Self.clear($0, except: [SyncRecordKey(.mediaItem, "photo"): .changed]) }.make()
        XCTAssertEqual(texts(photoGone), ["about it"])
    }

    /// Each change happens while iCloud is asked the second time.
    func testAnyChangeBeforeSendingCallsTheOfferOff() async throws {
        let changes: [(String, @MainActor () -> Void)] = [
            ("rewritten", { [self] in memory.text = "mine, but different" }),
            ("sealed", { [self] in memory.sealedUntilBothWritten = true }),
            ("photo deleted", { [self] in photo.deletedAt = t0 }),
            ("a new one", { [self] in context.insert(Memory(
                id: "new", text: "later", authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0, mediaID: "photo"
            )) }),
            ("deleted", { [self] in
                context.delete(memory)
                memory = Memory(id: "words", text: "mine") // not in the library; the old one is gone
            })
        ]
        for (name, change) in changes {
            try makeLibrary()
            let first = await offer { Self.clear($0) }.make()
            let shown = try XCTUnwrap(first)
            let unchanged = await offer { Self.clear($0) }.isStill(shown)
            XCTAssertTrue(unchanged, name)
            var isDone = false
            let still = await offer { keys in
                if !isDone { isDone = true; change(); try? self.context.save() }
                return Self.clear(keys, texts: ["words": self.memory.text, "new": "later"])
            }.isStill(shown)
            XCTAssertFalse(still, name)
        }
    }

    func testTheReadFailingBeforeSendingCallsTheOfferOff() async throws {
        let first = await offer { Self.clear($0) }.make()
        let shown = try XCTUnwrap(first)
        let failed = await offer { _ in nil }.isStill(shown)
        XCTAssertFalse(failed)
        let foreign = await offer(history: .no) { Self.clear($0) }.isStill(shown)
        XCTAssertFalse(foreign)
    }

    /// Autosave wrote it, but the sync has not queued it yet.
    func testWordsTheSyncHasNotSeenAreNotOffered() async throws {
        memory.text = "mine, half a sen"
        try context.save()
        let words = await offer { Self.clear($0) }.make()
        XCTAssertEqual(texts(words), ["about it"])
        XCTAssertEqual(words?.omissions.first { $0.id == "words" }?.reason, .unresolved)
    }

    /// Typed a moment ago and not saved: a read of the file would miss it.
    func testUnsavedWordsStopTheOffer() async {
        memory.text = "still typing"
        let words = await offer { Self.clear($0) }.make()
        XCTAssertNil(words)
    }

    func testAICouldHaveWrittenIt() async throws {
        let note = PhotoNote(id: "note", mediaID: "photo", text: "what I typed", createdAt: t0)
        context.insert(note)
        try context.save()
        XCTAssertNil(FriendWordsOffer.writing(of: memory, notes: [note], all: [note]), "Nobody knows")
        note.text = "mine"
        XCTAssertEqual(FriendWordsOffer.writing(of: memory, notes: [note], all: [note]), .personal)
        note.undoRecord.memories = [.init(recordID: "words", previousText: nil, created: true, writtenText: "mine")]
        XCTAssertEqual(FriendWordsOffer.writing(of: memory, notes: [note], all: [note]), .generated)
        try context.save()
        let words = await offer { Self.clear($0) }.make()
        XCTAssertEqual(texts(words), ["about it"])
        let text = CollectionMemory(id: "ai", scope: .trip, scopeKey: "chapter", text: "mine", createdAt: t0, sourceNoteID: "note")
        XCTAssertEqual(FriendWordsOffer.writing(of: text, notes: [note], all: [note]), .personal)
        note.undoRecord.collectionMemoryIDs = ["ai"]
        XCTAssertEqual(FriendWordsOffer.writing(of: text, notes: [note], all: [note]), .generated)
        XCTAssertNil(FriendWordsOffer.writing(of: text, notes: [], all: []))
    }

    // MARK: The read

    private let zone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let key = SyncRecordKey(.trip, "chapter")
    private let nameKey = Data(repeating: 0x33, count: 32)
    private var tripRecord: String { OwnZoneRecordName.make(type: .trip, wireID: "chapter", key: nameKey) }

    private func tagged(_ tag: String, _ name: String) throws -> CKRecord {
        let base = CKRecord(recordType: "OwnTrip", recordID: CKRecord.ID(recordName: name, zoneID: zone))
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        base.encodeSystemFields(with: archiver)
        archiver.encode(tag, forKey: "ETag")
        archiver.finishEncoding()
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
        unarchiver.requiresSecureCoding = true
        return try XCTUnwrap(CKRecord(coder: unarchiver))
    }

    /// An engine that has read its zone to the end and knows the chapter at "one".
    private func engine(_ fake: FakeCloudSyncBackend) async throws -> CloudSyncEngine {
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: zone, stateFolder: folder.appending(path: UUID().uuidString), recordNameKey: nameKey)],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), scaleEnabled: { true }
        )
        await engine.testAttachFakeSyncBackend(fake)
        await engine.testConfigureDirectRead(now: { Date.now }, handler: nil)
        await engine.start()
        let store = await engine.testStateStore(for: .own)
        let record = SyncRecord(type: .trip, id: "chapter", fields: ["name": .string("Synthetic"), "updatedAt": .date(t0)])
        try XCTUnwrap(store).setBase(record, recordName: tripRecord, systemFields: nil, recordChangeTag: "one")
        await engine.testMarkZoneComplete(for: .own)
        return engine
    }

    func testTheReadComparesWithICloud() async throws {
        let cases: [(CKRecord?, FriendWordsRead.Answer)] = [
            (try tagged("one", tripRecord), .same), (try tagged("two", tripRecord), .changed), (nil, .gone)
        ]
        for (record, expected) in cases {
            let engine = try await engine(FakeCloudSyncBackend(initialZones: [zone], initialRecords: record.map { [$0] } ?? []))
            let zones = await engine.readForFriendWords([key]) { _ in .init() }
            XCTAssertEqual(zones.count, 1)
            XCTAssertEqual(zones.first?.isComplete, true)
            XCTAssertEqual(zones.first?.isOwn, true)
            XCTAssertEqual(zones.first?.records, [key: expected])
        }
        let fake = FakeCloudSyncBackend(initialZones: [zone], initialRecords: [try tagged("one", tripRecord)])
        fake.omitPointReads(true)
        let silent = try await engine(fake)
        let zones = await silent.readForFriendWords([key]) { _ in .init() }
        XCTAssertEqual(zones.first?.records, [key: .unread], "No answer isn't a yes")
    }

    func testNewsLeavesTheReadIncomplete() async throws {
        let known = try tagged("one", tripRecord), changed = try tagged("two", tripRecord)
        let unknown = try tagged("one", OwnZoneRecordName.make(type: .trip, wireID: "unheard", key: nameKey))
        let cases: [(String, CloudSyncEngine.ZoneNews?, Bool)] = [
            ("nothing", .init(), true),
            ("known already", .init(modifications: [known]), true),
            ("changed", .init(modifications: [changed]), false),
            ("never seen", .init(modifications: [unknown]), false),
            ("deleted", .init(deletions: [(known.recordID, "OwnTrip")]), false),
            ("deleted, never seen", .init(deletions: [(unknown.recordID, "OwnTrip")]), true),
            ("one could not be read", .init(missed: true), false),
            ("no token", nil, false)
        ]
        for (label, news, expected) in cases {
            let engine = try await engine(FakeCloudSyncBackend(initialZones: [zone], initialRecords: [known]))
            let zones = await engine.readForFriendWords([key]) { _ in news }
            XCTAssertEqual(zones.first?.isComplete, expected, label)
        }
    }

    /// Before the shared zone ends, the library takes in what it lacks, also
    /// what an earlier read went past.
    func testTheWholeSharedZoneIsHereBeforeItEnds() async throws {
        let shared = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner")
        for (label, isReadable, news, expected) in [
            ("taken in", true, CloudSyncEngine.ZoneNews(), true), ("unreadable", false, .init(), false), ("news", true, .init(missed: true), false)
        ] {
            let library = try MomentsPersistence.makeContainer(inMemory: true)
            let record = SyncRecord(type: .trip, id: label, fields: [
                "id": .string(label), "name": .string("Synthetic"), "startDate": .date(t0), "endDate": .date(t0),
                "updatedAt": .date(t0), "updatedBy": .string("_synthetic-partner"), SyncSchema.formatField: .int(1)
            ])
            let theirs: CKRecord = CloudKitRecordCoding.ckRecord(
                from: record, recordName: SyncRecordName.make(type: .trip, id: label), zoneID: shared, systemFields: nil, assetFile: { _ in nil }
            )
            let fake = FakeCloudSyncBackend(initialZones: [shared], initialRecords: [theirs])
            if !isReadable { fake.omitPointReads(true) }
            let engine = try CloudSyncEngine.makeForTesting(
                container: library, scope: .privateDatabase,
                zones: [.init(space: .shared, zoneID: shared, stateFolder: folder.appending(path: UUID().uuidString))],
                accounts: accounts, previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), scaleEnabled: { true }
            )
            await engine.testAttachFakeSyncBackend(fake)
            await engine.testConfigureDirectRead(now: { Date.now }, handler: nil)
            await engine.start()
            await engine.testMarkZoneComplete(for: .shared)
            let holds: Bool = await engine.holdsTheWholeSharedZone { _ in news }
            XCTAssertEqual(holds, expected, label)
            XCTAssertEqual(try ModelContext(library).fetch(FetchDescriptor<Trip>()).count, isReadable ? 1 : 0, label)
        }
    }

    func testAFailedReadIsNotComplete() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [zone], initialRecords: [try tagged("one", tripRecord)])
        let engine = try await engine(fake)
        let offline = await engine.readForFriendWords([key]) { _ in throw CKError(.networkFailure) }
        XCTAssertEqual(offline.map(\.isComplete), [false])
        fake.pointReadHook.withLock { $0 = { throw CKError(.networkFailure) } }
        let refused = await engine.readForFriendWords([key]) { _ in .init() }
        XCTAssertEqual(refused.map(\.isComplete), [false])
    }
}
