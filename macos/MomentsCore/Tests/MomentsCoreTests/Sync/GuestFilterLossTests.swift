import XCTest
@testable import MomentsCore

/// What a review found once a guest exists: the filters hid or refused what is
/// the two people's own. Each runs with nobody else too, for comparison.
final class GuestFilterLossTests: XCTestCase {
    private typealias F = SyncFixtures
    private let guest = "acct-guest"
    private var known: KnownGuests { KnownGuests(ledgers: [.joined(guest)], ownZone: .readToItsEnd, isFlagOn: true) }

    private func owned(_ record: SyncRecord, _ field: String, by account: String) -> SyncRecord {
        var record = record; record[field] = .string(account); return record
    }
    private func revision(_ id: String, of memory: String, text: String, by account: String = SyncAccountMap.localAlias) -> SyncRecord {
        SyncRecord(type: .memoryRevision, id: id, fields: [
            "memoryID": .reference(memory), "text": .string(text), "editedBy": .string(account),
            "editedAt": .date(F.at(1)), "baseRevision": .int(1), "reason": .string("edit")])
    }
    private func preview(_ media: String, by account: String) -> SyncRecord {
        SyncRecord(type: .previewAsset, id: "preview:" + media, fields: ["mediaID": .reference(media), "updatedAt": .date(F.at(1)), "updatedBy": .string(account)])
    }
    private func name(_ row: SyncRecord) -> String { SyncRecordName.make(type: row.type, id: row.id) }

    // 1. Earlier versions of the owner's words, with and without a guest elsewhere.
    func testEarlierVersionsStillReachThePartner() throws {
        for guests in [KnownGuests.none, known] {
            let folder = F.temporaryFolder(), server = InMemorySyncServer()
            defer { try? FileManager.default.removeItem(at: folder) }
            let library = InMemorySyncLocalStore([F.trip("t"), F.media("p", trip: "t"), F.memory("m", media: "p", text: "now", at: 2), revision("r", of: "m", text: "before")])
            let state = try SyncStateStore(folder: folder)
            let view = PartnerZoneView(library: library, currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount, guests: guests)
            view.zoneVersion = { state.base(for: $0) }
            let mac = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount), state: state, database: .privateDatabase, local: view)
            let driver = InMemorySyncDriver(coordinator: mac, server: server)
            for _ in 0..<3 {
                driver.fetch()
                let seen = view.visible(library.records.values.sorted { $0.key < $1.key })
                mac.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: seen), memoryChanges: nil)
                driver.send(now: F.at(10))
            }
            XCTAssertEqual(server.records(of: .memory).count, 1)
            XCTAssertEqual(server.records(of: .memoryRevision).map(\.id), ["r"], "guests known: \(guests.accountIDs)")
        }
    }

    private func guestZone(_ library: InMemorySyncLocalStore, _ server: InMemorySyncServer, _ folder: URL, side: GuestZoneView.Side = .owner) throws -> (GuestZoneView, SyncCoordinator, InMemorySyncDriver, (Set<String>) -> Void) {
        let me = side == .owner ? F.ownerAccount : guest, other = side == .owner ? guest : F.ownerAccount
        let state = try SyncStateStore(folder: folder)
        let view = GuestZoneView(library: library, side: side, currentAccountID: me, otherAccountID: other)
        view.zoneVersion = { state.base(for: $0) }
        let mac = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: other), state: state, database: side == .owner ? .privateDatabase : .sharedDatabase, local: view)
        let driver = InMemorySyncDriver(coordinator: mac, server: server)
        return (view, mac, driver, { trips in
            let seen = view.visible(library.records.values.sorted { $0.key < $1.key }, sharedTrips: side == .owner ? trips : nil)
            mac.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: seen), memoryChanges: nil)
        })
    }

    // 2. Earlier versions in a guest zone, both ways.
    func testEarlierVersionsInAGuestZone() throws {
        let server = InMemorySyncServer(), a = F.temporaryFolder(), b = F.temporaryFolder()
        let mine = InMemorySyncLocalStore([F.trip("t"), F.media("p", trip: "t"), F.memory("m", media: "p", text: "now", at: 2), revision("r", of: "m", text: "before")])
        let theirs = InMemorySyncLocalStore()
        let owner = try guestZone(mine, server, a), other = try guestZone(theirs, server, b, side: .guest)
        func round() {
            owner.2.fetch(); owner.3(["t"]); owner.2.send(now: F.at(10))
            other.2.fetch(); other.3(["t"]); other.2.send(now: F.at(11))
        }
        for _ in 0..<3 { round() }
        XCTAssertNotNil(theirs.record(for: SyncRecordKey(.memory, "m")))
        XCTAssertNotNil(theirs.record(for: SyncRecordKey(.memoryRevision, "r")), "the owner's earlier version reaches the guest")
        theirs.write(F.memory("g", media: "p", text: "guest now", at: 3))
        theirs.write(revision("gr", of: "g", text: "guest before"))
        for _ in 0..<3 { round() }
        XCTAssertNotNil(mine.record(for: SyncRecordKey(.memory, "g")))
        XCTAssertNotNil(mine.record(for: SyncRecordKey(.memoryRevision, "gr")), "the guest's earlier version reaches the owner")
    }

    // 2b. As an older build or a fixed other side sends it: does it arrive?
    func testAnEarlierVersionOfTheGuestIsTaken() {
        let library = InMemorySyncLocalStore([F.trip("t"), F.media("p", trip: "t"), F.memory("g", media: "p", text: "now", author: guest, at: 2)])
        let view = GuestZoneView(library: library, side: .owner, currentAccountID: F.ownerAccount, otherAccountID: guest)
        XCTAssertTrue(view.applyCheckingPresence(revision("gr", of: "g", text: "before", by: guest)))
    }

    // 3. A device reads the zone where a photo changed after what hangs on it.
    func testWhatArrivesBeforeItsPhotoIsKept() throws {
        let server = InMemorySyncServer(), folder = F.temporaryFolder()
        var photo = F.media("p", trip: "t")
        photo = owned(owned(photo, "ownerAccountID", by: guest), "updatedBy", by: guest)
        let tag = owned(F.tag("g", name: "tag"), "updatedBy", by: guest), link = owned(F.mediaTag(media: "p", tag: "g"), "updatedBy", by: guest)
        let favorite = F.favorite(media: "p", account: guest, on: true, at: 1)
        let words = F.memory("w", media: "p", text: "words", author: guest, at: 1)
        let picture = preview("p", by: guest)
        var trip = F.trip("t"); trip["updatedBy"] = .string(F.ownerAccount)
        for row in [trip, photo, tag, picture, link, favorite, words] { _ = server.save(row, recordName: name(row), systemFields: nil) }
        // The guest corrects the photo: it is now the latest change.
        photo["width"] = .int(9); photo["updatedAt"] = .date(F.at(2))
        _ = server.save(photo, recordName: name(photo), systemFields: server.read(name(photo))?.fields)
        let library = InMemorySyncLocalStore([F.trip("t")])
        let owner = try guestZone(library, server, folder)
        for _ in 0..<4 { owner.3(["t"]); owner.2.fetch(); owner.3(["t"]); owner.2.send(now: F.at(10)) }
        for row in [photo, tag, words, picture, link, favorite] {
            XCTAssertNotNil(library.record(for: row.key), "\(row.key) never arrives")
            XCTAssertNotNil(server.record(type: row.type, recordName: name(row)), "\(row.key) in the zone")
        }
    }

    // 3b. One's own words on the other's photo travel only through this zone; a new or second device reads them.
    func testMyWordsOnTheirPhotoReachMySecondDeviceAheadOfThePhoto() throws {
        for side in [GuestZoneView.Side.owner, .guest] {
            let me = side == .owner ? F.ownerAccount : guest, other = side == .owner ? guest : F.ownerAccount
            let server = InMemorySyncServer(), folder = F.temporaryFolder()
            var trip = F.trip("t"); trip["updatedBy"] = .string(F.ownerAccount)
            var photo = owned(owned(F.media("p", trip: "t"), "ownerAccountID", by: other), "updatedBy", by: other)
            var words = F.memory("w", media: "p", text: "mine", author: me, at: 1); words["updatedBy"] = .string(me)
            let favorite = F.favorite(media: "p", account: me, on: true, at: 1)
            for row in [trip, photo, words, favorite] { _ = server.save(row, recordName: name(row), systemFields: nil) }
            photo["width"] = .int(9); photo["updatedAt"] = .date(F.at(2))
            _ = server.save(photo, recordName: name(photo), systemFields: server.read(name(photo))?.fields)
            let library = InMemorySyncLocalStore(side == .owner ? [F.trip("t")] : [])
            let device = try guestZone(library, server, folder, side: side)
            for _ in 0..<4 { device.3(["t"]); device.2.fetch(); device.3(["t"]); device.2.send(now: F.at(10)) }
            XCTAssertNotNil(library.record(for: photo.key))
            XCTAssertNotNil(library.record(for: words.key), "\(side): my words never arrive")
            XCTAssertNotNil(library.record(for: SyncRecordKey(.favorite, "p:local-me")), "\(side): my favorite never arrives")
        }
    }

    // 4. After a restore: the partner took the place off their photo since the backup.
    func testAPlaceTakenOffSinceTheBackupStaysOff() throws {
        for guests in [KnownGuests.none, known] {
            let root = F.temporaryFolder(), account = SyncStateStore.accountFolder(root: root, accountID: F.ownerAccount)
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = SyncStateStore.engineFolder(accountFolder: account, role: .owner), server = InMemorySyncServer()
            try SyncStateStore(folder: account).saveSettings(.init(scope: .selectedTrips(["t"]), partnerAccountID: F.partnerAccount, role: .owner, zoneOwnerName: nil))
            let photo = owned(F.media("p", trip: "t", place: "cafe"), "ownerAccountID", by: F.partnerAccount)
            let library = InMemorySyncLocalStore([F.trip("t"), F.place("cafe", name: "Cafe"), photo, F.media("q", trip: "t", place: "cafe")])
            var driver: InMemorySyncDriver!, view: PartnerZoneView!
            func open() throws {
                let state = try SyncStateStore(folder: folder)
                view = PartnerZoneView(library: library, currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount, guests: guests)
                view.zoneVersion = { state.base(for: $0) }
                driver = InMemorySyncDriver(coordinator: SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount), state: state, database: .privateDatabase, local: view), server: server)
            }
            func seen() -> [SyncRecord] { view.visible(library.records.values.sorted { $0.key < $1.key }) }
            func keys() -> Set<SyncRecordKey> { SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: seen()) }
            func reconcile() { driver.coordinator.reconcileSharedSnapshot(seen(), keys: keys(), memoryChanges: nil) }
            _ = server.save(photo, recordName: name(photo), systemFields: nil)
            try open()
            for _ in 0..<2 { reconcile(); driver.fetch(); reconcile(); driver.send(now: F.at(1)) }
            try driver.coordinator.flush(force: true)
            // Since the backup the partner takes the place off.
            var now = try XCTUnwrap(server.read(name(photo))).record
            now["placeID"] = nil; now["updatedAt"] = .date(F.at(5)); now["updatedBy"] = .string(F.partnerAccount)
            _ = server.save(now, recordName: name(photo), systemFields: server.read(name(photo))?.fields)
            try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: F.at(10))
            try open()
            reconcile(); driver.fetch()
            _ = try driver.coordinator.finishCatchingUpAfterRestore(localRecords: seen(), sharedKeys: keys())
            for _ in 0..<2 { reconcile(); driver.send(now: F.at(20)); driver.fetch() }
            XCTAssertNil(library.record(for: photo.key)?.string("placeID"), "here, guests: \(guests.accountIDs)")
            XCTAssertNil(server.read(name(photo))?.record.string("placeID"), "in the zone, guests: \(guests.accountIDs)")
        }
    }

    // 5. Edited here, offline; another device of the owner's shared the first version.
    func testAnEditOfWordsWhoseSourceIsGoneSurvivesTheZonesFirstCopy() throws {
        let chapterWords = SyncRecord(type: .collectionMemory, id: "w", fields: ["scopeRaw": .string("trip"), "scopeKey": .string("t"), "text": .string("first"),
            "authorAccountID": .string(SyncAccountMap.localAlias), "createdAt": .date(F.at(1)), "sourceNoteID": .reference("deleted-note"), "updatedAt": .date(F.at(1))])
        // The place has another name by now, or had a name of this person's own.
        let placeWords = SyncRecord(type: .placeNote, id: "w", fields: ["placeKey": .string("old name"), "placeName": .string("Old name"), "text": .string("first"),
            "authorAccountID": .string(SyncAccountMap.localAlias), "updatedAt": .date(F.at(1))])
        for guests in [KnownGuests.none, known] { for start in [chapterWords, placeWords] {
            let folder = F.temporaryFolder(), server = InMemorySyncServer()
            defer { try? FileManager.default.removeItem(at: folder) }
            var words = start
            let first = words
            words["text"] = .string("edited here"); words["updatedAt"] = .date(F.at(5))
            let library = InMemorySyncLocalStore([F.trip("t"), F.media("p", trip: "t"), words])
            let state = try SyncStateStore(folder: folder)
            let view = PartnerZoneView(library: library, currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount, guests: guests)
            view.zoneVersion = { state.base(for: $0) }
            let mac = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount), state: state, database: .privateDatabase, local: view)
            mac.ownZoneVersion = { $0 == first.key ? first : nil }
            let driver = InMemorySyncDriver(coordinator: mac, server: server)
            func reconcile() {
                let seen = view.visible(library.records.values.sorted { $0.key < $1.key })
                mac.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: seen), memoryChanges: nil)
            }
            reconcile()
            _ = server.save(owned(first, "authorAccountID", by: F.ownerAccount), recordName: name(first), systemFields: nil)
            for _ in 0..<3 { driver.fetch(); reconcile(); driver.send(now: F.at(10)) }
            let everything = library.records.values.compactMap { $0.string("text") }
            XCTAssertTrue(everything.contains("edited here"), "\(start.type), guests: \(guests.accountIDs), left: \(everything)")
        } }
    }

    // 6. A note about a place this person renamed for themselves (PlaceOverride): its key is that name.
    func testANoteAboutAPlaceIRenamedStillGoes() throws {
        let me = SyncValue.string(SyncAccountMap.localAlias)
        for guests in [KnownGuests.none, known] {
            let folder = F.temporaryFolder(), server = InMemorySyncServer()
            defer { try? FileManager.default.removeItem(at: folder) }
            let library = InMemorySyncLocalStore([F.trip("t"), F.place("cafe", name: "Cafe"), F.media("p", trip: "t", place: "cafe"),
                SyncRecord(type: .placeOverride, id: "o", fields: ["mediaID": .reference("p"), "accountID": me, "nameOverride": .string("Our cafe"), "updatedAt": .date(F.at(1)), "updatedBy": me]),
                SyncRecord(type: .photoNote, id: "source", fields: ["mediaID": .reference("p"), "text": .string("note"), "authorAccountID": me, "createdAt": .date(F.at(1)), "updatedAt": .date(F.at(1))]),
                SyncRecord(type: .placeNote, id: "n", fields: ["placeKey": .string("our cafe"), "placeName": .string("Our cafe"), "text": .string("about it"), "authorAccountID": me, "sourceNoteID": .reference("source"), "updatedAt": .date(F.at(1))])])
            let state = try SyncStateStore(folder: folder)
            let view = PartnerZoneView(library: library, currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount, guests: guests)
            view.zoneVersion = { state.base(for: $0) }
            let mac = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount), state: state, database: .privateDatabase, local: view)
            let driver = InMemorySyncDriver(coordinator: mac, server: server)
            for _ in 0..<3 {
                driver.fetch()
                let seen = view.visible(library.records.values.sorted { $0.key < $1.key })
                mac.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: seen), memoryChanges: nil)
                driver.send(now: F.at(10))
            }
            XCTAssertEqual(server.records(of: .placeOverride).count, 1, "the name itself goes")
            XCTAssertEqual(server.records(of: .placeNote).map(\.id), ["n"], "guests: \(guests.accountIDs)")
        }
    }
}
