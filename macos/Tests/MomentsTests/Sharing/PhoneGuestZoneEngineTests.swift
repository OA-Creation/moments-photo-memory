import CloudKit
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// The iPhone's engine with the zone of one more person: what it sends and
/// takes out, that a guest sees nothing of the partner, that today's partner
/// notices nothing, and when it makes this person's own zone.
/// The random runs with several people are in the package's tests.
@MainActor
final class PhoneGuestZoneEngineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let guestID = "0f8fad5b-d9cb-469f-a165-70867728950e"
    private let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private var guestZone: CKRecordZone.ID { .init(zoneName: GuestZone.zoneName(for: guestID), ownerName: CKCurrentUserDefaultName) }
    private let ownKey = Data(repeating: 0x45, count: 32)
    private let clock = OSAllocatedUnfairLock(initialState: Date.now)
    private var folder: URL!
    /// The invited person's two engines tell each other through it.
    private var board: PlaceBoard?
    private var container: ModelContainer!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "PhoneGuestZoneEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        container = try library()
    }

    override func tearDown() async throws {
        container = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func library() throws -> ModelContainer {
        let made = try MomentsPersistence.makeContainer(inMemory: true)
        let trip = Trip(id: "chapter", name: "Chapter", updatedAt: t0)
        made.mainContext.insert(trip)
        made.mainContext.insert(MediaItem(id: "photo", captureDate: t0, width: 100, height: 100, trip: trip, updatedAt: t0))
        made.mainContext.insert(Memory(id: "words", text: "mine", authorAccountID: MomentsAccount.localID,
                                       createdAt: t0, updatedAt: t0, mediaID: "photo"))
        try made.mainContext.save()
        return made
    }

    private var registration: CloudSyncEngine.ZoneRegistration {
        .init(kind: .guest(id: guestID), zoneID: guestZone,
              stateFolder: GuestZone.engineFolder(accountFolder: folder, id: guestID, owned: true),
              phonePushOnly: true, isOwner: true)
    }

    /// The owner's iPhone. `invited` is one who is today's partner's guest
    /// themselves: their engine for the private database has no `moments-shared`.
    private func start(_ fake: FakeCloudSyncBackend, invited: Bool = false, folder name: String = "a") async throws -> CloudSyncEngine {
        var zones: [CloudSyncEngine.ZoneRegistration] = []
        if !invited {
            zones.append(.init(space: .shared, zoneID: sharedZone, stateFolder: folder.appending(path: "\(name)/shared"),
                               phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { ["chapter"] }))
        }
        zones.append(.init(space: .own, zoneID: ownZone, stateFolder: folder.appending(path: "\(name)/own"),
                           phonePushOnly: true, isPartner: invited, isOwner: !invited, recordNameKey: ownKey))
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase, zones: zones,
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), deviceID: "dev-phone-guests",
            coupleRitualsEnabled: { true })
        await engine.testAttachFakeSyncBackend(fake)
        await answer(engine, with: nil)
        board = invited ? PlaceBoard() : nil
        if let board { await engine.setPlaceBoard(board) }
        await engine.start()
        return engine
    }

    /// What iCloud says to each read: `nil` lets the fake server answer.
    private func answer(_ engine: CloudSyncEngine, with error: CKError.Code?) async {
        let clock = self.clock
        guard let error else {
            return await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        }
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: { _, _ in CKError(error) })
    }

    private func passes(
        _ engine: CloudSyncEngine, _ count: Int = 6, saved: Set<SyncRecordKey> = [], deleted: Set<SyncRecordKey> = [], every step: TimeInterval = 20
    ) async {
        for turn in 0..<count {
            clock.withLock { $0 = $0.addingTimeInterval(step) }
            await engine.phoneSyncPrepare(saved: turn == 0 ? saved : [], deleted: turn == 0 ? deleted : [])
            // As the controller does around each pass.
            board?.beginPass()
            _ = await engine.syncNow()
            board?.endPass()
        }
    }

    /// The app ran before. CloudKit's engine keeps its state on disk then, and
    /// a phone reads its zones again; on a first launch CloudKit's own fetch
    /// brings them, which the fake server does not do.
    private func launchedBefore(folder name: String = "a") throws {
        for zone in ["own", "shared"] {
            try SyncStateStore(folder: folder.appending(path: "\(name)/\(zone)"))
                .saveEngineState(Data("synthetic-token".utf8), for: .privateDatabase)
        }
    }

    private func save(_ change: (inout GuestLedger) -> Void) throws {
        var ledger = CrossDeviceSyncKeys.loadGuestLedger(id: guestID, from: container) ?? GuestLedger()
        change(&ledger)
        try CrossDeviceSyncKeys.saveGuestLedger(ledger, id: guestID, in: container.mainContext)
        try container.mainContext.save()
    }

    private func guestJoins(with trips: [String] = ["chapter"]) throws {
        try save {
            $0.join(accountID: "_synthetic-guest", at: t0)
            for trip in trips { $0.scope.record(tripID: trip, shared: true, at: t0) }
        }
    }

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

    private func guestsPhoto() throws -> CKRecord {
        let record = SyncRecord(type: .mediaItem, id: "guest-photo", fields: [
            SyncSchema.idField: .string("guest-photo"), "tripID": .reference("chapter"), "kindRaw": .string("photo"),
            "width": .int(100), "height": .int(100), "ownerAccountID": .string("_synthetic-guest"),
            "captureDate": .date(t0), "updatedAt": .date(t0), "updatedBy": .string("_synthetic-guest")])
        return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: record, space: .shared, recordName: name(.mediaItem, "guest-photo"),
            zoneID: guestZone, systemFields: nil, assetFile: { _ in nil }))
    }

    private func name(_ type: SyncRecordType, _ id: String) -> String { SyncRecordName.make(type: type, id: id) }

    private func names(_ fake: FakeCloudSyncBackend, _ zone: CKRecordZone.ID) -> Set<String> {
        Set(fake.records(in: zone).map(\.recordID.recordName))
    }

    private var ledgerName: String {
        OwnZoneRecordName.make(
            type: .peopleGroup, wireID: CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: GuestZone.decisionKey(for: guestID)), key: ownKey)
    }

    /// The phone reads, sends and keeps the partner out of the guest's zone.
    /// The other way round comes with `moments-shared` on the iPhone.
    func testAGuestDoesNotSeeWhatThePartnerMade() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [try guestsPhoto()])
        try addPhoto("partner-photo", chapter: "chapter", owner: "_synthetic-partner")
        container.mainContext.insert(Memory(
            id: "partner-words", text: "theirs", authorAccountID: "_synthetic-partner", createdAt: t0, updatedAt: t0, mediaID: "photo"))
        container.mainContext.insert(Memory(
            id: "on-guest", text: "mine", authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0, mediaID: "guest-photo"))
        try container.mainContext.save()
        try guestJoins()
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine, 8)

        XCTAssertTrue(names(fake, ownZone).contains(ledgerName), "The other devices learn of the guest")
        let guest = names(fake, guestZone)
        XCTAssertTrue(guest.isSuperset(of: [name(.trip, "chapter"), name(.mediaItem, "photo"), name(.memory, "words"), name(.memory, "on-guest")]))
        XCTAssertFalse(guest.contains(name(.mediaItem, "partner-photo")))
        XCTAssertFalse(guest.contains(name(.memory, "partner-words")))
        for record in fake.records(in: guestZone) {
            XCTAssertFalse(record.allKeys().contains { record[$0] as? String == "_synthetic-partner" }, record.recordID.recordName)
        }
        XCTAssertEqual(fake.zoneSaveCount(for: guestZone), 0)
        await engine.stop()
    }

    /// Nothing goes out before somebody joined, and a chapter taken back
    /// leaves the zone and stays on the phone.
    func testAGuestGetsOnlyTheirChapters() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        try addPhoto("other-photo", chapter: "other")
        try save { $0.scope.record(tripID: "other", shared: true, at: t0) }
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine)
        XCTAssertEqual(names(fake, guestZone), [], "Nobody joined")

        try save { $0.join(accountID: "_synthetic-guest", at: t0) }
        await engine.refreshGuestSlots()
        await passes(engine)
        XCTAssertTrue(names(fake, guestZone).contains(name(.mediaItem, "other-photo")))
        XCTAssertFalse(names(fake, guestZone).contains(name(.mediaItem, "photo")))
        XCTAssertFalse(names(fake, sharedZone).contains(name(.mediaItem, "other-photo")))

        try save {
            $0.scope.record(tripID: "other", shared: false, at: t0.addingTimeInterval(60))
            $0.scope.record(tripID: "chapter", shared: true, at: t0.addingTimeInterval(60))
        }
        await engine.refreshGuestSlots()
        await passes(engine)
        XCTAssertTrue(names(fake, guestZone).contains(name(.mediaItem, "photo")))
        XCTAssertFalse(names(fake, guestZone).contains(name(.mediaItem, "other-photo")))
        XCTAssertFalse(names(fake, guestZone).contains(name(.trip, "other")))
        XCTAssertNotNil(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "other-photo" }, in: ModelContext(container)))
        await engine.stop()
    }

    /// Made private on another of this person's devices, or here: the photo
    /// leaves the guest's zone with the words on it and stays in the library.
    /// In Recently Deleted, the guest's app is told so.
    func testAPhotoMadePrivateLeavesTheZone() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        try addPhoto("second", chapter: "chapter")
        try guestJoins()
        let engine = try await start(fake)
        try await engine.registerGuestSlot(registration)
        await passes(engine)
        XCTAssertTrue(names(fake, guestZone).isSuperset(of: [name(.mediaItem, "photo"), name(.memory, "words"), name(.mediaItem, "second")]))

        let context = container.mainContext
        let hidden = Trip(id: "private", name: "Private", updatedAt: t0)
        context.insert(hidden)
        let photo = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "photo" }, in: context))
        photo.trip = hidden
        photo.updatedAt = t0.addingTimeInterval(60)
        let second = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "second" }, in: context))
        second.deletedAt = t0.addingTimeInterval(60)
        second.updatedAt = t0.addingTimeInterval(60)
        try context.save()
        await passes(engine, 8, saved: [
            SyncRecordKey(.trip, "private"), SyncRecordKey(.mediaItem, "photo"), SyncRecordKey(.mediaItem, "second")
        ])
        let held = names(fake, guestZone)
        XCTAssertFalse(held.contains(name(.mediaItem, "photo")))
        XCTAssertFalse(held.contains(name(.memory, "words")))
        XCTAssertFalse(held.contains(name(.trip, "private")))
        let marked = fake.records(in: guestZone).first { $0.recordID.recordName == name(.mediaItem, "second") }
        XCTAssertNotNil(marked?["deletedAt"])
        XCTAssertNotNil(try SyncModelCoding.find(Memory.self, #Predicate { $0.id == "words" }, in: ModelContext(container)))
        await engine.stop()
    }

    /// With an invitation nobody answered, `moments-shared` holds the same as without one.
    func testTodaysPartnerNoticesNothing() async throws {
        var held: [Set<String>] = []
        for withGuest in [false, true] {
            container = try library()
            let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
            try launchedBefore(folder: "same-\(withGuest)")
            let engine = try await start(fake, folder: "same-\(withGuest)")
            if withGuest { try await engine.registerGuestSlot(registration) }
            await passes(engine)
            await passes(engine, saved: [SyncRecordKey(.memory, "words")])
            held.append(names(fake, sharedZone))
            await engine.stop()
        }
        XCTAssertTrue(held[0].contains(name(.memory, "words")))
        XCTAssertEqual(held[0], held[1])
    }

    /// Chapters of someone whose guest this person is stay out of this
    /// person's own zone and of their guest's.
    func testAnotherPersonsChaptersAreNotPassedOn() async throws {
        let theirZone = CKRecordZone.ID(zoneName: GuestZone.zoneName(for: guestID), ownerName: "_synthetic-host")
        let board = GuestBoard(zones: [theirZone])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        try guestJoins()
        let engine = try await start(fake)
        await engine.setGuestBoard(board)
        try await engine.registerGuestSlot(registration)
        let trip = OwnZoneRecordName.make(type: .trip, wireID: "chapter", key: ownKey)
        await passes(engine)
        XCTAssertFalse(names(fake, ownZone).contains(trip))
        XCTAssertEqual(names(fake, guestZone), [], "Whose chapters came is not known yet")

        board.note(["chapter"], from: theirZone)
        await passes(engine)
        XCTAssertFalse(names(fake, ownZone).contains(trip))
        XCTAssertFalse(names(fake, guestZone).contains(name(.trip, "chapter")))
        await engine.stop()
    }

    /// While it is not known whose chapters came, the own zone takes nothing
    /// new, but what was deleted here by hand still leaves it.
    func testADeletionDoesNotWaitForTheHosts() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let day = MilestoneDate(id: "day", title: "Day", dayKey: "2023-01-01", createdAt: t0, updatedAt: t0)
        container.mainContext.insert(day)
        try container.mainContext.save()
        let engine = try await start(fake)
        let key = SyncRecordKey(.milestoneDate, "day")
        await passes(engine, saved: [key])
        let name = OwnZoneRecordName.make(type: .milestoneDate, wireID: "day", key: ownKey)
        XCTAssertTrue(names(fake, ownZone).contains(name))

        let theirZone = CKRecordZone.ID(zoneName: GuestZone.zoneName(for: guestID), ownerName: "_synthetic-host")
        await engine.setGuestBoard(GuestBoard(zones: [theirZone]))
        let note = CollectionMemory(id: "note", scope: .trip, scopeKey: "chapter", text: "note", authorAccountID: MomentsAccount.localID)
        container.mainContext.insert(note)
        container.mainContext.delete(day)
        try container.mainContext.save()
        await passes(engine, saved: [SyncRecordKey(.collectionMemory, "note")], deleted: [key])
        XCTAssertFalse(names(fake, ownZone).contains(name))
        XCTAssertFalse(names(fake, ownZone).contains(OwnZoneRecordName.make(type: .collectionMemory, wireID: "note", key: ownKey)))
        await engine.stop()
    }

    /// The invited person has only an iPhone and shares with someone. Without
    /// an own zone nobody could be let in, so the phone makes it, but only
    /// once iCloud itself said that there is none.
    func testTheOwnZoneIsMadeOnlyWhenICloudSaysThereIsNone() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [guestZone])
        try guestJoins()
        let engine = try await start(fake, invited: true)
        try await engine.registerGuestSlot(registration)
        let noAnswer: [CKError.Code] = [
            .networkUnavailable, .networkFailure, .serverResponseLost, .serviceUnavailable,
            .requestRateLimited, .notAuthenticated, .internalError
        ]
        for code in noAnswer {
            await answer(engine, with: code)
            await passes(engine, 2, every: 4_000)
            XCTAssertEqual(fake.zoneSaveCount(for: ownZone), 0, "\(code) does not say that there is none")
            XCTAssertFalse(fake.pendingZoneSaves.contains(ownZone), "\(code) does not say that there is none")
            XCTAssertEqual(names(fake, guestZone), [], "Nothing goes out before the ledger is in the own zone")
        }
        await answer(engine, with: nil)
        await passes(engine, 8, every: 4_000)
        XCTAssertEqual(fake.zoneSaveCount(for: ownZone), 1)
        XCTAssertTrue(names(fake, ownZone).contains(ledgerName))
        XCTAssertTrue(names(fake, guestZone).contains(name(.mediaItem, "photo")))
        await engine.stop()
    }

    /// Without anybody to let in, that iPhone still leaves the own zone to a Mac.
    func testAnInvitedPersonWithoutGuestsMakesNoOwnZone() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [])
        let engine = try await start(fake, invited: true)
        await passes(engine, 6, saved: [SyncRecordKey(.memory, "words")])
        XCTAssertEqual(fake.zoneSaveCount(for: ownZone), 0)
        await engine.stop()
    }

    /// An own zone that a Mac made is read, never made again.
    func testAnOwnZoneThatIsThereIsReadFirst() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [ownZone, guestZone])
        try guestJoins()
        let engine = try await start(fake, invited: true)
        try await engine.registerGuestSlot(registration)
        await passes(engine, 8)
        XCTAssertEqual(fake.zoneSaveCount(for: ownZone), 0)
        XCTAssertTrue(names(fake, guestZone).contains(name(.mediaItem, "photo")))
        await engine.stop()
    }

    /// An owner's iPhone with nothing to send makes no own zone, but the board
    /// hears that there is none, and only from iCloud itself.
    func testTheBoardHearsThatThereIsNoOwnZone() async throws {
        container = try MomentsPersistence.makeContainer(inMemory: true)
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone])
        let engine = try await start(fake)
        let board = GuestBoard()
        await engine.setGuestBoard(board)
        await answer(engine, with: .networkFailure)
        await passes(engine, 2, every: 4_000)
        XCTAssertEqual(board.ownZoneAnswer, .notRead)
        await answer(engine, with: nil)
        await passes(engine, 2, every: 4_000)
        XCTAssertEqual(board.ownZoneAnswer, .doesNotExist)
        XCTAssertEqual(fake.zoneSaveCount(for: ownZone), 0)
        await engine.stop()
    }

    /// While the own zone can't be read, nothing goes to a guest or comes in.
    func testAnUnreadOwnZoneKeepsTheGuestZoneShut() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [try guestsPhoto()])
        try guestJoins()
        let engine = try await start(fake)
        await engine.setGuestBoard(GuestBoard())
        try await engine.registerGuestSlot(registration)
        await answer(engine, with: .networkFailure)
        await passes(engine, 3, every: 4_000)
        let guest = await engine.testGuest(guestZone)
        XCTAssertEqual(guest?.isShut, true)
        XCTAssertEqual(names(fake, guestZone), [name(.mediaItem, "guest-photo")])
        XCTAssertNil(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "guest-photo" }, in: ModelContext(container)))
        await engine.stop()
    }

    /// Leaving `moments-shared` clears what the phone knew of the guest zones
    /// and takes everything received out of the library. No zone loses
    /// anything by that, and what is still shared comes back.
    func testWhatLeftTheLibraryStaysInTheGuestZone() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [try guestsPhoto()])
        try guestJoins()
        let first = try await start(fake)
        try await first.registerGuestSlot(registration)
        await passes(first, 8)
        let before = names(fake, guestZone)
        XCTAssertTrue(before.isSuperset(of: [name(.mediaItem, "guest-photo"), name(.mediaItem, "photo")]))
        await first.stop()

        try SyncStateStore(folder: registration.stateFolder).reset()
        let context = ModelContext(container)
        let received = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "guest-photo" }, in: context))
        context.delete(received)
        try context.save()

        try launchedBefore()
        let again = try await start(fake)
        try await again.registerGuestSlot(registration)
        // The save above reaches the phone's writers as deletions made here.
        await passes(again, 8, deleted: [SyncRecordKey(.mediaItem, "guest-photo")])
        XCTAssertEqual(names(fake, guestZone), before)
        XCTAssertNotNil(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "guest-photo" }, in: ModelContext(container)))
        await again.stop()
    }

    private var waiting: [String] {
        let common = SharedPreviewFiles(folder: folder.appending(path: "previews"))
        return (try? FileManager.default.contentsOfDirectory(atPath: common.madeFolder.appending(path: guestID).path)) ?? []
    }

    /// A photo whose original is not on the phone gets its picture from the
    /// own zone, for the guest alone: neither the common folder nor today's
    /// partner has it afterwards. A chapter added later is no different.
    func testTheGuestGetsPicturesFromTheOwnZone() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [try guestsPhoto()])
        try addPhoto("other-photo", chapter: "other")
        try addPhoto("partner-photo", chapter: "chapter", owner: "_synthetic-partner")
        try guestJoins()
        let engine = try await start(fake)
        let asked = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        await engine.setOwnPreviewFetch { (id: String) async -> Data? in
            asked.withLock { _ = $0.insert(id) }
            return Data("synthetic \(id)".utf8)
        }
        try await engine.registerGuestSlot(registration)
        await picturePasses(engine)
        let first = name(.previewAsset, SharedPreview.recordID(mediaID: "photo"))
        let second = name(.previewAsset, SharedPreview.recordID(mediaID: "other-photo"))
        XCTAssertTrue(names(fake, guestZone).contains(first))
        XCTAssertFalse(names(fake, guestZone).contains(second))
        XCTAssertEqual(asked.withLock { $0 }, ["photo"], "Only this person's")

        try save { $0.scope.record(tripID: "other", shared: true, at: t0.addingTimeInterval(60)) }
        await engine.refreshGuestSlots()
        await picturePasses(engine)
        XCTAssertTrue(names(fake, guestZone).contains(second))
        XCTAssertEqual(asked.withLock { $0 }, ["photo", "other-photo"])
        for photo in ["photo", "other-photo"] {
            let common = SharedPreviewFiles(folder: folder.appending(path: "previews"))
            XCTAssertNil(common.data(mediaID: photo))
        }
        XCTAssertTrue(names(fake, sharedZone).isDisjoint(with: [first, second]))
        await engine.stop()
    }

    /// The engine is stopped while a picture is on its way: another one may
    /// have the zone's folder by then, so nothing is written. The same engine
    /// started again makes it anew.
    func testAStoppedEngineKeepsNoPicture() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        try guestJoins()
        let engine = try await start(fake)
        let stops = OSAllocatedUnfairLock(initialState: true)
        await engine.setOwnPreviewFetch { (_: String) async -> Data? in
            let isFirst: Bool = stops.withLock { (value: inout Bool) -> Bool in
                defer { value = false }
                return value
            }
            if isFirst { await engine.stop() }
            return Data("synthetic".utf8)
        }
        try await engine.registerGuestSlot(registration)
        await picturePasses(engine)
        let picture = SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "photo"))
        XCTAssertFalse(stops.withLock { $0 }, "It was asked for")
        XCTAssertEqual(waiting, [])
        XCTAssertFalse(try SyncStateStore(folder: registration.stateFolder).loadPending().keys(for: .save).contains(picture))

        try launchedBefore()
        await engine.start()
        await picturePasses(engine)
        XCTAssertTrue(names(fake, guestZone).contains(name(.previewAsset, picture.id)))
        await engine.stop()
    }

    private func picturePasses(_ engine: CloudSyncEngine) async {
        for _ in 0..<8 {
            await passes(engine, 1)
            await engine.waitForGuestPictures()
        }
    }
}
