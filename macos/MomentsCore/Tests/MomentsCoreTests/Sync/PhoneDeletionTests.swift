import Foundation
import XCTest
@testable import MomentsCore

/// Deletions made by hand on the iPhone (``PhoneDeletion``) reach every zone,
/// wherever the app ends on the way. All records are synthetic.
final class PhoneDeletionTests: XCTestCase {
    private let trip = SyncFixtures.trip("t1", name: "Shared chapter")
    private let photo = SyncFixtures.media("m1", trip: "t1", day: "2023-11-14")
    private let words = SyncFixtures.memory("mem1", media: "m1", text: "his words")
    private let earlier = PhoneRuleFixtures.revision("r1", of: "mem1", by: SyncAccountMap.localAlias)
    private let wordsKey = SyncRecordKey(.memory, "mem1")
    private let earlierKey = SyncRecordKey(.memoryRevision, "r1")
    private let noted = Date(timeIntervalSince1970: 1_700_000_900)

    private var shared: InMemorySyncServer!
    private var own: InMemorySyncServer!
    private var phone: Phone!

    /// His iPhone: one library, a zone each for the share and for himself,
    /// and the notes the library keeps.
    private final class Phone {
        let local = InMemorySyncLocalStore([])
        var notes = Set<PhoneDeletion>()
        let servers: [SyncSpace: InMemorySyncServer]
        let folders: [SyncSpace: URL] = [.shared: SyncFixtures.temporaryFolder(), .own: SyncFixtures.temporaryFolder()]
        private(set) var writers: [SyncSpace: PhoneSyncWriter] = [:]
        private var drivers: [SyncSpace: InMemorySyncDriver] = [:]

        init(shared: InMemorySyncServer, own: InMemorySyncServer) throws {
            servers = [.shared: shared, .own: own]
            try open()
        }

        deinit { for folder in folders.values { try? FileManager.default.removeItem(at: folder) } }

        /// Everything in memory is gone; the library and the files stay.
        func open() throws {
            let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)
            for (space, folder) in folders {
                let coordinator = SyncCoordinator(
                    accounts: accounts, state: try SyncStateStore(folder: folder),
                    database: .privateDatabase, space: space, local: local
                )
                let zone: PhoneWriteRule.Zone = space == .shared ? .shared : .own(belongs: { _ in true })
                drivers[space] = InMemorySyncDriver(coordinator: coordinator, server: servers[space]!)
                writers[space] = PhoneSyncWriter(coordinator: coordinator, zone: zone)
            }
        }

        func fetch() throws {
            for space in [SyncSpace.shared, .own] {
                drivers[space]!.fetch()
                try writers[space]!.coordinator.flush()
            }
        }

        func send() throws {
            for space in [SyncSpace.shared, .own] {
                drivers[space]!.send()
                try writers[space]!.coordinator.flush()
            }
        }

        /// One save of the library: the records go and the notes come.
        func delete(_ keys: Set<SyncRecordKey>, at: Date) {
            for key in keys {
                local.remove(key)
                notes = notes.filter { $0.key != key }
                notes.insert(PhoneDeletion(key, at: at))
            }
        }

        func take(in spaces: [SyncSpace]) throws -> PhoneDeletion.Pass {
            try PhoneDeletion.take(notes, isHere: { self.local.record(for: $0) != nil }, writers: spaces.map { writers[$0]! })
        }

        func pass(in spaces: [SyncSpace] = [.shared, .own], hasShare: Bool = true) throws {
            let took = try take(in: spaces)
            notes.subtract(PhoneDeletion.settled(notes, by: [took], hasShare: hasShare))
        }

        func queued(_ key: SyncRecordKey, in space: SyncSpace) -> SyncPendingChange? {
            writers[space]!.coordinator.pending.pending(key)
        }
    }

    override func setUpWithError() throws {
        shared = InMemorySyncServer()
        own = InMemorySyncServer()
        // His Mac put the chapter into both zones.
        for server in [shared!, own!] {
            for record in [trip, photo, words, earlier] { put(record, on: server) }
        }
        phone = try Phone(shared: shared, own: own)
        try phone.fetch()
        XCTAssertNotNil(phone.local.record(for: wordsKey))
    }

    private func put(_ record: SyncRecord, on server: InMemorySyncServer) {
        let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)
        _ = server.save(accounts.toWire(record), recordName: SyncRecordName.make(type: record.type, id: record.id), systemFields: nil)
    }

    private func holds(_ server: InMemorySyncServer, _ key: SyncRecordKey) -> Bool {
        server.record(type: key.type, recordName: SyncRecordName.make(type: key.type, id: key.id)) != nil
    }

    // MARK: The app ends on the way

    func testTheAppEndsRightAfterTheDeletion() throws {
        phone.delete([wordsKey, earlierKey], at: noted)
        try phone.open()

        try phone.pass()
        XCTAssertEqual(phone.notes, [], "both queues are on disk")
        try phone.open()
        try phone.send()
        for server in [shared!, own!] {
            XCTAssertFalse(holds(server, wordsKey))
            XCTAssertFalse(holds(server, earlierKey))
            XCTAssertTrue(holds(server, photo.key), "the photo stays")
        }
    }

    func testHandingOverTwiceIsHarmless() throws {
        phone.delete([wordsKey, earlierKey], at: noted)
        _ = try phone.take(in: [.shared, .own])
        let first: SyncPendingChange? = phone.queued(wordsKey, in: .shared)
        XCTAssertEqual(first?.operation, .delete)
        // The queues are written, the notes are not gone yet.
        try phone.open()
        _ = try phone.take(in: [.shared, .own])
        XCTAssertEqual(phone.queued(wordsKey, in: .shared), first, "a deletion on its way is not queued anew")

        try phone.send()
        XCTAssertFalse(holds(shared, wordsKey))
        try phone.open()
        // Sent and confirmed, and the notes are still here.
        try phone.pass()
        XCTAssertEqual(phone.notes, [])
        for space in [SyncSpace.shared, .own] { XCTAssertTrue(phone.writers[space]!.coordinator.pending.isEmpty) }
    }

    func testWhatIsGoneFromTheZoneDoesNotHoldBackWhatRestedOnIt() throws {
        phone.delete([wordsKey], at: noted)
        _ = try phone.take(in: [.shared])
        try phone.send()
        XCTAssertFalse(holds(shared, wordsKey))
        // The note of the words still waits for the own zone.
        phone.delete([earlierKey], at: noted)
        _ = try phone.take(in: [.shared])
        try phone.send()
        XCTAssertFalse(holds(shared, earlierKey))
    }

    func testWordsNeverSentAreForgotten() throws {
        let new = SyncFixtures.memory("new", media: "m1", text: "never sent")
        phone.local.write(new)
        for space in [SyncSpace.shared, .own] { phone.writers[space]!.saved([new.key], deleted: []) }
        XCTAssertNotNil(phone.queued(new.key, in: .shared))
        phone.delete([new.key], at: noted)
        try phone.pass()
        try phone.send()
        XCTAssertFalse(holds(shared, new.key))
        XCTAssertEqual(phone.notes, [])
    }

    /// The app ended between the server taking the first save and its answer.
    func testAFirstSaveThatMayHaveLandedIsTakenBack() throws {
        let new = SyncFixtures.memory("new", media: "m1", text: "regretted")
        phone.local.write(new)
        for writer in phone.writers.values { writer.saved([new.key], deleted: []); try writer.coordinator.flush() }
        for server in [shared!, own!] { put(new, on: server) }
        phone.delete([new.key], at: noted)
        try phone.open()

        _ = try phone.take(in: [.shared, .own])
        // The rest of the pass says it once more.
        for writer in phone.writers.values { writer.saved([], deleted: [new.key]); try writer.coordinator.flush() }
        try phone.pass()
        try phone.send()
        try phone.fetch()
        for server in [shared!, own!] { XCTAssertFalse(holds(server, new.key)) }
        XCTAssertNil(phone.local.record(for: new.key))
        XCTAssertEqual(phone.notes, [])
        for writer in phone.writers.values { XCTAssertTrue(writer.coordinator.pending.isEmpty) }
    }

    /// The Mac may have written a draft or a place name under the same name.
    func testANameOtherDevicesGiveTooIsOnlyForgotten() throws {
        let draft = SyncRecord(type: .peopleGroup, id: "decision:draft", fields: ["name": .string("draft"), "updatedAt": .date(noted)])
        let place = SyncRecord(type: .placeOverride, id: "m1:\(SyncAccountMap.localAlias)", fields: [
            "mediaID": .reference("m1"), "accountID": .string(SyncAccountMap.localAlias),
            "nameOverride": .string("a cafe"), "updatedAt": .date(noted), "updatedBy": .string(SyncAccountMap.localAlias),
        ])
        for record in [draft, place] {
            phone.local.write(record)
            phone.writers[.own]!.saved([record.key], deleted: [])
            XCTAssertEqual(phone.queued(record.key, in: .own)?.operation, .save, record.id)
            phone.delete([record.key], at: noted)
            try phone.pass()
            XCTAssertNil(phone.queued(record.key, in: .own), record.id)
        }
        XCTAssertEqual(phone.notes, [])
    }

    /// The engine asked for what to send between the deletion and the pass.
    func testABatchBeforeThePassKeepsTheDeletion() throws {
        let new = SyncFixtures.memory("new", media: "m1", text: "regretted")
        phone.local.write(new)
        for writer in phone.writers.values { writer.saved([new.key], deleted: []); try writer.coordinator.flush() }
        for server in [shared!, own!] { put(new, on: server) }
        try phone.open()
        phone.delete([new.key], at: noted)
        for writer in phone.writers.values { _ = writer.coordinator.outgoingBatch() }
        try phone.pass()
        try phone.send()
        for server in [shared!, own!] { XCTAssertFalse(holds(server, new.key)) }
    }

    /// The owner stops sharing a chapter, deletes words in it, and shares it
    /// again before anything went out.
    func testSharingAgainDoesNotCancelADeletion() throws {
        for refreshes in [false, true] {
            let server = InMemorySyncServer()
            let local = InMemorySyncLocalStore([trip, photo, words])
            let folder = SyncFixtures.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            var chosen: Set<String> = ["t1"]
            let coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount),
                state: try SyncStateStore(folder: folder), database: .privateDatabase, space: .shared, local: local
            )
            let policy = PhoneWriteRule.LibraryWritePolicy.stage3(isOwner: { true }, ownerSharedTripIDs: { chosen })
            let writer = PhoneSyncWriter(coordinator: coordinator, zone: .shared, libraryWritePolicy: policy)
            let driver = InMemorySyncDriver(coordinator: coordinator, server: server)
            writer.shareTrips(["t1"], localRecords: Array(local.records.values))
            driver.send()
            XCTAssertTrue(holds(server, wordsKey))

            chosen = []
            writer.unshareTrips(["t1"], remainingSharedTripIDs: [])
            XCTAssertTrue(coordinator.authorizedZoneRemovals.contains(wordsKey))
            local.remove(wordsKey)
            _ = try PhoneDeletion.take([PhoneDeletion(wordsKey, at: noted)], isHere: { local.record(for: $0) != nil }, writers: [writer])
            if refreshes { writer.refreshRemovals() }
            chosen = ["t1"]
            writer.shareTrips(["t1"], localRecords: Array(local.records.values))
            driver.send()
            XCTAssertFalse(holds(server, wordsKey), "refreshes: \(refreshes)")
            XCTAssertTrue(holds(server, photo.key))
        }
    }

    // MARK: A zone that is not ready

    func testANoteWaitsForTheZoneThatWasNotReady() throws {
        phone.delete([wordsKey, earlierKey], at: noted)
        // The same when the app ends between the two zones.
        try phone.pass(in: [.shared])
        try phone.send()
        try phone.open()
        XCTAssertFalse(holds(shared, wordsKey))
        XCTAssertTrue(holds(own, wordsKey))
        XCTAssertEqual(phone.notes.count, 2, "the own zone has not got them")

        try phone.pass()
        try phone.send()
        XCTAssertFalse(holds(own, wordsKey))
        XCTAssertEqual(phone.notes, [])
    }

    func testALibraryThatCannotBeReadDeletesNothing() throws {
        phone.delete([wordsKey, earlierKey], at: noted)
        struct Unreadable: Error {}
        XCTAssertThrowsError(try PhoneDeletion.take(
            phone.notes, isHere: { _ in throw Unreadable() }, writers: [phone.writers[.shared]!]
        ), "a library that can't be read does not say that the record is gone")
        XCTAssertNil(phone.queued(wordsKey, in: .shared))
    }

    // MARK: What is here again

    func testARecordThatIsHereAgainIsNotDeleted() throws {
        phone.delete([wordsKey, earlierKey], at: noted)
        phone.local.write(words)

        try phone.pass()
        XCTAssertNil(phone.queued(wordsKey, in: .shared))
        XCTAssertNil(phone.queued(wordsKey, in: .own))
        XCTAssertEqual(phone.queued(earlierKey, in: .shared)?.operation, .delete)
        XCTAssertEqual(phone.notes, [], "nor is it deleted later")
    }

    func testARecordTypedAnewTakesItsQueuedDeletionBack() throws {
        phone.delete([wordsKey], at: noted)
        _ = try phone.take(in: [.shared, .own])
        phone.local.write(words)
        try phone.open()

        try phone.pass()
        try phone.send()
        XCTAssertTrue(holds(shared, wordsKey))
        XCTAssertTrue(holds(own, wordsKey))
    }

    // MARK: What is never deleted

    func testARecordMissingWithoutANoteStays() throws {
        phone.local.remove(wordsKey)
        phone.local.remove(photo.key)
        try phone.pass()
        try phone.send()
        XCTAssertTrue(holds(shared, wordsKey))
        XCTAssertTrue(holds(own, wordsKey))
    }

    func testANoteNeverTakesOutWhatThePhoneMayNot() throws {
        let hers = SyncFixtures.memory("hers", media: "m1", text: "her words", author: SyncFixtures.partnerAccount)
        put(hers, on: shared)
        try phone.fetch()
        phone.delete([hers.key, photo.key], at: noted)
        try phone.pass()
        try phone.send()
        XCTAssertTrue(holds(shared, hers.key))
        XCTAssertTrue(holds(shared, photo.key))
        XCTAssertEqual(phone.notes, [], "refused is an answer too")
    }

    func testNotesReachNoZoneThatNeverHeldTheRecord() throws {
        // Another person's zones: nothing of this library is known there.
        let other = try Phone(shared: InMemorySyncServer(), own: InMemorySyncServer())
        other.notes = [PhoneDeletion(wordsKey, at: noted)]
        try other.pass()
        for space in [SyncSpace.shared, .own] { XCTAssertTrue(other.writers[space]!.coordinator.pending.isEmpty) }
        XCTAssertEqual(other.notes, [])
    }

    // MARK: Which zones a note waits for

    func testANoteWaitsOnlyForZonesThatCanHoldTheRecord() {
        var ownOnly = PhoneDeletion.Pass()
        ownOnly.took = [.own]
        let memory = PhoneDeletion(wordsKey, at: noted)
        let draft = PhoneDeletion(SyncRecordKey(.peopleGroup, "draft"), at: noted)
        XCTAssertEqual(PhoneDeletion.settled([memory, draft], by: [ownOnly], hasShare: true), [draft])
        XCTAssertEqual(PhoneDeletion.settled([memory, draft], by: [ownOnly], hasShare: false), [memory, draft])
        XCTAssertEqual(PhoneDeletion.settled([memory, draft], by: [], hasShare: false), [])
        var sharedOnly = PhoneDeletion.Pass()
        sharedOnly.took = [.shared]
        XCTAssertEqual(PhoneDeletion.settled([memory], by: [sharedOnly, ownOnly], hasShare: true), [memory], "two engines, one zone each")
    }

    func testTheStoredNameSaysWhichRecord() throws {
        for key in [wordsKey, SyncRecordKey(.peopleGroup, "decision:moments.recent.draft.a/b.c"), SyncRecordKey(.comment, "")] {
            let note = PhoneDeletion(key, at: noted)
            XCTAssertEqual(PhoneDeletion(storedKey: note.storedKey, at: noted), key.id.isEmpty ? nil : note)
        }
        XCTAssertNil(PhoneDeletion(storedKey: "moments.phone.deleted.Unknown.x", at: noted))
        XCTAssertNil(PhoneDeletion(storedKey: "moments.recent.draft.x", at: noted))
    }
}
