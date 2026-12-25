import XCTest
@testable import MomentsCore

/// The owner and today's partner do the same things twice. Once alone, on a
/// device that is offline at times. Once with a guest's things in the owner's
/// library, and a zone that is shut at those times: no coordinator runs, and
/// one starts from disk when it opens. What is the two people's own has to
/// end the same.
final class PartnerZoneLossTests: XCTestCase {
    private typealias F = SyncFixtures
    private let guest = "acct-guest"

    /// Words on a photo, or replies to words, that are gone: nobody sees them.
    /// When they go too depends on what was still queued and on relaunches,
    /// also without a guest. Nobody changes them any more, else the runs part.
    private func isLeftover(_ row: SyncRecord, in rows: [SyncRecordKey: SyncRecord]) -> Bool {
        row.anchorKeys(includingTrip: false).contains { rows[$0].map { isLeftover($0, in: rows) } ?? true }
    }

    private func run(seed: UInt64, withGuest: Bool) throws -> [SyncRecordKey: SyncRecord] {
        var random = GuestRunGenerator(seed: seed)
        let library = InMemorySyncLocalStore(), theirs = InMemorySyncLocalStore(), server = InMemorySyncServer()
        for store in [library, theirs] { store.deletesAlongAsTheAppDoes = true }
        let root = F.temporaryFolder(), partnersFolder = F.temporaryFolder()
        defer { for folder in [root, partnersFolder] { try? FileManager.default.removeItem(at: folder) } }
        let account = SyncStateStore.accountFolder(root: root, accountID: F.ownerAccount), folder = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        try SyncStateStore(folder: account).saveSettings(.init(scope: .selectedTrips(["t", "u"]), partnerAccountID: F.partnerAccount, role: .owner, zoneOwnerName: nil))
        let accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
        // "h" is a chapter of someone whose guest the owner is; alone, it is private.
        for trip in ["t", "u", "h"] {
            library.write(F.trip(trip))
            for index in 0..<2 where trip != "h" { library.write(F.media("\(trip)\(index)", trip: trip, place: "pin")) }
        }
        for place in ["pin", "other"] { library.write(F.place(place, name: "name of \(place)")) }

        // "pin" was the owner's and in the zone before the guest; then the
        // guest named it. That, and what the guest brought, is all that
        // differs between the two runs. (With two such places, a move from one to
        // the other is no move for the partner, so a place the partner chose
        // at the same time would win.)
        let list = BroughtByOthers()
        var guests = KnownGuests.none, token = 0, isShut = false
        var owner: InMemorySyncDriver?
        var view: PartnerZoneView?
        func rows() -> [SyncRecord] {
            let all = library.records.values.sorted { $0.key < $1.key }
            return withGuest ? view?.visible(all) ?? all : all
        }
        func keys(_ rows: [SyncRecord]) -> Set<SyncRecordKey> { SharingScopeResolver.includedKeys(scope: .selectedTrips(["t", "u"]), records: rows) }
        func reconcile() {
            let seen = rows()
            owner?.coordinator.reconcileSharedSnapshot(seen, keys: keys(seen), memoryChanges: nil)
        }
        /// What the app does at launch while the zone stays shut, and after it
        /// closed. Alone too: else a relaunch forgets what was restored, and an
        /// edit then takes the whole record with it.
        func note() throws {
            let all = library.records.values.sorted { $0.key < $1.key }
            try SyncCoordinator.noteRestoredLibrary(all, sharedKeys: keys(all), accounts: accounts, state: try SyncStateStore(folder: folder), database: .privateDatabase)
        }
        func close() throws {
            guard let running = owner else { return }
            token = running.token
            try running.coordinator.flush(force: true)
            owner = nil
            if isShut { try note() }
        }
        func open() throws {
            let state = try SyncStateStore(folder: folder), seen = PartnerZoneView(
                library: library, currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount, guests: guests, isOthersTrip: { $0 == "h" }, brought: list)
            seen.zoneVersion = { state.base(for: $0) }
            view = seen
            owner = InMemorySyncDriver(coordinator: SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: withGuest ? seen : library),
                                       server: server, token: token)
            reconcile()
        }
        func catchUp() throws {
            guard let coordinator = owner?.coordinator, coordinator.state.isCatchingUpAfterRestore else { return }
            let seen = rows()
            _ = try coordinator.finishCatchingUpAfterRestore(localRecords: seen, sharedKeys: keys(seen))
        }
        try open()
        let partner = InMemorySyncDriver(coordinator: SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: F.partnerAccount, partnerAccountID: F.ownerAccount), state: try SyncStateStore(folder: partnersFolder),
            database: .sharedDatabase, local: theirs), server: server)
        /// `shuts`: the wait starts in the middle, after the fetch.
        func ownersPass(at seconds: Double, shuts: Bool = false) throws {
            if isShut { return reconcile() }
            owner?.fetch()
            try catchUp()
            if shuts { isShut = true; return withGuest ? try close() : reconcile() }
            reconcile()
            owner?.send(now: F.at(seconds))
        }
        func partnersPass(at seconds: Double) {
            partner.fetch()
            let all = theirs.records.values.sorted { $0.key < $1.key }
            let trips = Set(all.filter { $0.type == .trip }.map(\.id))
            partner.coordinator.reconcileSharedSnapshot(all, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: all), memoryChanges: nil)
            partner.send(now: F.at(seconds))
        }
        func passes(_ who: Int, at seconds: Double) throws {
            if who != 1 { try ownersPass(at: seconds) }
            if who != 0 { partnersPass(at: seconds) }
        }
        try passes(2, at: 1)
        if withGuest {
            guests = KnownGuests(ledgers: [.joined(guest)], hosts: ["acct-host"], ownZone: .readToItsEnd, isFlagOn: true)
            view?.guests = guests
            var place = try XCTUnwrap(library.record(for: SyncRecordKey(.place, "pin")))
            place["updatedBy"] = .string(guest)
            library.write(place)
            var photo = F.media("guests", trip: "t", place: "pin")
            photo["ownerAccountID"] = .string(guest)
            library.write(photo)
            library.write(F.memory("guests", media: "guests", text: "for the guest", at: 2))
        }
        var backup = library.records, restores = 0

        for step in 2..<90 {
            let clock = Double(step * 10), me = Bool.random(using: &random) ? library : theirs, isOwner = me === library
            func some(_ type: SyncRecordType, _ isWanted: (SyncRecord) -> Bool = { _ in true }) -> SyncRecord? {
                me.records.values.filter { $0.type == type && $0.id != "guests" && isWanted($0) && !isLeftover($0, in: me.records) }.sorted { $0.key < $1.key }.randomElement(using: &random)
            }
            // The app notes what this person's words are on as it saves them.
            func write(_ row: SyncRecord) {
                me.write(row)
                if isOwner { list.wrote(row, me: F.ownerAccount, isOthersTrip: { $0 == "h" }, lookup: library.record(for:)) }
            }
            func edit(_ row: SyncRecord?, _ field: String, _ value: SyncValue) {
                guard var row else { return }
                row[field] = value
                row["updatedAt"] = .date(F.at(clock))
                write(row)
            }
            func isMine(_ row: SyncRecord) -> Bool { row.string("ownerAccountID") ?? SyncAccountMap.localAlias == SyncAccountMap.localAlias && row.string("authorAccountID") ?? SyncAccountMap.localAlias == SyncAccountMap.localAlias }
            switch Int.random(in: 0..<16, using: &random) {
            case 0, 1:
                // The partner cannot choose the place the guest named: they do
                // not see it. On the partner's photos the zone decides, so it
                // is not kept there against theirs.
                let photo = some(.mediaItem), place = ["pin", "other", "p\(step)"].randomElement(using: &random)!
                if place == "p\(step)" { write(F.place(place, name: "name of \(place)")) }
                edit(photo, "placeID", .reference(place == "pin" && !(isOwner && photo.map(isMine) != false) ? "other" : place))
            case 2, 3: edit(some(.mediaItem), "width", .int(step))
            case 4:
                if let words = some(.memory, isMine) {
                    write(SyncRecord(type: .memoryRevision, id: "v\(step)", fields: [
                        "memoryID": .reference(words.id), "text": words["text"] ?? .string(""), "editedBy": .string(SyncAccountMap.localAlias),
                        "editedAt": .date(F.at(clock)), "baseRevision": .int(1), "reason": .string("edit")]))
                    edit(words, "text", .string("edit \(step)"))
                }
            case 5, 6:
                if let photo = some(.mediaItem) { write(F.memory("m\(step)", media: photo.id, text: "words \(step)", at: clock)) }
            case 7:
                if let memory = some(.memory) { write(F.comment("c\(step)", memory: memory.id, parent: nil, text: "reply \(step)", at: clock)) }
            case 8:
                // Not a photo at the guest's place: an edit of the partner's may
                // bring it back, and the zone never had that place.
                if let gone = some([.memory, .mediaItem].randomElement(using: &random)!, isMine), !isOwner || gone.string("placeID") != "pin" || gone.string("tripID") == "h" {
                    _ = me.applyDeletion(gone.key)
                }
            case 9:
                // The partner brings a photo, at times one taken out before.
                if !isOwner, let trip = some(.trip) {
                    var photo = F.media("theirs\(Int.random(in: 0..<3, using: &random))", trip: trip.id, place: "other")
                    photo["updatedAt"] = .date(F.at(clock))
                    if me.record(for: photo.key) == nil { write(photo) }
                }
            case 10:
                // The app starts, and the ledgers are not read yet.
                isShut = true
                try close()
                try note()
                if !withGuest { try open() }
            case 11:
                if !isShut { try ownersPass(at: clock, shuts: true) }
            case 12:
                // The owner's own photo, into a chapter that is not the partner's.
                // Not while catching up after a restore: a zone that was shut
                // then takes the partner's newer place and size for the photo,
                // which a relaunch forgets without a guest.
                if isOwner, try !SyncStateStore(folder: folder).isCatchingUpAfterRestore { edit(some(.mediaItem, isMine), "tripID", .reference("h")) }
            case 13:
                // Not a backup with a photo in "h": without the own zone, a
                // restore alone would take it back into the partner's chapter.
                // Nor once a photo was given the place the guest named: the
                // zone never had that, so only the own zone could bring it back.
                let isTooOld = backup.values.contains { $0.string("tripID") == "h" }
                    || library.records.values.contains { $0.string("placeID") == "pin" && backup[$0.key]?.string("placeID") != "pin" && $0.id != "guests" }
                if Bool.random(using: &random) || restores > 0 || isTooOld { backup = library.records } else {
                    restores += 1
                    owner = nil
                    token = 0
                    for key in library.records.keys { library.remove(key) }
                    for row in backup.values { library.write(row) }
                    try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: F.at(clock))
                    isShut = true
                    try note()
                    if !withGuest { try open() }
                }
            case 14:
                // Words about a place under a name of the owner's own, made
                // from a note that is gone, and about the chapter.
                if isOwner {
                    // The note is there while they are written, and gone at once.
                    write(SyncRecord(type: .photoNote, id: "gone", fields: ["text": .string("note"), "authorAccountID": .string(SyncAccountMap.localAlias), "updatedAt": .date(F.at(clock))]))
                    defer { library.remove(SyncRecordKey(.photoNote, "gone")) }
                    let about: [String: SyncValue] = ["text": .string("about \(step)"), "authorAccountID": .string(SyncAccountMap.localAlias), "sourceNoteID": .reference("gone"), "updatedAt": .date(F.at(clock))]
                    write(SyncRecord(type: .collectionMemory, id: "day", fields: about.merging(["scopeRaw": .string("trip"), "scopeKey": .string("t"), "createdAt": .date(F.at(1))]) { $1 }))
                    write(SyncRecord(type: .placeNote, id: "pin", fields: about.merging(["placeKey": .string("our place"), "placeName": .string("Our place")]) { $1 }))
                } else {
                    // The partner takes a place off a photo of theirs. On the
                    // owner's a place that was held back stays, so there the runs part.
                    var photo = some(.mediaItem, isMine)
                    photo?["placeID"] = nil
                    edit(photo, "width", .int(step))
                }
            default:
                isShut = false
                if owner == nil { try open() } else { reconcile() }
            }
            if Bool.random(using: &random) { try passes(Int.random(in: 0..<3, using: &random), at: clock) }
        }
        isShut = false
        if owner == nil { try open() } else { reconcile() }
        for _ in 0..<4 { try passes(2, at: 2_000) }
        XCTAssertEqual(owner?.coordinator.state.isCatchingUpAfterRestore, false, "seed \(seed)")
        XCTAssertEqual(theirs.records.values.filter { $0.id == "guests" }, [], "seed \(seed)")
        // Not when: choosing the place a photo has already is a change for
        // someone who was not shown that place.
        return library.records.filter { $0.key.type != .place && $0.key.id != "guests" }.mapValues { row in
            var row = row
            row.fields["updatedAt"] = nil
            // In a chapter that is not the partner's: what the partner changed
            // in the meantime may still come, and does not with a guest.
            if row.string("tripID") == "h" { (row.fields["placeID"], row.fields["width"]) = (nil, nil) }
            // No name and this person's own mean the same.
            if row.string("ownerAccountID") == SyncAccountMap.localAlias { row.fields["ownerAccountID"] = nil }
            return row
        }
    }

    func testTheTwoPeoplesThingsEndTheSameWithAGuest() throws {
        var kept = 0
        for seed in Array(1...40) + [587] {
            let alone = try run(seed: UInt64(seed), withGuest: false), together = try run(seed: UInt64(seed), withGuest: true)
            kept += alone.count
            for key in Set(alone.keys).union(together.keys) where alone[key] != together[key] {
                if alone[key].map({ isLeftover($0, in: alone) }) ?? true, together[key].map({ isLeftover($0, in: together) }) ?? true { continue }
                XCTFail("seed \(seed): \(key) alone \(String(describing: alone[key]?.fields)), with a guest \(String(describing: together[key]?.fields))")
            }
        }
        XCTAssertGreaterThan(kept, 400, "the runs delete nearly everything")
    }
}
