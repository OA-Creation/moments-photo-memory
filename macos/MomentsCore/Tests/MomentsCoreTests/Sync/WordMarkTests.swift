import XCTest
@testable import MomentsCore

/// Whom this person's words rest on is said by the device that wrote them, in
/// the own zone alone, and no other device works it out. Each case here is one
/// that a review of an earlier shape proved, or that this one promised.
/// ``SharedPeopleModelTests`` looks for more.
final class WordMarkTests: XCTestCase {
    private typealias F = SyncFixtures
    private typealias W = SharedPeopleWorld
    private let me = F.ownerAccount, x = "acct-xena"

    private func round(_ world: SharedPeopleWorld, _ times: Int = 1) throws { for _ in 0..<times { world.clock += 5; for device in world.devices { try world.pass(device) } } }

    private func move(_ photo: String, to trip: String, on device: SharedPeopleWorld.Device, _ world: SharedPeopleWorld) throws {
        var row = try XCTUnwrap(device.library.record(for: SyncRecordKey(.mediaItem, photo)))
        row["tripID"] = .reference(trip); row["updatedAt"] = .date(F.at(world.clock)); row["updatedBy"] = .string(W.alias)
        device.library.write(row)
    }

    private func words(_ person: String, _ world: SharedPeopleWorld) -> [String] { world.zones[person]!.server.records(of: .memory).compactMap { $0.string("text") }.sorted() }

    // MARK: What the last review proved

    /// Device 2 writes on somebody's copy of a file. Device 1 has my own copy
    /// of it and gets the words through the own zone: they stay with that person.
    func testWordsOnTheirCopyReachNobodyElseThroughMyOtherDevice() throws {
        for (person, other) in [(W.partner, W.guests[1]), (W.guests[0], W.partner), (W.guests[0], W.guests[1])] {
            let world = W(), them = world.device(of: person)
            world.scope[person] = ["t0"]
            try round(world, 2)
            world.mine[0].isOnline = false
            world.addPhoto("f0", trip: "private", on: world.mine[0])
            world.addPhoto("f0", trip: "t0", on: them)
            try round(world, 2)
            world.mine[0].isOnline = true
            try world.pass(world.mine[0])
            world.write(F.memory("mw", media: "f0", text: "ONLY FOR THEM", at: world.clock), on: world.mine[1])
            try world.pass(world.mine[1])
            try round(world, 3)
            try move("f0", to: "t1", on: world.mine[0], world)
            try round(world, 4)
            XCTAssertEqual(words(other, world), [], "\(person)'s, at \(other)")
            // From today's partner they go with my own copy, as in 1.2.1.
            if person != W.partner { XCTAssertEqual(words(person, world), ["ONLY FOR THEM"]) }
            XCTAssertEqual(world.leaks, [])
        }
    }

    /// A chapter's text made from a note on a guest's photo. The note is
    /// deleted, and my other device never knew it.
    func testTextFromADeletedNoteOnTheirPhotoStaysWithThem() throws {
        for keeps in [false, true] {
            let world = W(), device = world.mine[1]
            world.own.server.keepsUnnamedMarks = keeps
            try round(world, 2)
            world.addPhoto("f0", trip: "t0", on: world.device(of: x))
            try round(world, 2)
            world.write(world.note(id: "n", on: "f0", by: device), on: device)
            world.write(world.chapterText(id: "c", scope: "trip", key: "t0", source: "n", by: device), on: device)
            world.delete(SyncRecordKey(.photoNote, "n"), on: device, clearsPointers: true)
            try round(world, 4)
            XCTAssertNotNil(world.mine[0].library.record(for: SyncRecordKey(.collectionMemory, "c")))
            for person in [W.partner, W.guests[1]] { XCTAssertEqual(world.zones[person]!.server.records(of: .collectionMemory).count, 0, person) }
            XCTAssertEqual(world.zones[x]!.server.records(of: .collectionMemory).count, 1)
            XCTAssertEqual(world.leaks, [])
        }
    }

    /// A photo is deleted on one device and put in a host's chapter on the
    /// other: the two agree, whatever is missing on the first one.
    func testAPhotoMissingHereIsNoReasonToTakeWordsOutOfAHostsZone() throws {
        for isOnline in [true, false] {
            let world = W()
            try round(world, 2)
            world.write(F.memory("m", media: "p2", text: "mine", at: 1), on: world.mine[0])
            try round(world, 3)
            world.delete(SyncRecordKey(.mediaItem, "p2"), on: world.mine[0])
            try world.pass(world.mine[0], closesAfterOwnZone: true)
            try world.pass(world.mine[1])
            guard world.mine[1].library.record(for: SyncRecordKey(.mediaItem, "p2")) != nil else { return XCTFail("gone already") }
            try move("p2", to: "h", on: world.mine[1], world)
            world.mine[0].isOnline = isOnline
            try world.pass(world.mine[1])
            world.mine[0].isOnline = true
            try round(world, 4)
            let before = world.zones[W.host]!.server.latestToken
            try round(world, 6)
            XCTAssertEqual(world.zones[W.host]!.server.latestToken, before, "the devices keep sending")
            XCTAssertEqual(words(W.host, world), ["mine"])
        }
    }

    /// The other half of it: a photo that is here and was made private, or put
    /// in a chapter of mine, takes my words out of the host's zone with it.
    func testAPhotoMadePrivateHereTakesItsWordsOutOfAHostsZone() throws {
        for (trip, device) in [("private", 0), ("private", 1), ("t0", 0)] {
            let world = W()
            try round(world, 2)
            world.addPhoto("own", trip: "h", on: world.mine[0])
            world.write(F.memory("m", media: "own", text: "mine", at: 1), on: world.mine[0])
            try round(world, 3)
            XCTAssertEqual(words(W.host, world), ["mine"])
            try move("own", to: trip, on: world.mine[device], world)
            try round(world, 3)
            XCTAssertEqual(words(W.host, world), [], "to \(trip) on device \(device + 1)")
            XCTAssertFalse(world.zones[W.host]!.server.records(of: .mediaItem).contains { ($0.string(SyncSchema.idField) ?? $0.id) == "own" })
            for mine in world.mine { XCTAssertNotNil(mine.library.record(for: SyncRecordKey(.memory, "m"))) }
        }
    }

    // MARK: The mark

    private func list(_ rows: [SyncRecord]) -> (BroughtByOthers, InMemorySyncLocalStore) { (BroughtByOthers(), InMemorySyncLocalStore(rows)) }
    private func people(_ list: BroughtByOthers, _ row: SyncRecord, _ library: InMemorySyncLocalStore) -> Set<String> { list.people(behind: row, me: me, lookup: library.record(for:)) }

    private func chapterText(at: Double) -> SyncRecord {
        SyncRecord(type: .collectionMemory, id: "c", fields: ["scopeRaw": .string("day"), "scopeKey": .string("2023-11-14"), "text": .string("a day"), "authorAccountID": .string(me), "createdAt": .date(F.at(1)), "updatedAt": .date(F.at(at))])
    }

    /// Version 1.2.x changes a text and leaves the old mark on the server. Only
    /// the very edit a mark was made for is known, also by a clock that is behind.
    func testAMarkHoldsOnlyForTheEditItWasMadeFor() throws {
        for later in [90.0, 10] {
            let (writer, library) = list([]), (reader, _) = list([])
            let first = chapterText(at: 50), edited = chapterText(at: later)
            writer.wrote(first, me: me, lookup: library.record(for:))
            let mark = try XCTUnwrap(writer.wire(for: first))
            reader.arrived(first, mark: mark, fromOwnZone: true)
            XCTAssertEqual(people(reader, first, library), [])
            reader.arrived(edited, mark: mark, fromOwnZone: true)
            XCTAssertEqual(people(reader, edited, library), [BroughtByOthers.doubt])
            XCTAssertNil(reader.wire(for: edited), "the old mark is not passed on for it")
            // What I change here now may still hold what that edit put there.
            let mine = chapterText(at: 100)
            reader.wrote(mine, me: me, lookup: library.record(for:))
            XCTAssertEqual(people(reader, mine, library), [BroughtByOthers.doubt])
        }
    }

    /// Of all types, only descriptions of places and chapters can get
    /// something new to rest on by an edit, so only those need the edit's time.
    func testNothingElseCanRestOnSomethingNewByAnEdit() {
        for type in SyncRecordType.allCases where WordMark.isMarked(type) && !WordMark.followsEdits(type) {
            var row = SyncRecord(type: type, id: "r")
            for field in type.spec.fields where field.kind == .reference || field.kind == .string { row.fields[field.name] = field.kind == .reference ? .reference("a") : .string("a") }
            let before = Set(GuestZoneView.restsOn(row))
            for field in type.spec.fields where field.merge != .immutable && row.fields[field.name] != nil {
                var edited = row
                edited.fields[field.name] = field.kind == .reference ? .reference("b") : .string("b")
                XCTAssertEqual(Set(GuestZoneView.restsOn(edited)), before, "\(type).\(field.name)")
            }
        }
        // And what no mark is kept for rests on nothing of this person's words.
        for type in SyncRecordType.allCases where !WordMark.isMarked(type) && type.spaces.contains(.shared) {
            XCTAssertFalse(type.spec.fields.contains { $0.isAuthoredText && type.spec.ownership == .authored(field: "authorAccountID") }, "\(type)")
        }
    }

    /// The mark comes with the record, before the library has the words.
    func testAMarkCountsBeforeItsTextIsTakenIn() {
        let (list, library) = list([F.media("p", trip: "t")]), words = F.memory("m", media: "p", text: "x")
        list.arrived(words, mark: #"{"on":["acct-xena"]}"#, fromOwnZone: true)
        _ = list.look(library.records.values.map { $0 }, me: me)
        library.write(words)
        XCTAssertEqual(people(list, words, library), [x])
        // One without a mark through another zone takes nothing back, and a shorter one neither.
        list.arrived(words, mark: nil, fromOwnZone: false)
        list.arrived(words, mark: #"{"on":[]}"#, fromOwnZone: true)
        XCTAssertEqual(people(list, words, library), [x])
        XCTAssertTrue(list.isOwed(words), "the own zone has less than is known here")
    }

    /// The update to marks: what is here is in doubt until the own zone was
    /// read whole once, and a read that stops partway counts for nothing.
    func testTheOneFullReadSurvivesBeingInterrupted() throws {
        let folder = F.temporaryFolder(), file = folder.appendingPathComponent(BroughtByOthers.fileName)
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = (0..<6).map { F.memory("m\($0)", media: "p", text: "words \($0)") }, library = InMemorySyncLocalStore([F.media("p", trip: "t")] + rows)
        let server = InMemorySyncServer()
        for row in rows {
            var row = row
            row.fields[SyncSchema.restsOnField] = .string(#"{"on":["acct-xena"]}"#)
            _ = server.save(row, recordName: SyncRecordName.make(type: row.type, id: row.id), systemFields: nil)
        }
        func open() throws -> (BroughtByOthers, SyncCoordinator) {
            let list = BroughtByOthers(file: file)
            let coordinator = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: nil), state: try SyncStateStore(folder: folder.appendingPathComponent("own")), database: .privateDatabase, space: .own, local: library)
            coordinator.marks = list
            return (list, coordinator)
        }
        var (list, coordinator) = try open()
        list.begin(library.records.values.map { $0 }, me: me, everHadGuests: true)
        XCTAssertTrue(coordinator.needsMarks)
        for row in server.records(of: .memory).prefix(3) { coordinator.noteMark(row) }
        // Closed here.
        (list, coordinator) = try open()
        XCTAssertTrue(coordinator.needsMarks, "it begins again")
        XCTAssertEqual(rows.filter { people(list, $0, library).contains(BroughtByOthers.doubt) }.count, 3)
        for row in server.records(of: .memory) { coordinator.noteMark(row) }
        coordinator.wholeOwnZoneWasRead()
        (list, coordinator) = try open()
        XCTAssertFalse(coordinator.needsMarks)
        for row in rows { XCTAssertEqual(people(list, row, library), [x]) }
        XCTAssertEqual(library.records.count, 7, "the library has nothing to do with it")
    }

    /// From before this person ever had a guest: the partner goes on getting
    /// it, a new guest does not. Nor is it said to be sure before the own zone was read.
    func testWhatWasWrittenBeforeGoesToThePartnerAndToNoGuest() {
        let words = F.memory("m", media: "p", text: "x"), library = InMemorySyncLocalStore([F.media("p", trip: "t"), words]), folder = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let list = BroughtByOthers(file: folder.appendingPathComponent(BroughtByOthers.fileName))
        list.begin(library.records.values.map { $0 }, me: me, everHadGuests: false)
        XCTAssertEqual(people(list, words, library), [BroughtByOthers.doubt])
        list.ownZoneWasRead()
        XCTAssertEqual(people(list, words, library), [BroughtByOthers.old])
        let known = KnownGuests(ledgers: [.joined(x)], ownZone: .readToItsEnd, isFlagOn: true)
        let partner = PartnerZoneView(library: library, currentAccountID: me, partnerAccountID: F.partnerAccount, guests: known, brought: list)
        let guest = GuestZoneView(library: library, side: .owner, currentAccountID: me, otherAccountID: x, guests: known, brought: list)
        XCTAssertNotNil(partner.record(for: words.key))
        XCTAssertNil(guest.record(for: words.key))
        XCTAssertNotNil(guest.record(for: SyncRecordKey(.mediaItem, "p")), "the photo goes")
        // Answers to it, written now, go where it goes.
        let answer = F.comment("c", memory: "m", text: "still true")
        library.write(answer)
        list.wrote(answer, me: me, lookup: library.record(for:))
        XCTAssertNotNil(partner.record(for: answer.key))
        XCTAssertNil(guest.record(for: answer.key))
    }

    /// The list is lost and made anew: words written about a host's chapter
    /// after that go to that host. The zone that holds the chapter says whose it is.
    func testWordsAboutAHostsChapterAfterTheListWasLost() throws {
        let world = W(), device = world.mine[0]
        try round(world, 2)
        try world.quit(device)
        try FileManager.default.removeItem(at: device.folder.appendingPathComponent(BroughtByOthers.fileName))
        device.list = BroughtByOthers(file: device.folder.appendingPathComponent(BroughtByOthers.fileName))
        try world.pass(device)
        world.write(world.chapterText(id: "c", scope: "trip", key: "h", source: nil, by: device), on: device)
        try round(world, 2)
        XCTAssertEqual(world.zones[W.host]!.server.records(of: .collectionMemory).count, 1)
        XCTAssertEqual(world.leaks, [])
    }

    /// Words are on what they were first written on, whatever copy is there
    /// when another device changes them.
    func testAnEditDoesNotPutWordsOnAnotherCopy() {
        let (list, library) = list([F.media("f", trip: "private")])
        var words = F.memory("m", media: "f", text: "on mine")
        list.wrote(words, me: me, lookup: library.record(for:))
        var theirs = F.media("f", trip: "t")
        theirs["ownerAccountID"] = .string(x)
        library.write(theirs)
        words["text"] = .string("changed"); words["updatedAt"] = .date(F.at(9))
        list.wrote(words, me: me, lookup: library.record(for:))
        XCTAssertEqual(people(list, words, library), [])
    }

    /// No shared or guest zone and no digest ever has it.
    func testTheMarkIsNoFieldOfARecord() {
        for type in SyncRecordType.allCases {
            XCTAssertFalse(type.spec.fields.contains { $0.name == SyncSchema.restsOnField }, "\(type)")
            for space in [SyncSpace.shared, .circle, .ownPreviews] { XCTAssertFalse(SyncWireNames.hasRestsOn(type, in: space), "\(type)") }
        }
        var words = F.memory("m", media: "p", text: "x")
        let plain = SyncSchema.sanitized(words)
        words.fields[SyncSchema.restsOnField] = .string("{}")
        XCTAssertEqual(SyncSchema.sanitized(words), plain)
    }
}
