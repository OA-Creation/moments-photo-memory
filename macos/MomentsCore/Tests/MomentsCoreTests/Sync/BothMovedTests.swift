import Foundation
import XCTest
@testable import MomentsCore

/// A photo both sides know, moved here into a trip that is not shared, with
/// private words, and moved later into a shared trip on this person's other
/// device. The photo and the words stay out of the share.
final class BothMovedTests: XCTestCase {
    private typealias F = SyncFixtures
    private let old = F.trip("old"), next = F.trip("next"), third = F.trip("third")
    private let secret = F.trip("secret"), apart = F.trip("apart")
    private let photo = F.media("photo", trip: "old")
    private let words = F.memory("words", media: "photo", text: "private", at: 210)
    private let lone = F.media("photo", trip: "apart"), draft = F.memory("draft", media: "photo", text: "first")
    private let edit = F.memory("draft", media: "photo", text: "edited here", at: 210)
    private let shared: Set<String> = ["old", "next", "third"]
    private var trips: [SyncRecord] { [old, next, third, secret, apart] }

    private var server: InMemorySyncServer!
    private var ownServer: InMemorySyncServer!
    private var folders: [URL] = []

    override func setUp() {
        server = InMemorySyncServer()
        ownServer = InMemorySyncServer()
    }

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }

    // MARK: Helpers

    private func open(_ rows: [SyncRecord], folder: URL? = nil) throws -> SimulatedDevice {
        let place = folder ?? F.temporaryFolder()
        if folder == nil { folders.append(place) }
        return try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                   database: .privateDatabase, records: rows, stateFolder: place)
    }

    /// This person's own zone, into the same library.
    private func openOwn(_ local: InMemorySyncLocalStore, trips: Set<String>, role: SyncStateStore.Role? = .owner) throws -> SyncCoordinator {
        let folder = F.temporaryFolder()
        folders.append(folder)
        let state = try SyncStateStore(folder: folder)
        try state.saveSettings(.init(scope: .selectedTrips(trips), role: role))
        return SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
                               state: state, database: .privateDatabase, space: .own, local: local)
    }

    private func save(_ trips: Set<String>, on device: SimulatedDevice) throws {
        var settings = device.coordinator.state.loadSettings()
        settings.scope = .selectedTrips(trips)
        try device.coordinator.state.saveSettings(settings)
    }

    private func rows(of device: SimulatedDevice) -> [SyncRecord] { Array(device.local.records.values) }

    private func resolve(_ device: SimulatedDevice, trips: Set<String>, snapshot: Bool) {
        let rows = rows(of: device)
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows)
        if snapshot {
            device.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
        } else {
            device.coordinator.updateSharedKeys(keys)
            device.coordinator.reconcile(localRecords: rows)
        }
    }

    private func settle(_ device: SimulatedDevice, trips: Set<String>, snapshot: Bool) {
        for _ in 0..<3 {
            resolve(device, trips: trips, snapshot: snapshot)
            device.driver.sync()
        }
    }

    /// Everything sent and answered, and nothing waiting.
    private func synced(_ rows: [SyncRecord], snapshot: Bool) throws -> SimulatedDevice {
        let device = try open(rows)
        try save(shared, on: device)
        settle(device, trips: shared, snapshot: snapshot)
        XCTAssertTrue(device.coordinator.pending.isEmpty)
        try device.coordinator.flush(force: true)
        return device
    }

    private func zoneCopy(_ key: SyncRecordKey, in zone: InMemorySyncServer? = nil) -> (row: SyncRecord, name: String, tag: Data)? {
        for case let .saved(row, name, tag) in (zone ?? server).changes(since: 0)?.changes ?? []
        where row.type == key.type && (row.id == key.id || row.string(SyncSchema.idField) == key.id) {
            return (row, name, tag)
        }
        return nil
    }

    private func changeElsewhere(_ key: SyncRecordKey, in zone: InMemorySyncServer? = nil, _ change: (inout SyncRecord) -> Void) throws {
        var copy = try XCTUnwrap(zoneCopy(key, in: zone))
        change(&copy.row)
        guard case .saved? = (zone ?? server).save(copy.row, recordName: copy.name, systemFields: copy.tag)
        else { return XCTFail("The server should store the change") }
    }

    private func moved(_ row: SyncRecord, to trip: String?, at seconds: Double) -> SyncRecord {
        var row = row
        row["tripID"] = trip.map { .reference($0) }
        row["updatedAt"] = .date(F.at(seconds))
        return row
    }

    private func tripOfPhoto(_ device: SimulatedDevice) -> String? { device.local.record(for: photo.key)?.string("tripID") }

    private func eachMode(_ body: (Bool) throws -> Void) rethrows {
        for snapshot in [false, true] {
            setUp()
            try body(snapshot)
        }
    }

    private enum Order: CaseIterable {
        /// The scope first; a fetch first; a fetch first while the app still
        /// has the last scope; quit between the fetch and the scope; the
        /// queue lost when the app quit.
        case scopeFirst, fetchFirst, stillOpen, quitAfterFetch, queueLost
    }

    /// `rows` are written here, unseen by any scope yet. Then the zone is
    /// read in `order`, with one attempt offline.
    private func carryOn(_ first: SimulatedDevice, with rows: [SyncRecord], order: Order, snapshot: Bool,
                         trips: Set<String>? = nil) throws -> SimulatedDevice {
        let trips = trips ?? shared
        for row in rows { first.local.write(row) }
        var device = first
        if order == .queueLost { try first.coordinator.state.savePending(SyncPendingQueue()) }
        if order != .stillOpen { device = try open(self.rows(of: first), folder: first.folder) }
        if order != .scopeFirst {
            server.isReachable = false
            device.driver.fetch()
            server.isReachable = true
            device.driver.fetch()
            // Nothing goes out before the next scope.
            device.driver.send()
        }
        if order == .quitAfterFetch {
            device.coordinator.librarySaved()
            try device.coordinator.flush(force: true)
            device = try open(self.rows(of: device), folder: device.folder)
            device.driver.fetch()
        }
        resolve(device, trips: trips, snapshot: snapshot)
        server.isReachable = false
        device.driver.sync()
        server.isReachable = true
        settle(device, trips: trips, snapshot: snapshot)
        return device
    }

    private func eachOrder(_ body: (Order, Bool, String) throws -> Void) rethrows {
        for order in Order.allCases {
            try eachMode { try body(order, $0, "\(order), snapshot \($0)") }
        }
    }

    // MARK: The leak

    func testAnAcknowledgedPhotoStaysOutOfTheShare() throws {
        for seconds in [100.0, 200, 300] {
            for place in [secret.id, nil] {
                try eachOrder { order, snapshot, name in
                    let name = "\(name), at \(seconds), \(place ?? "no trip")"
                    let first = try synced(trips + [photo], snapshot: snapshot)
                    try changeElsewhere(photo.key) { $0 = self.moved($0, to: self.next.id, at: seconds) }
                    let device = try carryOn(first, with: [moved(photo, to: place, at: 200), words], order: order, snapshot: snapshot)
                    XCTAssertEqual(tripOfPhoto(device), place, name)
                    XCTAssertEqual(device.text(of: words.id), "private", name)
                    XCTAssertTrue(server.records(of: .memory).isEmpty, name)
                    XCTAssertNil(zoneCopy(photo.key), name)
                    XCTAssertTrue(device.coordinator.pending.isEmpty, name)
                }
            }
        }
    }

    /// Words moved to a photo that is not shared, and elsewhere to another
    /// shared photo.
    func testAcknowledgedWordsStayOutOfTheShare() throws {
        let hidden = F.media("hidden", trip: secret.id), other = F.media("other", trip: next.id)
        try eachOrder { order, snapshot, name in
            let first = try synced(trips + [photo, hidden, other, draft], snapshot: snapshot)
            try changeElsewhere(draft.key) { $0["mediaID"] = .reference(other.id); $0["updatedAt"] = .date(F.at(100)) }
            let mine = F.memory(draft.id, media: hidden.id, text: "private", at: 200)
            let device = try carryOn(first, with: [mine], order: order, snapshot: snapshot)
            XCTAssertEqual(device.local.record(for: draft.key)?.string("mediaID"), hidden.id, name)
            XCTAssertEqual(device.text(of: draft.id), "private", name)
            XCTAssertNil(zoneCopy(draft.key), name)
        }
    }

    /// An edit was on its way when the photo moved on both sides: the answer
    /// is a conflict.
    func testAConflictDoesNotBringItBack() throws {
        try eachMode { snapshot in
            let device = try synced(trips + [photo], snapshot: snapshot)
            var edited = photo
            edited["localDayKey"] = .string("2023-11-15")
            edited["updatedAt"] = .date(F.at(150))
            device.edit(edited)
            guard case let .save(row, name, fields, change)? = device.coordinator.outgoingBatch().first else { return XCTFail("No save") }
            try changeElsewhere(photo.key) { $0 = self.moved($0, to: self.next.id, at: 300) }
            device.local.write(moved(edited, to: secret.id, at: 200))
            device.local.write(words)
            guard case let .conflict(current, tag)? = server.save(row, recordName: name, systemFields: fields) else { return XCTFail("No conflict") }
            device.coordinator.saveConflicted(change, serverRecord: current, recordName: name, systemFields: tag)
            settle(device, trips: shared, snapshot: snapshot)
            XCTAssertEqual(tripOfPhoto(device), secret.id)
            XCTAssertEqual(device.local.record(for: photo.key)?.string("localDayKey"), "2023-11-15")
            XCTAssertTrue(server.records(of: .memory).isEmpty)
            XCTAssertNil(zoneCopy(photo.key))
        }
    }

    /// The trip it was moved to left the share a moment ago, or the one
    /// chosen elsewhere joined it: the last scope does not know yet.
    func testTheSavedSettingsCountBeforeTheNextScope() throws {
        for joined in [false, true] {
            for order in [Order.fetchFirst, .stillOpen] {
                try eachMode { snapshot in
                    let name = "\(order), joined \(joined), snapshot \(snapshot)"
                    let first = try synced(trips + [photo], snapshot: snapshot)
                    let mine = joined ? secret.id : third.id, theirs = joined ? apart.id : next.id
                    let now: Set<String> = joined ? shared.union([apart.id]) : shared.subtracting([third.id])
                    try save(now, on: first)
                    try changeElsewhere(photo.key) { $0 = self.moved($0, to: theirs, at: 300) }
                    let device = try carryOn(first, with: [moved(photo, to: mine, at: 200), words], order: order, snapshot: snapshot, trips: now)
                    XCTAssertEqual(tripOfPhoto(device), mine, name)
                    XCTAssertTrue(server.records(of: .memory).isEmpty, name)
                    XCTAssertNil(zoneCopy(photo.key), name)
                }
            }
        }
    }

    /// The trip chosen elsewhere has not arrived here: it may be shared.
    func testAnUnknownTripCountsAsShared() throws {
        try eachMode { snapshot in
            let device = try synced(trips + [photo], snapshot: snapshot)
            try changeElsewhere(photo.key) { $0 = self.moved($0, to: "late", at: 300) }
            for row in [moved(photo, to: secret.id, at: 200), words] { device.local.write(row) }
            device.driver.fetch()
            XCTAssertEqual(tripOfPhoto(device), secret.id)
        }
    }

    /// The iPhone, which works out no scope of its own. What it may send is
    /// up to ``PhoneWriteRule``.
    func testThePhoneKeepsItsPrivateMove() throws {
        for space in [SyncSpace.shared, .own] {
            setUp()
            let local = InMemorySyncLocalStore(trips + [photo]), folder = F.temporaryFolder()
            folders.append(folder)
            let state = try SyncStateStore(folder: folder)
            try state.saveSettings(.init(scope: .selectedTrips(shared), role: .owner))
            let sync = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
                                       state: state, database: .privateDatabase, space: space, local: local)
            let writer = PhoneSyncWriter(coordinator: sync, zone: space == .shared ? .shared : .own(belongs: { _ in true }),
                                         libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: shared))
            let driver = InMemorySyncDriver(coordinator: sync, server: server)
            writer.saved(Set((trips + [photo]).map(\.key)), deleted: [])
            driver.sync()
            try changeElsewhere(photo.key) { $0 = self.moved($0, to: self.next.id, at: 300) }
            for row in [moved(photo, to: secret.id, at: 200), words] { local.write(row) }
            writer.saved([photo.key, words.key], deleted: [])
            for _ in 0..<2 { driver.sync() }
            XCTAssertEqual(local.record(for: photo.key)?.string("tripID"), secret.id, "\(space)")
        }
    }

    /// The upload's answer never came, and the scope was worked out before
    /// the zone was read: the photo leaves the zone as in any other order.
    func testAnUnansweredPhotoLeavesTheZoneWhenTheScopeComesFirst() throws {
        for seconds in [100.0, 300] {
            try eachMode { snapshot in
                let name = "at \(seconds), snapshot \(snapshot)"
                let first = try open(trips + [photo])
                try save(shared, on: first)
                resolve(first, trips: shared, snapshot: snapshot)
                for case let .save(row, name, fields, _) in first.coordinator.outgoingBatch() {
                    _ = server.save(row, recordName: name, systemFields: fields)
                }
                try first.coordinator.flush(force: true)
                try changeElsewhere(photo.key) {
                    $0 = self.moved($0, to: self.next.id, at: seconds)
                    $0["localDayKey"] = .string("2023-11-15")
                }
                let device = try carryOn(first, with: [moved(photo, to: secret.id, at: 200), words], order: .scopeFirst, snapshot: snapshot)
                XCTAssertEqual(tripOfPhoto(device), secret.id, name)
                XCTAssertEqual(device.local.record(for: photo.key)?.string("localDayKey") == "2023-11-15", seconds > 200, name)
                XCTAssertTrue(server.records(of: .memory).isEmpty, name)
                XCTAssertNil(zoneCopy(photo.key), name)
                XCTAssertTrue(device.coordinator.pending.isEmpty, name)
                XCTAssertNil(device.coordinator.pending.exitedWrites, name)
            }
        }
    }

    // MARK: What does not change

    func testOrdinaryMovesGoAsBefore() throws {
        // Where it is moved here (nil: not moved) and when, elsewhere, and the winner.
        let cases: [(here: String?, elsewhere: String, at: Double, winner: String)] = [
            (nil, "next", 300, "next"), (nil, "next", 100, "next"),
            ("third", "next", 300, "next"), ("third", "next", 100, "third"),
            ("secret", "apart", 300, "apart"), ("secret", "apart", 100, "secret"),
            ("next", "next", 300, "next"), ("third", "apart", 300, "apart")
        ]
        for one in cases {
            for order in [Order.fetchFirst, .stillOpen, .quitAfterFetch] {
                try eachMode { snapshot in
                    let name = "\(one), \(order), snapshot \(snapshot)"
                    let first = try synced(trips + [photo], snapshot: snapshot)
                    try changeElsewhere(photo.key) { $0 = self.moved($0, to: one.elsewhere, at: one.at) }
                    let rows = one.here.map { [moved(photo, to: $0, at: 200)] } ?? []
                    let device = try carryOn(first, with: rows, order: order, snapshot: snapshot)
                    XCTAssertEqual(tripOfPhoto(device), one.winner, name)
                    XCTAssertEqual(zoneCopy(photo.key)?.row.string("tripID"), shared.contains(one.winner) ? one.winner : nil, name)
                }
            }
        }
    }

    /// The other person's photo is where they put it, also in a conflict.
    func testHerPhotoFollowsHerMove() throws {
        var hers = photo
        hers["ownerAccountID"] = .string(F.partnerAccount)
        try eachMode { snapshot in
            let device = try synced(trips + [hers], snapshot: snapshot)
            var edited = hers
            edited["localDayKey"] = .string("2023-11-15")
            edited["updatedAt"] = .date(F.at(150))
            device.edit(edited)
            guard case let .save(row, name, fields, change)? = device.coordinator.outgoingBatch().first else { return XCTFail("No save") }
            try changeElsewhere(photo.key) { $0 = self.moved($0, to: self.next.id, at: 100) }
            device.local.write(moved(edited, to: secret.id, at: 200))
            guard case let .conflict(current, tag)? = server.save(row, recordName: name, systemFields: fields) else { return XCTFail("No conflict") }
            device.coordinator.saveConflicted(change, serverRecord: current, recordName: name, systemFields: tag)
            XCTAssertEqual(tripOfPhoto(device), next.id, "snapshot \(snapshot)")
        }
    }

    /// What else changed elsewhere still comes in, and no words are lost.
    func testOtherChangesStillComeIn() throws {
        try eachMode { snapshot in
            let first = try synced(trips + [photo, draft], snapshot: snapshot)
            try changeElsewhere(photo.key) {
                $0 = self.moved($0, to: self.next.id, at: 300)
                $0["localDayKey"] = .string("2023-11-15")
            }
            try changeElsewhere(draft.key) { $0["text"] = .string("other Mac"); $0["updatedAt"] = .date(F.at(300)) }
            let mine = F.memory(draft.id, media: photo.id, text: "mine", at: 200)
            let device = try carryOn(first, with: [moved(photo, to: secret.id, at: 200), mine], order: .fetchFirst, snapshot: snapshot)
            XCTAssertEqual(tripOfPhoto(device), secret.id)
            XCTAssertEqual(device.local.record(for: photo.key)?.string("localDayKey"), "2023-11-15")
            XCTAssertEqual(device.text(of: draft.id), "other Mac")
            XCTAssertEqual(rows(of: device).filter { $0.type == .memoryRevision }.compactMap { $0.string("text") }, ["mine"])
            XCTAssertNil(zoneCopy(draft.key))
            XCTAssertTrue(server.records(of: .memoryRevision).isEmpty)
        }
    }

    // MARK: This person's own zone

    /// Both zones bring the move made elsewhere into one library.
    func testTheOwnZoneDoesNotBringItBackEither() throws {
        try eachArrival { ownFirst, snapshot, name in
            let device = try synced(trips + [photo], snapshot: snapshot)
            let own = try openOwn(device.local, trips: shared)
            let ownDriver = InMemorySyncDriver(coordinator: own, server: ownServer)
            func pass() {
                resolve(device, trips: shared, snapshot: snapshot)
                own.reconcile(localRecords: rows(of: device))
            }
            pass()
            ownDriver.sync()
            for zone in [server!, ownServer!] {
                try changeElsewhere(photo.key, in: zone) { $0 = self.moved($0, to: self.next.id, at: 300) }
            }
            device.local.write(moved(photo, to: secret.id, at: 200))
            device.local.write(words)
            if ownFirst { ownDriver.fetch(); device.driver.fetch() } else { device.driver.fetch(); ownDriver.fetch() }
            for _ in 0..<3 {
                pass()
                ownDriver.sync()
                device.driver.sync()
            }
            XCTAssertEqual(tripOfPhoto(device), secret.id, name)
            XCTAssertTrue(server.records(of: .memory).isEmpty, name)
            XCTAssertNil(zoneCopy(photo.key), name)
            XCTAssertEqual(zoneCopy(photo.key, in: ownServer)?.row.string("tripID"), secret.id, name)
        }
    }

    /// `synced` is in this person's own zone. Then the shared zone brings
    /// `theirs` for the first time (`inOwn`: the own zone has it too), and
    /// `here` was written on this device meanwhile.
    private func firstArrival(_ synced: [SyncRecord], theirs: [SyncRecord], inOwn: Bool = true, here: [SyncRecord],
                              ownFirst: Bool, snapshot: Bool) throws -> SimulatedDevice {
        let device = try self.synced(trips + synced, snapshot: snapshot)
        let own = try openOwn(device.local, trips: shared)
        device.coordinator.ownZoneVersion = { own.state.base(for: $0) }
        let ownDriver = InMemorySyncDriver(coordinator: own, server: ownServer)
        own.reconcile(localRecords: rows(of: device))
        ownDriver.sync()
        for row in theirs {
            _ = server.save(row, recordName: SyncRecordName.make(type: row.type, id: row.id), systemFields: nil)
            if inOwn { try changeElsewhere(row.key, in: ownServer) { copy in row.fields.forEach { copy[$0.key] = $0.value } } }
        }
        for row in here { device.local.write(row) }
        if ownFirst { ownDriver.fetch(); device.driver.fetch() } else { device.driver.fetch(); ownDriver.fetch() }
        for _ in 0..<3 {
            resolve(device, trips: shared, snapshot: snapshot)
            own.reconcile(localRecords: rows(of: device))
            ownDriver.sync()
            device.driver.sync()
        }
        return device
    }

    private func eachArrival(_ body: (Bool, Bool, String) throws -> Void) rethrows {
        for ownFirst in [false, true] { try eachMode { try body(ownFirst, $0, "own first \(ownFirst), snapshot \($0)") } }
    }

    func testAPhotoNeverSharedBeforeStaysPrivateToo() throws {
        for seconds in [100.0, 300] {
            try eachArrival { ownFirst, snapshot, name in
                let device = try firstArrival([lone, draft], theirs: [moved(lone, to: next.id, at: seconds), draft],
                                              here: [moved(lone, to: secret.id, at: 200), edit, words], ownFirst: ownFirst, snapshot: snapshot)
                XCTAssertEqual(tripOfPhoto(device), secret.id, name)
                XCTAssertEqual(device.text(of: draft.id), "edited here", name)
                XCTAssertFalse(server.records(of: .memory).contains { ["private", "edited here"].contains($0.string("text")) }, name)
                XCTAssertNil(zoneCopy(photo.key), name)
            }
        }
    }

    /// Only old words are edited here, and only the other device moves the
    /// photo into the share: it follows, and the edit is not lost.
    func testAnEditHereSurvivesAMoveElsewhere() throws {
        try eachArrival { ownFirst, snapshot, name in
            let device = try firstArrival([lone, draft], theirs: [moved(lone, to: next.id, at: 300), draft], here: [edit],
                                          ownFirst: ownFirst, snapshot: snapshot)
            XCTAssertEqual(tripOfPhoto(device), next.id, name)
            XCTAssertEqual(device.text(of: draft.id), "edited here", name)
            XCTAssertEqual(zoneCopy(draft.key)?.row.string("text"), "edited here", name)
        }
    }

    /// A phone that did not know of the private move yet puts the photo into
    /// the shared zone where it was before. Another edit here meanwhile does
    /// not make that older place a new move.
    func testAnOlderSharedCopyDoesNotMoveItBack() throws {
        try eachArrival { ownFirst, snapshot, name in
            var edited = moved(photo, to: secret.id, at: 300)
            edited["localDayKey"] = .string("2023-11-15")
            let device = try firstArrival([moved(photo, to: secret.id, at: 200)], theirs: [moved(photo, to: next.id, at: 100)], inOwn: false,
                                          here: [edited, words], ownFirst: ownFirst, snapshot: snapshot)
            XCTAssertEqual(tripOfPhoto(device), secret.id, name)
            XCTAssertEqual(device.local.record(for: photo.key)?.string("localDayKey"), "2023-11-15", name)
            XCTAssertTrue(server.records(of: .memory).isEmpty, name)
            XCTAssertNil(zoneCopy(photo.key), name)
        }
    }

    /// Both devices edited the same old words, and the later ones are in the
    /// own zone already: the earlier ones become an earlier version.
    func testEarlierWordsFromElsewhereAreKept() throws {
        try eachArrival { ownFirst, snapshot, name in
            let early = F.memory(draft.id, media: photo.id, text: "earlier", at: 200)
            let device = try firstArrival([lone, edit], theirs: [moved(lone, to: next.id, at: 230), early], inOwn: false, here: [],
                                          ownFirst: ownFirst, snapshot: snapshot)
            XCTAssertEqual(device.text(of: draft.id), "edited here", name)
            XCTAssertTrue(rows(of: device).contains { $0.type == .memoryRevision && $0.string("text") == "earlier" }, name)
        }
    }

    /// The device that moved it into the shared trip learns of the private
    /// move second: were its move kept, the words would follow it there.
    func testTheOtherDeviceTakesThePrivateMove() throws {
        for (role, winner) in [(SyncStateStore.Role.owner, secret.id), (.participant, next.id)] {
            let local = InMemorySyncLocalStore(trips + [photo])
            let own = try openOwn(local, trips: shared, role: role)
            setUp()
            let driver = InMemorySyncDriver(coordinator: own, server: ownServer)
            own.reconcile(localRecords: Array(local.records.values))
            driver.sync()
            try changeElsewhere(photo.key, in: ownServer) { $0 = self.moved($0, to: self.secret.id, at: 200) }
            local.write(moved(photo, to: next.id, at: 300))
            own.reconcile(localRecords: Array(local.records.values))
            driver.send()
            driver.fetch()
            XCTAssertEqual(local.record(for: photo.key)?.string("tripID"), winner, "\(role)")
            XCTAssertEqual(zoneCopy(photo.key, in: ownServer)?.row.string("tripID"), winner, "\(role)")
            XCTAssertTrue(own.pending.isEmpty)
        }
    }
}
