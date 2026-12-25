import Foundation
import XCTest
@testable import MomentsCore

/// One device stops sharing a trip. Its deletions reach iCloud before its
/// "no longer shared" does, and another device of the same person is stopped
/// partway through reading them. That device still thinks the trip is shared:
/// it must not send back what it has just seen leave.
final class InterruptedUnshareTests: XCTestCase {
    private typealias F = SyncFixtures
    private enum Stop: CaseIterable { case quit, offline }

    private final class Mac {
        let local: InMemorySyncLocalStore
        let root: URL
        var trips: Set<String> = ["a", "b"]
        private(set) var shared: SyncCoordinator!, own: SyncCoordinator!
        private(set) var sharedLink: InMemorySyncDriver!, ownLink: InMemorySyncDriver!
        private let sharedZone: InMemorySyncServer, ownZone: InMemorySyncServer

        init(_ rows: [SyncRecord], _ sharedZone: InMemorySyncServer, _ ownZone: InMemorySyncServer) throws {
            local = InMemorySyncLocalStore(rows)
            root = F.temporaryFolder().appendingPathComponent("account-one", isDirectory: true)
            self.sharedZone = sharedZone
            self.ownZone = ownZone
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try choose(trips)
            try open(sharedToken: 0, ownToken: 0)
        }

        /// What the settings say is shared: here the choice arrives by hand.
        func choose(_ trips: Set<String>) throws {
            self.trips = trips
            try SyncStateStore(folder: root).saveSettings(.init(scope: .selectedTrips(trips), role: .owner))
        }

        private func open(sharedToken: Int, ownToken: Int) throws {
            let accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
            let one = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("owner")),
                                      database: .privateDatabase, space: .shared, local: local)
            let two = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("own")),
                                      database: .privateDatabase, space: .own, local: local)
            one.otherZonesHold = { [unowned two] (key: SyncRecordKey) -> Bool in two.isInZone(key) }
            two.otherZonesHold = { [unowned one] (key: SyncRecordKey) -> Bool in one.isInZone(key) }
            one.ownZoneDropped = { [unowned two] (key: SyncRecordKey) -> Bool in two.hasDropped(key) }
            SyncCoordinator.join(shared: one, own: two)
            sharedLink = InMemorySyncDriver(coordinator: one, server: sharedZone, token: sharedToken)
            ownLink = InMemorySyncDriver(coordinator: two, server: ownZone, token: ownToken)
            shared = one
            own = two
        }

        /// The app is gone and opened again: only what is on disk is left.
        func reopen(sharedToken: Int? = nil, flushing: Bool = true, whileClosed: () throws -> Void = {}) throws {
            if flushing { try shared.flush(force: true) }
            try own.flush(force: true)
            try whileClosed()
            try open(sharedToken: sharedToken ?? sharedLink.token, ownToken: ownLink.token)
        }
        func fetchShared() { sharedLink.fetch(); shared.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false } }
        func fetchOwn() { ownLink.fetch(); own.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false } }
        func pass() {
            let rows = Array(local.records.values)
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows)
            shared.releaseHolds(outside: keys)
            shared.holdWhatRestsOnDroppedTrips(in: keys) { SharingScopeResolver.includedKeys(scope: $0, records: rows) }
            shared.updateSharedKeys(keys)
            shared.reconcile(localRecords: rows)
            let ownKeys = OwnZoneScope(accounts: own.accounts, othersTrips: []).includedKeys(records: rows)
            own.releaseHolds(outside: ownKeys)
            own.updateSharedKeys(ownKeys)
            own.reconcile(localRecords: rows)
        }
        func send() { sharedLink.send(); ownLink.send() }
        func sync() { fetchShared(); fetchOwn(); pass(); send() }
    }

    private var sharedZone = InMemorySyncServer(), ownZone = InMemorySyncServer()
    private let gone: Set<String> = ["a", "p", "q", "m", "n"]
    private let rows: [SyncRecord] = [
        F.trip("a"), F.trip("b"), F.media("p", trip: "a"), F.media("q", trip: "a"), F.media("r", trip: "b"),
        F.memory("m", media: "p", text: "first"), F.memory("n", media: "q", text: "second"), F.memory("o", media: "r", text: "third")
    ]

    private let note = SyncRecord(type: .collectionMemory, id: "note", fields: [
        "scopeRaw": .string("trip"), "scopeKey": .string("a"), "text": .string("about it"),
        "authorAccountID": .string(SyncAccountMap.localAlias), "createdAt": .date(F.t0), "updatedAt": .date(F.at(50))
    ])

    private var visible: Set<String> {
        let types: [SyncRecordType] = [.trip, .mediaItem, .memory, .place, .collectionMemory]
        return Set(types.flatMap { sharedZone.records(of: $0) }.map(\.id))
    }

    /// Both devices in step, then the first takes trip "a" out of the share.
    private func unshared() throws -> (one: Mac, two: Mac) {
        let one = try Mac(rows, sharedZone, ownZone), two = try Mac(rows, sharedZone, ownZone)
        for _ in 0..<4 { one.sync(); two.sync() }
        XCTAssertEqual(visible, gone.union(["b", "r", "o"]))
        try one.choose(["b"])
        one.sync(); one.sync()
        XCTAssertEqual(visible, ["b", "r", "o"])
        return (one, two)
    }

    private func stop(_ mac: Mac, _ how: Stop) throws { if how == .quit { try mac.reopen() } }

    func testADeviceStoppedPartwayDoesNotSendTheTripBack() throws {
        for how in Stop.allCases {
            for limit in 1...5 {
                sharedZone = InMemorySyncServer(); ownZone = InMemorySyncServer()
                let (_, two) = try unshared()
                two.sharedLink.fetch(limit: limit)
                try stop(two, how)
                // Syncs again without the rest of the fetch, then with it.
                two.fetchOwn(); two.pass(); two.send()
                XCTAssertTrue(visible.isDisjoint(with: gone), "\(how), \(limit): \(visible)")
                for _ in 0..<3 {
                    two.sync()
                    XCTAssertTrue(visible.isDisjoint(with: gone), "\(how), \(limit), later: \(visible)")
                }
                XCTAssertEqual(two.local.records.count, rows.count, "\(how), \(limit): nothing leaves the library")
                XCTAssertEqual(visible, ["b", "r", "o"])
            }
        }
    }

    func testWordsWrittenMeanwhileStayHereAndGoOutWhenItIsSharedAgain() throws {
        for how in Stop.allCases {
            sharedZone = InMemorySyncServer(); ownZone = InMemorySyncServer()
            let (one, two) = try unshared()
            two.sharedLink.fetch(limit: 3)
            try stop(two, how)
            two.local.write(F.memory("m", media: "p", text: "changed", at: 50))
            two.local.write(F.memory("new", media: "p", text: "new", at: 50))
            two.fetchOwn(); two.pass(); two.send()
            for _ in 0..<2 { two.sync() }
            XCTAssertEqual(visible, ["b", "r", "o"], "\(how)")
            // "No longer shared" arrives; later the trip is shared again.
            try two.choose(["b"])
            for _ in 0..<2 { two.sync(); one.sync() }
            XCTAssertEqual(visible, ["b", "r", "o"], "\(how)")
            try one.choose(["a", "b"]); try two.choose(["a", "b"])
            for _ in 0..<3 { one.sync(); two.sync() }
            XCTAssertEqual(visible, gone.union(["b", "r", "o", "new"]), "\(how)")
            XCTAssertEqual(sharedZone.records(of: .memory).first { $0.id == "m" }?.string("text"), "changed")
        }
    }

    /// The other device shared it again before this one heard of either.
    func testSharedAgainElsewhereItComesBackHere() throws {
        for how in Stop.allCases {
            sharedZone = InMemorySyncServer(); ownZone = InMemorySyncServer()
            let (one, two) = try unshared()
            two.sharedLink.fetch(limit: 3)
            try stop(two, how)
            try one.choose(["a", "b"])
            one.sync(); one.sync()
            for _ in 0..<3 { two.sync(); one.sync() }
            XCTAssertEqual(visible, gone.union(["b", "r", "o"]), "\(how)")
            XCTAssertTrue(two.shared.droppedKeys.isEmpty)
            two.local.write(F.memory("m", media: "p", text: "later", at: 60))
            two.sync(); two.sync()
            XCTAssertEqual(sharedZone.records(of: .memory).first { $0.id == "m" }?.string("text"), "later", "\(how)")
        }
    }

    /// Turned off and on again here, by hand, before the fetch went on.
    func testSharedAgainByHandHereItGoesOut() throws {
        for how in Stop.allCases {
            sharedZone = InMemorySyncServer(); ownZone = InMemorySyncServer()
            let (_, two) = try unshared()
            two.sharedLink.fetch(limit: 3)
            try stop(two, how)
            try two.choose(["b"]); two.pass()
            try two.choose(["a", "b"])
            for _ in 0..<4 { two.sync() }
            XCTAssertTrue(visible.isSuperset(of: ["a"]), "\(how): \(visible)")
        }
    }

    /// Added here while the trip is already out of the share: a photo with
    /// its place and words, and a note about the trip.
    func testWhatIsAddedMeanwhileWaitsWithItsTrip() throws {
        for how in Stop.allCases {
            sharedZone = InMemorySyncServer(); ownZone = InMemorySyncServer()
            let (one, two) = try unshared()
            two.sharedLink.fetch(limit: 3)
            try stop(two, how)
            two.local.write(F.place("cafe", name: "Synthetic cafe"))
            two.local.write(F.media("late", trip: "a", place: "cafe"))
            two.local.write(F.memory("w", media: "late", text: "late words"))
            two.local.write(note)
            // The other trip goes on as ever.
            two.local.write(F.media("s", trip: "b"))
            for _ in 0..<3 { two.sync() }
            XCTAssertEqual(visible, ["b", "r", "o", "s"], "\(how)")
            try two.choose(["b"])
            for _ in 0..<2 { two.sync(); one.sync() }
            XCTAssertEqual(visible, ["b", "r", "o", "s"], "\(how)")
            try one.choose(["a", "b"]); try two.choose(["a", "b"])
            for _ in 0..<3 { one.sync(); two.sync() }
            XCTAssertEqual(visible, gone.union(["b", "r", "o", "s", "late", "w", "cafe", "note"]), "\(how)")
        }
    }

    /// The app looks at the library first, then reads, then sends: what was
    /// queued before the trip was seen leaving waits as well.
    func testWhatWasQueuedBeforeTheReadWaitsToo() throws {
        for limit in [3, nil] {
            sharedZone = InMemorySyncServer(); ownZone = InMemorySyncServer()
            let (_, two) = try unshared()
            two.local.write(F.place("cafe", name: "Synthetic cafe"))
            two.local.write(F.media("late", trip: "a", place: "cafe"))
            two.local.write(note)
            two.local.write(F.media("s", trip: "b"))
            two.pass()
            two.sharedLink.fetch(limit: limit)
            two.fetchOwn(); two.send()
            XCTAssertTrue(visible.isSubset(of: ["b", "r", "o", "s"]), "\(visible)")
            for _ in 0..<3 { two.pass(); two.fetchShared(); two.fetchOwn(); two.send() }
            XCTAssertEqual(visible, ["b", "r", "o", "s"])
        }
    }

    /// The partner's photo and this person's words on it stay in the zone
    /// until the partner's Mac takes them out. New words do not join them.
    func testWordsOnThePartnersPhotoWaitWithTheTrip() throws {
        for (how, limit) in [(Stop.quit, 3), (.offline, 3), (.quit, 5), (.offline, 5), (.offline, nil)] {
            sharedZone = InMemorySyncServer(); ownZone = InMemorySyncServer()
            var theirs = F.media("theirs", trip: "a")
            theirs["ownerAccountID"] = .string(F.partnerAccount)
            let more = rows + [theirs, F.memory("mine", media: "theirs", text: "before")]
            let one = try Mac(more, sharedZone, ownZone), two = try Mac(more, sharedZone, ownZone)
            let accounts = SyncAccountMap(currentAccountID: F.partnerAccount, partnerAccountID: F.ownerAccount)
            let wire = accounts.toWire(theirs)
            _ = sharedZone.save(wire, recordName: SyncRecordName.make(type: .mediaItem, id: wire.id), systemFields: nil)
            for _ in 0..<4 { one.sync(); two.sync() }
            func words() -> String? { sharedZone.records(of: .memory).first { $0.id == "mine" }?.string("text") }
            XCTAssertEqual(words(), "before")
            try one.choose(["b"])
            one.sync(); one.sync()
            if let limit { two.sharedLink.fetch(limit: limit) } else { two.fetchShared() }
            try stop(two, how)
            two.local.write(F.memory("mine", media: "theirs", text: "after", at: 50))
            two.local.write(F.memory("fresh", media: "theirs", text: "after", at: 50))
            for _ in 0..<3 { two.pass(); two.fetchOwn(); two.send() }
            XCTAssertNotEqual(words(), "after", "\(how)")
            XCTAssertFalse(visible.contains("fresh"), "\(how)")
            XCTAssertEqual(two.local.record(for: SyncRecordKey(.memory, "mine"))?.string("text"), "after")
        }
    }

    /// The first word of the trip having gone is a refused save.
    func testAnEditAnsweredWithGoneIsNotSentAnew() throws {
        for how in Stop.allCases {
            sharedZone = InMemorySyncServer(); ownZone = InMemorySyncServer()
            let (one, two) = try unshared()
            two.local.write(F.memory("m", media: "p", text: "changed", at: 50))
            two.fetchOwn(); two.pass(); two.fetchOwn(); two.send()
            try stop(two, how)
            for _ in 0..<3 { two.fetchOwn(); two.pass(); two.fetchOwn(); two.send() }
            XCTAssertEqual(visible, ["b", "r", "o"], "\(how)")
            try one.choose(["a", "b"])
            for _ in 0..<4 { one.sync(); two.sync() }
            XCTAssertEqual(visible, gone.union(["b", "r", "o"]), "\(how)")
            XCTAssertEqual(sharedZone.records(of: .memory).first { $0.id == "m" }?.string("text"), "changed", "\(how)")
        }
    }

    /// One photo leaves a trip that stays shared: the rest is not held.
    func testOnePhotoTakenOutHoldsNothingElse() throws {
        for how in Stop.allCases {
            sharedZone = InMemorySyncServer(); ownZone = InMemorySyncServer()
            let more = rows + [F.trip("private")]
            let one = try Mac(more, sharedZone, ownZone), two = try Mac(more, sharedZone, ownZone)
            for _ in 0..<4 { one.sync(); two.sync() }
            var moved = try XCTUnwrap(one.local.record(for: SyncRecordKey(.mediaItem, "p")))
            moved["tripID"] = .reference("private")
            moved["updatedAt"] = .date(F.at(20))
            one.local.write(moved)
            one.sync(); one.sync()
            two.sharedLink.fetch(limit: 1)
            try stop(two, how)
            two.local.write(F.media("late", trip: "a"))
            two.local.write(F.memory("n", media: "q", text: "changed", at: 50))
            for _ in 0..<3 { two.sync() }
            XCTAssertEqual(visible, ["a", "b", "q", "n", "r", "o", "late"], "\(how)")
            XCTAssertEqual(sharedZone.records(of: .memory).first { $0.id == "n" }?.string("text"), "changed")
        }
    }

    // MARK: On disk

    private func file(_ name: String, of mac: Mac) -> URL { mac.root.appendingPathComponent("owner").appendingPathComponent(name) }

    func testADamagedListIsNotAnEmptyOne() throws {
        for (limit, name) in [(3, "dropped.json"), (nil, "held-back.json")] {
            sharedZone = InMemorySyncServer(); ownZone = InMemorySyncServer()
            let (one, two) = try unshared()
            if let limit { two.sharedLink.fetch(limit: limit) } else { two.fetchShared() }
            try two.shared.flush(force: true)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file(name, of: two).path))
            try two.reopen {
                try Data("not a list".utf8).write(to: self.file(name, of: two))
            }
            two.local.write(F.memory("m", media: "p", text: "changed", at: 50))
            for _ in 0..<3 { two.sync() }
            XCTAssertEqual(visible, ["b", "r", "o"], name)
            // Known again: a later launch and a new photo are not held up.
            try two.reopen()
            two.local.write(F.media("s", trip: "b"))
            for _ in 0..<2 { two.sync() }
            XCTAssertEqual(visible, ["b", "r", "o", "s"], name)
            try two.choose(["b"])
            for _ in 0..<2 { two.sync(); one.sync() }
            try one.choose(["a", "b"]); try two.choose(["a", "b"])
            for _ in 0..<3 { one.sync(); two.sync() }
            XCTAssertEqual(visible, gone.union(["b", "r", "o", "s"]), name)
            XCTAssertEqual(sharedZone.records(of: .memory).first { $0.id == "m" }?.string("text"), "changed")
        }
    }

    /// A milestone hangs on no trip and could not be shared again by hand:
    /// still queued, it was never dropped, and goes out.
    func testADamagedListHoldsNothingThatWasStillQueuedAndHangsOnNoTrip() throws {
        let folder = F.temporaryFolder()
        let day = SyncRecord(type: .milestoneDate, id: "day", fields: ["title": .string("Synthetic"), "updatedAt": .date(F.t0)])
        let late = F.media("late", trip: "a")
        let local = InMemorySyncLocalStore([F.trip("a"), late, day])
        func open() throws -> SyncCoordinator {
            let one = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
                                      state: try SyncStateStore(folder: folder), database: .privateDatabase, local: local)
            one.coupleRitualsEnabled = { true }
            return one
        }
        let keys: Set<SyncRecordKey> = [SyncRecordKey(.trip, "a"), late.key, day.key]
        let first = try open()
        first.updateSharedKeys(keys)
        try first.flush(force: true)
        try Data("not a list".utf8).write(to: folder.appendingPathComponent("held-back.json"))
        let second = try open()
        second.updateSharedKeys(keys)
        XCTAssertEqual(second.heldBackKeys, [SyncRecordKey(.trip, "a"), late.key])
        XCTAssertEqual(second.outgoingBatch().count, 1)
    }

    /// Without room for the list, what the zone last held is not forgotten on
    /// disk either: after a restart the fetch brings the deletions again.
    func testAFullDiskKeepsTheServerVersions() throws {
        let (_, two) = try unshared()
        try two.shared.flush(force: true)
        let token = two.sharedLink.token
        two.sharedLink.fetch(limit: 3)
        two.shared.state.beforeWriteFile = { (url: URL) throws -> Void in
            if url.lastPathComponent == "dropped.json" { throw CocoaError(.fileWriteOutOfSpace) }
        }
        XCTAssertThrowsError(try two.shared.flush(force: true))
        let onDisk = try SyncStateStore(folder: two.root.appendingPathComponent("owner"))
        for row in rows { XCTAssertTrue(onDisk.hasBase(for: row.key), "\(row.key)") }
        // The app keeps its token when the flush fails.
        try two.reopen(sharedToken: token, flushing: false)
        for _ in 0..<3 {
            two.sync()
            XCTAssertEqual(visible, ["b", "r", "o"])
        }
        XCTAssertEqual(two.local.records.count, rows.count)
    }

    /// The list went to disk, the server versions did not: the deletions come
    /// again, and nothing is deleted from the zone in between.
    func testAStopBetweenTheTwoWritesDoesNoHarm() throws {
        let (one, two) = try unshared()
        try two.shared.flush(force: true)
        let token = two.sharedLink.token
        two.sharedLink.fetch(limit: 3)
        two.shared.state.beforeWriteFile = { (url: URL) throws -> Void in
            if url.lastPathComponent != "dropped.json" { throw CocoaError(.fileWriteOutOfSpace) }
        }
        XCTAssertThrowsError(try two.shared.flush(force: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("dropped.json", of: two).path))
        try one.choose(["a", "b"])
        one.sync(); one.sync()
        try two.reopen(sharedToken: token, flushing: false)
        two.fetchOwn(); two.pass(); two.send()
        XCTAssertEqual(visible, gone.union(["b", "r", "o"]))
        for _ in 0..<2 { two.sync(); one.sync() }
        XCTAssertEqual(visible, gone.union(["b", "r", "o"]))
    }
}
