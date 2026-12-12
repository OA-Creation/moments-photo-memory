import XCTest
@testable import Moments

/// A thumbnail cell never drops back to its grey tint for the photo it
/// already shows: a size change, an edit in Photos or a failed load keep the
/// picture until a new one arrives; only another photo clears it.
final class ThumbnailSlotTests: XCTestCase {
    private typealias Slot = ThumbnailSlot<String>

    func testASizeChangeKeepsThePictureUntilTheNewSizeArrives() {
        var slot = Slot()
        slot.begin("a")
        slot.finish("a", loaded: "a@280")

        // The cell grows past the compact tier: a new load starts for the
        // same photo, with nothing of the new size in memory.
        slot.begin("a")
        XCTAssertEqual(slot.shown(for: "a", exact: nil, best: nil), "a@280")
        XCTAssertFalse(slot.acceptsPreview(for: "a"))

        slot.finish("a", loaded: "a@560")
        XCTAssertEqual(slot.shown(for: "a", exact: nil, best: nil), "a@560")
    }

    func testAnEditKeepsTheOldPictureUntilTheEditedOneArrives() {
        var slot = Slot()
        slot.begin("a")
        slot.finish("a", loaded: "a-edition0")

        // The edition changed, so the memory cache holds nothing current.
        slot.begin("a")
        XCTAssertEqual(slot.shown(for: "a", exact: nil, best: nil), "a-edition0")

        slot.finish("a", loaded: "a-edition1")
        XCTAssertEqual(slot.shown(for: "a", exact: nil, best: nil), "a-edition1")
    }

    func testAFailedLoadKeepsWhatIsShown() {
        var slot = Slot()
        slot.begin("a")
        slot.finish("a", loaded: "a@280")
        slot.begin("a")
        slot.finish("a", loaded: nil)
        XCTAssertEqual(slot.shown(for: "a", exact: nil, best: nil), "a@280")
    }

    func testAnotherPhotoClearsThePicture() {
        var slot = Slot()
        slot.begin("a")
        slot.finish("a", loaded: "a@280")

        // Before the new photo's task runs, the old photo is never drawn.
        XCTAssertNil(slot.shown(for: "b", exact: nil, best: nil))
        XCTAssertEqual(slot.shown(for: "b", exact: nil, best: "b@46"), "b@46")

        slot.begin("b")
        XCTAssertNil(slot.picture)
        XCTAssertTrue(slot.acceptsPreview(for: "b"))
        XCTAssertNil(slot.shown(for: "b", exact: nil, best: nil))
    }

    func testAnEmptyCellUsesTheExactSizeThenAnySizeInMemory() {
        let slot = Slot()
        XCTAssertEqual(slot.shown(for: "a", exact: "a@280", best: "a@560"), "a@280")
        XCTAssertEqual(slot.shown(for: "a", exact: nil, best: "a@560"), "a@560")
        XCTAssertNil(slot.shown(for: "a", exact: nil, best: nil))
    }
}
