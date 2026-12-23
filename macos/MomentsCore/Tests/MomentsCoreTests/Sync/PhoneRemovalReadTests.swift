import Foundation
import XCTest
@testable import MomentsCore

/// The owner's iPhone unshares a trip: what changed elsewhere in the zone is
/// read by name and merged here before the removal goes out, as on the Mac
/// (``RemovalReadTests``). Nothing private goes into the zone meanwhile.
final class PhoneRemovalReadTests: XCTestCase {
    private typealias F = SyncFixtures
    private let trip = F.trip("chosen"), other = F.trip("other")
    private let photo = F.media("photo", trip: "chosen")
    private let words = F.memory("words", media: "photo", text: "first")
    private var server = InMemorySyncServer()
    private var folder = F.temporaryFolder()
    private var shared: Set<String> = [], removed: Set<String> = []

    override func setUp() {
        server = InMemorySyncServer()
        folder = F.temporaryFolder()
        shared = ["chosen", "other"]
        removed = []
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private struct Phone {
        let local: SyncLocalStore, writer: PhoneSyncWriter, driver: InMemorySyncDriver
        var sync: SyncCoordinator { writer.coordinator }
        func text(_ key: SyncRecordKey) -> String? { local.record(for: key)?.string("text") }
    }

    private func open(_ local: SyncLocalStore, token: Int? = nil) throws -> Phone {
        let sync = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
            state: try SyncStateStore(folder: folder), database: .privateDatabase, local: local)
        sync.readsBeforeRemoving = true
        let writer = PhoneSyncWriter(coordinator: sync, zone: .shared, libraryWritePolicy: .stage3(
            isOwner: { true }, ownerSharedTripIDs: { [unowned self] in shared }))
        writer.ownerRemovalScope = { [unowned self] in .init(epoch: 1, ids: removed) }
        writer.refreshRemovals()
        return Phone(local: local, writer: writer, driver: InMemorySyncDriver(coordinator: sync, server: server, token: token ?? server.latestToken))
    }

    private func unshare(_ phone: Phone) throws {
        shared.remove(trip.id)
        removed.insert(trip.id)
        phone.writer.unshareTrips([trip.id], remainingSharedTripIDs: shared)
        try phone.sync.flush(force: true)
        XCTAssertEqual(phone.sync.pending.pending(words.key)?.operation, .delete)
    }

    /// Both trips in the zone, then `chosen` is unshared here. Nothing sent yet.
    private func unshared(_ store: SyncLocalStore? = nil) throws -> Phone {
        let rows = [trip, other, photo, words]
        let phone = try open(store ?? InMemorySyncLocalStore(rows))
        phone.writer.shareTrips(shared, localRecords: rows)
        phone.driver.sync()
        XCTAssertEqual(server.records(of: .memory).count, 1)
        try unshare(phone)
        return phone
    }

    private func elsewhere(_ key: SyncRecordKey, at seconds: Double = 100, _ fields: [String: SyncValue]) throws {
        let name = SyncRecordName.make(type: key.type, id: key.id)
        let copy = try XCTUnwrap(server.read(name))
        var row = copy.record
        for (field, value) in fields { row[field] = value }
        row["updatedAt"] = .date(F.at(seconds))
        guard case .saved? = server.save(row, recordName: name, systemFields: copy.fields)
        else { return XCTFail("The server should store the change") }
    }

    private func zoneTexts() -> [String] {
        [SyncRecordType.memory, .memoryRevision, .comment].flatMap { server.records(of: $0) }.compactMap { $0.string("text") }
    }

    private func expectLeft(_ phone: Phone, line: UInt = #line) {
        XCTAssertEqual(server.records(of: .trip).map(\.id), ["other"], line: line)
        XCTAssertTrue(server.records(of: .mediaItem).isEmpty, line: line)
        XCTAssertEqual(zoneTexts(), [], line: line)
        XCTAssertTrue(phone.sync.pending.isEmpty, line: line)
    }

    func testAChangeElsewhereIsMergedBeforeTheRemoval() throws {
        for (fetched, restart) in [(false, false), (false, true), (true, false), (true, true)] {
            setUp()
            var phone = try unshared()
            try elsewhere(words.key, ["text": .string("other device")])
            try elsewhere(photo.key, ["localDayKey": .string("2020-01-01")])
            if fetched { phone.driver.fetch() }
            if restart {
                try phone.sync.flush(force: true)
                phone = try open(phone.local)
            }
            XCTAssertTrue(phone.sync.outgoingBatch().isEmpty, "nothing leaves unread")
            phone.driver.send()
            XCTAssertEqual(phone.text(words.key), "other device", "fetched \(fetched), restart \(restart)")
            XCTAssertEqual(phone.local.record(for: photo.key)?.string("localDayKey"), "2020-01-01")
            expectLeft(phone)
            tearDown()
        }
    }

    /// Offline for a while with the removal queued: a new memory, an edit of
    /// one the zone still has, and passes over the library.
    func testPrivateWordsWrittenWhileTheRemovalWaitsStayHere() throws {
        let phone = try unshared(), local = phone.local as! InMemorySyncLocalStore
        let fresh = F.memory("fresh", media: photo.id, text: "private new", at: 200)
        local.write(fresh)
        local.write(F.memory(words.id, media: photo.id, text: "private edit", at: 200))
        phone.writer.saved([fresh.key, words.key], deleted: [])
        try elsewhere(words.key, ["text": .string("other device")])
        for _ in 0..<3 {
            phone.driver.fetch()
            phone.writer.catchUp(localRecords: Array(local.records.values))
            XCTAssertTrue(phone.sync.outgoingBatch().isEmpty)
        }
        phone.driver.send()
        expectLeft(phone)
        XCTAssertEqual(phone.text(words.key), "private edit")
        XCTAssertEqual(phone.text(fresh.key), "private new")
        XCTAssertEqual(local.records.values.filter { $0.type == .memoryRevision }.map { $0.string("text") }, ["other device"])
        for _ in 0..<2 {
            phone.writer.catchUp(localRecords: Array(local.records.values))
            phone.driver.sync()
        }
        expectLeft(phone)
    }

    /// Moved elsewhere meanwhile: to a trip still shared, it stays there and
    /// moves here too; to one that is not, it leaves. A trip the phone does
    /// not have yet may be shared: the photo leaves and is not moved here.
    func testMovedElsewhereMeanwhile() throws {
        for target in ["other", "private", "unknown"] {
            setUp()
            let phone = try unshared()
            (phone.local as! InMemorySyncLocalStore).write(F.trip("private"))
            try elsewhere(photo.key, ["tripID": .reference(target)])
            phone.driver.send()
            XCTAssertEqual(phone.local.record(for: photo.key)?.string("tripID"), target == "unknown" ? trip.id : target)
            if target == "other" {
                XCTAssertEqual(server.records(of: .mediaItem).map { $0.string("tripID") }, ["other"])
            } else {
                expectLeft(phone)
            }
            tearDown()
        }
    }

    /// Something was written here since, so the photo does not follow a move
    /// into a shared trip: it would take the private words with it.
    func testPrivateWordsKeepThePhotoOut() throws {
        for (fetched, edits, restart) in [(false, true, false), (false, false, false), (true, true, false), (true, false, false), (false, true, true), (false, false, true)] {
            setUp()
            var phone = try unshared()
            let local = phone.local as! InMemorySyncLocalStore
            let key = edits ? words.key : SyncRecordKey(.memory, "fresh")
            local.write(F.memory(key.id, media: photo.id, text: "private", at: 60))
            phone.writer.saved([key], deleted: [])
            if restart {
                try phone.sync.flush(force: true)
                phone = try open(local)
            }
            try elsewhere(photo.key, ["tripID": .reference("other")])
            for _ in 0..<3 {
                if fetched { phone.driver.fetch() }
                phone.writer.catchUp(localRecords: Array(local.records.values))
                phone.driver.send()
                XCTAssertFalse(zoneTexts().contains("private"), "fetched \(fetched), edits \(edits), restart \(restart)")
            }
            phone.driver.sync()
            XCTAssertEqual(phone.text(key), "private")
            expectLeft(phone)
            tearDown()
        }
    }

    /// The app was closed with a new memory on the photo. Its first fetch, or
    /// its first read, brings the move before anything else ran.
    func testAMoveThatArrivesRightAfterALaunchDoesNotTakePrivateWords() throws {
        for fetched in [true, false] {
            setUp()
            var phone = try unshared()
            let local = phone.local as! InMemorySyncLocalStore, seen = server.latestToken
            let fresh = F.memory("fresh", media: photo.id, text: "private", at: 60)
            local.write(fresh)
            phone.writer.saved([fresh.key], deleted: [])
            try phone.sync.flush(force: true)
            try elsewhere(photo.key, ["tripID": .reference("other")])
            phone = try open(local, token: seen)
            phone.writer.noteWordsWrittenBefore(localRecords: Array(local.records.values))
            if fetched { phone.driver.fetch() } else { phone.driver.send() }
            for _ in 0..<3 {
                phone.writer.catchUp(localRecords: Array(local.records.values))
                phone.driver.sync()
                XCTAssertFalse(zoneTexts().contains("private"), "fetched \(fetched)")
            }
            XCTAssertEqual(phone.text(fresh.key), "private")
            expectLeft(phone)
            tearDown()
        }
    }

    /// Already out of the zone: sent before without an answer, or taken out
    /// by the Mac. The removal is over at once, and nothing leaves the
    /// library when a fetch lists the deletions afterwards.
    func testAlreadyGoneFromTheZone() throws {
        for listed in [false, true] {
            setUp()
            var phone = try unshared()
            let seen = server.latestToken
            for key in [words.key, photo.key, trip.key] {
                server.delete(key.type, recordName: SyncRecordName.make(type: key.type, id: key.id))
            }
            if listed { phone = try open(phone.local, token: seen) }
            phone.driver.send()
            XCTAssertTrue(phone.sync.pending.isEmpty, "listed \(listed)")
            phone.driver.fetch()
            for row in [trip, photo, words] { XCTAssertNotNil(phone.local.record(for: row.key), "listed \(listed)") }
            expectLeft(phone)
            tearDown()
        }
    }

    /// The Mac made a trip, shared it and moved the photo there. The phone
    /// shares that trip too once it has it: the private words stay out.
    func testAMoveIntoATripSharedElsewhereSinceIsNotFollowed() throws {
        let new = F.trip("new", at: 90)
        for (tripFirst, restart) in [(false, false), (true, false), (false, true), (true, true)] {
            setUp()
            var phone = try unshared()
            let local = phone.local as! InMemorySyncLocalStore
            local.write(F.memory(words.id, media: photo.id, text: "private", at: 60))
            phone.writer.saved([words.key], deleted: [])
            _ = server.save(new, recordName: SyncRecordName.make(type: .trip, id: new.id), systemFields: nil)
            try elsewhere(photo.key, ["tripID": .reference(new.id)])
            for key in tripFirst ? [new.key, photo.key] : [photo.key, new.key] {
                let name = SyncRecordName.make(type: key.type, id: key.id), copy = try XCTUnwrap(server.read(name))
                phone.sync.fetched(copy.record, recordName: name, systemFields: copy.fields)
            }
            shared.insert(new.id)
            phone.writer.shareTrips([new.id], localRecords: Array(local.records.values))
            if restart {
                try phone.sync.flush(force: true)
                phone = try open(local)
            }
            for _ in 0..<3 {
                phone.writer.catchUp(localRecords: Array(local.records.values))
                phone.driver.sync()
                XCTAssertFalse(zoneTexts().contains("private"), "trip first \(tripFirst), restart \(restart)")
            }
            XCTAssertEqual(phone.text(words.key), "private")
            XCTAssertEqual(local.record(for: photo.key)?.string("tripID"), trip.id)
            XCTAssertTrue(server.records(of: .mediaItem).isEmpty)
            tearDown()
        }
    }

    /// Moved on both: the private side wins, and the photo still leaves.
    func testMovedHereAndElsewhere() throws {
        let phone = try unshared(), local = phone.local as! InMemorySyncLocalStore
        var moved = photo
        moved["tripID"] = .reference("private")
        moved["updatedAt"] = .date(F.at(50))
        local.write(moved)
        try elsewhere(photo.key, ["tripID": .reference("other")])
        phone.driver.send()
        XCTAssertEqual(local.record(for: photo.key)?.string("tripID"), "private")
        expectLeft(phone)
    }

    /// Moved here, then elsewhere too, into the same trip that has left the
    /// share: the photo still leaves.
    func testMovedToTheSameUnsharedTripOnBoth() throws {
        let rows = [trip, other, photo, words], local = InMemorySyncLocalStore(rows)
        let phone = try open(local)
        phone.writer.shareTrips(shared, localRecords: rows)
        phone.driver.sync()
        var moved = photo
        moved["tripID"] = .reference("other")
        moved["updatedAt"] = .date(F.at(50))
        local.write(moved)
        phone.writer.saved([photo.key], deleted: [])
        shared = ["chosen"]
        removed = ["other"]
        phone.writer.unshareTrips(removed, remainingSharedTripIDs: shared)
        XCTAssertEqual(phone.sync.pending.pending(photo.key)?.operation, .delete)
        try elsewhere(photo.key, ["tripID": .reference("other")])
        phone.driver.fetch()
        phone.writer.refreshRemovals()
        phone.driver.send()
        XCTAssertTrue(server.records(of: .mediaItem).isEmpty)
        XCTAssertEqual(zoneTexts(), [])
        XCTAssertEqual(local.record(for: photo.key)?.string("tripID"), "other")
    }

    /// The library cannot take the change: the removal waits and reads again,
    /// and after a few tries privacy goes first.
    func testAChangeTheLibraryCannotTake() throws {
        for recovers in [true, false] {
            setUp()
            let store = RefusingStore([trip, other, photo, words])
            let phone = try unshared(store)
            try elsewhere(words.key, ["text": .string("other device")])
            store.refused = .memory
            phone.driver.send()
            XCTAssertTrue(zoneTexts() == ["other device"], "still in the zone")
            if recovers { store.refused = nil }
            for _ in 0..<SyncCoordinator.removalReadRefusals { phone.driver.send() }
            XCTAssertEqual(phone.text(words.key), recovers ? "other device" : "first")
            XCTAssertEqual(zoneTexts(), [])
            tearDown()
        }
    }

    func testSharedAgainBeforeTheReadIsAnswered() throws {
        let phone = try unshared()
        let late = phone.sync.unresolvedExitReads()
        XCTAssertEqual(late.count, 3)
        shared.insert(trip.id)
        removed = []
        phone.writer.shareTrips([trip.id], localRecords: [trip, other, photo, words])
        for read in late { phone.sync.verifiedExit(read, record: nil, systemFields: nil) }
        phone.driver.sync()
        XCTAssertEqual(zoneTexts(), ["first"])
        XCTAssertEqual(phone.text(words.key), "first")
    }

    /// Deleted by hand on the phone: no read, as before.
    func testADeletionByHandDoesNotWait() throws {
        let phone = try open(InMemorySyncLocalStore([trip, other, photo, words]))
        phone.writer.shareTrips(shared, localRecords: [trip, other, photo, words])
        phone.driver.sync()
        (phone.local as! InMemorySyncLocalStore).remove(words.key)
        phone.writer.saved([], deleted: [words.key])
        XCTAssertEqual(phone.sync.outgoingBatch().map(\.change.key), [words.key])
    }
}
