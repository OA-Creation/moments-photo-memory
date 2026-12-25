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
        let seen = Set(view().visible(Array(library.records.values)).map(\.id))
        XCTAssertEqual(seen, ["p", "m", "c-x"])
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
        // Coming back unchanged, it does not rewrite who edited it.
        view().apply(seen)
        XCTAssertEqual(library.record(for: photo.key), photo)
        // The owner's other device moved it: what the zone never saw stays.
        var moved = seen
        moved["tripID"] = .reference("t2")
        view().apply(moved)
        XCTAssertEqual(library.record(for: photo.key)?.string("tripID"), "t2")
        XCTAssertNotNil(library.record(for: photo.key)?["dailySourceJSON"])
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

    func testRitualsDailyAndOthersChaptersStayOut() {
        library.write(SyncFixtures.trip("t"))
        library.write(SyncRecord(type: .milestoneDate, id: "day"))
        library.write(SyncRecord(type: .wishlistPlace, id: "wish"))
        library.write(SyncRecord(type: .dailyMoment, id: "daily"))
        library.write(SyncRecord(type: .person, id: "person"))
        XCTAssertEqual(view().visible(Array(library.records.values)).map(\.id), ["t"])
        XCTAssertEqual(view(foreign: ["t"]).visible(Array(library.records.values)), [])
    }
}
