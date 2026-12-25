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
    }

    /// The pictures of this zone lie apart: it neither writes nor removes one
    /// of the library's, whoever has a photo of the same file.
    func testTheZonesPicturesAreNotTheLibrarys() {
        var preview = SyncRecord(type: .previewAsset, id: "preview:p")
        preview.setReference("mediaID", "p")
        let zone = view()
        var removed: [String] = []
        zone.removePicture = { removed.append($0) }
        XCTAssertTrue(zone.applyCheckingPresence(preview), "What the zone holds is known")
        zone.apply(preview)
        XCTAssertNil(library.record(for: preview.key))
        library.write(preview)
        XCTAssertEqual(zone.applyDeletion(preview.key), [])
        XCTAssertNotNil(library.record(for: preview.key))
        XCTAssertEqual(removed, ["p"])

        var photo = SyncFixtures.media("p", trip: "t")
        XCTAssertFalse(zone.isOthersPhotoHere("p"))
        library.write(photo)
        XCTAssertFalse(zone.isOthersPhotoHere("p"))
        photo["ownerAccountID"] = .string("x")
        library.write(photo)
        XCTAssertTrue(zone.isOthersPhotoHere("p"))
    }

    /// Only a picture made for this zone goes there, only for one's own photo,
    /// and only while the zone has none.
    func testThePictureInTheZoneIsTheOneMadeForIt() {
        func preview(_ photo: String, _ hash: String) -> SyncRecord {
            var record = SyncRecord(type: .previewAsset, id: "preview:" + photo)
            record.setReference("mediaID", photo)
            record["preview"] = .asset(SyncAssetRef(sha256: hash, byteCount: 1, pixelWidth: 0, pixelHeight: 0))
            return record
        }
        for (id, owner) in [("mine", "me"), ("without", "me"), ("theirs", "x"), ("strangers", "y")] {
            var photo = SyncFixtures.media(id, trip: "t")
            photo["ownerAccountID"] = .string(owner)
            library.write(photo)
            library.write(preview(id, "library"))
        }
        let zone = view()
        func seen(_ id: String) -> SyncRecord? { zone.record(for: SyncRecordKey(.previewAsset, "preview:" + id)) }
        func pictures() -> Set<String> { Set(zone.visible(Array(library.records.values)).filter { $0.type == .previewAsset }.map(\.id)) }
        XCTAssertEqual(pictures(), [], "The library's own previews stay here")
        XCTAssertNil(seen("mine"))

        zone.madePicture = { $0 == "without" ? nil : preview($0, "made") }
        XCTAssertEqual(pictures(), ["preview:mine"])
        XCTAssertEqual(seen("mine")?["preview"], preview("mine", "made")["preview"])
        for id in ["without", "theirs", "strangers", "gone"] { XCTAssertNil(seen(id), id) }

        zone.zoneVersion = { $0.type == .previewAsset ? preview(String($0.id.dropFirst(8)), "zone") : nil }
        XCTAssertEqual(seen("mine")?["preview"], preview("mine", "zone")["preview"], "The first one there stays")
        library.applyDeletion(SyncRecordKey(.mediaItem, "mine"))
        XCTAssertNil(seen("mine"), "The picture goes with its photo")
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
        library.write(SyncFixtures.place("manual-unnamed", name: "Whose?"))
        library.write(SyncFixtures.media("p", trip: "t", place: "cafe"))
        library.write(SyncFixtures.media("q", trip: "t", place: "manual-unnamed"))
        XCTAssertEqual(Set(view().visible(Array(library.records.values)).map(\.id)), ["p", "q"])
        XCTAssertNil(view().record(for: SyncRecordKey(.mediaItem, "p"))?.string("placeID"))
    }

    /// Old imports did not note who made a place. The app looked its name up,
    /// so the name may go; where it was made for, which may be another
    /// person's photos, may not. A tag is something somebody wrote.
    func testAnOldImportsPlaceGoesWithItsNameOnly() throws {
        var city = SyncFixtures.place("city", name: "Synthetic Town", parent: "manual-theirs")
        city["mapLink"] = .string("https://example.invalid")
        library.write(city)
        library.write(SyncFixtures.place("spot", name: "Spot 1", parent: "city"))
        var pin = SyncFixtures.place("manual-theirs", name: "Y's pin")
        pin["updatedBy"] = .string("y")
        library.write(pin)
        library.write(SyncFixtures.media("p", trip: "t", place: "spot"))
        library.write(SyncRecord(type: .tag, id: "tag", fields: ["displayName": .string("Whose?")]))
        XCTAssertEqual(Set(view().visible(Array(library.records.values)).map(\.id)), ["p", "spot", "city"])
        XCTAssertEqual(view().record(for: SyncRecordKey(.mediaItem, "p"))?.string("placeID"), "spot")
        XCTAssertEqual(view().record(for: SyncRecordKey(.place, "spot"))?.string("parentID"), "city")
        let sent = try XCTUnwrap(view().record(for: city.key))
        XCTAssertEqual(sent.string("name"), "Synthetic Town")
        XCTAssertEqual(sent.editor, SyncAccountMap.localAlias)
        for field in ["latitude", "longitude", "mapLink", "parentID"] { XCTAssertNil(sent.fields[field], field) }

        // The owner named a pin somebody else dropped: the name goes, not where it is.
        var named = SyncFixtures.place("manual-mine", name: "Our bench")
        named["updatedBy"] = .string(SyncAccountMap.localAlias)
        library.write(named)
        XCTAssertEqual(view().record(for: named.key)?.string("name"), "Our bench")
        XCTAssertNil(view().record(for: named.key)?.fields["latitude"])

        // The other person's record under the same ID changes nothing here.
        var other = SyncFixtures.place("city", name: "Changed")
        other["updatedBy"] = .string("x")
        view().apply(other)
        view().applyDeletion(city.key)
        XCTAssertEqual(library.record(for: city.key), city)
    }

    /// Such a place goes for a photo of the owner's, not for one of the guest's
    /// that was put there on this device.
    func testAnOldPlaceGoesOnlyWithAPhotoOfOnesOwn() {
        library.write(SyncFixtures.trip("t"))
        library.write(SyncFixtures.place("for-mine", name: "Synthetic Town"))
        library.write(SyncFixtures.place("for-theirs", name: "Synthetic Bay"))
        library.write(SyncFixtures.media("mine", trip: "t", place: "for-mine"))
        var theirs = SyncFixtures.media("theirs", trip: "t")
        theirs["ownerAccountID"] = .string("x")
        let guests = view()
        guests.zoneVersion = { [theirs] in $0 == theirs.key ? theirs : nil }
        theirs["placeID"] = .reference("for-theirs")
        library.write(theirs)
        let seen = guests.visible(Array(library.records.values))
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: seen)
        XCTAssertTrue(keys.isSuperset(of: [SyncRecordKey(.place, "for-mine"), theirs.key]))
        XCTAssertFalse(keys.contains(SyncRecordKey(.place, "for-theirs")))
    }

    func testAVoiceIsTakenOnlyWhereItsRecordIs() throws {
        let view = GuestZoneView(library: library, side: .owner, currentAccountID: "acct-me", otherAccountID: "acct-x")
        func voice(_ id: String, of author: String?, on photo: String) -> SyncRecord {
            var record = SyncRecord(type: .voiceMemory, id: id)
            record.setReference("mediaID", photo)
            record.set("authorAccountID", author)
            return record
        }
        func photo(_ id: String, of owner: String?) -> SyncRecord {
            var photo = SyncFixtures.media(id, trip: "t")
            photo.set("ownerAccountID", owner)
            return photo
        }
        library.write(photo("mine", of: nil))
        library.write(photo("theirs", of: "acct-x"))
        library.write(voice("known", of: SyncAccountMap.localAlias, on: "mine"))
        library.write(voice("partners", of: "acct-partner", on: "mine"))
        XCTAssertTrue(view.takes(voice("new", of: "acct-x", on: "mine")))
        XCTAssertTrue(view.takes(voice("from-my-phone", of: SyncAccountMap.localAlias, on: "theirs")))
        XCTAssertFalse(view.takes(voice("strangers", of: "acct-y", on: "mine")))
        XCTAssertFalse(view.takes(voice("known", of: "acct-x", on: "mine")), "An ID of this person's")
        XCTAssertFalse(view.takes(voice("partners", of: "acct-x", on: "mine")), "An ID of somebody else's")
        XCTAssertFalse(view.takes(voice("mine-on-mine", of: SyncAccountMap.localAlias, on: "mine")), "The own zone brings it")
        // The app trims an ID before it names the file, and before it finds the photo.
        for id in [" known", "known\n"] { XCTAssertFalse(view.takes(voice(id, of: "acct-x", on: "theirs")), id) }
        XCTAssertFalse(view.takes(voice("on-mine", of: SyncAccountMap.localAlias, on: " mine")))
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

    /// The other person took everything out after the backup was made: it goes
    /// here too, on both sides, and what is this person's own stays.
    func testWhatWasWithdrawnSinceTheBackupGoesAfterARestore() throws {
        for side in [GuestZoneView.Side.owner, .guest] {
            let root = SyncFixtures.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: root) }
            let me = "acct-me", other = "acct-other"
            let folder = GuestZone.engineFolder(accountFolder: SyncStateStore.accountFolder(root: root, accountID: me), id: "g", owned: side == .owner)
            try SyncStateStore(folder: folder).saveEngineState(Data([1]), for: .privateDatabase)
            try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(100))
            let state = try SyncStateStore(folder: folder)
            let library = InMemorySyncLocalStore()
            library.write(SyncFixtures.trip("shared"))
            library.write(SyncFixtures.trip("private"))
            var theirs = SyncFixtures.media("theirs", trip: "shared")
            theirs.set("ownerAccountID", other)
            library.write(theirs)
            library.write(SyncFixtures.media("mine", trip: "private"))
            let view = GuestZoneView(library: library, side: side, currentAccountID: me, otherAccountID: other)
            view.zoneVersion = { state.base(for: $0) }
            let coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: other), state: state,
                database: side == .owner ? .privateDatabase : .sharedDatabase, local: view)
            coordinator.zoneIsComplete = true
            let all = view.visibleAfterRestore(Array(library.records.values))
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(side == .owner ? ["shared"] : []), records: all)
            XCTAssertTrue(try coordinator.finishCatchingUpAfterRestore(localRecords: all, sharedKeys: keys))
            XCTAssertNil(library.record(for: SyncRecordKey(.mediaItem, "theirs")), "\(side)")
            XCTAssertEqual(library.record(for: SyncRecordKey(.trip, "shared")) == nil, side == .guest, "The host's chapter must not become this person's")
            XCTAssertNotNil(library.record(for: SyncRecordKey(.mediaItem, "mine")))
            XCTAssertNotNil(library.record(for: SyncRecordKey(.trip, "private")))
        }
    }

    /// The view shows the other person's photo as the zone has it, so a move
    /// made here is found in the library itself.
    func testAMoveOfTheOtherPersonsPhotoIsPutBack() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = try SyncStateStore(folder: folder), library = InMemorySyncLocalStore()
        var photo = SyncFixtures.media("theirs", trip: "shared")
        photo.set("ownerAccountID", "acct-other")
        state.setBase(photo, recordName: "theirs", systemFields: nil)
        var moved = photo
        moved.fields["tripID"] = nil
        library.write(moved)
        let view = GuestZoneView(library: library, side: .guest, currentAccountID: "acct-me", otherAccountID: "acct-other")
        view.zoneVersion = { state.base(for: $0) }
        let coordinator = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: "acct-me", partnerAccountID: "acct-other"), state: state,
            database: .sharedDatabase, local: view)
        XCTAssertTrue(coordinator.putBackMoves(in: [moved], live: { library.record(for: $0) }))
        XCTAssertEqual(library.record(for: photo.key)?.fields["tripID"], photo.fields["tripID"])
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
