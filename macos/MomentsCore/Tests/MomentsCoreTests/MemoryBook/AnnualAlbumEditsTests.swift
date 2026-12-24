import Foundation
import XCTest
@testable import MomentsCore

final class AnnualAlbumEditsTests: XCTestCase {
    private func page(_ ids: [String], layout: Int = 0, originals: [String: String] = [:]) -> AlbumPageInfo {
        AlbumPageInfo(key: ids.joined(), sectionID: "month", photoIDs: ids, originals: originals, layouts: [], layout: layout)
    }

    func testPageEditsAreAppliedInsideTheirOwnDay() {
        func photo(_ id: String) -> MemoryBookPhoto { MemoryBookPhoto(id: id, memories: [.init(text: "about \(id)", isOwn: true)]) }
        let days = [MemoryBookDay(id: "1", memories: [.init(text: "the day", isOwn: false)], photos: [photo("a"), photo("b")]), MemoryBookDay(id: "2", photos: [photo("c")])]
        let pools: [String: Set<String>] = ["1": ["a", "b", "spare"], "2": ["c", "other"]]
        var edits = AnnualAlbumEdits()
        edits.swap("a", for: "spare", on: page(["a", "b"]))
        edits.swap("b", for: "other", on: page(["a", "b"]))
        edits.setWordless(true, on: page(["c"]))
        let result = edits.applied(to: days, pools: pools) { photo($0) }
        // Another day's photo never comes in, and the day keeps its words.
        XCTAssertEqual(result.sections.map { $0.photos.map(\.id) }, [["spare", "b"], ["c"]])
        XCTAssertEqual(result.sections[0].memories, days[0].memories)
        XCTAssertEqual(result.sections[0].photos[0].memories.map(\.text), ["about spare"])
        XCTAssertEqual(result.standIns, ["spare": "a"])
        XCTAssertTrue(result.sections[1].photos[0].memories.isEmpty)
        XCTAssertEqual(result.choices.originals["c"]?.memories.count, 1)
        // A photo that is gone from the library is not printed.
        XCTAssertEqual(edits.applied(to: days, pools: pools) { _ in nil }.sections[0].photos.map(\.id), ["a", "b"])
    }

    private func decode(_ json: String) throws -> AnnualAlbumEdits {
        try JSONDecoder().decode(AnnualAlbumEdits.self, from: Data(json.utf8))
    }

    /// The text versions 1.1.0 and 1.1.1 saved.
    func testPhotosPickedBeforePageEditsAreStillRead() throws {
        let edits = try decode(#"{"added":["b"],"removed":["a"],"cover":"b"}"#)
        XCTAssertEqual(edits.added, ["b"])
        XCTAssertEqual(edits.removed, ["a"])
        XCTAssertEqual(edits.cover, "b")
        XCTAssertTrue(edits.swaps.isEmpty && edits.wordless.isEmpty && edits.layouts.isEmpty)
        XCTAssertNil(try decode(#"{"added":[],"removed":["a"]}"#).cover)
    }

    func testUnreadablePageEditsNeverCostThePickedPhotos() throws {
        let edits = try decode(#"{"added":["b"],"removed":["a"],"swaps":7,"wordless":{"x":1},"layouts":["y"]}"#)
        XCTAssertEqual(edits.added, ["b"])
        XCTAssertEqual(edits.removed, ["a"])
        XCTAssertTrue(edits.swaps.isEmpty && edits.wordless.isEmpty && edits.layouts.isEmpty)
    }

    func testPageEditsRoundTripAndCanBeRestored() throws {
        var edits = AnnualAlbumEdits()
        edits.setLayout(2, on: page(["a", "b"]))
        edits.setWordless(true, on: page(["a", "b"]))
        edits.swap("a", for: "c", on: page(["a", "b"]))
        XCTAssertEqual(edits.swaps, ["a": "c"])
        XCTAssertEqual(edits.wordless, ["b", "c"])
        XCTAssertFalse(edits.changesSelection)
        XCTAssertEqual(try JSONDecoder().decode(AnnualAlbumEdits.self, from: JSONEncoder().encode(edits)), edits)
        XCTAssertTrue(edits.changes(page(["c"], originals: ["c": "a"])))
        XCTAssertFalse(edits.changes(page(["d"])))
        var shown = page(["c", "b"], layout: 2, originals: ["c": "a"])
        shown.key = "ab"
        edits.restore(shown)
        XCTAssertEqual(edits, AnnualAlbumEdits())
    }

    func testSwappingAgainKeepsThePlace() {
        var edits = AnnualAlbumEdits()
        edits.swap("a", for: "c", on: page(["a"]))
        edits.swap("c", for: "d", on: page(["c"], originals: ["c": "a"]))
        XCTAssertEqual(edits.swaps, ["a": "d"])
        edits.swap("d", for: "a", on: page(["d"], originals: ["d": "a"]))
        XCTAssertEqual(edits, AnnualAlbumEdits())
    }

    func testOnlyASwapThatTakesWordsOutSaysSo() {
        var edits = AnnualAlbumEdits()
        XCTAssertTrue(edits.swapTakesWords(of: "a", written: ["a"]))
        XCTAssertFalse(edits.swapTakesWords(of: "b", written: ["a"]))
        // The words were already left out of the page.
        edits.setWordless(true, on: page(["a", "b"]))
        XCTAssertFalse(edits.swapTakesWords(of: "a", written: ["a"]))
        edits.setWordless(false, on: page(["a", "b"]))
        XCTAssertTrue(edits.swapTakesWords(of: "a", written: ["a"]))
    }

    func testPickingPhotosAfterASwapLosesNoneChosenByHand() {
        let automatic: Set<String> = ["a", "b"]
        var swapped = AnnualAlbumEdits()
        swapped.swap("a", for: "c", on: page(["a"]))
        // Choosing "a" again keeps "c", which was chosen by hand too.
        var edits = swapped
        edits.set("a", selected: true, automatic: automatic, standIns: ["c": "a"])
        XCTAssertEqual(edits.swaps, [:])
        XCTAssertEqual(edits.added, ["c"])
        // Taking "c" out does not bring "a" back.
        edits = swapped
        edits.set("c", selected: false, automatic: automatic, standIns: ["c": "a"])
        XCTAssertEqual(edits.swaps, [:])
        XCTAssertEqual(edits.removed, ["a"])
        XCTAssertTrue(edits.added.isEmpty)
        // "c" as the cover stays where it is.
        edits = swapped
        edits.chooseCover("c", automatic: automatic, standIns: ["c": "a"])
        XCTAssertEqual(edits.swaps, ["a": "c"])
        XCTAssertEqual(edits.cover, "c")
    }

    func testASwapOutOfUseDoesNotMisleadLaterChanges() {
        // "c" was put in for "a", then came into the book by itself.
        let automatic: Set<String> = ["a", "c"]
        var stale = AnnualAlbumEdits()
        stale.swap("a", for: "c", on: page(["a"]))
        var edits = stale
        XCTAssertFalse(edits.changes(page(["c"])))
        edits.swap("c", for: "d", on: page(["c"]))
        XCTAssertEqual(edits.swaps["c"], "d")
        edits = stale
        edits.set("c", selected: false, automatic: automatic)
        XCTAssertEqual(edits.removed, ["c"])
        // "a" left the book, so "c" is not shown and can be chosen.
        edits = stale
        edits.set("c", selected: true, automatic: ["b"])
        XCTAssertEqual(edits.added, ["c"])
        // One photo never stands in two places.
        edits = stale
        edits.swap("d", for: "c", on: page(["d"]))
        XCTAssertEqual(edits.swaps, ["d": "c"])
    }

    func testPhotosThatAreGoneEndTheirEdits() {
        var edits = AnnualAlbumEdits()
        edits.swap("a", for: "c", on: page(["a"]))
        edits.setWordless(true, on: page(["b"]))
        XCTAssertEqual(edits.available(in: ["a", "b", "c"]), edits)
        XCTAssertEqual(edits.available(in: ["a"]), AnnualAlbumEdits())
    }
}
