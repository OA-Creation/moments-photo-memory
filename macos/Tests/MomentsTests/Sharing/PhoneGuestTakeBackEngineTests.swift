import CloudKit
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// A guest's iPhone takes back the photos they made private, with its two
/// engines as they run in the app: one for the own zone, one for the zone of
/// the person who shares with them. What may leave is in the package's
/// `PhoneGuestTakeBackTests`; here it is when the engines ask, send and stop.
@MainActor
final class PhoneGuestTakeBackEngineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let zoneName = "0f8fad5b-d9cb-469f-a165-70867728950e"
    private let me = "_synthetic-guest", host = "_synthetic-host"
    private let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let partnerZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_synthetic-partner")
    private var hostZone: CKRecordZone.ID { .init(zoneName: GuestZone.zoneName(for: zoneName), ownerName: host) }
    private let ownKey = Data(repeating: 0x46, count: 32)
    private let clock = OSAllocatedUnfairLock(initialState: Date.now)
    private let events = OSAllocatedUnfairLock<[GuestZoneEvent]>(initialState: [])
    private var folder: URL!
    private var container: ModelContainer!

    /// This person's phone while the app runs.
    private struct Phone {
        let own: CloudSyncEngine, shared: CloudSyncEngine
        let board: PlaceBoard

        func stop() async {
            await shared.stop()
            await own.stop()
        }
    }

    /// The two databases, which outlive the app.
    private struct Cloud {
        let own: FakeCloudSyncBackend, shared: FakeCloudSyncBackend
    }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "PhoneGuestTakeBackEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        container = try MomentsPersistence.makeContainer(inMemory: true)
        container.mainContext.insert(Trip(id: "private", name: "Private", updatedAt: t0))
        try container.mainContext.save()
    }

    override func tearDown() async throws {
        container = nil
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: The phone

    private var hostFolder: URL { GuestZone.engineFolder(accountFolder: folder, id: zoneName, owned: false) }

    /// As the controller builds and joins them. The app ran before, so both
    /// engines find CloudKit's state on disk and read their zones themselves.
    /// `invited` is one who is today's partner too, with `moments-shared` of
    /// somebody else: only their iPhone leaves making the own zone to a Mac.
    private func launch(_ cloud: Cloud, invited: Bool = false) async throws -> Phone {
        let token = Data("synthetic-token".utf8)
        try SyncStateStore(folder: folder.appending(path: "own")).saveEngineState(token, for: .privateDatabase)
        try SyncStateStore(folder: hostFolder).saveEngineState(token, for: .sharedDatabase)
        let partnerFolder: URL = folder.appending(path: "partner")
        if invited { try SyncStateStore(folder: partnerFolder).saveEngineState(token, for: .sharedDatabase) }
        let accounts = SyncAccountMap(currentAccountID: me, partnerAccountID: invited ? partnerZone.ownerName : nil)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews"))
        let own = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZone, stateFolder: folder.appending(path: "own"),
                          phonePushOnly: true, isPartner: invited, othersTripsProvider: { [] },
                          sharedZoneReadyProvider: { true }, recordNameKey: ownKey)],
            accounts: accounts, previews: previews, deviceID: "dev-guest-phone")
        var others: [CloudSyncEngine.ZoneRegistration] = [
            .init(kind: .guest(id: zoneName), zoneID: hostZone, stateFolder: hostFolder, phonePushOnly: true)
        ]
        if invited {
            others.insert(.init(space: .shared, zoneID: partnerZone, stateFolder: partnerFolder, phonePushOnly: true, isPartner: true), at: 0)
        }
        let shared = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase, zones: others,
            accounts: accounts, previews: previews, deviceID: "dev-guest-phone")
        let phone = Phone(own: own, shared: shared, board: PlaceBoard())
        let guests = GuestBoard(zones: [hostZone])
        let holds = OSAllocatedUnfairLock<[CKRecordZone.ID: Set<SyncRecordKey>]>(initialState: [:])
        let drops = OSAllocatedUnfairLock<Set<SyncRecordKey>>(initialState: [])
        for engine in [shared, own] {
            await engine.setOwnZoneDrops(drops)
            await engine.setPlaceBoard(phone.board)
            await engine.setGuestBoard(guests)
            await engine.setExternalZoneHoldByZoneID { (zoneID: CKRecordZone.ID, key: SyncRecordKey) -> Bool in
                holds.withLock { zones in zones.contains { $0.key != zoneID && $0.value.contains(key) } }
            }
            await engine.setZoneMembershipByZoneHandler { (zoneID: CKRecordZone.ID, kind: ZoneSlotKind, keys: Set<SyncRecordKey>) -> Void in
                if kind == .own { holds.withLock { $0[zoneID] = keys } }
            }
        }
        let events = self.events
        await shared.setGuestZoneHandler { (_: CKRecordZone.ID, event: GuestZoneEvent) -> Void in events.withLock { $0.append(event) } }
        for (engine, fake) in [(shared, cloud.shared), (own, cloud.own)] {
            await engine.testAttachFakeSyncBackend(fake)
            await answer(engine, with: nil)
            await engine.start()
        }
        return phone
    }

    /// What iCloud says to each read: `nil` lets the fake server answer.
    private func answer(_ engine: CloudSyncEngine, with error: CKError.Code?) async {
        let clock = self.clock
        guard let error else {
            return await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        }
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: { _, _ in CKError(error) })
    }

    /// As the controller does each time: the own zone goes first, and what
    /// could not go asks for the next pass.
    private func pass(_ phone: Phone, saved: Set<SyncRecordKey> = [], readsHost: Bool = false, after wait: TimeInterval = 20) async {
        clock.withLock { $0 = $0.addingTimeInterval(wait) }
        await phone.shared.phoneSyncPrepare(saved: saved, deleted: [])
        await phone.own.phoneSyncPrepare(saved: saved, deleted: [])
        phone.board.beginPass()
        _ = await phone.own.syncNow()
        _ = await phone.shared.syncNow(readZone: readsHost)
        phone.board.endPass()
        await phone.shared.scheduleOwnZoneRead()
    }

    private func passes(_ phone: Phone, _ count: Int, readsHost: Bool = false, after wait: TimeInterval = 20) async {
        for _ in 0..<count { await pass(phone, readsHost: readsHost, after: wait) }
    }

    // MARK: The scene

    private func name(_ type: SyncRecordType, _ id: String) -> String { SyncRecordName.make(type: type, id: id) }

    private func hostRecord(_ type: SyncRecordType, _ id: String, _ fields: [String: SyncValue]) throws -> CKRecord {
        var all = fields
        all[SyncSchema.idField] = .string(id)
        all["updatedAt"] = .date(t0)
        return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: type, id: id, fields: all), space: .shared, recordName: name(type, id),
            zoneID: hostZone, systemFields: nil, assetFile: { _ in nil }))
    }

    private func names(_ fake: FakeCloudSyncBackend, _ zone: CKRecordZone.ID) -> Set<String> {
        Set(fake.records(in: zone).map(\.recordID.recordName))
    }

    private func held(_ cloud: Cloud) -> Set<String> { names(cloud.shared, hostZone) }
    private func hasPhoto(_ cloud: Cloud) -> Bool { held(cloud).contains(name(.mediaItem, "mine")) }

    /// What this person has in the host's zone and may take back.
    private var mine: Set<String> {
        [name(.mediaItem, "mine"), name(.memory, "words"), name(.comment, "reply"), name(.placeNote, "place-note")]
    }

    /// The host's chapter with a photo of this person's, their words on it, a
    /// reply to the host's words, and a note about its place.
    private func scene(ownZoneExists: Bool = true, invited: Bool = false) async throws -> (phone: Phone, cloud: Cloud) {
        let trip = try hostRecord(.trip, "chapter", ["name": .string("Chapter"), "updatedBy": .string(host)])
        let cloud = Cloud(
            own: FakeCloudSyncBackend(initialZones: ownZoneExists ? [ownZone] : []),
            shared: FakeCloudSyncBackend(initialZones: invited ? [partnerZone, hostZone] : [hostZone], initialRecords: [trip]))
        let phone = try await launch(cloud, invited: invited)
        await passes(phone, 4, readsHost: true)

        let context = container.mainContext
        let chapter = try XCTUnwrap(SyncModelCoding.find(Trip.self, #Predicate { $0.id == "chapter" }, in: context), "The chapter did not come")
        let place = Place(id: "spot", name: "Synthetic Bay", updatedAt: t0, updatedBy: MomentsAccount.localID)
        context.insert(place)
        context.insert(MediaItem(id: "mine", captureDate: t0, width: 100, height: 100, place: place, trip: chapter, updatedAt: t0))
        context.insert(Memory(id: "words", text: "mine", authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0, mediaID: "mine"))
        context.insert(PlaceNote(id: "place-note", placeName: "Synthetic Bay", text: "calm water", updatedAt: t0))
        try context.save()
        await pass(phone, saved: [
            SyncRecordKey(.place, "spot"), SyncRecordKey(.mediaItem, "mine"), SyncRecordKey(.memory, "words"), SyncRecordKey(.placeNote, "place-note")
        ])
        await passes(phone, 5, readsHost: true)

        cloud.shared.seedRecord(try hostRecord(.memory, "host-words", [
            "text": .string("theirs"), "authorAccountID": .string(host), "mediaID": .reference("mine"), "createdAt": .date(t0)]))
        await passes(phone, 2, readsHost: true)
        XCTAssertNotNil(try SyncModelCoding.find(Memory.self, #Predicate { $0.id == "host-words" }, in: ModelContext(container)), "The host's words did not come")
        context.insert(Comment(id: "reply", memoryID: "host-words", text: "mine", createdAt: t0, updatedAt: t0))
        try context.save()
        await pass(phone, saved: [SyncRecordKey(.comment, "reply")])
        await passes(phone, 5, readsHost: true)
        XCTAssertTrue(held(cloud).isSuperset(of: mine), "Set-up: the zone lacks \(mine.subtracting(held(cloud)).sorted())")
        XCTAssertEqual(cloud.shared.deleteRequests, [], "Set-up: something left already")
        XCTAssertEqual(cloud.own.hasZone(ownZone), ownZoneExists || !invited)
        return (phone, cloud)
    }

    private func makePrivate() throws {
        let context = container.mainContext
        let hidden = try XCTUnwrap(SyncModelCoding.find(Trip.self, #Predicate { $0.id == "private" }, in: context))
        let photo = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "mine" }, in: context))
        photo.trip = hidden
        photo.tripID = "private"
        photo.updatedAt = t0.addingTimeInterval(60)
        try context.save()
    }

    private let photo: Set<SyncRecordKey> = [SyncRecordKey(.mediaItem, "mine")]

    /// Whatever happens in the zone, the library keeps what this person made.
    private func assertNothingLostHere(_ line: UInt = #line) throws {
        let context = ModelContext(container)
        let kept = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "mine" }, in: context), "The photo is lost", line: line)
        XCTAssertEqual(kept.tripID, "private", line: line)
        XCTAssertNotNil(try SyncModelCoding.find(Memory.self, #Predicate { $0.id == "words" }, in: context), "The words are lost", line: line)
        XCTAssertNotNil(try SyncModelCoding.find(Comment.self, #Predicate { $0.id == "reply" }, in: context), "The reply is lost", line: line)
        XCTAssertNotNil(try SyncModelCoding.find(PlaceNote.self, #Predicate { $0.id == "place-note" }, in: context), "The note is lost", line: line)
    }

    // MARK: The share ends, or the guest leaves, while a removal waits

    /// The own zone can't be read, so the removal waits, and the host stops
    /// sharing. Nothing is sent any more, also once the own zone can be read,
    /// and nothing is lost here.
    func testAShareThatEndsWhileARemovalWaitsTakesNothingAlong() async throws {
        let (phone, cloud) = try await scene()
        await answer(phone.own, with: .networkFailure)
        try makePrivate()
        await pass(phone, saved: photo, after: 4_000)
        await passes(phone, 2, after: 4_000)
        XCTAssertTrue(hasPhoto(cloud), "Set-up: the removal does not wait")
        XCTAssertEqual(cloud.shared.deleteRequests, [], "Set-up: something left already")
        let saves = cloud.shared.saveRequests

        cloud.shared.removeZone(hostZone)
        await answer(phone.own, with: nil)
        await passes(phone, 6, after: 4_000)
        XCTAssertEqual(events.withLock { $0 }, [.ended])
        XCTAssertFalse(cloud.shared.hasZone(hostZone))
        XCTAssertEqual(cloud.shared.zoneSaveCount(for: hostZone), 0)
        XCTAssertEqual(cloud.shared.saveRequests, saves)
        XCTAssertEqual(cloud.shared.deleteRequests, [])
        try assertNothingLostHere()
        await phone.stop()

        // Nor after a restart, while the controller has not cleared up yet.
        let again = try await launch(cloud)
        await passes(again, 4, after: 4_000)
        XCTAssertEqual(cloud.shared.zoneSaveCount(for: hostZone), 0)
        XCTAssertEqual(cloud.shared.saveRequests, saves)
        XCTAssertEqual(cloud.shared.deleteRequests, [])
        try assertNothingLostHere()
        await again.stop()
    }

    /// The guest leaves by themselves while it waits: the zone's records are
    /// the host's from then on, and this phone does not touch them.
    func testAGuestWhoLeavesWhileARemovalWaitsTouchesNothing() async throws {
        let (phone, cloud) = try await scene()
        await answer(phone.own, with: .networkFailure)
        try makePrivate()
        await pass(phone, saved: photo, after: 4_000)
        await passes(phone, 2, after: 4_000)
        XCTAssertTrue(hasPhoto(cloud), "Set-up: the removal does not wait")
        let before = held(cloud), saves = cloud.shared.saveRequests

        let left = try await phone.shared.unregisterGuestSlot(zoneID: hostZone)
        XCTAssertTrue(left)
        await answer(phone.own, with: nil)
        await passes(phone, 6, after: 4_000)
        XCTAssertEqual(held(cloud), before)
        XCTAssertEqual(cloud.shared.saveRequests, saves)
        XCTAssertEqual(cloud.shared.deleteRequests, [])
        try assertNothingLostHere()
        await phone.stop()
    }

    // MARK: When it leaves

    /// Not after one read of the own zone, but after two that agree. The note
    /// about the place leaves first and the photo follows by itself.
    func testAPhotoLeavesAfterTwoReadsOfTheOwnZone() async throws {
        let (phone, cloud) = try await scene()
        try await assertLeavesAfterTwoReads(phone, cloud)
    }

    /// A guest who has only an iPhone and is in no `moments-shared`: their
    /// phone made the own zone, and that zone has to agree like any other.
    func testAPhotoLeavesAfterTwoReadsOfAnOwnZoneThePhoneMade() async throws {
        let (phone, cloud) = try await scene(ownZoneExists: false)
        XCTAssertEqual(cloud.own.zoneSaveCount(for: ownZone), 1)
        try await assertLeavesAfterTwoReads(phone, cloud)
    }

    private func assertLeavesAfterTwoReads(_ phone: Phone, _ cloud: Cloud) async throws {
        let before = held(cloud), reads = cloud.own.directReadAttemptCount(for: ownZone)
        try makePrivate()
        await pass(phone, saved: photo)
        var count = 1
        while hasPhoto(cloud), count < 10 {
            await pass(phone)
            count += 1
        }
        XCTAssertFalse(hasPhoto(cloud), "Still there after \(count) passes")
        XCTAssertGreaterThanOrEqual(cloud.own.directReadAttemptCount(for: ownZone) - reads, 2)
        XCTAssertGreaterThan(count, 1)
        await passes(phone, 3)
        XCTAssertTrue(held(cloud).isDisjoint(with: mine), "\(held(cloud).intersection(mine).sorted())")
        XCTAssertTrue(before.subtracting(held(cloud)).isSuperset(of: mine))
        XCTAssertTrue(held(cloud).isSuperset(of: [name(.trip, "chapter"), name(.memory, "host-words")]), "The host's own stays")

        func request(of record: String) -> Int? {
            cloud.shared.deleteRequests.firstIndex { (ids: [CKRecord.ID]) -> Bool in ids.contains { $0.recordName == record } }
        }
        let note = try XCTUnwrap(request(of: name(.placeNote, "place-note")))
        let photoItself = try XCTUnwrap(request(of: name(.mediaItem, "mine")))
        XCTAssertLessThan(note, photoItself, "The photo waits for the note's answer")
        try assertNothingLostHere()
        await phone.stop()
    }

    /// A guest who is today's partner too, with only an iPhone: it leaves the
    /// own zone to a Mac. iCloud has to say in two passes that there is none.
    func testWithoutAnOwnZoneAPhotoLeavesInALaterPass() async throws {
        let (phone, cloud) = try await scene(ownZoneExists: false, invited: true)
        try makePrivate()
        await pass(phone, saved: photo)
        XCTAssertTrue(hasPhoto(cloud), "Not in the first pass")
        await passes(phone, 5)
        XCTAssertFalse(hasPhoto(cloud))
        XCTAssertTrue(held(cloud).isDisjoint(with: mine), "\(held(cloud).intersection(mine).sorted())")
        XCTAssertEqual(cloud.own.zoneSaveCount(for: ownZone), 0)
        try assertNothingLostHere()
        await phone.stop()
    }

    /// Nobody touches the phone after the photo was made private: what waits
    /// asks for each next pass, and for none once the photo has gone.
    func testWaitingAsksForThePassesAndThenStops() async throws {
        let (phone, cloud) = try await scene()
        var isPlanned = await phone.shared.testOwnZoneReadIsScheduled()
        XCTAssertFalse(isPlanned, "Set-up: something waits already")
        try makePrivate()
        await pass(phone, saved: photo)
        var count = 0
        isPlanned = await phone.shared.testOwnZoneReadIsScheduled()
        while isPlanned, count < 12 {
            await phone.shared.ownZoneReadIsDue()
            await pass(phone)
            count += 1
            isPlanned = await phone.shared.testOwnZoneReadIsScheduled()
        }
        XCTAssertFalse(isPlanned, "Still asking after \(count) passes")
        XCTAssertFalse(hasPhoto(cloud), "Stopped asking after \(count) passes")
        XCTAssertTrue(held(cloud).isDisjoint(with: mine))
        await phone.stop()
    }

    /// While the own zone can't be read nothing leaves. It goes after the next
    /// good reads.
    func testNothingLeavesWhileTheOwnZoneCannotBeRead() async throws {
        let (phone, cloud) = try await scene()
        let before = held(cloud)
        await answer(phone.own, with: .networkFailure)
        try makePrivate()
        await pass(phone, saved: photo, after: 4_000)
        await passes(phone, 5, after: 4_000)
        XCTAssertEqual(held(cloud), before)
        XCTAssertEqual(cloud.shared.deleteRequests, [])

        await answer(phone.own, with: nil)
        await passes(phone, 8, after: 4_000)
        XCTAssertTrue(held(cloud).isDisjoint(with: mine), "\(held(cloud).intersection(mine).sorted())")
        try assertNothingLostHere()
        await phone.stop()
    }

    /// iCloud took the deletions, the answer was lost and the app was closed.
    /// The next launch reads that they are gone from the zone: none of it is
    /// taken for a deletion by the host.
    func testNothingIsLostWithTheAnswerToADeletion() async throws {
        let (phone, cloud) = try await scene()
        // The note's answer comes, or the photo would never go.
        let unanswered: Set<String> = mine.subtracting([name(.placeNote, "place-note")])
        cloud.shared.losesDeleteAnswers.withLock { $0 = unanswered }
        try makePrivate()
        await pass(phone, saved: photo)
        var count = 1
        while hasPhoto(cloud), count < 10 {
            await pass(phone)
            count += 1
        }
        XCTAssertFalse(hasPhoto(cloud), "Set-up: the photo did not leave in \(count) passes")
        await phone.stop()

        cloud.shared.losesDeleteAnswers.withLock { $0 = [] }
        let again = try await launch(cloud)
        await passes(again, 10, readsHost: true)
        try assertNothingLostHere()
        XCTAssertTrue(held(cloud).isDisjoint(with: mine), "\(held(cloud).intersection(mine).sorted())")
        await again.stop()
        try assertNothingLostHere()
    }
}
