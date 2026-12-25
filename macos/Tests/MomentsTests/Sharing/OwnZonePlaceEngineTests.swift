import CloudKit
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// The app's side of "the own zone says where a photo is": when the shared
/// zone waits, what ends the wait, and that nothing waits for ever.
/// The rule itself is in `PhotoPlaceTests` (MomentsCore).
@MainActor
final class OwnZonePlaceEngineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownKey = Data(repeating: 0x33, count: 32)
    private let clock = OSAllocatedUnfairLock(initialState: Date.now)
    private var folder: URL!
    private var container: ModelContainer!
    private var memory: Memory!
    /// What was saved since the last pass. The app tells the engine; without
    /// it the engine goes by the library it read before.
    private var saved = SyncLocalChanges()

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "OwnZonePlaceEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        container = try MomentsPersistence.makeContainer(inMemory: true)
        let trip = Trip(id: "t-shared", name: "Shared", updatedAt: t0)
        let photo = MediaItem(id: "photo", captureDate: t0, width: 100, height: 100, title: "", trip: trip, updatedAt: t0)
        photo.ownerAccountID = MomentsAccount.localID
        memory = Memory(id: "words", text: "first", authorAccountID: MomentsAccount.localID,
                        createdAt: t0, updatedAt: t0, mediaID: "photo")
        let context = container.mainContext
        context.insert(trip)
        context.insert(photo)
        context.insert(memory)
        try context.save()
    }

    override func tearDown() async throws {
        memory = nil
        container = nil
        try? FileManager.default.removeItem(at: folder)
    }

    /// With a device list, as the app always has one.
    private func makeEngine(_ fake: FakeCloudSyncBackend, deviceID: String? = "dev-own-place", sharing: Bool = true, voices: URL? = nil) async throws -> CloudSyncEngine {
        var zones: [CloudSyncEngine.ZoneRegistration] = [
            .init(space: .own, zoneID: ownZone, stateFolder: folder.appending(path: "own"), recordNameKey: ownKey)
        ]
        if sharing { zones.insert(.init(space: .shared, zoneID: sharedZone, stateFolder: folder.appending(path: "shared")), at: 0) }
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: zones,
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")),
            voiceAudioRoot: voices, deviceID: deviceID, voiceMemoriesEnabled: { voices != nil })
        await engine.testJoinOwnPlaces()
        await engine.testAttachFakeSyncBackend(fake)
        let clock = self.clock
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        await engine.start()
        return engine
    }

    private func pass(_ engine: CloudSyncEngine) async {
        clock.withLock { $0 = $0.addingTimeInterval(20) }
        await reconcile(engine)
        _ = await engine.syncNow()
    }

    private func write(_ text: String, at seconds: TimeInterval) throws {
        memory.text = text
        memory.updatedAt = t0.addingTimeInterval(seconds)
        try container.mainContext.save()
        saved.saved.insert(memory.persistentModelID)
    }

    private func reconcile(_ engine: CloudSyncEngine) async {
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-shared"]), localChanges: saved)
        saved = SyncLocalChanges()
    }

    private func sharedWords(_ fake: FakeCloudSyncBackend, in zone: CKRecordZone.ID? = nil) -> [String] {
        fake.records(in: zone ?? sharedZone).filter { $0.recordType == "Memory" }.compactMap { $0["text"] as? String }
    }

    private func pendingShared(_ engine: CloudSyncEngine) async -> Int {
        await engine.status(for: .shared).pendingCount
    }

    /// A first share ends with everything sent, and nothing is left waiting.
    private func settledEngine(_ fake: FakeCloudSyncBackend, deviceID: String? = "dev-own-place") async throws -> CloudSyncEngine {
        let engine = try await makeEngine(fake, deviceID: deviceID)
        for _ in 0..<6 { await pass(engine) }
        let trace = await engine.testOwnPlaceTrace()
        XCTAssertEqual(sharedWords(fake), ["first"], trace)
        let left = await pendingShared(engine)
        XCTAssertEqual(left, 0, trace)
        return engine
    }

    /// A read of the whole zone counts, also where no device list is kept.
    func testReadsCountWithoutADeviceList() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await settledEngine(fake, deviceID: nil)
        await engine.stop()
    }

    /// A pass just after another may not read again yet. The words stay
    /// queued, the timer is set, and the next pass that reads sends them.
    func testWordsWaitForTheNextReadThenGo() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await settledEngine(fake)
        _ = await engine.syncNow(readZone: true)
        try write("later", at: 60)
        await reconcile(engine)
        _ = await engine.syncNow()
        XCTAssertEqual(sharedWords(fake), ["first"], "read less than fifteen seconds ago")
        let waiting = await engine.awaitsOwnZoneRead
        let timer = await engine.testOwnZoneReadIsScheduled()
        XCTAssertTrue(waiting)
        XCTAssertTrue(timer)

        await pass(engine)
        await pass(engine)
        XCTAssertEqual(sharedWords(fake), ["later"])
        let left = await pendingShared(engine)
        let stillTimed = await engine.testOwnZoneReadIsScheduled()
        XCTAssertEqual(left, 0)
        XCTAssertFalse(stillTimed)
        await engine.stop()
    }

    /// Words still being written wait for their box, in both zones. They do not
    /// count as not sent yet, and no pass is asked for on their account.
    func testWordsBeingWrittenWaitForTheirBoxAndCountAsNothingStuck() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await settledEngine(fake)
        let box = "engine test"
        defer { UnfinishedWords.shared.left(box) }
        UnfinishedWords.shared.willSave([SyncRecordKey(.memory, "words")], in: box)
        try write("unfin", at: 60)
        for _ in 0..<3 { await pass(engine) }
        XCTAssertEqual(sharedWords(fake), ["first"])
        let ownTexts: [String] = fake.records(in: ownZone).compactMap { $0["text"] as? String }
        XCTAssertFalse(ownTexts.contains("unfin"))
        let status = await engine.status(for: .shared)
        XCTAssertEqual(status.pendingCount, 0)
        XCTAssertEqual(status.beingWrittenCount, 1)
        XCTAssertTrue(status.pendingMemoryIDs.isEmpty)
        let waiting = await engine.awaitsOwnZoneRead
        let timer = await engine.testOwnZoneReadIsScheduled()
        XCTAssertFalse(waiting)
        XCTAssertFalse(timer)

        try write("unfinished no more", at: 70)
        UnfinishedWords.shared.left(box)
        for _ in 0..<3 { await pass(engine) }
        XCTAssertEqual(sharedWords(fake), ["unfinished no more"])
        await engine.stop()
    }

    /// While the own zone cannot be read nothing goes out, the timer asks for
    /// another pass each time, and the words go once it can.
    func testAZoneThatCannotBeReadHoldsWordsAndKeepsAsking() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await settledEngine(fake)
        let asked = OSAllocatedUnfairLock(initialState: 0)
        await engine.setTroubleRetryHandler { asked.withLock { $0 += 1 } }
        let clock = self.clock
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: { _, _ in CKError(.networkUnavailable) })
        try write("offline", at: 60)
        for round in 1...3 {
            await pass(engine)
            XCTAssertEqual(sharedWords(fake), ["first"])
            await engine.ownZoneReadIsDue()
            XCTAssertEqual(asked.withLock { $0 }, round)
        }
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        clock.withLock { $0 = $0.addingTimeInterval(900) }
        for _ in 0..<3 { await pass(engine) }
        XCTAssertEqual(sharedWords(fake), ["offline"])
        await engine.stop()
    }

    /// The own zone can be read, but iCloud is full: the words stay queued
    /// for that. The passes must come further and further apart, not every
    /// few seconds for as long as it is full.
    func testAReadThatDoesNotEmptyTheQueueDoesNotStartTheWaitsOver() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await settledEngine(fake)
        try write("no room", at: 60)
        await reconcile(engine)
        await engine.noteExternalStorageFull(CKError(.quotaExceeded))
        for round in 1...4 {
            await pass(engine)
            await engine.ownZoneReadIsDue()
            let tries = await engine.testOwnZoneReadTries()
            XCTAssertEqual(tries, round)
        }
        XCTAssertEqual(sharedWords(fake), ["first"])
        await engine.tryNow()
        for _ in 0..<3 { await pass(engine) }
        XCTAssertEqual(sharedWords(fake), ["no room"])
        let tries = await engine.testOwnZoneReadTries()
        XCTAssertEqual(tries, 0)
        await engine.stop()
    }

    /// iCloud answers every save with "busy". A send it refused whole must not
    /// start the waits over either; one it took does.
    func testARefusedSendDoesNotStartTheWaitsOver() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await settledEngine(fake)
        fake.saveError.withLock { $0 = CKError(.serviceUnavailable) }
        try write("busy", at: 60)
        await reconcile(engine)
        for round in 1...4 {
            await pass(engine)
            await engine.ownZoneReadIsDue()
            let tries = await engine.testOwnZoneReadTries()
            XCTAssertEqual(tries, round)
        }
        XCTAssertEqual(sharedWords(fake), ["first"])
        fake.saveError.withLock { $0 = nil }
        for _ in 0..<3 { await pass(engine) }
        XCTAssertEqual(sharedWords(fake), ["busy"])
        let tries = await engine.testOwnZoneReadTries()
        XCTAssertEqual(tries, 0)
        await engine.stop()
    }

    /// One record of the own zone could not be read, and it may be the move
    /// of a photo: nothing leaves on the strength of that listing. When it is
    /// known to be one photo's, only that photo waits.
    func testAListingThatMissedARecordDoesNotCountAsARead() async throws {
        let engine = try await settledEngine(FakeCloudSyncBackend(initialZones: [sharedZone, ownZone]))
        let found = await engine.testCoordinator(for: .own)
        let own = try XCTUnwrap(found)
        let before = own.completedReads
        await engine.testCompleteDirectReadTokenListing(for: .own, libraryMissing: 1, didApplyChanges: true)
        XCTAssertEqual(own.completedReads, before)
        let photo = SyncRecordKey(.mediaItem, "photo")
        await engine.testCompleteDirectReadTokenListing(for: .own, libraryMissing: 1, unreadPhotos: [photo], didApplyChanges: true)
        XCTAssertEqual(own.completedReads, before + 1)
        XCTAssertEqual(own.unreadPhotos, [photo])
        await engine.testCompleteDirectReadTokenListing(for: .own)
        XCTAssertEqual(own.completedReads, before + 2)
        XCTAssertTrue(own.unreadPhotos.isEmpty)
        await engine.stop()
    }

    /// Another device made the photo private, and this one is told of the
    /// change but cannot read it. That photo waits until its record is read,
    /// also over a restart, and nothing else does.
    func testAMoveThatAReadMissedHoldsThePhotoUntilItIsRead() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await settledEngine(fake)
        let found = await engine.testCoordinator(for: .own)
        let own = try XCTUnwrap(found)
        let photo = SyncRecordKey(.mediaItem, "photo")
        let name = OwnZoneRecordName.make(type: .mediaItem, wireID: "photo", key: ownKey)
        let old = try XCTUnwrap(fake.records(in: ownZone).first { $0.recordID.recordName == name })
        let moves: [SyncRecord] = [
            SyncRecord(type: .trip, id: "t-private", fields: [
                SyncSchema.idField: .string("t-private"), "name": .string("Private"), "updatedAt": .date(t0)]),
            SyncRecord(type: .mediaItem, id: "photo", fields: [
                SyncSchema.idField: .string("photo"), "tripID": .reference("t-private"), "kindRaw": .string("photo"),
                "width": .int(100), "height": .int(100), "ownerAccountID": .string("_synthetic-owner"),
                "captureDate": .date(t0), "updatedAt": .date(t0.addingTimeInterval(50)), "updatedBy": .string("_synthetic-owner")])
        ]
        for move in moves {
            fake.seedRecord(try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: move, space: .own, recordName: OwnZoneRecordName.make(type: move.type, wireID: move.id, key: ownKey),
                zoneID: ownZone, systemFields: nil, assetFile: { _ in nil })))
        }
        fake.unreadable.withLock { $0 = [old.recordID] }

        // The app's own order without a push: a page, then what was missed.
        func read(_ page: UInt8, missed: Set<String> = []) async throws {
            let applied = await engine.testApplyDirectReadPage(zoneID: ownZone, modifications: [], missed: missed, tokenData: Data([page]))
            XCTAssertTrue(applied)
            try await engine.testEndIncrementalRead(for: .own)
        }
        let before = own.completedReads
        try await read(1, missed: [name])
        XCTAssertEqual(own.completedReads, before + 1, "one broken record does not stop the rest")
        XCTAssertEqual(own.unreadPhotos, [photo])
        try await read(2)
        XCTAssertEqual(own.unreadPhotos, [photo], "a read that brought nothing new lets nothing go")
        await engine.testSimulateEngineFetchedZone(forZoneID: ownZone)
        XCTAssertEqual(own.completedReads, before + 2, "CloudKit's engine does not tell what it missed")

        try write("private words", at: 60)
        for _ in 0..<3 { await pass(engine) }
        XCTAssertEqual(sharedWords(fake), ["first"])
        await engine.stop()

        // The token is past the record; what was missed is still known.
        let again = try await makeEngine(fake)
        let foundAgain = await again.testCoordinator(for: .own)
        let ownAgain = try XCTUnwrap(foundAgain)
        try await again.testEndIncrementalRead(for: .own)
        XCTAssertEqual(ownAgain.unreadPhotos, [photo])

        fake.unreadable.withLock { $0 = [] }
        try await again.testEndIncrementalRead(for: .own)
        XCTAssertTrue(ownAgain.unreadPhotos.isEmpty)
        let trips = try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).map(\.tripID)
        XCTAssertEqual(trips, ["t-private"], "read by name")
        for _ in 0..<4 { await pass(again) }
        XCTAssertFalse(sharedWords(fake).contains("private words"))
        await again.stop()
    }

    /// Missed while nothing was shared from this device: the photo still waits
    /// once it is. One deleted meanwhile waits for the news of that.
    func testAMissBeforeSharingStartsStillHoldsThePhoto() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let settled = try await settledEngine(fake)
        await settled.stop()
        let record = CKRecord.ID(recordName: OwnZoneRecordName.make(type: .mediaItem, wireID: "photo", key: ownKey), zoneID: ownZone)
        fake.unreadable.withLock { $0 = [record] }

        let alone = try await makeEngine(fake, sharing: false)
        let applied = await alone.testApplyDirectReadPage(
            zoneID: ownZone, modifications: [], missed: [record.recordName], tokenData: Data([1]))
        XCTAssertTrue(applied)
        try await alone.testEndIncrementalRead(for: .own)
        await alone.stop()

        let engine = try await makeEngine(fake)
        let found = await engine.testCoordinator(for: .own)
        let own = try XCTUnwrap(found)
        try await engine.testEndIncrementalRead(for: .own)
        XCTAssertEqual(own.unreadPhotos, [SyncRecordKey(.mediaItem, "photo")])
        fake.unreadable.withLock { $0 = [] }
        fake.removeSeededRecord(record)
        try await engine.testEndIncrementalRead(for: .own)
        XCTAssertEqual(own.unreadPhotos, [SyncRecordKey(.mediaItem, "photo")])
        await engine.stop()
    }

    /// Words that can never be read stop nothing. The choice of what is
    /// shared does: what it says decides where everything goes.
    func testOnlyAnUnreadableSharingChoiceStopsEverything() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await settledEngine(fake)
        let found = await engine.testCoordinator(for: .own)
        let own = try XCTUnwrap(found)
        let words = CKRecord.ID(recordName: OwnZoneRecordName.make(type: .memory, wireID: "words", key: ownKey), zoneID: ownZone)
        XCTAssertTrue(fake.records(in: ownZone).contains { $0.recordID == words })
        fake.unreadable.withLock { $0 = [words] }
        try write("later", at: 60)
        for _ in 0..<3 { await pass(engine) }
        XCTAssertEqual(sharedWords(fake), ["later"])

        let choice = OwnZoneRecordName.make(type: .peopleGroup, wireID: CrossDeviceSyncKeys.ownerSharingScopeRecordID, key: ownKey)
        let record = CKRecord(recordType: "OwnPeopleGroup", recordID: CKRecord.ID(recordName: choice, zoneID: ownZone))
        fake.seedRecord(record)
        fake.unreadable.withLock { $0 = [record.recordID] }
        let before = own.completedReads
        try write("held", at: 70)
        for _ in 0..<3 { await pass(engine) }
        XCTAssertEqual(own.completedReads, before)
        XCTAssertEqual(sharedWords(fake), ["later"])
        await engine.stop()
    }

    /// A voice waits like words do and goes out whole with its sound. What it
    /// says can be changed later without the sound here, and it can be deleted.
    func testAVoiceGoesOutAfterTheReadWithItsSound() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let voices = VoiceAudioStore.rootFolder(in: folder.appending(path: "voices", directoryHint: .isDirectory))
        let engine = try await makeEngine(fake, voices: voices)
        for _ in 0..<6 { await pass(engine) }
        XCTAssertEqual(sharedWords(fake), ["first"])

        let sound = folder.appending(path: "voice.m4a")
        _ = try SyntheticAudioFixture.writeM4A(to: sound)
        let stored = try VoiceAudioStore.storeSyncedAudio(from: sound, voiceID: "voice", bucket: .own, in: voices)
        let voice = VoiceMemory(
            id: "voice", mediaID: "photo", authorAccountID: MomentsAccount.localID, durationSeconds: 0.6,
            byteCount: stored.byteCount, audioSHA256: stored.sha256, transcript: "spoken", createdAt: t0, updatedAt: t0)
        container.mainContext.insert(voice)
        try container.mainContext.save()
        saved.saved.insert(voice.persistentModelID)
        func shared() -> [CKRecord] { fake.records(in: sharedZone).filter { $0.recordType == "VoiceMemory" } }
        await reconcile(engine)
        let early = await engine.testBuildOutgoingRecords(for: .shared)
        XCTAssertFalse(early.saves.contains { $0.recordType == "VoiceMemory" }, "not before the read")
        for _ in 0..<3 { await pass(engine) }
        XCTAssertEqual(shared().map { $0["transcript"] as? String }, ["spoken"])
        XCTAssertNotNil(shared().first?["audio"] as? CKAsset)

        VoiceAudioStore.removeAudioFiles(voiceIDs: ["voice"], bucket: nil, in: voices)
        voice.transcript = "changed"
        voice.updatedAt = t0.addingTimeInterval(60)
        try container.mainContext.save()
        saved.saved.insert(voice.persistentModelID)
        for _ in 0..<3 { await pass(engine) }
        XCTAssertEqual(shared().map { $0["transcript"] as? String }, ["changed"])
        let left = await pendingShared(engine)
        XCTAssertEqual(left, 0)

        saved.deleted.insert(voice.persistentModelID)
        container.mainContext.delete(voice)
        try container.mainContext.save()
        for _ in 0..<3 { await pass(engine) }
        XCTAssertTrue(shared().isEmpty)
        await engine.stop()
    }

    /// This person's iPhone shares a trip and takes it back: photo and words
    /// arrive after the read, all of it leaves again, and the own zone keeps it.
    /// On a first launch CloudKit's engine reads the shared zone from its start.
    func testAnIPhoneSharesATripAndTakesItBack() async throws {
        try await shareAndTakeBack(engineHadState: false)
    }

    /// The same when the share was just made and the engine goes on from an
    /// earlier state: this app then lists the new zone itself.
    func testAnIPhoneInUseSharesATripAndTakesItBack() async throws {
        try await shareAndTakeBack(engineHadState: true)
    }

    private func makePhone(_ fake: FakeCloudSyncBackend, trips: OSAllocatedUnfairLock<Set<String>>) async throws -> CloudSyncEngine {
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZone, stateFolder: folder.appending(path: "phone-shared"), phonePushOnly: true,
                      isOwner: true, ownerSharedTripIDsProvider: { trips.withLock { $0 } }),
                .init(space: .own, zoneID: ownZone, stateFolder: folder.appending(path: "phone-own"), phonePushOnly: true,
                      isOwner: true, ownerSharedTripIDsProvider: { trips.withLock { $0 } }, recordNameKey: ownKey)
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), deviceID: "dev-own-phone")
        await engine.testAttachFakeSyncBackend(fake)
        let clock = self.clock
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        await engine.start()
        return engine
    }

    private func shareAndTakeBack(engineHadState: Bool) async throws {
        if engineHadState {
            let own = try SyncStateStore(folder: folder.appending(path: "phone-own"))
            try own.saveEngineState(Data("earlier".utf8), for: .privateDatabase)
        }
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let trips = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        let engine = try await makePhone(fake, trips: trips)
        let before = await engine.testFormatsMaySend(for: .shared)
        XCTAssertFalse(before, "an iPhone sends nothing into a zone it has not read")
        // The test's cloud stands in for sends and this app's own reads, not
        // for the fetch CloudKit's engine starts each pass with.
        if !engineHadState { await engine.testSimulateEngineFetchedZone(forZoneID: sharedZone) }
        func phonePass() async {
            clock.withLock { $0 = $0.addingTimeInterval(20) }
            await engine.phoneSyncPrepare(saved: [], deleted: [])
            _ = await engine.syncNow()
        }
        func ids(_ zone: CKRecordZone.ID, _ type: String) -> Int { fake.records(in: zone).filter { $0.recordType == type }.count }
        await engine.phoneSyncPrepare(
            saved: [SyncRecordKey(.trip, "t-shared"), SyncRecordKey(.mediaItem, "photo"), SyncRecordKey(.memory, "words")], deleted: [])
        for _ in 0..<4 { await phonePass() }
        XCTAssertEqual(ids(ownZone, "OwnMediaItem"), 1)
        XCTAssertEqual(ids(sharedZone, "MediaItem"), 0)

        trips.withLock { $0 = ["t-shared"] }
        _ = await engine.phoneShareTrips(["t-shared"])
        for _ in 0..<4 { await phonePass() }
        let trace = await engine.testOwnPlaceTrace()
        XCTAssertEqual(ids(sharedZone, "MediaItem"), 1, trace)
        XCTAssertEqual(sharedWords(fake), ["first"], trace)

        trips.withLock { $0 = [] }
        _ = await engine.phoneUnshareTrips(["t-shared"], remainingSharedTripIDs: [])
        for _ in 0..<4 { await phonePass() }
        for type in ["Trip", "MediaItem", "Memory"] {
            XCTAssertEqual(ids(sharedZone, type), 0, type)
            XCTAssertEqual(ids(ownZone, "Own" + type), 1, type)
        }
        await engine.stop()
    }

    /// CloudKit's engine may send by itself between two passes. Nothing of
    /// this person's photos goes out then, though the own zone was read before.
    func testNothingOfAPhotoIsSentBetweenPasses() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await settledEngine(fake)
        try write("between", at: 60)
        await reconcile(engine)
        await engine.testMarkZoneComplete(for: .own)
        let batch = await engine.testBuildOutgoingRecords(for: .shared)
        XCTAssertFalse(batch.saves.contains { $0.recordType == "Memory" })
        for _ in 0..<2 { await pass(engine) }
        XCTAssertEqual(sharedWords(fake), ["between"])
        await engine.stop()
    }

    /// Words queued before a quit wait for this launch's own first read.
    func testWordsQueuedBeforeARestartWaitForAReadAndThenGo() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let first = try await settledEngine(fake)
        try write("before quitting", at: 60)
        await reconcile(first)
        await first.stop()

        let second = try await makeEngine(fake)
        let batch = await second.testBuildOutgoingRecords(for: .shared)
        XCTAssertFalse(batch.saves.contains { $0.recordType == "Memory" })
        for _ in 0..<3 { await pass(second) }
        XCTAssertEqual(sharedWords(fake), ["before quitting"])
        let left = await pendingShared(second)
        XCTAssertEqual(left, 0)
        await second.stop()
    }

    /// Another device stopped sharing the trip; its "no longer shared" is not
    /// here yet. This one read some of the deletions and quit: it sends none
    /// of it back, and nothing leaves the library or the own zone.
    func testATripReadAsGoneBeforeAQuitIsNotSentBack() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let first = try await settledEngine(fake)
        // So that no listing of its own starts below.
        _ = await first.syncNow(readZone: true)
        let there = fake.records(in: sharedZone).filter { ["Trip", "MediaItem", "Memory"].contains($0.recordType) }
        XCTAssertEqual(there.count, 3)
        for record in there { fake.removeSeededRecord(record.recordID) }
        for type in ["MediaItem", "Trip"] {
            let part = there.filter { $0.recordType == type }.map { (id: $0.recordID, type: $0.recordType) }
            let durable = await first.testApplyFetched(modifications: [], deletions: part, finishFetch: false)
            XCTAssertTrue(durable)
            // An engine fetch that read nothing is not the rest of it.
            await first.testSimulateEngineFetchReadingNoZone()
            let waits = await first.testCoordinator(for: .shared)?.hasUnsettledDrops
            XCTAssertEqual(waits, true, type)
        }
        await first.stop()

        let second = try await makeEngine(fake)
        try write("written since", at: 60)
        for _ in 0..<4 { await pass(second) }
        let back = fake.records(in: sharedZone).map(\.recordType).filter { ["Trip", "MediaItem", "Memory"].contains($0) }
        XCTAssertEqual(back, [])
        let own = Set(fake.records(in: ownZone).map(\.recordType))
        XCTAssertTrue(own.isSuperset(of: ["OwnTrip", "OwnMediaItem", "OwnMemory"]))
        XCTAssertEqual(memory.text, "written since")
        // Shared again by hand: all of it goes out, with the newer words.
        _ = await second.reconcile(sharingScope: .selectedTrips([]), localChanges: saved)
        saved = SyncLocalChanges()
        for _ in 0..<4 { await pass(second) }
        XCTAssertEqual(sharedWords(fake), ["written since"])
        await second.stop()
    }

    /// A listing of the whole zone that finds deletions but doesn't trust
    /// them is not the rest of the read; the engine's own read is.
    func testAListingThatHoldsDeletionsBackDoesNotEndTheWait() async throws {
        try await listAfterAPartialRead(more: 0, expired: true, waits: true)
    }

    func testAListingThatMissesMostOfTheZoneDoesNotEndTheWait() async throws {
        try await listAfterAPartialRead(more: 21, expired: false, waits: true)
    }

    func testAListingThatBringsTheDeletionsEndsTheWait() async throws {
        try await listAfterAPartialRead(more: 0, expired: false, waits: false)
    }

    private func listAfterAPartialRead(more: Int, expired: Bool, waits: Bool) async throws {
        let context = container.mainContext
        let trip = try XCTUnwrap(context.fetch(FetchDescriptor<Trip>()).first)
        for number in 0..<more {
            let photo = MediaItem(id: "more-\(number)", captureDate: t0, width: 100, height: 100, title: "", trip: trip, updatedAt: t0)
            photo.ownerAccountID = MomentsAccount.localID
            context.insert(photo)
        }
        try context.save()
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await settledEngine(fake)
        _ = await engine.syncNow(readZone: true)
        let there = fake.records(in: sharedZone).filter { ["Trip", "MediaItem", "Memory"].contains($0.recordType) }
        XCTAssertEqual(there.count, 3 + more)
        for record in there { fake.removeSeededRecord(record.recordID) }
        let photo = there.filter { $0.recordType == "MediaItem" }.prefix(1).map { (id: $0.recordID, type: $0.recordType) }
        _ = await engine.testApplyFetched(modifications: [], deletions: photo, finishFetch: false)
        if expired { _ = await engine.testSimulateDirectReadTokenExpired(in: .shared) }
        let coordinator = await engine.testCoordinator(for: .shared)
        // Its token may lie past the rest: an empty read proves nothing.
        await engine.testFinishEmptyIncrementalRead()
        XCTAssertEqual(coordinator?.hasUnsettledDrops, true)
        clock.withLock { $0 = $0.addingTimeInterval(20) }
        _ = await engine.syncNow(readZone: true)
        XCTAssertEqual(coordinator?.hasUnsettledDrops, waits)
        await engine.testSimulateEngineFetchedZone(forZoneID: sharedZone)
        XCTAssertEqual(coordinator?.hasUnsettledDrops, false)
        await engine.stop()
    }

    /// Another device put this person's private photo into a shared chapter
    /// where the other person already has the same file: the two are one photo
    /// now, theirs. Here it becomes that too, and the words on it stay, though
    /// only the own zone was read before the next pass. Words never sent stay here.
    func testMyWordsStayWhenAnotherDeviceSharesAPhotoTheOtherPersonHasToo() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await settledEngine(fake)
        try await sameFileBecomesTheirs(
            (engine, fake, sharedZone), (engine, fake, ownKey), me: "_synthetic-owner", them: "_synthetic-partner",
            waitsForThePass: true, pass: { _ in await self.pass(engine) })
        await engine.stop()
    }

    /// An iPhone goes over its library as soon as the read ends.
    func testMyWordsStayOnMyIPhoneWhenThePhotoBecomesTheirs() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await makePhone(fake, trips: OSAllocatedUnfairLock(initialState: ["t-shared"]))
        await engine.testSimulateEngineFetchedZone(forZoneID: sharedZone)
        let clock = self.clock
        try await sameFileBecomesTheirs(
            (engine, fake, sharedZone), (engine, fake, ownKey), me: "_synthetic-owner", them: "_synthetic-partner",
            waitsForThePass: false, pass: { (saved: Set<SyncRecordKey>) in
                clock.withLock { $0 = $0.addingTimeInterval(20) }
                await engine.phoneSyncPrepare(saved: saved, deleted: [])
                _ = await engine.syncNow()
            })
        await engine.stop()
    }

    /// The invited person's iPhone has an engine for each zone: the shared one
    /// hears of it only in its next pass, which looks at what was saved alone.
    func testMyWordsStayOnTheInvitedPersonsIPhoneWhenThePhotoBecomesTheirs() async throws {
        let host = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_synthetic-owner")
        let tripRecord = try hostsTrip(in: host)
        let sharedFake = FakeCloudSyncBackend(initialZones: [host], initialRecords: [tripRecord])
        let ownFake = FakeCloudSyncBackend(initialZones: [ownZone])
        let board = PlaceBoard()
        let (shared, own) = try await makeInvitedPhone(host: host, sharedFake, ownFake, board)
        // As the app lets the two know what the other holds and dropped.
        let membership = OSAllocatedUnfairLock<[SyncSpace: Set<SyncRecordKey>]>(initialState: [:])
        let drops = OSAllocatedUnfairLock<Set<SyncRecordKey>>(initialState: [])
        for engine in [shared, own] {
            await engine.setZoneMembershipHandler { space, keys in membership.withLock { $0[space] = keys } }
            await engine.setExternalZoneHold { space, key in
                membership.withLock { map in map.contains { $0.key != space && $0.value.contains(key) } }
            }
            await engine.setOwnZoneDrops(drops)
        }
        await shared.testApplyFetched(modifications: [tripRecord])
        let clock = self.clock
        try await sameFileBecomesTheirs(
            (shared, sharedFake, host), (own, ownFake, Data(repeating: 0x55, count: 32)), me: "_synthetic-partner", them: "_synthetic-owner",
            waitsForThePass: true, pass: { (saved: Set<SyncRecordKey>) in
                clock.withLock { $0 = $0.addingTimeInterval(20) }
                await shared.phoneSyncPrepare(saved: saved, deleted: [])
                await own.phoneSyncPrepare(saved: saved, deleted: [], partnerOthersTrips: ["t-shared"], sharedZoneReady: true)
                board.beginPass()
                _ = await own.syncNow()
                _ = await shared.syncNow()
                board.endPass()
            })
        await shared.stop()
        await own.stop()
    }

    /// `waitsForThePass`: the photo is still private after the read, so it is
    /// the pass that has to take it over.
    private func sameFileBecomesTheirs(
        _ shared: (engine: CloudSyncEngine, fake: FakeCloudSyncBackend, zone: CKRecordZone.ID),
        _ own: (engine: CloudSyncEngine, fake: FakeCloudSyncBackend, key: Data),
        me: String, them: String, waitsForThePass: Bool, pass: (Set<SyncRecordKey>) async -> Void
    ) async throws {
        func record(_ type: SyncRecordType, _ id: String, _ fields: [String: SyncValue], in space: SyncSpace) throws -> CKRecord {
            var record = SyncRecord(type: type, id: id, fields: fields)
            record["updatedAt"] = .date(t0)
            record[SyncSchema.idField] = .string(id)
            record[SyncSchema.formatField] = .int(1)
            let name = space == .own ? OwnZoneRecordName.make(type: type, wireID: id, key: own.key) : SyncRecordName.make(type: type, id: id)
            return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: record, space: space, recordName: name, zoneID: space == .own ? ownZone : shared.zone,
                systemFields: nil, assetFile: { _ in nil }))
        }
        func photo(of owner: String, trip: String) -> [String: SyncValue] {
            ["ownerAccountID": .string(owner), "tripID": .reference(trip), "kindRaw": .string(MediaKind.photo.rawValue),
             "width": .int(100), "height": .int(100)]
        }
        func here() throws -> (owner: String?, trip: String?) {
            // Read while its context is there.
            let context = ModelContext(container)
            let photo = try context.fetch(FetchDescriptor<MediaItem>()).first { $0.id == "same" }
            return (photo?.ownerAccountID, photo?.trip?.id)
        }
        func words(_ id: String) throws -> String? {
            let context = ModelContext(container)
            return try context.fetch(FetchDescriptor<Memory>()).first { $0.id == id }?.text
        }
        let mine: [String: SyncValue] = [
            "mediaID": .reference("same"), "text": .string("my words"), "authorAccountID": .string(me), "createdAt": .date(t0)
        ]
        let trip = try record(.trip, "t-private", ["name": .string("Private")], in: .own)
        let gone = [try record(.mediaItem, "same", photo(of: me, trip: "t-private"), in: .own), try record(.memory, "mine", mine, in: .own)]
        for record in [trip] + gone { own.fake.seedRecord(record) }
        await own.engine.testApplyFetched(modifications: [trip] + gone)
        for _ in 0..<3 { await pass([]) }
        // So that no listing of its own starts below.
        clock.withLock { $0 = $0.addingTimeInterval(20) }
        for engine in [own.engine, shared.engine] { _ = await engine.syncNow(readZone: true) }
        XCTAssertFalse(sharedWords(shared.fake, in: shared.zone).contains("my words"))

        // Shared elsewhere: the shared zone tells first, the own zone later.
        let there = [try record(.mediaItem, "same", photo(of: them, trip: "t-shared"), in: .shared), try record(.memory, "mine", mine, in: .shared)]
        for record in there { shared.fake.seedRecord(record) }
        await shared.engine.testApplyFetched(modifications: there)
        XCTAssertEqual(try here().trip, "t-private", "still private here")
        let late = Memory(id: "late", text: "late words", authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0, mediaID: "same")
        container.mainContext.insert(late)
        try container.mainContext.save()
        saved.saved.insert(late.persistentModelID)
        for record in gone { own.fake.removeSeededRecord(record.recordID) }
        await own.engine.testApplyFetched(modifications: [], deletions: gone.map { (id: $0.recordID, type: $0.recordType) }, finishFetch: false)
        await own.engine.testSimulateEngineFetchedZone(forZoneID: ownZone)
        XCTAssertEqual(try here().trip, waitsForThePass ? "t-private" : "t-shared")

        await pass([SyncRecordKey(.memory, "late")])
        XCTAssertEqual(try here().owner, them)
        XCTAssertEqual(try here().trip, "t-shared")
        for _ in 0..<2 { await pass([]) }
        XCTAssertEqual(try here().owner, them)
        XCTAssertEqual(try words("mine"), "my words")
        XCTAssertEqual(try words("late"), "late words")
        let sent = sharedWords(shared.fake, in: shared.zone)
        XCTAssertTrue(sent.contains("my words"))
        XCTAssertFalse(sent.contains("late words"), "never sent from the private photo")
    }

    /// On the invited person's devices each zone has an engine of its own.
    /// The own zone's engine reads because the shared zone waits, and only
    /// then do the words go; when it cannot be read, a next pass is asked for.
    func testTheInvitedPersonsTwoEnginesWaitForEachOther() async throws {
        let host = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_synthetic-owner")
        let tripRecord = try hostsTrip(in: host)
        let sharedFake = FakeCloudSyncBackend(initialZones: [host], initialRecords: [tripRecord])
        let ownFake = FakeCloudSyncBackend(initialZones: [ownZone])
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-partner", partnerAccountID: "_synthetic-owner")
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews"))
        let shared = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: host, stateFolder: folder.appending(path: "p-shared"), isPartner: true)],
            accounts: accounts, previews: previews, deviceID: "dev-invited")
        let own = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZone, stateFolder: folder.appending(path: "p-own"), isPartner: true,
                          recordNameKey: Data(repeating: 0x44, count: 32))],
            accounts: accounts, previews: previews, deviceID: "dev-invited")
        let board = PlaceBoard()
        let clock = self.clock
        for (engine, fake) in [(shared, sharedFake), (own, ownFake)] {
            await engine.setPlaceBoard(board)
            await engine.testAttachFakeSyncBackend(fake)
            await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
            await engine.start()
        }
        await shared.testApplyFetched(modifications: [tripRecord])

        func pass() async {
            clock.withLock { $0 = $0.addingTimeInterval(20) }
            let changes = saved
            saved = SyncLocalChanges()
            _ = await shared.reconcile(sharingScope: nil, localChanges: changes)
            _ = await own.reconcile(sharingScope: nil, localChanges: changes, isPartner: true, partnerOthersTrips: ["t-shared"], sharedZoneReady: true)
            board.beginPass()
            _ = await own.syncNow()
            _ = await shared.syncNow()
            board.endPass()
            await shared.scheduleOwnZoneRead()
        }
        func words() -> [String] {
            sharedFake.records(in: host).filter { $0.recordType == "Memory" }.compactMap { $0["text"] as? String }
        }
        for _ in 0..<6 { await pass() }
        let trace = await shared.testOwnPlaceTrace()
        XCTAssertEqual(words(), ["first"], trace)

        await own.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: { _, _ in CKError(.networkUnavailable) })
        try write("offline", at: 60)
        for _ in 0..<2 { await pass() }
        XCTAssertEqual(words(), ["first"])
        XCTAssertTrue(board.shareAwaitsRead)
        let timed = await shared.testOwnZoneReadIsScheduled()
        let ownTimed = await own.testOwnZoneReadIsScheduled()
        XCTAssertTrue(timed)
        XCTAssertFalse(ownTimed, "only one of the two asks for the next pass")

        await own.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        clock.withLock { $0 = $0.addingTimeInterval(900) }
        for _ in 0..<3 { await pass() }
        XCTAssertEqual(words(), ["offline"])
        await shared.stop()
        await own.stop()
    }

    private func hostsTrip(in host: CKRecordZone.ID) throws -> CKRecord {
        var trip = SyncRecord(type: .trip, id: "t-shared")
        trip["name"] = .string("Shared")
        trip["updatedAt"] = .date(t0)
        trip[SyncSchema.idField] = .string("t-shared")
        trip[SyncSchema.formatField] = .int(1)
        return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: trip, space: .shared, recordName: SyncRecordName.make(type: .trip, id: "t-shared"),
            zoneID: host, systemFields: nil, assetFile: { _ in nil }))
    }

    private func makeInvitedPhone(
        host: CKRecordZone.ID, _ sharedFake: FakeCloudSyncBackend, _ ownFake: FakeCloudSyncBackend, _ board: PlaceBoard
    ) async throws -> (shared: CloudSyncEngine, own: CloudSyncEngine) {
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-partner", partnerAccountID: "_synthetic-owner")
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews"))
        let shared = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: host, stateFolder: folder.appending(path: "ph-shared"), phonePushOnly: true, isPartner: true)],
            accounts: accounts, previews: previews, deviceID: "dev-invited-phone")
        let own = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZone, stateFolder: folder.appending(path: "ph-own"), phonePushOnly: true, isPartner: true,
                          othersTripsProvider: { ["t-shared"] }, sharedZoneReadyProvider: { true },
                          recordNameKey: Data(repeating: 0x55, count: 32))],
            accounts: accounts, previews: previews, deviceID: "dev-invited-phone")
        let clock = self.clock
        for (engine, fake) in [(shared, sharedFake), (own, ownFake)] {
            await engine.setPlaceBoard(board)
            await engine.testAttachFakeSyncBackend(fake)
            await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
            await engine.start()
        }
        return (shared, own)
    }

    /// The invited person has only an iPhone, which never makes the own zone.
    /// On a first launch it asks for the zone, learns that there is none, and
    /// shares without it. No answer is not that answer.
    func testAnInvitedPersonsIPhoneWithoutAnOwnZoneStillShares() async throws {
        let host = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_synthetic-owner")
        let tripRecord = try hostsTrip(in: host)
        let sharedFake = FakeCloudSyncBackend(initialZones: [host], initialRecords: [tripRecord])
        let ownFake = FakeCloudSyncBackend(initialZones: [])
        let board = PlaceBoard()
        let (shared, own) = try await makeInvitedPhone(host: host, sharedFake, ownFake, board)
        await shared.testApplyFetched(modifications: [tripRecord])
        let clock = self.clock

        func pass(_ saved: Set<SyncRecordKey>) async {
            clock.withLock { $0 = $0.addingTimeInterval(20) }
            await shared.phoneSyncPrepare(saved: saved, deleted: [])
            await own.phoneSyncPrepare(saved: saved, deleted: [], partnerOthersTrips: ["t-shared"], sharedZoneReady: true)
            board.beginPass()
            _ = await own.syncNow()
            _ = await shared.syncNow()
            board.endPass()
            await shared.scheduleOwnZoneRead()
        }
        func words() -> [String] {
            sharedFake.records(in: host).filter { $0.recordType == "Memory" }.compactMap { $0["text"] as? String }
        }
        let photo = SyncRecordKey(.mediaItem, "photo"), text = SyncRecordKey(.memory, "words")
        await pass([photo, text])
        for _ in 0..<4 { await pass([]) }
        let trace = await shared.testOwnPlaceTrace()
        XCTAssertEqual(words(), ["first"], trace)
        XCTAssertEqual(ownFake.zoneSaveCount(for: ownZone), 0, "this iPhone still makes no own zone")

        await own.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: { _, _ in CKError(.networkUnavailable) })
        try write("offline", at: 60)
        await pass([text])
        await pass([])
        XCTAssertEqual(words(), ["first"])
        await own.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        clock.withLock { $0 = $0.addingTimeInterval(900) }
        for _ in 0..<3 { await pass([]) }
        XCTAssertEqual(words(), ["offline"])
        await shared.stop()
        await own.stop()
    }
}
