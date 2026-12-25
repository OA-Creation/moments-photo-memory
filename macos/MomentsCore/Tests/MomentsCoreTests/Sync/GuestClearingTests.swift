import Foundation
import XCTest
@testable import MomentsCore

/// What a share of somebody else's brought goes once it ended; this person's words stay.
@MainActor
final class GuestClearingTests: XCTestCase {
    private typealias F = SyncFixtures
    private let cloud = GuestInvitationsTests.Cloud()
    private var root: URL!
    private let ledgers = GuestInvitationsTests.Ledgers()
    private var accountID = "_me"
    private let (a, b) = (GuestZone.newID(), GuestZone.newID())
    private var library: [SyncRecordKey: SyncRecord] = [:]
    private var files = Set<String>()
    private var asked: [String] = []
    /// Stops the removal before the library is saved (1) or before the files go (2).
    private var stopsAt = 0

    override func setUp() async throws { root = F.temporaryFolder() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private var account: URL { root.appendingPathComponent(accountID) }
    private func folder(_ id: String) -> URL { GuestZone.engineFolder(accountFolder: account, id: id, owned: false) }
    private func index() throws -> GuestZoneIndex { try GuestZoneIndex.load(accountFolder: account) }

    /// A new one is what a restart leaves.
    private func launch() -> GuestInvitations {
        GuestInvitations(account: { [unowned self] in
            GuestInvitations.Account(
                accountID: accountID, folder: account, cloud: cloud, ledgers: ledgers,
                register: { _ in }, ledgerChanged: { _ in })
        }, now: { F.at(9) })
    }

    private func save(_ id: String, _ owner: String, ended: Bool) throws {
        var index = try index()
        index.hosts[id] = .init(zoneOwnerName: owner, accountID: owner, since: F.at(0), endedAt: ended ? F.at(5) : nil)
        try index.save(accountFolder: account)
    }

    private func hold(_ records: [SyncRecord], in folder: URL) throws {
        let state = try SyncStateStore(folder: folder)
        for record in records { state.setBase(record, recordName: "\(record.key)", systemFields: nil) }
        try state.flushBases()
    }

    private func photo(_ id: String, trip: String, by owner: String?, day: String = "2023-11-14") -> SyncRecord {
        var photo = F.media(id, trip: trip, day: day)
        photo.set("ownerAccountID", owner)
        return photo
    }

    private func row(_ type: SyncRecordType, _ id: String, _ fields: [String: String]) -> SyncRecord {
        var row = SyncRecord(type: type, id: id)
        for (name, value) in fields { row.set(name, value) }
        return row
    }

    private func write(_ records: [SyncRecord]) {
        for record in records { library[record.key] = record }
        files.formUnion(records.filter { $0.type == .mediaItem }.map(\.id))
    }

    /// As the app does it: one save, then the files.
    private func remove(_ zone: EndedHostZone) throws -> Set<SyncRecordKey> {
        asked.append(zone.id)
        if stopsAt == 1 { throw CocoaError(.fileWriteOutOfSpace) }
        let leaving = zone.leaving(Array(library.values), originals: [])
        for key in leaving.records { library[key] = nil }
        if stopsAt == 2 { throw CocoaError(.fileWriteOutOfSpace) }
        files.subtract(leaving.records.map(\.id))
        files.subtract(zone.photosWithoutRow(Set(library.keys.filter { $0.type == .mediaItem }.map(\.id))))
        return leaving.waitsFor
    }

    private func ids(_ type: SyncRecordType) -> Set<String> { Set(library.keys.filter { $0.type == type }.map(\.id)) }

    // MARK: What goes

    private func zone(_ held: [SyncRecord] = [], keys: [SyncRecord], trips: Set<String> = []) -> EndedHostZone {
        EndedHostZone(id: a, keys: Set(keys.map(\.key)), tripIDs: trips, heldElsewhere: Set(held.map(\.key)), hosts: ["_host"])
    }

    func testOwnWordsStayAndTheirsGo() async {
        let mine = SyncAccountMap.localAlias
        let brought: [SyncRecord] = [
            F.trip("t"), photo("p", trip: "t", by: "_host"),
            F.memory("theirs", media: "p", text: "theirs", author: "_host"),
            F.memory("own", media: "p", text: "own"),
            F.comment("own-reply", memory: "theirs", text: "own"),
            F.comment("their-reply", memory: "own", text: "theirs", author: "_host"),
            F.comment("own-answer", memory: "own", parent: "their-reply", text: "own"),
            row(.memoryRevision, "own-earlier", ["memoryID": "own", "text": "earlier", "editedBy": mine]),
            row(.photoNote, "own-note", ["mediaID": "p", "authorAccountID": mine]),
            row(.photoNote, "their-note", ["mediaID": "p", "authorAccountID": "_host"]),
            row(.voiceMemory, "own-voice", ["mediaID": "p", "authorAccountID": mine]),
            row(.voiceMemory, "their-voice", ["mediaID": "p", "authorAccountID": "_host"]),
            row(.collectionMemory, "own-about", ["scopeRaw": "trip", "scopeKey": "t", "authorAccountID": mine]),
            row(.collectionMemory, "their-about", ["scopeRaw": "trip", "scopeKey": "t", "authorAccountID": "_host"]),
            F.favorite(media: "p", on: true), F.mediaTag(media: "p", tag: "tag"),
        ]
        let left = zone(keys: brought).leaving(brought + [F.tag("tag", name: "sea")], originals: []).records
        let staying = Set(brought.map(\.key)).subtracting(left).map(\.id)
        XCTAssertEqual(Set(staying), ["own", "own-reply", "own-answer", "own-earlier", "own-note", "own-voice", "own-about"])
        XCTAssertFalse(left.contains(SyncRecordKey(.tag, "tag")))
    }

    func testWhatIsNotSurelyTheirsStays() async {
        let trip = F.trip("t")
        let rows = [
            trip, photo("mine", trip: "t", by: nil), photo("other-guest", trip: "t", by: "_former-guest"), photo("theirs", trip: "t", by: "_host"),
            F.memory("on-mine", media: "mine", text: "theirs", author: "_host"),
            row(.voiceMemory, "voice-on-mine", ["mediaID": "mine", "authorAccountID": "_host"]),
        ]
        let left = zone(keys: rows).leaving(rows, originals: []).records
        XCTAssertEqual(left, [SyncRecordKey(.mediaItem, "theirs"), SyncRecordKey(.voiceMemory, "voice-on-mine")],
                       "Also the chapter stays, with one's own photo in it")

        // The same file imported here too is this person's again.
        let imported = zone(keys: rows).leaving(rows, originals: ["mine", "theirs"])
        XCTAssertEqual(imported.mineAgain, [SyncRecordKey(.mediaItem, "theirs")])
        XCTAssertFalse(imported.records.contains(SyncRecordKey(.mediaItem, "theirs")))
    }

    func testWhatAnotherZoneHoldsStays() async {
        let (trip, shared, only) = (F.trip("t"), photo("shared", trip: "t", by: "_host"), photo("only", trip: "t", by: "_host"))
        let memory = F.memory("m", media: "only", text: "theirs", author: "_host")
        let version = row(.memoryRevision, "v", ["memoryID": "m", "editedBy": "_host"])
        let left = zone([shared, version], keys: [trip, shared, only, memory]).leaving([trip, shared, only, memory, version], originals: [])
        XCTAssertEqual(left.records, [only.key], "A memory's versions go with it, so it stays for one that is held")
    }

    func testAPictureAnotherZoneHasIsKnownWithoutItsPhoto() async {
        let picture = row(.previewAsset, "preview:p", ["mediaID": "p"])
        let ended = zone([picture], keys: [photo("p", trip: "t", by: "_host"), photo("q", trip: "t", by: "_host")])
        XCTAssertEqual(ended.photosWithoutRow([]), ["p", "q"])
        XCTAssertEqual(ended.photosPicturedElsewhere, ["p"])
    }

    func testAfterAResetTheChaptersTell() async {
        let rows = [F.trip("t"), photo("p", trip: "t", by: "_host"), F.trip("own"), photo("q", trip: "own", by: "_host")]
        XCTAssertEqual(zone(keys: [], trips: ["t"]).leaving(rows, originals: []).records, [SyncRecordKey(.trip, "t"), SyncRecordKey(.mediaItem, "p")])
    }

    func testTheirWordsAboutADayOrPlaceStayWithAPhotoOfIt() async {
        var there = photo("mine", trip: "own", by: nil, day: "2023-01-01")
        there.setReference("placeID", "spot")
        let rows = [
            there, F.place("city", name: "Oslo"), F.place("spot", name: "Harbour", parent: "city"),
            row(.collectionMemory, "day", ["scopeRaw": "day", "scopeKey": "2023-01-01", "authorAccountID": "_host"]),
            row(.collectionMemory, "other-day", ["scopeRaw": "day", "scopeKey": "2023-02-02", "authorAccountID": "_host"]),
            row(.placeNote, "oslo", ["placeKey": SharingScopeResolver.placeNoteKey("Oslo"), "authorAccountID": "_host"]),
            row(.placeNote, "rome", ["placeKey": SharingScopeResolver.placeNoteKey("Rome"), "authorAccountID": "_host"]),
        ]
        XCTAssertEqual(Set(zone(keys: rows).leaving(rows, originals: []).records.map(\.id)), ["other-day", "rome"])
    }

    // MARK: Steps and restarts

    private func endedZone() throws -> [SyncRecord] {
        let rows = [F.trip("t"), photo("p", trip: "t", by: "_host"), F.memory("w", media: "p", text: "own")]
        write(rows)
        try hold(rows, in: folder(a))
        try save(a, "_host", ended: true)
        return rows
    }

    private func expectCleared(line: UInt = #line) throws {
        XCTAssertEqual(Set(library.keys), [SyncRecordKey(.memory, "w")], line: line)
        XCTAssertEqual(files, [], line: line)
        XCTAssertNotNil(try index().hosts[a]?.clearedAt, line: line)
        XCTAssertEqual(try index().hosts[a]?.tripIDs, ["t"], "Never this person's chapters", line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder(a).deletingLastPathComponent().path), line: line)
    }

    func testAnEndedZoneIsClearedOnce() async throws {
        _ = try endedZone()
        XCTAssertTrue(launch().clearEnded(remove: remove))
        try expectCleared()
        XCTAssertTrue(launch().clearEnded(remove: remove))
        XCTAssertEqual(asked, [a])
        try expectCleared()
    }

    /// The app ends, or the disk is full, before the save, before the files
    /// go, and before the mark is there: the next start finishes it.
    func testStoppedAnywhereTheNextStartFinishes() async throws {
        for step in 1...3 {
            library = [:]
            try? FileManager.default.removeItem(at: account)
            let rows = try endedZone()
            stopsAt = step
            if step < 3 {
                XCTAssertFalse(launch().clearEnded(remove: remove))
                XCTAssertEqual(library.count, step == 1 ? rows.count : 1)
                XCTAssertEqual(files, ["p"])
                XCTAssertNil(try index().hosts[a]?.clearedAt)
            } else {
                // Everything done but the mark and the folder.
                _ = try remove(EndedHostZone(id: a, keys: Set(rows.map(\.key)), tripIDs: ["t"], heldElsewhere: [], hosts: ["_host"]))
            }
            stopsAt = 0
            XCTAssertTrue(launch().clearEnded(remove: remove))
            try expectCleared()
        }
    }

    /// The mark is there, the folder is not gone yet.
    func testALeftFolderHoldsNothingBack() async throws {
        let rows = try endedZone()
        XCTAssertTrue(launch().clearEnded(remove: remove))
        try hold(rows, in: folder(a))
        write([rows[0], rows[1]])
        try hold([rows[0], rows[1]], in: folder(b))
        try save(b, "_other", ended: true)
        XCTAssertTrue(launch().clearEnded(remove: remove))
        try expectCleared()
        XCTAssertEqual(asked, [a, b])
    }

    func testTwoOwnersWithTheSameFile() async throws {
        let rows = try endedZone()
        try save(b, "_other", ended: false)
        try hold([rows[1]], in: folder(b))
        let before = try Data(contentsOf: XCTUnwrap(basesOf(folder(b)).first))
        XCTAssertFalse(launch().clearEnded(remove: remove))
        XCTAssertEqual(ids(.mediaItem), ["p"], "The other zone would send its deletion")
        XCTAssertNil(try index().hosts[a]?.clearedAt, "Not all is gone")
        XCTAssertFalse(launch().clearEnded(remove: remove))
        XCTAssertEqual(asked, [a], "Nothing changed, so the library is not read again")
        XCTAssertEqual(files, ["p"])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(basesOf(folder(b)).first)), before)
        // That one ends as well.
        try save(b, "_other", ended: true)
        XCTAssertTrue(launch().clearEnded(remove: remove))
        XCTAssertEqual(ids(.mediaItem), [])
        XCTAssertEqual(files, [])
    }

    /// As the engine does it: the library has the photo from one, so the other
    /// one's copy is refused, and nothing but a note says that zone has it.
    func testAPhotoTheOtherZoneHasButCouldNotBringStaysUntilItGoesThere() async throws {
        let rows = try endedZone()
        try save(b, "_other", ended: false)
        let hers = InMemorySyncLocalStore(rows), server = InMemorySyncServer()
        let photo = F.media("p", trip: "other-trip")
        let his = InMemorySyncLocalStore([F.trip("other-trip"), photo])
        let owner = try Side(his, .owner, "_other", "_me", server)
        owner.pass(["other-trip"])
        let guest = try Side(hers, .guest, "_me", "_other", server, folder: folder(b))
        guest.driver.fetch()
        try guest.coordinator.state.flushBases()
        XCTAssertEqual(hers.record(for: rows[1].key)?.string("ownerAccountID"), "_host")
        XCTAssertFalse(guest.coordinator.state.hasBase(for: rows[1].key))

        XCTAssertFalse(launch().clearEnded(remove: remove))
        XCTAssertEqual(ids(.mediaItem), ["p"], "It would not come again")
        // They take it out.
        his.remove(photo.key)
        owner.pass(["other-trip"])
        guest.driver.fetch()
        try guest.coordinator.state.flushBases()
        XCTAssertTrue(launch().clearEnded(remove: remove))
        try expectCleared()
    }

    func testTheirOwnChapterByHandGoesWithItsLastPhoto() async {
        let rows = [
            photo("p", trip: "t", by: "_host"), photo("mine", trip: "own", by: nil),
            row(.userGroup, "gone", ["ownerAccountID": "_host"]), row(.userGroup, "in-use", ["ownerAccountID": "_host"]),
            row(.userGroup, "own", ["ownerAccountID": SyncAccountMap.localAlias]),
            row(.userGroupItem, "1", ["groupID": "gone", "mediaID": "p"]), row(.userGroupItem, "2", ["groupID": "in-use", "mediaID": "mine"]),
            row(.userGroupItem, "3", ["groupID": "in-use", "mediaID": "p"]), row(.userGroupItem, "4", ["groupID": "own", "mediaID": "p"]),
        ]
        XCTAssertEqual(Set(zone(keys: rows).leaving(rows, originals: []).records.map(\.id)), ["p", "gone", "1", "3", "4"])
        XCTAssertEqual(Set(zone(keys: [rows[0]]).leaving(rows, originals: []).records.map(\.id)), ["p", "gone", "1", "3", "4"], "Also when only the photo is known")
    }

    // MARK: After a backup took the library's place

    private func restore() throws {
        // The folder's name is the one of an account.
        accountID = "account-me"
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: F.at(20))
    }

    func testWhatABackupBringsBackGoesAgain() async throws {
        for wasCleared in [true, false] {
            library = [:]
            files = []
            accountID = "account-me"
            try? FileManager.default.removeItem(at: account)
            let rows = try endedZone()
            if wasCleared { XCTAssertTrue(launch().clearEnded(remove: remove)) } else { try save(a, "_host", ended: false) }
            try restore()
            write(rows)
            if !wasCleared {
                // Their share ends before it was read again.
                var index = try index()
                index.hosts[a]?.endedAt = F.at(30)
                try index.save(accountFolder: account)
            }
            XCTAssertTrue(launch().clearEnded(remove: remove))
            try expectCleared()
        }
    }

    func testAfterABackupNothingGoesBeforeTheOthersWereReadAgain() async throws {
        accountID = "account-me"
        let rows = try endedZone()
        try hold([rows[1]], in: account.appendingPathComponent("own"))
        try restore()
        XCTAssertFalse(launch().clearEnded(remove: remove))
        XCTAssertEqual(asked, [])
        XCTAssertEqual(library.count, rows.count)
    }

    func testAZoneNobodyKnowsAnythingOfIsNotCalledCleared() async throws {
        accountID = "account-me"
        try save(a, "_host", ended: true)
        for hasFolder in [false, true] {
            if hasFolder { _ = try SyncStateStore(folder: folder(a)) }
            try restore()
            XCTAssertFalse(launch().clearEnded(remove: remove))
            XCTAssertNil(try index().hosts[a]?.clearedAt)
        }
        XCTAssertEqual(asked, [])
    }

    func testABackupMayBringBackAChapterTheyTookOutSince() async throws {
        accountID = "account-me"
        let rows = try endedZone()
        try save(a, "_host", ended: false)
        XCTAssertTrue(launch().clearEnded(remove: remove))
        // They take it out, then end the share.
        let state = try SyncStateStore(folder: folder(a))
        for row in rows { state.removeBase(row.key) }
        try state.flushBases()
        library = [:]
        var index = try index()
        index.hosts[a]?.endedAt = F.at(30)
        try index.save(accountFolder: account)
        XCTAssertTrue(launch().clearEnded(remove: remove))
        try restore()
        write(rows)
        XCTAssertTrue(launch().clearEnded(remove: remove))
        try expectCleared()
    }

    /// Closed on another device, or a link nobody opened: no engine reads it
    /// again, so nothing may wait for that. One with somebody in it is waited for.
    func testOwnZonesNobodyReadsHoldNothingBack() async throws {
        accountID = "account-me"
        let rows = try endedZone()
        let ids = (0..<4).map { _ in GuestZone.newID() }
        var closed = GuestLedger(ownerAccountID: accountID), joined = closed
        XCTAssertTrue(joined.join(accountID: "_guest", at: F.at(1)))
        XCTAssertTrue(closed.join(accountID: "_guest", at: F.at(1)))
        closed.close(at: F.at(2))
        ledgers.rows = [ids[0]: closed, ids[1]: GuestLedger(ownerAccountID: accountID), ids[2]: joined]
        for id in ids { try hold([rows[1]], in: GuestZone.engineFolder(accountFolder: account, id: id, owned: true)) }
        try restore()
        XCTAssertFalse(launch().clearEnded(remove: remove))
        XCTAssertEqual(asked, [])
        ledgers.rows[ids[2]] = closed
        XCTAssertTrue(launch().clearEnded(remove: remove))
        try expectCleared()
    }

    private func basesOf(_ folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("bases"), includingPropertiesForKeys: nil)
    }

    /// The own zone, today's share, a guest zone of one's own: any folder counts.
    func testEveryOtherZoneHoldsItsOwn() async throws {
        for name in ["own", "owner", "participant", "guests/with-\(GuestZone.newID())/engine"] {
            library = [:]
            try? FileManager.default.removeItem(at: account)
            let rows = try endedZone()
            try hold([rows[1]], in: account.appendingPathComponent(name))
            XCTAssertFalse(launch().clearEnded(remove: remove))
            XCTAssertEqual(ids(.mediaItem), ["p"], name)
        }
    }

    func testWhatCantBeReadOrWasNotReadLeavesEverything() async throws {
        let rows = try endedZone()
        // Joined, and not read yet.
        try save(b, "_other", ended: false)
        XCTAssertFalse(launch().clearEnded(remove: remove))
        try hold([F.trip("x")], in: folder(b))
        // Damaged.
        let base = try XCTUnwrap(basesOf(folder(b)).first)
        let whole = try Data(contentsOf: base)
        try Data("damaged".utf8).write(to: base)
        XCTAssertFalse(launch().clearEnded(remove: remove))
        try whole.write(to: base)
        XCTAssertEqual(library.count, rows.count)
        XCTAssertEqual(asked, [])
        XCTAssertNil(try index().hosts[a]?.clearedAt)
        XCTAssertTrue(launch().clearEnded(remove: remove))
        try expectCleared()
    }

    func testNothingIsClearedWithoutAnEnding() async throws {
        _ = try endedZone()
        try save(a, "_host", ended: false)
        XCTAssertTrue(launch().clearEnded(remove: remove))
        // Nor with another account.
        try save(a, "_host", ended: true)
        accountID = "_someone"
        XCTAssertTrue(launch().clearEnded(remove: remove))
        XCTAssertEqual(asked, [])
    }

    /// iCloud said it was gone, and lists it again.
    func testAZoneThatIsThereAfterAllIsReadWhole() async throws {
        for joinsAgain in [false, true] {
            library = [:]
            try? FileManager.default.removeItem(at: account)
            let rows = try endedZone()
            // The library was cleared, and the app ended before that was noted.
            stopsAt = 2
            XCTAssertFalse(launch().clearEnded(remove: remove))
            stopsAt = 0
            let host = GuestZoneIndex.Host(zoneOwnerName: "_host", accountID: "_host", since: F.at(0))
            cloud.joined = [a: host]
            if joinsAgain { try await launch().join(id: a, host: host) {} } else { try await launch().findZones(ownZoneWasRead: false) }
            XCTAssertNil(try index().hosts[a]?.endedAt)
            XCTAssertNil(try index().hosts[a]?.clearedAt)
            XCTAssertEqual(try index().hosts[a]?.tripIDs, ["t"])
            XCTAssertEqual(try SyncStateStore(folder: folder(a)).allBaseKeys(), [], "Or what is missing would count as deleted here")
            XCTAssertEqual(rows.count, 3)
        }
    }

    // MARK: One person with two links

    private final class Side {
        let view: GuestZoneView
        let coordinator: SyncCoordinator
        let driver: InMemorySyncDriver
        let library: InMemorySyncLocalStore

        init(_ library: InMemorySyncLocalStore, _ side: GuestZoneView.Side, _ me: String, _ other: String, _ server: InMemorySyncServer, folder: URL = F.temporaryFolder()) throws {
            self.library = library
            view = GuestZoneView(library: library, side: side, currentAccountID: me, otherAccountID: other)
            coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: other), state: try SyncStateStore(folder: folder),
                database: side == .owner ? .privateDatabase : .sharedDatabase, local: view)
            view.zoneVersion = { [weak coordinator] in coordinator?.state.base(for: $0) }
            driver = InMemorySyncDriver(coordinator: coordinator, server: server)
        }

        func pass(_ trips: Set<String>? = nil) {
            driver.fetch()
            let seen = view.visible(library.records.values.sorted { $0.key < $1.key })
            let scope = trips ?? Set(library.records.values.filter { $0.type == .trip }.map(\.id))
            coordinator.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(scope), records: seen), memoryChanges: nil)
            driver.send(now: F.at(50))
        }
    }

    /// The owner joins two zones of one guest: words from the zone that ended
    /// are on the photo in the one that stays, whichever came first.
    func testWordsFollowIntoTheZoneThatStays() async throws {
        for cameFirst in [false, true] {
            let his = InMemorySyncLocalStore([F.trip("t"), F.media("p", trip: "t")]), hers = InMemorySyncLocalStore()
            let (one, two) = (InMemorySyncServer(), InMemorySyncServer())
            let (his1, his2) = (try Side(his, .owner, "_host", "_her", one), try Side(his, .owner, "_host", "_her", two))
            let (her1, her2) = (try Side(hers, .guest, "_her", "_host", one), try Side(hers, .guest, "_her", "_host", two))
            func first() { for _ in 0..<3 { his1.pass(["t"]); her1.pass() } }
            func second() { for _ in 0..<3 { his2.pass(["t"]); her2.pass() } }
            first()
            hers.write(F.memory("w", media: "p", text: "her words", at: 1))
            first()
            his.write(F.comment("c", memory: "w", text: "his reply", at: 2))
            first()
            if cameFirst { second() }

            let ended = EndedHostZone(
                id: a, keys: Set(her1.coordinator.state.allBaseKeys()), tripIDs: ["t"],
                heldElsewhere: Set(her2.coordinator.state.allBaseKeys()), hosts: ["_host"])
            let leaving = ended.leaving(Array(hers.records.values), originals: []).records
            XCTAssertEqual(leaving.isEmpty, cameFirst)
            for key in leaving { hers.remove(key) }
            XCTAssertNotNil(hers.record(for: SyncRecordKey(.memory, "w")))
            second()

            for key in [SyncRecordKey(.mediaItem, "p"), SyncRecordKey(.memory, "w"), SyncRecordKey(.comment, "c")] {
                XCTAssertNotNil(hers.record(for: key), "\(key)")
                XCTAssertNotNil(his.record(for: key), "\(key)")
                XCTAssertEqual(two.records(of: key.type).map(\.id), [key.id])
            }
            let settled = two.latestToken
            second()
            XCTAssertEqual(two.latestToken, settled, "Both sides stop sending")
        }
    }
}
