import XCTest
@testable import MomentsCore

/// The owner's first Mac took a chapter out of `moments-shared`; its choice has
/// not reached this second device. The device saves the page with those
/// removals and is closed before the fetch ends.
final class SecondDeviceMidFetchTests: XCTestCase {
    private typealias F = SyncFixtures

    private final class Device {
        let library: InMemorySyncLocalStore
        let shared: SyncCoordinator, own: SyncCoordinator
        let sharedLink: InMemorySyncDriver, ownLink: InMemorySyncDriver
        var writers: [PhoneSyncWriter] = []
        var ownWasRead = false
        var choice: Set<String> = ["shared"]
        let isPhone: Bool

        init(_ library: InMemorySyncLocalStore, _ root: URL, _ sharedZone: InMemorySyncServer, _ ownZone: InMemorySyncServer, isPhone: Bool) throws {
            self.library = library
            self.isPhone = isPhone
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try SyncStateStore(folder: root).saveSettings(.init(scope: .selectedTrips(["shared"]), role: .owner))
            let accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
            shared = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("owner")),
                                     database: .privateDatabase, space: .shared, local: library)
            own = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("own")),
                                  database: .privateDatabase, space: .own, local: library)
            sharedLink = InMemorySyncDriver(coordinator: shared, server: sharedZone)
            ownLink = InMemorySyncDriver(coordinator: own, server: ownZone)
            shared.otherZonesHold = { [unowned own] (key: SyncRecordKey) -> Bool in own.isInZone(key) }
            own.otherZonesHold = { [unowned shared] (key: SyncRecordKey) -> Bool in shared.isInZone(key) }
            SyncCoordinator.join(shared: shared, own: own)
            shared.ownZoneUnreadInPass = { [unowned self] in !self.ownWasRead }
            guard isPhone else { return }
            let policy: PhoneWriteRule.LibraryWritePolicy = .stage3(isOwner: { true }, ownerSharedTripIDs: { [unowned self] in self.choice })
            let first = PhoneSyncWriter(coordinator: shared, zone: .shared, libraryWritePolicy: policy)
            first.ownerRemovalScope = { [unowned self] in .init(epoch: 1, ids: self.choice.isEmpty ? ["shared"] : []) }
            writers = [first, PhoneSyncWriter(coordinator: own, zone: .own(belongs: { (_: SyncRecord) -> Bool in true }), libraryWritePolicy: policy)]
        }

        var rows: [SyncRecord] { library.records.values.sorted { $0.key < $1.key } }

        func compare() {
            let rows: [SyncRecord] = self.rows
            if isPhone {
                for writer in writers { writer.catchUp(localRecords: rows) }
                return
            }
            let keys: Set<SyncRecordKey> = SharingScopeResolver.includedKeys(scope: .selectedTrips(choice), records: rows)
            shared.releaseHolds(outside: keys)
            shared.updateSharedKeys(keys)
            shared.reconcile(localRecords: rows)
            let ownKeys: Set<SyncRecordKey> = OwnZoneScope(accounts: own.accounts, othersTrips: []).includedKeys(records: rows)
            own.releaseHolds(outside: ownKeys)
            own.updateSharedKeys(ownKeys)
            own.reconcile(localRecords: rows)
        }

        /// As the app: compare, fetch both zones to the end, then send.
        func sync(settles: Bool = true) {
            compare()
            fetch(settles: settles)
            if isPhone { compare() }
            sharedLink.send(now: F.at(500)); ownLink.send(now: F.at(500))
            compare()
            sharedLink.send(now: F.at(501)); ownLink.send(now: F.at(501))
        }
        func fetch(settles: Bool) {
            sharedLink.fetch()
            guard settles else { return }
            shared.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false }
            ownLink.fetch()
            own.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false }
            shared.zoneIsComplete = true; own.zoneIsComplete = true
            shared.noteCompletedRead()
            own.noteCompletedRead()
            ownWasRead = true
        }
    }

    private func run(isPhone: Bool, fetchEnded: Bool, choiceArrives: Bool = false) throws {
        let root = F.temporaryFolder().appendingPathComponent("account", isDirectory: true)
        let sharedZone = InMemorySyncServer(), ownZone = InMemorySyncServer()
        let library = InMemorySyncLocalStore([F.trip("shared"), F.media("photo", trip: "shared"), F.memory("words", media: "photo", text: "mine", at: 1)])
        // Another Mac of theirs put it all there.
        let one = try Device(InMemorySyncLocalStore(library.records.values.map { $0 }), F.temporaryFolder().appendingPathComponent("one"), sharedZone, ownZone, isPhone: false)
        for _ in 0..<3 { one.sync() }
        let first = try Device(library, root, sharedZone, ownZone, isPhone: isPhone)
        for _ in 0..<3 { first.sync() }
        XCTAssertEqual(sharedZone.records(of: .memory).count, 1)
        XCTAssertEqual(ownZone.records(of: .mediaItem).count, 1)
        try first.shared.flush(force: true); try first.own.flush(force: true)
        XCTAssertTrue(first.shared.isInZone(SyncRecordKey(.trip, "shared")))

        for (type, id) in [(SyncRecordType.memory, "words"), (.mediaItem, "photo"), (.trip, "shared")] {
            XCTAssertTrue(sharedZone.delete(type, recordName: SyncRecordName.make(type: type, id: id)))
        }
        first.fetch(settles: fetchEnded)
        try first.shared.flush(force: true); try first.own.flush(force: true)

        let second = try Device(library, root, sharedZone, ownZone, isPhone: isPhone)
        if choiceArrives { second.choice = [] }
        for _ in 0..<3 { second.sync() }
        let back: [String] = [SyncRecordType.trip, .mediaItem, .memory].flatMap { (type: SyncRecordType) -> [String] in sharedZone.records(of: type).map(\.id) }
        XCTAssertEqual(back, [], "iPhone: \(isPhone), fetch ended: \(fetchEnded), choice arrives: \(choiceArrives)")
        XCTAssertNotNil(library.record(for: SyncRecordKey(.memory, "words")))
    }

    func testMacControl() throws { try run(isPhone: false, fetchEnded: true) }
    func testMacClosedInTheFetch() throws { try run(isPhone: false, fetchEnded: false) }
    func testMacClosedInTheFetchChoiceArrives() throws { try run(isPhone: false, fetchEnded: false, choiceArrives: true) }
    func testPhoneControl() throws { try run(isPhone: true, fetchEnded: true) }
    func testPhoneClosedInTheFetch() throws { try run(isPhone: true, fetchEnded: false) }
}
