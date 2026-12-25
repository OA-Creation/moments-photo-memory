import Foundation
import XCTest
@testable import MomentsCore

/// Where this person's photo is: their own zone says, the shared zone follows.
/// Trip "a" is shared, "s" is not.
final class PhotoPlaceTests: XCTestCase {
    private typealias F = SyncFixtures
    private let photo = SyncRecordKey(.mediaItem, "p")
    private let words = SyncRecordKey(.memory, "m")

    private func start(in trip: String) -> [SyncRecord] {
        [F.trip("a"), F.trip("s"), F.media("p", trip: trip), F.memory("m", media: "p", text: "first", at: 10)]
    }

    private func mac(_ shared: InMemorySyncServer, _ own: InMemorySyncServer, _ rows: [SyncRecord]) throws -> ModelDevice {
        let mac = try ModelDevice(kind: .mac, isOwner: true, sharedZone: shared, ownZone: own, records: rows)
        mac.sharedTrips = ["a"]
        let sharing: SyncCoordinator = mac.shared.coordinator, private_: SyncCoordinator = mac.own.coordinator
        try sharing.state.saveSettings(.init(scope: .selectedTrips(["a"]), role: .owner))
        try private_.state.saveSettings(.init(scope: .selectedTrips(["a"]), role: .owner))
        sharing.otherZonesHold = { [unowned private_] (key: SyncRecordKey) -> Bool in private_.isInZone(key) }
        private_.otherZonesHold = { [unowned sharing] (key: SyncRecordKey) -> Bool in sharing.isInZone(key) }
        SyncCoordinator.join(shared: sharing, own: private_)
        return mac
    }

    private func edit(_ mac: ModelDevice, _ key: SyncRecordKey, _ field: String, _ value: SyncValue, at seconds: Double) throws {
        var row = try XCTUnwrap(mac.local.record(for: key))
        row[field] = value
        row["updatedAt"] = .date(F.at(seconds))
        mac.macEdit(row)
    }

    private func sharedWords(_ zone: InMemorySyncServer) -> [String] {
        (zone.records(of: .memory) + zone.records(of: .memoryRevision)).compactMap { $0.string("text") }.sorted()
    }

    private func settle(_ macs: ModelDevice...) {
        for _ in 0..<5 { for mac in macs { mac.macSync() } }
        for mac in macs { XCTAssertTrue(mac.shared.coordinator.pending.isEmpty && mac.own.coordinator.pending.isEmpty) }
    }

    /// The words wait until the own zone has the move, then they go out.
    func testAMoveIntoTheShareGoesOutOnceTheOwnZoneHasIt() throws {
        let shared = InMemorySyncServer(), own = InMemorySyncServer()
        let one = try mac(shared, own, start(in: "s"))
        settle(one)
        try edit(one, photo, "tripID", .reference("a"), at: 20)
        one.syncSharedZone()
        XCTAssertEqual(sharedWords(shared), [])
        settle(one)
        XCTAssertEqual(sharedWords(shared), ["first"])
    }

    /// A pass that failed, or asked iCloud nothing, leaves the zone marked
    /// complete. Words written since still wait for a pass that read it.
    func testWordsWaitForAReadNotForAPassThatReadNothing() throws {
        let shared = InMemorySyncServer(), own = InMemorySyncServer()
        let one = try mac(shared, own, start(in: "a"))
        settle(one)
        let sharing: SyncCoordinator = one.shared.coordinator, private_: SyncCoordinator = one.own.coordinator
        try edit(one, words, "text", .string("later"), at: 20)
        one.syncSharedZone(sending: false)
        private_.zoneIsComplete = false
        private_.zoneIsComplete = true
        XCTAssertTrue(sharing.pendingRecordNames().isEmpty)
        private_.noteCompletedRead()
        settle(one)
        XCTAssertEqual(sharedWords(shared), ["later"])
    }

    /// One record that cannot be read holds its own photo, however often the
    /// zone is read, and nothing else. Once it can be read, that goes too.
    func testARecordThatCannotBeReadHoldsOnlyItsOwnPhoto() throws {
        let shared = InMemorySyncServer(), own = InMemorySyncServer()
        let one = try mac(shared, own, start(in: "a") + [F.media("q", trip: "a"), F.memory("n", media: "q", text: "other", at: 10)])
        settle(one)
        try edit(one, words, "text", .string("waits"), at: 20)
        try edit(one, SyncRecordKey(.memory, "n"), "text", .string("goes"), at: 20)
        one.own.coordinator.unreadPhotos = [photo]
        for _ in 0..<4 { one.macSync() }
        XCTAssertEqual(sharedWords(shared), ["first", "goes"])
        one.own.coordinator.unreadPhotos = []
        settle(one)
        XCTAssertEqual(sharedWords(shared), ["goes", "waits"])
    }

    /// Taking the photo out of the share does not wait for that record.
    func testARecordThatCannotBeReadDoesNotKeepAPhotoInTheShare() throws {
        let shared = InMemorySyncServer(), own = InMemorySyncServer()
        let one = try mac(shared, own, start(in: "a"))
        settle(one)
        one.own.coordinator.unreadPhotos = [photo]
        try edit(one, photo, "tripID", .reference("s"), at: 20)
        for _ in 0..<3 { one.macSync() }
        XCTAssertEqual(sharedWords(shared), [])
        XCTAssertTrue(shared.records(of: .mediaItem).isEmpty)
    }

    /// Turned off, the shared zone sends by itself again.
    func testPartedZonesGoByThemselves() throws {
        let shared = InMemorySyncServer(), own = InMemorySyncServer()
        let one = try mac(shared, own, start(in: "a"))
        SyncCoordinator.join(shared: one.shared.coordinator, own: one.own.coordinator, enabled: false)
        one.syncSharedZone()
        XCTAssertEqual(sharedWords(shared), ["first"])
    }

    /// The photo went private on one device while another, which had no
    /// common version in the own zone, only changed its date later.
    func testALaterDateDoesNotBringAPrivatePhotoBack() throws {
        let shared = InMemorySyncServer(), own = InMemorySyncServer()
        let two = try mac(shared, own, start(in: "a"))
        two.fetch(two.shared); two.syncSharedZone()
        two.own.driver.fetch(); two.own.coordinator.updateSharedKeys([]) // reads it, puts nothing there
        let one = try mac(shared, own, start(in: "s"))
        one.syncOwnZone()
        try edit(two, photo, "localDayKey", .string("2024-01-02"), at: 40)
        try edit(one, words, "text", .string("private"), at: 30)
        settle(one, two)
        for mac in [one, two] {
            XCTAssertEqual(mac.local.record(for: photo)?.string("tripID"), "s")
            XCTAssertEqual(mac.text(of: "m"), "private")
        }
        XCTAssertFalse(sharedWords(shared).contains("private"))
    }

    /// Both Macs move it, one there and back: the private side wins and its
    /// words never reach the shared zone, whichever goes first.
    func testAPrivatePlaceWinsAndItsWordsStay() throws {
        for lateFirst in [false, true] {
            let shared = InMemorySyncServer(), own = InMemorySyncServer()
            let one = try mac(shared, own, start(in: "a")), two = try mac(shared, own, start(in: "a"))
            settle(one, two)
            try edit(one, photo, "tripID", .reference("s"), at: 20)
            try edit(one, words, "text", .string("private"), at: 21)
            try edit(two, photo, "localDayKey", .string("2024-01-02"), at: 40)
            if lateFirst { two.syncSharedZone(); two.macSync(); one.macSync() } else { one.macSync(); two.syncSharedZone(); two.macSync() }
            settle(one, two)
            for mac in [one, two] {
                XCTAssertEqual(mac.local.record(for: photo)?.string("tripID"), "s", "late first \(lateFirst)")
                XCTAssertEqual(mac.text(of: "m"), "private", "late first \(lateFirst)")
            }
            XCTAssertFalse(sharedWords(shared).contains("private"), "late first \(lateFirst)")
        }
    }

    /// Deleted on one Mac while the other moved it out and back in: whatever
    /// wins, the zones do not wait for each other for ever.
    func testAPhotoDeletedElsewhereIsNotQueuedForEver() throws {
        let shared = InMemorySyncServer(), own = InMemorySyncServer()
        let one = try PlainMac(start(in: "a"), shared, own), two = try PlainMac(start(in: "a"), shared, own)
        for _ in 0..<3 { one.sync(); two.sync() }
        one.local.applyDeletion(photo)
        two.move("s", at: 30)
        one.pass(); one.ownLink.send()
        two.sync(); one.sync()
        two.move("a", at: 40)
        for _ in 0..<6 { one.sync(); two.sync() }
        for mac in [one, two] { XCTAssertTrue(mac.shared.pending.isEmpty && mac.own.pending.isEmpty) }
        XCTAssertEqual(one.local.record(for: photo) == nil, two.local.record(for: photo) == nil)
    }

    /// Only this Mac touched the photo, so taking it out of the share does
    /// not wait for the own zone, which may not be readable.
    func testTakingAPhotoOutDoesNotWaitWhenOnlyThisMacMovedIt() throws {
        let shared = InMemorySyncServer(), own = InMemorySyncServer()
        let one = try PlainMac(start(in: "a"), shared, own)
        for _ in 0..<4 { one.sync() }
        one.move("a", at: 20)
        one.pass(); one.sharedLink.send()
        one.move("s", at: 30)
        one.sharedLink.fetch() // brings its own save back
        one.pass(); one.sharedLink.send()
        XCTAssertTrue(shared.records(of: .mediaItem).isEmpty)
        XCTAssertEqual(sharedWords(shared), [])
    }

    /// The other Mac puts a photo with its old words into the share again
    /// while the words written here still wait to reach the own zone.
    func testOldWordsInTheShareDoNotReplaceWordsNotSentYet() throws {
        let shared = InMemorySyncServer(), own = InMemorySyncServer()
        let one = try PlainMac(start(in: "a"), shared, own)
        for _ in 0..<4 { one.sync() }
        let two = try PlainMac(start(in: "a"), shared, own)
        two.ownLink.fetch(); two.pass()
        one.move("s", at: 20)
        one.write("private", at: 21)
        two.sharedLink.send()
        one.sharedLink.fetch(); one.pass(); one.sharedLink.send()
        for _ in 0..<5 { two.sync(); one.sync() }
        for mac in [one, two] {
            XCTAssertEqual(mac.local.record(for: photo)?.string("tripID"), "s")
            XCTAssertEqual(mac.local.record(for: words)?.string("text"), "private")
        }
        XCTAssertEqual(sharedWords(shared), [])
    }

    /// A voice on this person's photo waits like words do, and loses nothing by
    /// it: it goes out whole, so does a later edit, and a deletion waits for nothing.
    func testAVoiceWaitsForTheOwnZoneAndThenGoes() throws {
        let shared = InMemorySyncServer(), own = InMemorySyncServer()
        let one = try PlainMac(start(in: "a"), shared, own)
        let key = SyncRecordKey(.voiceMemory, "v")
        let audio = SyncValue.asset(SyncAssetRef(sha256: String(repeating: "a", count: 64), byteCount: 48_000, pixelWidth: 0, pixelHeight: 0))
        func speak(_ text: String, at seconds: Double) {
            one.local.write(SyncRecord(type: .voiceMemory, id: "v", fields: [
                "mediaID": .reference("p"), "authorAccountID": .string(SyncAccountMap.localAlias), "transcript": .string(text),
                "durationSeconds": .double(12.5), "byteCount": .int(48_000), "audio": audio,
                "audioSHA256": .string(String(repeating: "a", count: 64)),
                "createdAt": .date(F.at(20)), "updatedAt": .date(F.at(seconds))]))
        }
        for _ in 0..<4 { one.sync() }
        for (text, seconds) in [("spoken", 20.0), ("spoken again", 30.0)] {
            let before = shared.records(of: .voiceMemory).first
            speak(text, at: seconds)
            one.pass(); one.sharedLink.send()
            XCTAssertEqual(shared.records(of: .voiceMemory).first, before)
            for _ in 0..<2 { one.sync() }
            XCTAssertEqual(shared.records(of: .voiceMemory).first?["transcript"], .string(text))
            XCTAssertEqual(shared.records(of: .voiceMemory).first?["audio"], audio)
            XCTAssertTrue(one.shared.pending.isEmpty && one.own.pending.isEmpty)
        }
        one.local.applyDeletion(key)
        one.pass(); one.sharedLink.send()
        XCTAssertTrue(shared.records(of: .voiceMemory).isEmpty)
        XCTAssertNil(one.local.record(for: key))
    }

    /// Whether a save waits is asked for what a batch may take, not for the
    /// whole queue each time: in the app every answer reads the library.
    func testABatchDoesNotLookUpTheWholeQueue() throws {
        let shared = InMemorySyncServer(), own = InMemorySyncServer()
        let photos = (0..<1_000).map { F.media("p\($0)", trip: "a") }
        let one = try PlainMac([F.trip("a")] + photos, shared, own)
        one.sharedLink.fetch(); one.ownLink.fetch(); one.pass()
        one.ownLink.send(); one.ownLink.fetch()
        one.local.lookups = 0
        XCTAssertEqual(one.shared.outgoingBatch(limit: 100).count, 100)
        XCTAssertLessThan(one.local.lookups, 1_000)
    }
}

/// A Mac whose library, like the app's, deletes what it is told to.
private final class PlainMac {
    private typealias F = SyncFixtures
    let local: CountingStore
    let shared: SyncCoordinator, own: SyncCoordinator
    let sharedLink: InMemorySyncDriver, ownLink: InMemorySyncDriver

    init(_ rows: [SyncRecord], _ sharedZone: InMemorySyncServer, _ ownZone: InMemorySyncServer) throws {
        local = CountingStore(rows)
        let root = F.temporaryFolder().appendingPathComponent("account-one", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try SyncStateStore(folder: root).saveSettings(.init(scope: .selectedTrips(["a"]), role: .owner))
        let accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
        shared = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("owner")),
                                 database: .privateDatabase, space: .shared, local: local)
        own = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("own")),
                              database: .privateDatabase, space: .own, local: local)
        sharedLink = InMemorySyncDriver(coordinator: shared, server: sharedZone)
        ownLink = InMemorySyncDriver(coordinator: own, server: ownZone)
        shared.otherZonesHold = { [unowned own] (key: SyncRecordKey) -> Bool in own.isInZone(key) }
        own.otherZonesHold = { [unowned shared] (key: SyncRecordKey) -> Bool in shared.isInZone(key) }
        for zone in [shared, own] { zone.voiceMemoriesEnabled = { true } }
        shared.ownZoneDropped = { [unowned own] (key: SyncRecordKey) -> Bool in own.hasDropped(key) }
        SyncCoordinator.join(shared: shared, own: own)
    }

    func pass() {
        let rows = Array(local.records.values)
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["a"]), records: rows, voiceMemoriesEnabled: true)
        shared.releaseHolds(outside: keys)
        shared.updateSharedKeys(keys)
        shared.reconcile(localRecords: rows)
        own.releaseHolds(outside: OwnZoneScope(accounts: own.accounts, othersTrips: [], voiceMemoriesEnabled: true).includedKeys(records: rows))
        own.updateSharedKeys(OwnZoneScope(accounts: own.accounts, othersTrips: [], voiceMemoriesEnabled: true).includedKeys(records: rows))
        own.reconcile(localRecords: rows)
    }
    func sync() {
        sharedLink.fetch(); shared.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false }
        ownLink.fetch(); own.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false }
        pass(); sharedLink.send(); ownLink.send()
    }
    func move(_ trip: String, at seconds: Double) {
        guard var row = local.record(for: SyncRecordKey(.mediaItem, "p")) else { return XCTFail("missing") }
        row["tripID"] = .reference(trip)
        row["updatedAt"] = .date(F.at(seconds))
        local.write(row)
    }
    func write(_ text: String, at seconds: Double) {
        local.write(F.memory("m", media: "p", text: text, at: seconds))
    }
}

/// The in-memory library, counting how often a record is looked up.
private final class CountingStore: SyncLocalStore {
    private let library: InMemorySyncLocalStore
    var lookups = 0
    var records: [SyncRecordKey: SyncRecord] { library.records }

    init(_ rows: [SyncRecord]) { library = InMemorySyncLocalStore(rows) }

    func record(for key: SyncRecordKey) -> SyncRecord? {
        lookups += 1
        return library.record(for: key)
    }
    func apply(_ record: SyncRecord) { library.apply(record) }
    @discardableResult
    func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> { library.applyDeletion(key) }
    func write(_ record: SyncRecord) { library.write(record) }
}
