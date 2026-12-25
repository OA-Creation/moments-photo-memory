import XCTest
@testable import MomentsCore

/// The list of what other people's zones brought: on disk before the library
/// has the thing, there after a restore, and never guessed around.
final class BroughtByOthersTests: XCTestCase {
    private typealias F = SyncFixtures
    private let guest = "acct-guest", folder = F.temporaryFolder()
    private var file: URL { folder.appendingPathComponent(BroughtByOthers.fileName) }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func theirs(_ row: SyncRecord) -> SyncRecord {
        var row = row
        for field in [SyncRecord.makerField(of: row.type), row.type.spec.editorField].compactMap({ $0 }) { row.set(field, guest) }
        return row
    }

    private func isListed(_ key: SyncRecordKey) -> Bool { BroughtByOthers(file: file).has(key) { $0 == self.guest } }

    private func guestView(_ library: SyncLocalStore, _ list: BroughtByOthers, side: GuestZoneView.Side = .owner, other: String? = nil) -> GuestZoneView {
        GuestZoneView(library: library, side: side, currentAccountID: F.ownerAccount, otherAccountID: other ?? guest, brought: list)
    }

    private func partnerView(_ library: SyncLocalStore, _ list: BroughtByOthers) -> PartnerZoneView {
        PartnerZoneView(library: library, currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount,
                        guests: KnownGuests(ledgers: [.joined(guest), .joined("acct-other")], ownZone: .readToItsEnd, isFlagOn: true), brought: list)
    }

    /// Asks the disk each time something arrives, as if the app ended there.
    private final class Watching: SyncLocalStore {
        let inner = InMemorySyncLocalStore()
        let arrives: (SyncRecordKey) -> Void
        init(_ arrives: @escaping (SyncRecordKey) -> Void) { self.arrives = arrives }
        func record(for key: SyncRecordKey) -> SyncRecord? { inner.record(for: key) }
        func apply(_ record: SyncRecord) { arrives(record.key); inner.apply(record) }
        func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> { inner.applyDeletion(key) }
    }

    func testTheNoteIsOnDiskBeforeTheLibraryHasTheThing() {
        var arrived = 0
        let library = Watching { [self] key in
            arrived += 1
            if key.type != .place { XCTAssertTrue(isListed(key), "\(key)") }
        }
        let view = guestView(library, BroughtByOthers(file: file), side: .guest)
        let rows = [F.trip("t"), theirs(F.media("p", trip: "t")), theirs(F.place("pin", name: " Their Cafe")), theirs(F.tag("g", name: "g")),
                    F.memory("mine", media: "p", text: "mine, on theirs")]
        for row in rows { XCTAssertTrue(view.applyCheckingPresence(row)) }
        view.apply(theirs(F.memory("m", media: "p", text: "theirs")))
        XCTAssertEqual(arrived, 6)
        // What this person made of their own, and the zone refused, is not listed.
        library.inner.write(F.media("own", trip: "t"))
        _ = view.applyCheckingPresence(theirs(F.media("own", trip: "t")))
        _ = view.visible(Array(library.inner.records.values))
        XCTAssertFalse(isListed(SyncRecordKey(.mediaItem, "own")))
    }

    /// The app ended in the middle of a line, or could not write for a while.
    func testAHalfLineIsDroppedAndAFailedWriteIsMadeUpFor() throws {
        func note(_ list: BroughtByOthers, _ id: String) { list.note([SyncRecordKey(.comment, id)], by: guest) }
        note(BroughtByOthers(file: file), "one")
        var data = try Data(contentsOf: file)
        data += Data(#"{"key":"Comm"#.utf8)
        try data.write(to: file)
        let list = BroughtByOthers(file: file)
        XCTAssertTrue(list.isReadable)
        note(list, "two")
        for id in ["one", "two"] { XCTAssertTrue(isListed(SyncRecordKey(.comment, id)), id) }
        let whole = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        note(list, "three")
        XCTAssertThrowsError(try list.save(), "the library must not be saved now")
        try FileManager.default.removeItem(at: file)
        try whole.write(to: file)
        try list.save()
        for id in ["one", "two", "three"] { XCTAssertTrue(isListed(SyncRecordKey(.comment, id)), id) }
    }

    /// Shut for someone with a guest, as while a ledger can't be read. The
    /// file is left as it is, and counts again once it can be read.
    func testAListThatCannotBeReadKeepsTheZoneShut() throws {
        BroughtByOthers(file: file).note([SyncRecordKey(.comment, "one")], by: guest)
        let whole = try Data(contentsOf: file), broken = Data("no list\n".utf8)
        try broken.write(to: file)
        let list = BroughtByOthers(file: file)
        XCTAssertFalse(list.isReadable)
        // The person's own work is still saved: nothing of anybody else's comes in.
        try list.save()
        XCTAssertEqual(try Data(contentsOf: file), broken)
        for (ledgers, isFlagOn, wait) in [([], false, nil), ([], true, .unreadableLedger), ([GuestLedger.joined(guest)], false, .unreadableLedger)] as [([GuestLedger], Bool, KnownGuests.Wait?)] {
            XCTAssertEqual(KnownGuests(ledgers: ledgers, ownZone: .readToItsEnd, isFlagOn: isFlagOn, isListRead: list.isReadable).waitsFor, wait)
        }
        // No zone can run: there is no view of one. The partner alone doesn't need the list.
        let library = InMemorySyncLocalStore([F.media("p", trip: "t")])
        func partnerView(_ ledgers: [GuestLedger]) throws -> PartnerZoneView {
            try PartnerZoneView(library: library, currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount,
                                guests: KnownGuests(ledgers: ledgers, ownZone: .readToItsEnd, isFlagOn: false), brought: list, everything: { [] })
        }
        XCTAssertThrowsError(try partnerView([.joined(guest)]))
        XCTAssertThrowsError(try GuestZoneView(library: library, side: .owner, currentAccountID: F.ownerAccount, otherAccountID: guest, guests: .none, brought: list, everything: { [] }))
        XCTAssertNotNil(try partnerView([]).record(for: SyncRecordKey(.mediaItem, "p")))
        try whole.write(to: file)
        XCTAssertTrue(list.isReadable)
        try list.save()
        XCTAssertTrue(isListed(SyncRecordKey(.comment, "one")))
    }

    /// The list survives a restore on the same device. On another device the
    /// first look at the restored library makes a new one.
    func testAfterARestoreTheListIsThereOrMadeAnew() throws {
        let root = folder, account = SyncStateStore.accountFolder(root: root, accountID: F.ownerAccount)
        try SyncStateStore(folder: account).saveSettings(.init(scope: .selectedTrips(["t"]), partnerAccountID: F.partnerAccount, role: .owner, zoneOwnerName: nil))
        let kept = BroughtByOthers.list(accountFolder: account), listFile = account.appendingPathComponent(BroughtByOthers.fileName)
        XCTAssertTrue(kept === BroughtByOthers.list(accountFolder: account), "both engines write one list")
        kept.note([SyncRecordKey(.memory, "before")], by: guest)
        for isEmpty in [false, true] {
            try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: F.at(10), rebuildingEmptyLibrary: isEmpty)
            XCTAssertTrue(BroughtByOthers(file: listFile).has(SyncRecordKey(.memory, "before")) { $0 == guest })
        }

        let library = InMemorySyncLocalStore([
            F.trip("t"), theirs(F.media("p", trip: "t")), F.memory("mine", media: "p", text: "x"), F.comment("answer", memory: "mine", parent: nil, text: "about theirs")
        ])
        let fresh = BroughtByOthers(file: file)
        _ = fresh.look(Array(library.records.values), me: F.ownerAccount)
        for key in [SyncRecordKey(.mediaItem, "p"), SyncRecordKey(.memory, "mine")] { library.remove(key) }
        let answer = SyncRecordKey(.comment, "answer")
        XCTAssertNil(partnerView(library, BroughtByOthers(file: file)).record(for: answer))
        XCTAssertNil(guestView(library, BroughtByOthers(file: file), other: "acct-other").record(for: answer))
        // Given up: a device that never knew the guest's thing sends the person's own words about it.
        XCTAssertNotNil(partnerView(library, BroughtByOthers()).record(for: answer))
    }

    /// Two guests: what one brought and took back stays out of the other's
    /// zone and of the partner's, and the partner's out of both.
    func testWhatIsGoneStaysOutOfEveryOtherZone() {
        for (maker, side) in [(guest, "guest"), ("acct-other", "other"), (F.partnerAccount, "partner")] {
            let library = InMemorySyncLocalStore([F.trip("t"), F.media("p", trip: "t"), F.memory("m", media: "p", text: "mine")]), list = BroughtByOthers()
            var words = theirs(F.memory("w", media: "p", text: "theirs")), tag = theirs(F.tag("g", name: "g")), place = theirs(F.place("pin", name: "Their Cafe"))
            words["authorAccountID"] = .string(maker)
            for row in [words, tag, place].indices {
                var one = [words, tag, place][row]
                one["updatedBy"] = .string(maker)
                library.write(one)
                (words, tag, place) = (row == 0 ? one : words, row == 1 ? one : tag, row == 2 ? one : place)
            }
            var link = F.mediaTag(media: "p", tag: "g")
            link["updatedBy"] = .string(SyncAccountMap.localAlias)
            let mine = [F.comment("c", memory: "w", text: "to them"), link]
            for row in mine { library.write(row) }
            let zones: [(String, SyncLocalStore, ([SyncRecord]) -> [SyncRecord])] = [
                { let view = partnerView(library, list); return ("partner", view, { view.visible($0) }) }(),
                { let view = guestView(library, list); return ("guest", view, { view.visible($0) }) }(),
                { let view = guestView(library, list, other: "acct-other"); return ("other", view, { view.visible($0) }) }()
            ]
            for isGone in [false, true] {
                if isGone { for row in [words, tag, place] { library.remove(row.key) } }
                for (name, _, visible) in zones where name != side {
                    let seen = Set(visible(Array(library.records.values)).map(\.key))
                    XCTAssertTrue(seen.contains(SyncRecordKey(.memory, "m")))
                    XCTAssertEqual(seen.intersection(mine.map(\.key)), [], "of \(side) in \(name), gone: \(isGone)")
                }
            }
        }
    }

    /// The library may not say who made a tag or a place; the list does.
    func testATagWithoutANameIsStillTheGuests() {
        let library = InMemorySyncLocalStore([F.media("p", trip: "t")]), list = BroughtByOthers(), view = guestView(library, list)
        view.apply(theirs(F.tag("g", name: "g")))
        library.write(F.tag("g", name: "g"))
        library.write(F.tag("old", name: "from before"))
        library.write(F.mediaTag(media: "p", tag: "g"))
        XCTAssertEqual(Set(partnerView(library, list).visible(Array(library.records.values)).map(\.id)), ["p", "old"])
    }

    /// Words about a guest's photo that lie in the partner's zone all the
    /// same: that photo gone or not, nothing more about it goes there, and the
    /// zone takes nothing from the library.
    func testWhatIsInTheZoneAlreadyStaysAsItIsThere() {
        let words = F.memory("m", media: "p", text: "first"), list = BroughtByOthers()
        list.note([SyncRecordKey(.mediaItem, "p")], by: guest)
        var edited = words
        edited["text"] = .string("edited")
        let library = InMemorySyncLocalStore([edited]), view = partnerView(library, list)
        XCTAssertNil(view.record(for: words.key))
        view.zoneVersion = { $0 == words.key ? words : nil }
        XCTAssertEqual(view.record(for: words.key), words)
        XCTAssertEqual(view.applyDeletion(words.key), [])
    }

    /// A host's chapter that is gone here, and that the app no longer names.
    func testWordsAboutAHostsChapterStayOutOnceItIsGone() {
        let library = InMemorySyncLocalStore(), list = BroughtByOthers()
        guestView(library, list, side: .guest).apply(F.trip("hosts"))
        library.write(SyncRecord(type: .collectionMemory, id: "w", fields: [
            "scopeRaw": .string("trip"), "scopeKey": .string("hosts"), "text": .string("x"), "authorAccountID": .string(SyncAccountMap.localAlias)]))
        let words = SyncRecordKey(.collectionMemory, "w")
        for isGone in [false, true] {
            if isGone { library.remove(SyncRecordKey(.trip, "hosts")) }
            XCTAssertNil(partnerView(library, list).record(for: words))
        }
    }

    /// Words written and gone with the guest's photo before any look at the
    /// whole library: what is about them, however far down, stays out.
    func testWordsThatWentAlongWithTheGuestsPhotoAreNoted() {
        let library = InMemorySyncLocalStore(), list = BroughtByOthers(), view = guestView(library, list)
        library.deletesAlongAsTheAppDoes = true
        view.apply(theirs(F.media("p", trip: "t")))
        let answer = F.comment("c", memory: "m", text: "more")
        for row in [F.memory("m", media: "p", text: "about theirs"), answer] { library.write(row) }
        XCTAssertEqual(view.applyDeletion(SyncRecordKey(.mediaItem, "p")).count, 2)
        let partner = partnerView(library, list)
        XCTAssertEqual(partner.visible([answer]), [])
        library.remove(answer.key)
        let before = SyncRecord(type: .memoryRevision, id: "r", fields: ["memoryID": .reference("c"), "text": .string("more"), "editedBy": .string(SyncAccountMap.localAlias)])
        XCTAssertEqual(partner.visible([before]), [])
    }
}
