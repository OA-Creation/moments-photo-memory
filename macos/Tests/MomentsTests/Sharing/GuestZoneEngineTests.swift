import CloudKit
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// The app's engine with the zone of one more person: when it may be read,
/// what goes into it and when, how it ends, and that `moments-shared` and
/// the own zone never notice it. What it may show is in the package's tests.
@MainActor
final class GuestZoneEngineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let guestID = "0f8fad5b-d9cb-469f-a165-70867728950e"
    private let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private var guestZone: CKRecordZone.ID { .init(zoneName: GuestZone.zoneName(for: guestID), ownerName: CKCurrentUserDefaultName) }
    private let ownKey = Data(repeating: 0x44, count: 32)
    private let clock = OSAllocatedUnfairLock(initialState: Date.now)
    private let events = OSAllocatedUnfairLock<[GuestZoneEvent]>(initialState: [])
    private let spaces = OSAllocatedUnfairLock<[Set<SyncRecordKey>]>(initialState: [])
    private var folder: URL!
    private var container: ModelContainer!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "GuestZoneEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        container = try library()
    }

    override func tearDown() async throws {
        container = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func library() throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let trip = Trip(id: "chapter", name: "Chapter", updatedAt: t0)
        container.mainContext.insert(trip)
        container.mainContext.insert(MediaItem(id: "photo", captureDate: t0, width: 100, height: 100, trip: trip, updatedAt: t0))
        container.mainContext.insert(Memory(id: "words", text: "mine", authorAccountID: MomentsAccount.localID,
                                            createdAt: t0, updatedAt: t0, mediaID: "photo"))
        try container.mainContext.save()
        return container
    }

    private var registration: CloudSyncEngine.ZoneRegistration {
        let folder = GuestZone.engineFolder(accountFolder: folder, id: guestID, owned: true)
        return .init(kind: .guest(id: guestID), zoneID: guestZone, stateFolder: folder, isOwner: true)
    }

    private func start(_ fake: FakeCloudSyncBackend, folder name: String = "a", shared: String = "shared") async throws -> CloudSyncEngine {
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZone, stateFolder: folder.appending(path: "\(name)/\(shared)")),
                .init(space: .own, zoneID: ownZone, stateFolder: folder.appending(path: "\(name)/own"), recordNameKey: ownKey)
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), deviceID: "dev-guests")
        await engine.testAttachFakeSyncBackend(fake)
        let (clock, events, spaces) = (self.clock, self.events, self.spaces)
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        await engine.setGuestZoneHandler { _, event in events.withLock { $0.append(event) } }
        await engine.setZoneMembershipHandler { space, keys in
            if space == .shared { spaces.withLock { $0.append(keys) } }
        }
        await engine.start()
        return engine
    }

    private func passes(_ engine: CloudSyncEngine, _ count: Int = 4, readZone: Bool = false) async {
        for _ in 0..<count {
            clock.withLock { $0 = $0.addingTimeInterval(20) }
            _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
            _ = await engine.syncNow(readZone: readZone)
        }
    }

    private func save(_ change: (inout GuestLedger) -> Void) throws {
        var ledger = CrossDeviceSyncKeys.loadGuestLedger(id: guestID, from: container) ?? GuestLedger()
        change(&ledger)
        try CrossDeviceSyncKeys.saveGuestLedger(ledger, id: guestID, in: container.mainContext)
        try container.mainContext.save()
    }

    /// The guest joined and has the chapter their photo is in. Their photo
    /// leaves with a chapter that is not shared with them.
    private func shareWithGuest() throws {
        try save {
            $0.join(accountID: "_synthetic-guest", at: t0)
            $0.scope.record(tripID: "chapter", shared: true, at: t0)
        }
    }

    private func photo(of account: String, id: String = "guest-photo") throws -> CKRecord {
        let record = SyncRecord(type: .mediaItem, id: id, fields: [
            SyncSchema.idField: .string(id), "tripID": .reference("chapter"), "kindRaw": .string("photo"),
            "width": .int(100), "height": .int(100), "ownerAccountID": .string(account),
            "captureDate": .date(t0), "updatedAt": .date(t0), "updatedBy": .string(account)])
        return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: record, space: .shared, recordName: SyncRecordName.make(type: .mediaItem, id: id),
            zoneID: guestZone, systemFields: nil, assetFile: { _ in nil }))
    }

    private func hasPhoto(_ id: String = "guest-photo") throws -> Bool {
        try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == id }, in: ModelContext(container)) != nil
    }

    private func names(_ fake: FakeCloudSyncBackend, _ zone: CKRecordZone.ID) -> Set<String> {
        Set(fake.records(in: zone).map(\.recordID.recordName))
    }

    func testAZonesNameSaysWhatItIs() throws {
        XCTAssertEqual(try ZoneSlotKind.resolve(space: .shared, zoneID: guestZone), .guest(id: guestID))
        XCTAssertEqual(try ZoneSlotKind.resolve(space: .shared, zoneID: sharedZone), .partnerShared)
        XCTAssertNil(ZoneSlotKind.guest(id: guestID).dailyCircleID, "No daily posts in a guest zone")
        let wrong = CloudSyncEngine.ZoneRegistration(kind: .partnerShared, zoneID: guestZone, stateFolder: folder)
        XCTAssertThrowsError(try wrong.resolveKind(), "A guest zone never stands in for moments-shared")
    }

    func testOnlyAGuestZoneOfThisDatabaseIsTaken() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let engine = try await start(fake)
        let theirs = CKRecordZone.ID(zoneName: guestZone.zoneName, ownerName: "_synthetic-host")
        for onPhone in [false, true] {
            let refused = CloudSyncEngine.ZoneRegistration(
                space: .shared, zoneID: theirs, stateFolder: folder.appending(path: "x"), phonePushOnly: onPhone)
            do {
                _ = try await engine.registerGuestSlot(refused)
                XCTFail("Must be refused")
            } catch {}
        }
        let first = try await engine.registerGuestSlot(registration)
        let again = try await engine.registerGuestSlot(registration)
        XCTAssertTrue(first)
        XCTAssertFalse(again)
        await engine.stop()
    }

    /// What the zone brings while nobody knows the guest is not taken, and is
    /// not lost either: once the ledger is in the own zone, all of it is read.
    func testNothingIsTakenBeforeTheGuestIsKnownAndAllOfItAfter() async throws {
        let theirs = try photo(of: "_synthetic-guest")
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [theirs])
        let engine = try await start(fake)
        try save { _ in }
        try await engine.registerGuestSlot(registration)
        await passes(engine)
        await engine.applyFetched(modifications: [theirs], deletions: [])
        XCTAssertFalse(try hasPhoto(), "Nobody knows yet whose it is")
        XCTAssertEqual(fake.directReadAttemptCount(for: guestZone), 0)

        try shareWithGuest()
        await engine.refreshGuestSlots()
        var guest = await engine.testGuest(guestZone)
        XCTAssertEqual(guest?.guest, "_synthetic-guest")
        XCTAssertEqual(guest?.isShut, true, "The ledger is not in the own zone yet")
        await engine.applyFetched(modifications: [theirs], deletions: [])
        XCTAssertFalse(try hasPhoto())

        await passes(engine, 6)
        guest = await engine.testGuest(guestZone)
        XCTAssertEqual(guest?.isShut, false)
        XCTAssertEqual(guest?.owesRead, false)
        XCTAssertTrue(try hasPhoto(), "The whole zone was read")
        await engine.stop()
    }

    /// The zone shuts while its records are on their way: what was left out
    /// comes again, from a listing and from a page alike.
    func testNothingIsLostWhenTheZoneShutsDuringARead() async throws {
        let theirs = try photo(of: "_synthetic-guest")
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [theirs])
        try shareWithGuest()
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        let zone = guestZone
        let hits = OSAllocatedUnfairLock(initialState: 0)
        fake.pointReadHook.withLock {
            $0 = {
                guard await engine.testGuest(zone)?.isShut == false else { return }
                hits.withLock { $0 += 1 }
                try await engine.setZonePendingDeletion(true, zoneID: zone)
            }
        }
        await passes(engine, 6)
        XCTAssertEqual(hits.withLock { $0 }, 1, "It shut while the photo was read")
        XCTAssertFalse(try hasPhoto())
        let page = await engine.testApplyDirectReadPage(zoneID: zone, modifications: [theirs], tokenData: Data([1]))
        XCTAssertFalse(page, "The token must not move past what was left out")
        var guest = await engine.testGuest(zone)
        XCTAssertEqual(guest?.owesRead, true)
        XCTAssertEqual(guest?.needsDeviceList, true, "Nor does the device list count as read")

        fake.pointReadHook.withLock { $0 = nil }
        try await engine.setZonePendingDeletion(false, zoneID: zone)
        await passes(engine)
        XCTAssertTrue(try hasPhoto())
        guest = await engine.testGuest(zone)
        XCTAssertEqual(guest?.owesRead, false)
        XCTAssertEqual(guest?.needsDeviceList, false)
        await engine.stop()
    }

    /// The guest left. Only a listing that began afterwards and brought every
    /// record says that their last words are here.
    func testAHeldZoneCountsAsReadOnlyAfterANewListing() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [try photo(of: "_synthetic-guest")])
        try shareWithGuest()
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        let zone = guestZone
        let fails = OSAllocatedUnfairLock(initialState: true)
        fake.pointReadHook.withLock {
            $0 = { if fails.withLock({ $0 }) { throw CKError(.networkUnavailable) } }
        }
        await engine.holdGuestZone(zoneID: zone, true)
        await passes(engine)
        var wasRead: Bool = await engine.wasReadWhileHeld(zoneID: zone)
        XCTAssertFalse(wasRead, "The photo did not come")
        fails.withLock { $0 = false }
        await engine.holdGuestZone(zoneID: zone, true)
        await passes(engine)
        wasRead = await engine.wasReadWhileHeld(zoneID: zone)
        XCTAssertTrue(wasRead)
        XCTAssertTrue(try hasPhoto())

        // Back, and gone again: what was read before says nothing.
        await engine.holdGuestZone(zoneID: zone, false)
        await engine.holdGuestZone(zoneID: zone, true)
        wasRead = await engine.wasReadWhileHeld(zoneID: zone)
        XCTAssertFalse(wasRead)
        // Nothing here is unread, so the controller asks (`readAgain`).
        await passes(engine, readZone: true)
        wasRead = await engine.wasReadWhileHeld(zoneID: zone)
        XCTAssertTrue(wasRead)
        await engine.stop()
    }

    /// An invitation nobody answered, or a zone that is over, must not make
    /// the app think it does not know yet what others can see.
    func testOnlyAZoneSomebodyIsInHasToBeRead() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine)
        var reads = await engine.sharedZoneReads
        XCTAssertEqual(reads.wanted, [sharedZone])
        XCTAssertTrue(reads.isDone)
        try save { $0.join(accountID: "_synthetic-guest", at: t0) }
        await engine.refreshGuestSlots()
        reads = await engine.sharedZoneReads
        XCTAssertEqual(reads.wanted, [sharedZone, guestZone])
        XCTAssertFalse(reads.isDone)
        await passes(engine, 6)
        reads = await engine.sharedZoneReads
        XCTAssertTrue(reads.isDone)
        await engine.stop()
    }

    /// After a restart the own zone is read before the guest zone again.
    func testARestartReadsTheOwnZoneFirst() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        try shareWithGuest()
        let first = try await start(fake)
        try await first.registerGuestSlot(registration)
        await passes(first, 6)
        await first.stop()

        let theirs = try photo(of: "_synthetic-guest")
        fake.seedRecord(theirs)
        let second = try await start(fake)
        try await second.registerGuestSlot(registration)
        await second.applyFetched(modifications: [theirs], deletions: [])
        XCTAssertFalse(try hasPhoto(), "The own zone was not read since launch")
        await passes(second)
        XCTAssertTrue(try hasPhoto())
        await second.stop()
    }

    /// A photo of somebody who is not in this zone stays out.
    func testAStrangersPhotoIsNotTaken() async throws {
        let fake = FakeCloudSyncBackend(
            initialZones: [sharedZone, ownZone, guestZone],
            initialRecords: [try photo(of: "_synthetic-guest"), try photo(of: "_synthetic-stranger", id: "strange")])
        try shareWithGuest()
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine, 6)
        XCTAssertTrue(try hasPhoto())
        XCTAssertFalse(try hasPhoto("strange"))
        await engine.stop()
    }

    private func name(_ type: SyncRecordType, _ id: String) -> String { SyncRecordName.make(type: type, id: id) }

    private func addPhoto(_ id: String, chapter: String, owner: String? = nil) throws {
        let context = container.mainContext
        let trip = try SyncModelCoding.find(Trip.self, #Predicate { $0.id == chapter }, in: context) ?? {
            let made = Trip(id: chapter, name: chapter, updatedAt: t0)
            context.insert(made)
            return made
        }()
        let item = MediaItem(id: id, captureDate: t0, width: 100, height: 100, trip: trip, updatedAt: t0)
        item.ownerAccountID = owner
        context.insert(item)
        try context.save()
    }

    /// One chapter shared with today's partner and with a guest: each gets
    /// this person's things, and nothing of the other's.
    func testNobodySeesWhatAnotherPersonMade() async throws {
        let theirs = try photo(of: "_synthetic-guest")
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [theirs])
        try addPhoto("partner-photo", chapter: "chapter", owner: "_synthetic-partner")
        container.mainContext.insert(Memory(
            id: "partner-words", text: "theirs", authorAccountID: "_synthetic-partner", createdAt: t0, updatedAt: t0, mediaID: "photo"))
        container.mainContext.insert(Memory(
            id: "on-guest", text: "mine", authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0, mediaID: "guest-photo"))
        try container.mainContext.save()
        try save {
            $0.join(accountID: "_synthetic-guest", at: t0)
            $0.scope.record(tripID: "chapter", shared: true, at: t0)
        }
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine, 8)
        XCTAssertTrue(try hasPhoto())

        let guest = names(fake, guestZone)
        XCTAssertTrue(guest.isSuperset(of: [name(.trip, "chapter"), name(.mediaItem, "photo"), name(.memory, "words"), name(.memory, "on-guest")]))
        XCTAssertFalse(guest.contains(name(.mediaItem, "partner-photo")))
        XCTAssertFalse(guest.contains(name(.memory, "partner-words")))
        let partner = names(fake, sharedZone)
        XCTAssertTrue(partner.isSuperset(of: [name(.trip, "chapter"), name(.mediaItem, "photo"), name(.memory, "words")]))
        XCTAssertFalse(partner.contains(name(.mediaItem, "guest-photo")))
        XCTAssertFalse(partner.contains(name(.memory, "on-guest")), "It would tell that somebody else is there")
        for record in fake.records(in: guestZone) + fake.records(in: sharedZone) {
            let other = record.recordID.zoneID == guestZone ? "_synthetic-partner" : "_synthetic-guest"
            XCTAssertFalse(record.allKeys().contains { record[$0] as? String == other }, record.recordID.recordName)
        }
        XCTAssertFalse(names(fake, ownZone).contains(OwnZoneRecordName.make(type: .mediaItem, wireID: "guest-photo", key: ownKey)))
        XCTAssertEqual(fake.zoneSaveCount(for: guestZone), 0)
        await engine.stop()
    }

    /// The guest gets the chapters chosen for them, whatever the partner has;
    /// one taken back leaves the zone and stays here.
    func testAGuestGetsOnlyTheirChapters() async throws {
        try addPhoto("other-photo", chapter: "other")
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        try save {
            $0.join(accountID: "_synthetic-guest", at: t0)
            $0.scope.record(tripID: "other", shared: true, at: t0)
        }
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine, 6)
        XCTAssertTrue(names(fake, guestZone).contains(name(.mediaItem, "other-photo")))
        XCTAssertFalse(names(fake, guestZone).contains(name(.mediaItem, "photo")))
        XCTAssertFalse(names(fake, sharedZone).contains(name(.mediaItem, "other-photo")))

        try save {
            $0.scope.record(tripID: "other", shared: false, at: t0.addingTimeInterval(60))
            $0.scope.record(tripID: "chapter", shared: true, at: t0.addingTimeInterval(60))
        }
        await engine.refreshGuestSlots()
        await passes(engine, 6)
        XCTAssertTrue(names(fake, guestZone).contains(name(.mediaItem, "photo")))
        XCTAssertFalse(names(fake, guestZone).contains(name(.mediaItem, "other-photo")))
        XCTAssertTrue(try hasPhoto("other-photo"))
        await engine.stop()
    }

    /// Until the ledger with the guest is in the own zone, and until the scope
    /// was worked out from the ledger as it is now, nothing goes out.
    func testNothingIsSentBeforeTheScopeIsKnown() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        try save { $0.scope.record(tripID: "chapter", shared: true, at: t0) }
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine)
        XCTAssertEqual(names(fake, guestZone), [], "Nobody joined")

        try save { $0.join(accountID: "_synthetic-guest", at: t0) }
        await engine.refreshGuestSlots()
        await passes(engine, 6)
        XCTAssertTrue(names(fake, guestZone).contains(name(.mediaItem, "photo")))

        try addPhoto("late", chapter: "chapter")
        _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
        try save { $0.scope.record(tripID: "chapter", shared: false, at: t0.addingTimeInterval(60)) }
        await engine.refreshGuestSlots()
        clock.withLock { $0 = $0.addingTimeInterval(20) }
        _ = await engine.syncNow()
        XCTAssertFalse(names(fake, guestZone).contains(name(.mediaItem, "late")), "Queued for a chapter that was taken back since")
        await engine.stop()
    }

    /// What another of the owner's devices deleted goes here too, and does not
    /// come back to the guest, whichever zone tells of it first.
    func testWhatWasDeletedElsewhereDoesNotGoBackToTheGuest() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        try save {
            $0.join(accountID: "_synthetic-guest", at: t0)
            $0.scope.record(tripID: "chapter", shared: true, at: t0)
        }
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine, 6)
        let words = CKRecord.ID(recordName: name(.memory, "words"), zoneID: guestZone)
        XCTAssertTrue(names(fake, guestZone).contains(words.recordName))
        let own = CKRecord.ID(recordName: OwnZoneRecordName.make(type: .memory, wireID: "words", key: ownKey), zoneID: ownZone)
        for id: CKRecord.ID in [own, .init(recordName: words.recordName, zoneID: sharedZone), words] {
            let type = try XCTUnwrap(fake.records(in: id.zoneID).first { $0.recordID == id }).recordType
            await engine.applyFetched(modifications: [], deletions: [(id: id, type: type)])
        }
        let left = try SyncModelCoding.find(Memory.self, #Predicate { $0.id == "words" }, in: ModelContext(container))
        XCTAssertNil(left)
        _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
        let pending = await engine.testPendingKeys(for: guestZone)
        XCTAssertFalse(pending.saves.contains(SyncRecordKey(.memory, "words")))
        await engine.stop()
    }

    /// While a ledger cannot be read, or a host's chapters are not known,
    /// `moments-shared` stands still: a deletion there is not lost, it waits.
    func testTheSharedZoneWaitsUntilEverybodyIsKnown() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        try addPhoto("partner-photo", chapter: "chapter", owner: "_synthetic-partner")
        let engine = try await start(fake)
        let theirZone = CKRecordZone.ID(zoneName: GuestZone.zoneName(for: guestID), ownerName: "_synthetic-host")
        let board = GuestBoard(zones: [theirZone])
        await engine.setGuestBoard(board)
        await passes(engine)
        XCTAssertEqual(names(fake, sharedZone), [], "Nothing goes out")
        let photo = CKRecord.ID(recordName: name(.mediaItem, "partner-photo"), zoneID: sharedZone)
        let page = await engine.applyFetched(modifications: [], deletions: [(id: photo, type: SyncRecordType.mediaItem.rawValue)])
        XCTAssertFalse(page, "The token must not move past what was left out")
        XCTAssertTrue(try hasPhoto("partner-photo"))

        board.note([], from: theirZone)
        await passes(engine, 6)
        XCTAssertTrue(names(fake, sharedZone).contains(name(.mediaItem, "photo")))
        await engine.stop()
    }

    /// Another version of the app wrote the ledger, or it broke; `readable`
    /// puts one back that this version reads.
    private func writeLedger(readable: Bool) throws {
        let context = container.mainContext
        let key = GuestZone.decisionKey(for: guestID)
        let text = readable ? SyncMerger.encodeGuestLedger(GuestLedger()) : "from a later version"
        let value = try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(text)))
        if let row = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context) {
            row.value = value
            row.updatedAt = row.updatedAt.addingTimeInterval(1)
        } else {
            context.insert(LocalDecision(key: key, value: value, updatedAt: t0))
        }
        try context.save()
    }

    private func delete(photo id: String) throws {
        let context = container.mainContext
        context.delete(try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == id }, in: context)))
        try context.save()
    }

    private func partnersPhoto(_ id: String) throws -> CKRecord {
        let record = SyncRecord(type: .mediaItem, id: id, fields: [
            SyncSchema.idField: .string(id), "tripID": .reference("chapter"), "kindRaw": .string("photo"),
            "width": .int(100), "height": .int(100), "ownerAccountID": .string("_synthetic-partner"),
            "captureDate": .date(t0), "updatedAt": .date(t0), "updatedBy": .string("_synthetic-partner")])
        return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: record, space: .shared, recordName: name(.mediaItem, id), zoneID: sharedZone, systemFields: nil, assetFile: { _ in nil }))
    }

    /// While it is shut the partner adds a photo and one is deleted here, and
    /// the app may restart: afterwards both hold, and nothing goes out twice.
    func testWhatChangesWhileTheSharedZoneIsShutHolds() async throws {
        // The app goes on, starts anew, or its engine alone does.
        for restarts in ["no", "app", "engine"] {
            container = try library()
            try addPhoto("mine-2", chapter: "chapter")
            let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
            let state = "shut-\(restarts)"
            var engine = try await start(fake, folder: state)
            await passes(engine, 6)
            XCTAssertTrue(names(fake, sharedZone).isSuperset(of: [name(.mediaItem, "photo"), name(.mediaItem, "mine-2")]))
            let sent = fake.recordSaveCounts(in: sharedZone)

            try writeLedger(readable: false)
            await passes(engine, 1)
            var waits = await engine.sharedSlotWaits
            XCTAssertTrue(waits)
            try delete(photo: "mine-2")
            let theirs = try partnersPhoto("partner-photo")
            fake.seedRecord(theirs)
            let all = await engine.applyFetched(modifications: [theirs], deletions: [])
            XCTAssertFalse(all, "What CloudKit's engine brings all the same does not count as read")
            await passes(engine, 2)
            XCTAssertFalse(try hasPhoto("partner-photo"))
            XCTAssertTrue(names(fake, sharedZone).contains(name(.mediaItem, "mine-2")))
            let held = await engine.currentZoneKeys(space: .shared)
            XCTAssertTrue(held.contains(SyncRecordKey(.mediaItem, "photo")), "It still counts as shared")
            var reads = await engine.sharedZoneReads
            XCTAssertEqual(reads.wanted, [sharedZone])
            XCTAssertFalse(reads.isDone, "Nobody may take what is missing here for gone")
            if restarts != "no" {
                await engine.stop()
                if restarts == "app" { engine = try await start(fake, folder: state) } else { await engine.start() }
                waits = await engine.sharedSlotWaits
                XCTAssertTrue(waits, "It is found shut")
            }

            try writeLedger(readable: true)
            await passes(engine, 8)
            waits = await engine.sharedSlotWaits
            XCTAssertFalse(waits)
            reads = await engine.sharedZoneReads
            XCTAssertTrue(reads.isDone)
            XCTAssertTrue(try hasPhoto("partner-photo"), "\(restarts)")
            XCTAssertFalse(try hasPhoto("mine-2"), "\(restarts)")
            XCTAssertFalse(names(fake, sharedZone).contains(name(.mediaItem, "mine-2")), "\(restarts)")
            let after = fake.recordSaveCounts(in: sharedZone)
            for id: String in [name(.mediaItem, "photo"), name(.memory, "words"), name(.trip, "chapter")] {
                let record = CKRecord.ID(recordName: id, zoneID: sharedZone)
                XCTAssertEqual(after[record], sent[record], "\(id) was sent again")
            }
            await engine.stop()
        }
    }

    /// The library is compared before the zone is read: the partner's change
    /// of something not touched here holds against the older copy, and what
    /// was deleted here stays deleted, whatever they changed on it. Nothing
    /// goes out before both were compared.
    func testTheLibraryIsComparedBeforeTheZoneIsRead() async throws {
        try addPhoto("mine-2", chapter: "chapter")
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await start(fake)
        await passes(engine, 6)
        try writeLedger(readable: false)
        await passes(engine, 1)
        try delete(photo: "mine-2")
        try writeLedger(readable: true)
        _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
        let pending = await engine.testPendingKeys(for: sharedZone)
        XCTAssertFalse(pending.saves.contains(SyncRecordKey(.trip, "chapter")))

        let before = try XCTUnwrap(fake.records(in: sharedZone).first { $0.recordID.recordName == name(.trip, "chapter") })
        var trip = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: before, expectedSpace: .shared, storeAsset: { _, _, _ in nil }))
        trip.set("name", "Theirs")
        trip.fields["updatedAt"] = .date(t0.addingTimeInterval(60))
        trip.set("updatedBy", "_synthetic-partner")
        let renamed = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: trip, space: .shared, recordName: before.recordID.recordName, zoneID: sharedZone, systemFields: nil, assetFile: { _ in nil }))
        let old = try XCTUnwrap(fake.records(in: sharedZone).first { $0.recordID.recordName == name(.mediaItem, "mine-2") })
        var photo = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: old, expectedSpace: .shared, storeAsset: { _, _, _ in nil }))
        photo.fields["updatedAt"] = .date(t0.addingTimeInterval(60))
        photo.fields["width"] = .int(120)
        let changed = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: photo, space: .shared, recordName: old.recordID.recordName, zoneID: sharedZone, systemFields: nil, assetFile: { _ in nil }))
        let page = await engine.testApplyDirectReadPage(zoneID: sharedZone, modifications: [renamed, changed], tokenData: Data([1]))
        XCTAssertTrue(page)
        XCTAssertFalse(try hasPhoto("mine-2"))
        await engine.testFinishEmptyIncrementalRead()
        let early = await engine.nextRecordZoneChangeBatch(scope: .zoneIDs([sharedZone])) == nil
        XCTAssertTrue(early, "What the read brought was not compared yet")
        _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
        let here = try SyncModelCoding.find(Trip.self, #Predicate { $0.id == "chapter" }, in: ModelContext(container))
        XCTAssertEqual(here?.name, "Theirs")
        let left = await engine.testPendingKeys(for: sharedZone)
        XCTAssertFalse(left.saves.contains(SyncRecordKey(.trip, "chapter")))
        await engine.stop()
    }

    /// A guest takes back a file that the partner has shared too, while the
    /// partner's zone is shut: that zone still holds it, so it stays here.
    func testAFileInTheShutZoneStaysWhenAGuestTakesItBack() async throws {
        let guests = try photo(of: "_synthetic-guest", id: "same-file")
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [guests])
        try shareWithGuest()
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine, 8)
        XCTAssertTrue(try hasPhoto("same-file"))
        let partners = try partnersPhoto("same-file")
        fake.seedRecord(partners)
        await engine.applyFetched(modifications: [partners], deletions: [])
        let theirZone = CKRecordZone.ID(zoneName: GuestZone.zoneName(for: guestID), ownerName: "_synthetic-host")
        await engine.setGuestBoard(GuestBoard(zones: [theirZone]))
        await passes(engine, 1)
        let waits = await engine.sharedSlotWaits
        XCTAssertTrue(waits)
        let held = await engine.currentZoneKeys(space: .shared)
        XCTAssertTrue(held.contains(SyncRecordKey(.mediaItem, "same-file")))
        await engine.applyFetched(modifications: [], deletions: [(id: guests.recordID, type: guests.recordType)])
        XCTAssertTrue(try hasPhoto("same-file"))
        await engine.stop()
    }

    /// The owner's very first launch, with no zone and no saved state, and
    /// the shared zone shut until the own zone was read.
    func testAFirstLaunchMakesTheSharedZoneAfterItOpened() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [ownZone])
        let engine = try await start(fake)
        await engine.setGuestBoard(GuestBoard())
        let waits = await engine.sharedSlotWaits
        XCTAssertTrue(waits)
        XCTAssertFalse(fake.pendingZoneSaves.contains(sharedZone))
        await passes(engine, 8)
        XCTAssertTrue(names(fake, sharedZone).isSuperset(of: [name(.trip, "chapter"), name(.mediaItem, "photo")]))
        await engine.stop()
    }

    /// Closing is called off while a fetch leaves the zone out: it is read anew.
    func testAClosingThatIsCalledOffReadsTheZoneAgain() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await start(fake)
        await passes(engine, 6)
        await engine.testSetEngineFetching(true)
        try writeLedger(readable: false)
        _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
        let left = await engine.zonesNotFetched
        XCTAssertEqual(left, [sharedZone])
        try writeLedger(readable: true)
        _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
        await engine.testSetEngineFetching(false)
        let owes = await engine.awaitsOwnZoneRead
        XCTAssertTrue(owes)
        await passes(engine, 4)
        let still = await engine.awaitsOwnZoneRead
        XCTAssertFalse(still)
        await engine.stop()
    }

    /// The ledger breaks while CloudKit's engine fetches: that fetch is taken
    /// in whole, nothing new goes out, then the zone shuts. When the app quits
    /// in between, the next launch finds it shut.
    func testAFetchIsFinishedBeforeTheSharedZoneShuts() async throws {
        for quits in [false, true] {
            container = try library()
            let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
            let state = "closing-\(quits)"
            var engine = try await start(fake, folder: state)
            await passes(engine, 6)
            await engine.testSetEngineFetching(true)
            try writeLedger(readable: false)
            try addPhoto("late", chapter: "chapter")
            _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
            var waits = await engine.sharedSlotWaits
            XCTAssertFalse(waits, "Not in the middle of a fetch")
            let theirs = try partnersPhoto("partner-photo")
            let all = await engine.applyFetched(modifications: [theirs], deletions: [])
            XCTAssertTrue(all)
            XCTAssertTrue(try hasPhoto("partner-photo"))
            let batch = await engine.nextRecordZoneChangeBatch(scope: .zoneIDs([sharedZone])) == nil
            XCTAssertTrue(batch, "Nothing more goes out")
            if quits {
                await engine.stop()
                engine = try await start(fake, folder: state)
            } else {
                await engine.testSetEngineFetching(false)
                await passes(engine, 1)
            }
            waits = await engine.sharedSlotWaits
            XCTAssertTrue(waits, "\(quits)")
            XCTAssertFalse(names(fake, sharedZone).contains(name(.mediaItem, "late")))
            await engine.stop()
        }
    }

    /// Sharing with the partner can be stopped while the zone is shut, and
    /// it does not come back when the ledger can be read.
    func testStoppingWhileTheSharedZoneIsShut() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await start(fake)
        await passes(engine, 6)
        try writeLedger(readable: false)
        await passes(engine, 1)
        let zoneSaves = fake.zoneSaveCount(for: sharedZone)
        try await engine.setZonePendingDeletion(true, space: .shared)
        fake.removeZone(sharedZone)
        try await engine.forget(space: .shared)
        let kept = await engine.currentZoneKeys(space: .shared)
        XCTAssertEqual(kept, [])
        try writeLedger(readable: true)
        await passes(engine, 4)
        XCTAssertFalse(fake.hasZone(sharedZone))
        XCTAssertEqual(fake.zoneSaveCount(for: sharedZone), zoneSaves)
        XCTAssertEqual(names(fake, sharedZone), [])
        XCTAssertTrue(try hasPhoto("photo"))
        await engine.stop()
    }

    /// A backup was restored and the zone is still shut: what is deleted here
    /// then does not come back when it opens.
    func testADeletionWhileShutHoldsAfterARestore() async throws {
        let account = SyncStateStore.accountFolder(root: folder, accountID: "_synthetic-owner")
        try SyncStateStore(folder: account).saveSettings(.init(
            scope: .selectedTrips(["chapter"]), partnerAccountID: "_synthetic-partner", role: .owner, zoneOwnerName: nil))
        try addPhoto("mine-2", chapter: "chapter")
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        var engine = try await start(fake, folder: account.lastPathComponent, shared: "owner")
        await passes(engine, 6)
        XCTAssertTrue(names(fake, sharedZone).contains(name(.mediaItem, "mine-2")))
        await engine.stop()
        try SyncStateStore.forgetProgressAfterRestore(root: folder, restoredAt: .now)

        try writeLedger(readable: false)
        engine = try await start(fake, folder: account.lastPathComponent, shared: "owner")
        let waits = await engine.sharedSlotWaits
        XCTAssertTrue(waits)
        // The own zone, which is open, notes what it held with this one.
        await passes(engine, 1)
        try delete(photo: "mine-2")
        await passes(engine, 2)
        try writeLedger(readable: true)
        await passes(engine, 10)
        XCTAssertFalse(try hasPhoto("mine-2"))
        XCTAssertFalse(names(fake, sharedZone).contains(name(.mediaItem, "mine-2")))
        XCTAssertTrue(names(fake, sharedZone).contains(name(.mediaItem, "photo")))
        await engine.stop()
    }

    /// The invited person's Mac on its first launch: CloudKit's engine brings
    /// the partner's zone while it has to wait, and never again.
    func testAFirstLaunchReadsWhatCameWhileItWaited() async throws {
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_synthetic-partner")
        let record = SyncRecord(type: .mediaItem, id: "partner-photo", fields: [
            SyncSchema.idField: .string("partner-photo"), "tripID": .reference("theirs"), "kindRaw": .string("photo"),
            "width": .int(100), "height": .int(100), "ownerAccountID": .string("_synthetic-partner"),
            "captureDate": .date(t0), "updatedAt": .date(t0), "updatedBy": .string("_synthetic-partner")])
        let theirs = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: record, space: .shared, recordName: name(.mediaItem, "partner-photo"),
            zoneID: zone, systemFields: nil, assetFile: { _ in nil }))
        let fake = FakeCloudSyncBackend(initialZones: [zone], initialRecords: [theirs])
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: zone, stateFolder: folder.appending(path: "first/shared"))],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), deviceID: "dev-guests")
        await engine.testAttachFakeSyncBackend(fake)
        let clock = self.clock
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        let board = GuestBoard()
        await engine.setGuestBoard(board)
        await engine.start()
        let all = await engine.applyFetched(modifications: [theirs], deletions: [])
        XCTAssertFalse(all)
        await passes(engine, 2)
        XCTAssertFalse(try hasPhoto("partner-photo"), "The own zone was not read yet")
        board.noteOwnZone(.readToItsEnd)
        await passes(engine)
        XCTAssertTrue(try hasPhoto("partner-photo"))
        await engine.stop()
    }

    /// A host who stopped before their zone was read must not hold up the rest.
    func testAHostsZoneThatEndedIsNotWaitedFor() async throws {
        let theirZone = CKRecordZone.ID(zoneName: GuestZone.zoneName(for: guestID), ownerName: "_synthetic-host")
        try addPhoto("host-photo", chapter: "hosts", owner: "_synthetic-host")
        let board = GuestBoard(zones: [theirZone])
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: .init(zoneName: SyncStateStore.defaultZoneName, ownerName: "_synthetic-partner"),
                          stateFolder: folder.appending(path: "shared-db/shared"))],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), deviceID: "dev-guests")
        await engine.setGuestBoard(board)
        try await engine.registerGuestSlot(.init(
            kind: .guest(id: guestID), zoneID: theirZone,
            stateFolder: GuestZone.engineFolder(accountFolder: folder, id: guestID, owned: false)))
        XCTAssertNil(board.othersTrips)
        try await engine.unregisterGuestSlot(zoneID: theirZone)
        XCTAssertEqual(board.othersTrips, ["hosts"], "Its owner's chapters stay out of the own zone")
    }

    /// Chapters of someone whose guest this person is stay out of the own zone
    /// and of every zone of this person's, and nothing goes there before they
    /// are known.
    func testAnotherPersonsChaptersAreNotPassedOn() async throws {
        let theirZone = CKRecordZone.ID(zoneName: GuestZone.zoneName(for: guestID), ownerName: "_synthetic-host")
        let board = GuestBoard(zones: [theirZone])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        try save {
            $0.join(accountID: "_synthetic-guest", at: t0)
            $0.scope.record(tripID: "chapter", shared: true, at: t0)
        }
        let engine = try await start(fake)
        await engine.setGuestBoard(board)
        try await engine.registerGuestSlot(registration)
        await passes(engine, 6)
        let trip = OwnZoneRecordName.make(type: .trip, wireID: "chapter", key: ownKey)
        XCTAssertFalse(names(fake, ownZone).contains(trip))
        XCTAssertEqual(names(fake, guestZone), [])

        board.note(["chapter"], from: theirZone)
        await passes(engine, 6)
        XCTAssertFalse(names(fake, ownZone).contains(trip))
        XCTAssertFalse(names(fake, guestZone).contains(name(.trip, "chapter")))
        await engine.stop()
    }

    /// `moments-shared` and the own zone end up the same with a guest zone
    /// next to them, and nobody hears of it under their name.
    func testTheOtherZonesDoNotNotice() async throws {
        var results: [(shared: Set<String>, own: Set<String>)] = []
        for withGuest in [false, true] {
            container = try library()
            spaces.withLock { $0 = [] }
            let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
            let engine = try await start(fake, folder: "same-\(withGuest)")
            if withGuest { try await engine.registerGuestSlot(registration) }
            await passes(engine, 6)
            results.append((names(fake, sharedZone), names(fake, ownZone)))
            let known = await engine.currentZoneKeys(space: .shared)
            XCTAssertFalse(known.isEmpty)
            XCTAssertEqual(spaces.withLock { $0.last }, known, "Guest zone or not, the space is moments-shared")
            let status = await engine.status(for: .shared)
            XCTAssertEqual(status.pendingCount, 0)
            await engine.stop()
        }
        XCTAssertEqual(results[0].shared, results[1].shared)
        XCTAssertEqual(results[0].own, results[1].own)
    }

    /// A zone that is gone is told once, by its ID, and never made again.
    func testAGoneZoneIsToldAndNotMadeAgain() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone],
                                        initialRecords: [try photo(of: "_synthetic-guest")])
        try shareWithGuest()
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine, 6)
        let held = await engine.currentZoneKeys(zoneID: guestZone)
        XCTAssertTrue(held.contains(SyncRecordKey(.mediaItem, "guest-photo")))
        fake.removeZone(guestZone)
        // Read again, as after a launch.
        await engine.stop()
        let second = try await start(fake)
        try await second.registerGuestSlot(registration)
        await passes(second, 6)
        XCTAssertEqual(events.withLock { $0 }, [.ended])
        XCTAssertFalse(fake.hasZone(guestZone))
        XCTAssertEqual(fake.zoneSaveCount(for: guestZone), 0)
        XCTAssertTrue(try hasPhoto(), "What happens to it is not the engine's to decide")
        let still = await second.currentZoneKeys(zoneID: guestZone)
        XCTAssertEqual(still, held)
        let shared = await second.currentZoneKeys(space: .shared)
        XCTAssertFalse(shared.isEmpty, "moments-shared goes on")
        await second.stop()
    }

    func testAShareRecordIsToldByZoneAlsoBeforeTheGuestIsKnown() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await engine.applyFetched(modifications: [CKShare(recordZoneID: guestZone)], deletions: [])
        XCTAssertEqual(events.withLock { $0 }, [.shareChanged])
        await engine.stop()
    }

    /// Stopping with one person leaves the others and, when asked, what the zone held.
    func testStoppingOneZoneLeavesTheOthers() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone],
                                        initialRecords: [try photo(of: "_synthetic-guest")])
        try save { $0.join(accountID: "_synthetic-guest", at: t0) }
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine, 6)
        let before = (await engine.currentZoneKeys(space: .shared), await engine.currentZoneKeys(space: .own))
        try await engine.unregisterGuestSlot(zoneID: guestZone)
        try await engine.registerGuestSlot(registration)
        var held = await engine.currentZoneKeys(zoneID: guestZone)
        XCTAssertFalse(held.isEmpty)
        try await engine.unregisterGuestSlot(zoneID: guestZone, forgetState: true)
        try await engine.registerGuestSlot(registration)
        held = await engine.currentZoneKeys(zoneID: guestZone)
        XCTAssertTrue(held.isEmpty)
        let after = (await engine.currentZoneKeys(space: .shared), await engine.currentZoneKeys(space: .own))
        XCTAssertEqual(before.0, after.0)
        XCTAssertEqual(before.1, after.1)
        await engine.stop()
    }

    /// What leaving asks: how much has not gone, also words still being written.
    func testWhatAZoneStillLacksIsCountedOnceItWasRead() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        try shareWithGuest()
        let engine = try await start(fake)
        let zone = guestZone, key = SyncRecordKey(.memory, "words"), box = "test-\(UUID().uuidString)"
        var count = await engine.unsentCount(zoneID: zone)
        XCTAssertNil(count, "Not registered")
        try await engine.registerGuestSlot(registration)
        count = await engine.unsentCount(zoneID: zone)
        XCTAssertNil(count, "Not read: nothing waiting would be a guess")
        await passes(engine, 6)
        count = await engine.unsentCount(zoneID: zone)
        XCTAssertEqual(count, 0)

        // A comparison that gives up leaves no older count standing.
        await engine.owesComparison(zoneID: zone)
        _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), ownerScopeIsCurrent: { false })
        count = await engine.unsentCount(zoneID: zone)
        XCTAssertNil(count)
        await passes(engine, 2)
        count = await engine.unsentCount(zoneID: zone)
        XCTAssertEqual(count, 0)

        defer { UnfinishedWords.shared.left(box) }
        UnfinishedWords.shared.willSave([key], in: box)
        let context = ModelContext(container)
        let words = try XCTUnwrap(SyncModelCoding.find(Memory.self, #Predicate { $0.id == "words" }, in: context))
        words.text = "mine, and more"
        words.updatedAt = t0.addingTimeInterval(60)
        try context.save()
        await passes(engine, 2)
        count = await engine.unsentCount(zoneID: zone)
        XCTAssertEqual(count, 1)
        await engine.finishWords(zoneID: zone)
        XCTAssertFalse(UnfinishedWords.shared.holds(key))
        await passes(engine, 2)
        count = await engine.unsentCount(zoneID: zone)
        XCTAssertEqual(count, 0)
        await engine.stop()
    }

    /// Closed on another device: nothing more is read from the zone here.
    func testAZoneClosedInTheLedgerIsShut() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        try save { $0.join(accountID: "_synthetic-guest", at: t0) }
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine, 6)
        try save { $0.close(at: t0.addingTimeInterval(60)) }
        await engine.refreshGuestSlots()
        fake.seedRecord(try photo(of: "_synthetic-guest"))
        await passes(engine)
        let guest = await engine.testGuest(guestZone)
        XCTAssertEqual(guest?.isShut, true)
        XCTAssertFalse(try hasPhoto())
        await engine.stop()
    }

    /// Two of the owner's devices: what each knows adds up, in either order,
    /// and nothing that arrives makes a device forget who was let in.
    func testTheLedgerTravelsAndIsNeverForgotten() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        try save { $0.join(accountID: "_synthetic-guest", at: t0) }
        let first = try await start(fake)
        await passes(first)
        await first.stop()

        container = try library()
        try save { $0.scope.record(tripID: "chapter", shared: true, at: t0) }
        let second = try await start(fake, folder: "b")
        await passes(second, 6)
        let ledger = CrossDeviceSyncKeys.loadGuestLedger(id: guestID, from: container)
        XCTAssertEqual(ledger?.guestAccountID, "_synthetic-guest")
        XCTAssertEqual(ledger?.sharedTripIDs, ["chapter"])

        let name = OwnZoneRecordName.make(
            type: .peopleGroup, wireID: CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: GuestZone.decisionKey(for: guestID)), key: ownKey)
        let record = try XCTUnwrap(fake.records(in: ownZone).first { $0.recordID.recordName == name })
        await second.applyFetched(modifications: [], deletions: [(id: record.recordID, type: record.recordType)])
        XCTAssertEqual(CrossDeviceSyncKeys.loadGuestLedger(id: guestID, from: container), ledger)
        await second.stop()
    }
}
