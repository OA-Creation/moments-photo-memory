import Foundation
import XCTest
@testable import MomentsCore

final class AnnualAlbumEditsTests: XCTestCase {
    private func page(_ ids: [String], layout: Int = 0) -> AlbumPageInfo {
        AlbumPageInfo(key: ids.joined(), sectionID: "month", photoIDs: ids, layoutCount: 3, layout: layout)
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
        edits.swap("a", for: "c")
        XCTAssertEqual(edits.swaps, ["a": "c"])
        XCTAssertEqual(edits.wordless, ["b", "c"])
        XCTAssertFalse(edits.changesSelection)
        XCTAssertEqual(try JSONDecoder().decode(AnnualAlbumEdits.self, from: JSONEncoder().encode(edits)), edits)
        XCTAssertTrue(edits.changes(page(["c"])))
        XCTAssertFalse(edits.changes(page(["d"])))
        var shown = page(["c", "b"], layout: 2)
        shown.key = "ab"
        edits.restore(shown)
        XCTAssertEqual(edits, AnnualAlbumEdits())
    }

    func testSwappingAgainKeepsThePlace() {
        var edits = AnnualAlbumEdits()
        edits.swap("a", for: "c")
        edits.swap("c", for: "d")
        XCTAssertEqual(edits.swaps, ["a": "d"])
        edits.swap("d", for: "a")
        XCTAssertEqual(edits, AnnualAlbumEdits())
    }

    func testPickingPhotosAfterASwapLosesNoneChosenByHand() {
        let automatic: Set<String> = ["a", "b"]
        var swapped = AnnualAlbumEdits()
        swapped.swap("a", for: "c")
        // Choosing "a" again keeps "c", which was chosen by hand too.
        var edits = swapped
        edits.set("a", selected: true, automatic: automatic)
        XCTAssertEqual(edits.swaps, [:])
        XCTAssertEqual(edits.added, ["c"])
        // Taking "c" out does not bring "a" back.
        edits = swapped
        edits.set("c", selected: false, automatic: automatic)
        XCTAssertEqual(edits.swaps, [:])
        XCTAssertEqual(edits.removed, ["a"])
        XCTAssertTrue(edits.added.isEmpty)
        // "c" as the cover stays where it is.
        edits = swapped
        edits.chooseCover("c", automatic: automatic)
        XCTAssertEqual(edits.swaps, ["a": "c"])
        XCTAssertEqual(edits.cover, "c")
    }

    func testPhotosThatAreGoneEndTheirEdits() {
        var edits = AnnualAlbumEdits()
        edits.swap("a", for: "c")
        edits.setWordless(true, on: page(["b"]))
        XCTAssertEqual(edits.available(in: ["a", "b", "c"]), edits)
        XCTAssertEqual(edits.available(in: ["a"]), AnnualAlbumEdits())
    }
}
