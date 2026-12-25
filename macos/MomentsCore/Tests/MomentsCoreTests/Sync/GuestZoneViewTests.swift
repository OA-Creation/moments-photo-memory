import XCTest
@testable import MomentsCore

final class GuestZoneViewTests: XCTestCase {
    private let library = InMemorySyncLocalStore()
    private func view(_ other: String? = "x", side: GuestZoneView.Side = .owner, foreign: Set<String> = []) -> GuestZoneView {
        GuestZoneView(library: library, side: side, currentAccountID: "me", otherAccountID: other) { foreign.contains($0) }
    }

    func testAReplyToHiddenWordsIsHiddenToo() {
        library.write(SyncFixtures.media("p", trip: "t"))
        library.write(SyncFixtures.memory("m", media: "p", text: "mine"))
        library.write(SyncFixtures.comment("c-y", memory: "m", text: "from Y", author: "y"))
        library.write(SyncFixtures.comment("c-me", memory: "m", parent: "c-y", text: "answer to Y"))
        library.write(SyncFixtures.comment("c-x", memory: "m", text: "from X", author: "x"))
        let zone = view()
        XCTAssertEqual(Set(zone.visible(Array(library.records.values)).map(\.id)), ["p", "m"], "each side sends only its own")
        zone.zoneVersion = { $0.id == "c-x" ? self.library.record(for: $0) : nil }
        XCTAssertEqual(Set(zone.visible(Array(library.records.values)).map(\.id)), ["p", "m", "c-x"])
        XCTAssertNil(view().record(for: SyncRecordKey(.comment, "c-me")))
    }

    func testAnotherPersonsEditGoesOutAsTheOwners() throws {
        var trip = SyncFixtures.trip("t", name: "Renamed")
        trip["updatedBy"] = .string("y")
        library.write(trip)
        var photo = SyncFixtures.media("p", trip: "t")
        photo["updatedBy"] = .string("y")
        photo["latitude"] = .double(0.0123456789)
        photo["dailySourceJSON"] = .string("{\"friendReplies\":[\"Y\"]}")
        library.write(photo)
        let seen = try XCTUnwrap(view().record(for: photo.key))
        XCTAssertEqual(seen.editor, SyncAccountMap.localAlias)
        XCTAssertNil(seen["dailySourceJSON"])
        XCTAssertEqual(seen.double("latitude"), 0.0123456789, "the exact place goes along")
        XCTAssertEqual(view().record(for: trip.key)?.editor, SyncAccountMap.localAlias)
        // Coming back, it does not rewrite who edited it.
        view().apply(seen)
        XCTAssertEqual(library.record(for: photo.key), photo)
    }

    func testAGuestChangesOnlyWhatTheyAdded() {
        library.write(SyncFixtures.trip("t"))
        library.write(SyncFixtures.media("p", trip: "t"))
        var theirs = SyncFixtures.media("theirs", trip: "t")
        theirs["ownerAccountID"] = .string("x")
        theirs["updatedBy"] = .string("x")
        view().apply(theirs)
        XCTAssertNotNil(library.record(for: theirs.key))
        for mine in [SyncFixtures.trip("t", name: "X's name", at: 9), SyncFixtures.media("p", trip: nil)] {
            var edited = mine
            edited["updatedBy"] = .string("x")
            let before = library.record(for: mine.key)
            view().apply(edited)
            XCTAssertEqual(library.record(for: mine.key), before)
            XCTAssertEqual(view().applyDeletion(mine.key), [])
            XCTAssertEqual(library.record(for: mine.key), before)
        }
        XCTAssertEqual(view().applyDeletion(theirs.key), [theirs.key])
    }

    func testAnAnswerStaysHiddenWhenTheHiddenWordsAreDeleted() {
        library.write(SyncFixtures.media("p", trip: "t"))
        library.write(SyncFixtures.memory("m", media: "p", text: "mine"))
        library.write(SyncFixtures.comment("answer", memory: "m", parent: "gone", text: "answer to Y"))
        let key = SyncRecordKey(.comment, "answer")
        let zone = view()
        XCTAssertNil(zone.record(for: key))
        XCTAssertFalse(zone.visible(Array(library.records.values)).contains { $0.key == key })
        // Answering X, it was in the zone before X deleted their words.
        zone.zoneVersion = { $0 == key ? self.library.record(for: key) : nil }
        XCTAssertNotNil(zone.record(for: key))
        // The guest's own reply may arrive before what it answers.
        zone.apply(SyncFixtures.comment("early", memory: "m", parent: "later", text: "from X", author: "x"))
        XCTAssertNotNil(library.record(for: SyncRecordKey(.comment, "early")))
    }

    func testATagWithoutAMakerStaysHere() {
        library.write(SyncFixtures.media("p", trip: "t"))
        library.write(SyncFixtures.tag("partners", name: "Partner's tag"))
        library.write(SyncFixtures.mediaTag(media: "p", tag: "partners"))
        var mine = SyncFixtures.tag("mine", name: "Mine")
        mine["updatedBy"] = .string(SyncAccountMap.localAlias)
        library.write(mine)
        XCTAssertEqual(Set(view().visible(Array(library.records.values)).map(\.id)), ["p", "mine"])
    }

    func testTheOwnersThingsNeverChangeThroughTheZone() {
        // Merged with a later edit of the owner's, so it carries their name.
        var trip = SyncFixtures.trip("t", name: "X's name", at: 9)
        trip["updatedBy"] = .string(SyncAccountMap.localAlias)
        var words = SyncFixtures.memory("m", media: "p", text: "changed by X", at: 9)
        words["updatedBy"] = .string("x")
        // The guest imported the same file, in another chapter.
        var sameFile = SyncFixtures.media("p", trip: "t1")
        sameFile["updatedBy"] = .string(SyncAccountMap.localAlias)
        var theirs = sameFile
        theirs["ownerAccountID"] = .string("x")
        library.write(SyncFixtures.trip("t"))
        library.write(SyncFixtures.media("p", trip: "t"))
        library.write(SyncFixtures.memory("m", media: "p", text: "mine"))
        let before = library.records
        for change in [trip, words, sameFile, theirs] { view().apply(change) }
        XCTAssertEqual(library.records, before)
        for key in before.keys { XCTAssertEqual(view().applyDeletion(key), []) }
        XCTAssertEqual(library.records, before)
    }

    func testWordsOnTheGuestsPhotoReachTheOwnersOtherDevice() {
        // One's own words on another's photo travel only through this zone.
        var photo = SyncFixtures.media("p", trip: "t")
        photo["ownerAccountID"] = .string("x")
        view().apply(photo)
        let words = SyncFixtures.memory("m", media: "p", text: "from my phone")
        view().apply(words)
        XCTAssertEqual(library.record(for: words.key)?.string("text"), "from my phone")
        XCTAssertEqual(view().applyDeletion(words.key), [words.key])
        // The picture goes with the photo, whichever deletion comes first.
        var preview = SyncRecord(type: .previewAsset, id: "p")
        preview.setReference("mediaID", "p")
        view().apply(preview)
        XCTAssertNotNil(library.record(for: preview.key))
        view().applyDeletion(photo.key)
        XCTAssertEqual(view().applyDeletion(preview.key), [preview.key])
    }

    func testThePreviewOfMyCopyOfTheSameFileIsMine() {
        for side in [GuestZoneView.Side.owner, .guest] {
            var theirs = SyncFixtures.media("p", trip: "t")
            theirs["ownerAccountID"] = .string("x")
            var preview = SyncRecord(type: .previewAsset, id: "preview:p")
            preview.setReference("mediaID", "p")
            preview.set("updatedAt", SyncFixtures.t0)
            library.write(SyncFixtures.media("p", trip: "t"))
            library.write(preview)
            var other = preview
            other.set("updatedAt", SyncFixtures.at(9))
            other.set("updatedBy", "x")
            let zone = view(side: side)
            zone.zoneVersion = { $0 == theirs.key ? theirs : $0 == preview.key ? other : nil }
            zone.apply(other)
            XCTAssertEqual(library.record(for: preview.key), preview)
            XCTAssertEqual(zone.applyDeletion(preview.key), [])
            XCTAssertEqual(zone.applyDeletion(theirs.key), [])
            XCTAssertNotNil(library.record(for: preview.key))
            // Nothing of it is sent either: the zone holds theirs.
            XCTAssertEqual(zone.record(for: preview.key), other)
        }
    }

    /// The owner has a file in a private chapter, the guest the same one in
    /// the shared chapter: what the owner added to theirs stays here. Once
    /// both are in chapters the guest sees, it goes along.
    func testWhatIsOnMyPrivateCopyOfTheirFileStaysHere() {
        var theirs = SyncFixtures.media("p", trip: "t")
        theirs["ownerAccountID"] = .string("x")
        library.write(SyncFixtures.trip("t"))
        library.write(SyncFixtures.trip("private"))
        let zone = view()
        zone.zoneVersion = { [library] in $0 == theirs.key ? theirs : $0.id == "t" ? library.record(for: $0) : nil }
        for (photosTrip, isSeen) in [("private", false), (nil, false), ("t", true)] {
            library.write(SyncFixtures.media("p", trip: photosTrip))
            library.write(SyncFixtures.memory("m", media: "p", text: "private words"))
            library.write(SyncFixtures.comment("c", memory: "m", text: "more of them"))
            library.write(SyncFixtures.favorite(media: "p", on: true, at: 1))
            var tag = SyncFixtures.mediaTag(media: "p", tag: "mine")
            tag["updatedBy"] = .string(SyncAccountMap.localAlias)
            library.write(tag)
            library.write(SyncFixtures.memory("theirs", media: "p", text: "X's words", author: "x"))
            library.write(SyncFixtures.comment("answer", memory: "theirs", text: "to X"))
            var own = SyncFixtures.tag("mine", name: "Mine")
            own["updatedBy"] = .string(SyncAccountMap.localAlias)
            library.write(own)
            let seen = Set(zone.visible(Array(library.records.values)).map(\.key)), mine: Set = [SyncRecordKey(.memory, "m"), SyncRecordKey(.comment, "c"), tag.key, SyncFixtures.favorite(media: "p", on: true, at: 1).key]
            XCTAssertEqual(seen.intersection(mine), isSeen ? mine : [], "\(photosTrip ?? "no chapter")")
            XCTAssertTrue(seen.contains(SyncRecordKey(.comment, "answer")), "an answer to the guest's own words is no secret from them")
        }
        // The guest's words on that file still arrive.
        library.write(SyncFixtures.media("p", trip: "private"))
        zone.apply(SyncFixtures.memory("new", media: "p", text: "X's new words", author: "x"))
        XCTAssertNotNil(library.record(for: SyncRecordKey(.memory, "new")))
    }

    /// The same through the coordinator: on a private copy nothing goes out,
    /// in a shared chapter it does, and with the chapter it is taken back.
    /// What was written before the chapter closed, offline, never goes.
    func testWhatIsOnMyCopyOfTheirFileFollowsMyChapter() throws {
        let folder = SyncFixtures.temporaryFolder(), server = InMemorySyncServer()
        defer { try? FileManager.default.removeItem(at: folder) }
        for trip in ["shared", "closing", "private"] { library.write(SyncFixtures.trip(trip)) }
        library.write(SyncFixtures.media("same", trip: "private"))
        library.write(SyncFixtures.memory("secret", media: "same", text: "only mine", at: 5))
        var theirs = SyncFixtures.media("same", trip: "shared")
        theirs["ownerAccountID"] = .string("x")
        theirs["updatedBy"] = .string("x")
        _ = server.save(theirs, recordName: SyncRecordName.make(type: .mediaItem, id: "same"), systemFields: nil)
        let state = try SyncStateStore(folder: folder), zone = view()
        zone.zoneVersion = { state.base(for: $0) }
        let mac = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: "me", partnerAccountID: "x"), state: state, database: .privateDatabase, local: zone)
        let driver = InMemorySyncDriver(coordinator: mac, server: server)
        func sent(_ trips: Set<String>) -> Set<String> {
            for _ in 0..<2 {
                driver.fetch()
                let seen = zone.visible(library.records.values.sorted { $0.key < $1.key }, sharedTrips: trips)
                mac.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: seen), memoryChanges: nil)
                driver.send(now: SyncFixtures.at(10))
            }
            return Set((server.records(of: .memory) + server.records(of: .comment)).map(\.id))
        }
        XCTAssertEqual(sent(["shared", "closing"]), [])
        library.write(SyncFixtures.media("same", trip: "closing"))
        library.write(SyncFixtures.comment("more", memory: "secret", text: "mine too"))
        XCTAssertEqual(sent(["shared", "closing"]), ["secret", "more"])
        server.isReachable = false
        library.write(SyncFixtures.memory("offline", media: "same", text: "while it was shared", at: 6))
        _ = sent(["shared", "closing"])
        _ = sent(["shared"])
        server.isReachable = true
        library.write(SyncFixtures.memory("later", media: "same", text: "after", at: 7))
        let before = server.latestToken
        XCTAssertEqual(sent(["shared"]), [])
        let went = try XCTUnwrap(server.changes(since: before)).changes.map { String(describing: $0) }
        XCTAssertFalse(went.contains { $0.contains("offline") || $0.contains("later") })
        XCTAssertEqual(server.records(of: .mediaItem).map(\.id), ["same"], "the guest keeps their photo")
        XCTAssertEqual(Set(library.records.values.filter { $0.type == .memory }.map(\.id)), ["secret", "offline", "later"])
        XCTAssertNotNil(library.record(for: SyncRecordKey(.comment, "more")))
    }

    func testACoverNamesOnlyPhotosTheZoneMaySee() {
        var theirs = SyncFixtures.media("of-y", trip: "t")
        theirs["ownerAccountID"] = .string("y")
        library.write(theirs)
        library.write(SyncFixtures.media("mine", trip: "t"))
        func sent(_ cover: String) -> String? {
            var trip = SyncFixtures.trip("t")
            trip.set("splitOverrideDayKeys", cover)
            library.write(trip)
            return view().record(for: trip.key)?.string("splitOverrideDayKeys")
        }
        let own = "2023-11-14\n#moments.cover={\"coverID\":\"mine\"}"
        XCTAssertEqual(sent(own), own)
        XCTAssertEqual(sent("2023-11-14"), "2023-11-14")
        let hidden = sent("2023-11-14\n#moments.cover={\"coverID\":\"of-y\",\"focus\":{\"mine\":{\"x\":0.5,\"y\":0.5},\"of-y\":{\"x\":0,\"y\":0}}}")
        XCTAssertEqual(hidden?.contains("of-y"), false)
        XCTAssertEqual(hidden?.hasPrefix("2023-11-14\n#moments.cover="), true)
        XCTAssertEqual(hidden?.contains("mine"), true)
    }

    func testMyAnswerReachesMyOtherDeviceBeforeWhatItAnswers() {
        library.write(SyncFixtures.media("p", trip: "t"))
        library.write(SyncFixtures.memory("m", media: "p", text: "mine"))
        let answer = SyncFixtures.comment("answer", memory: "m", parent: "later", text: "mine, to X")
        view().apply(answer)
        XCTAssertEqual(library.record(for: answer.key), answer)
    }

    func testAPlaceSomebodyElseNamedStaysOut() throws {
        var place = SyncFixtures.place("cafe", name: "Y's place")
        place["updatedBy"] = .string("y")
        library.write(place)
        library.write(SyncFixtures.place("unnamed", name: "Whose?"))
        library.write(SyncFixtures.media("p", trip: "t", place: "cafe"))
        library.write(SyncFixtures.media("q", trip: "t", place: "unnamed"))
        XCTAssertEqual(Set(view().visible(Array(library.records.values)).map(\.id)), ["p", "q"])
        XCTAssertNil(view().record(for: SyncRecordKey(.mediaItem, "p"))?.string("placeID"))
        let own = GuestZoneView(library: library, side: .owner, currentAccountID: "me", otherAccountID: "x", isSurelyOwn: { $0.id == "unnamed" })
        XCTAssertEqual(Set(own.visible(Array(library.records.values)).map(\.id)), ["p", "q", "unnamed"])
    }

    func testRitualsDailyAndOthersChaptersStayOut() {
        library.write(SyncFixtures.trip("t"))
        library.write(SyncRecord(type: .milestoneDate, id: "day"))
        library.write(SyncRecord(type: .wishlistPlace, id: "wish"))
        library.write(SyncRecord(type: .dailyMoment, id: "daily"))
        library.write(SyncRecord(type: .person, id: "person"))
        XCTAssertEqual(view().visible(Array(library.records.values)).map(\.id), ["t"])
        XCTAssertEqual(view(foreign: ["t"]).visible(Array(library.records.values)), [])
    }

    /// The owner's note about a place carries the name another guest gave it.
    func testAPlaceNoteDoesNotCarryAnothersNameForThePlace() {
        var pin = SyncFixtures.place("pin", name: "Cafe of Y")
        pin["updatedBy"] = .string("y")
        library.write(pin)
        library.write(SyncFixtures.trip("t"))
        library.write(SyncFixtures.media("p", trip: "t", place: "pin"))
        library.write(SyncRecord(type: .photoNote, id: "source", fields: ["mediaID": .reference("p"), "text": .string("mine"), "authorAccountID": .string(SyncAccountMap.localAlias)]))
        let note = SyncRecord(type: .placeNote, id: "n", fields: [
            "placeKey": .string("cafe of y"), "placeName": .string("Cafe of Y"), "text": .string("mine"),
            "sourceNoteID": .reference("source"), "authorAccountID": .string(SyncAccountMap.localAlias)
        ])
        library.write(note)
        let zone = view()
        XCTAssertNil(zone.record(for: note.key), "before any snapshot it waits")
        XCTAssertEqual(Set(zone.visible(Array(library.records.values)).map(\.id)), ["t", "p", "source"])
        // The owner's own place of that name: the name is theirs too.
        var own = SyncFixtures.place("own", name: "cafe of Y")
        own["updatedBy"] = .string(SyncAccountMap.localAlias)
        library.write(own)
        XCTAssertTrue(zone.visible(Array(library.records.values)).contains { $0.key == note.key })
    }

    /// While the zone's version changes, the view goes by the one before.
    func testAnAnswerIsStillHereWhileTheZoneLosesIt() {
        library.write(SyncFixtures.media("p", trip: "t"))
        library.write(SyncFixtures.memory("m", media: "p", text: "mine"))
        let answer = SyncFixtures.comment("c", memory: "m", parent: "gone", text: "mine")
        library.write(answer)
        let zone = view()
        XCTAssertNil(zone.record(for: answer.key))
        zone.zoneWillChange(answer.key, from: answer)
        XCTAssertNotNil(zone.record(for: answer.key))
        zone.zoneDidChange()
        XCTAssertNil(zone.record(for: answer.key))
    }
}
