import MomentsCore
import XCTest

final class LibraryPinchZoomTests: XCTestCase {
    /// The slider's steps at the smallest window.
    private let steps = [3, 4, 5, 6, 8, 10]
    /// The smallest window's grid: 900 less the sidebar and the insets.
    private let grid = 660.0

    private func width(_ columns: Int) -> Double {
        LibraryPinchZoom.photoWidth(columns: columns, gridWidth: grid)
    }

    func testPhotoWidthsMatchTheGrid() {
        // Prints: 24 pt apart.
        XCTAssertEqual(LibraryPinchZoom.photoWidth(columns: 4, gridWidth: 4 * 200 + 3 * 24), 200, accuracy: 1e-9)
        // Dense grid: 6 pt apart.
        XCTAssertEqual(LibraryPinchZoom.photoWidth(columns: 8, gridWidth: 8 * 100 + 7 * 6), 100, accuracy: 1e-9)
        // More per row, narrower, all the way.
        for (fewer, more) in zip(steps, steps.dropFirst()) {
            XCTAssertGreaterThan(width(fewer), width(more))
        }
    }

    func testTheFingersSetThePhotoWidth() {
        // Twice the distance between the fingers, twice as wide (within the steps).
        XCTAssertEqual(LibraryPinchZoom.fingerWidth(startColumns: 8, magnification: 1.5, steps: steps, gridWidth: grid), width(8) * 1.5, accuracy: 1e-9)
        XCTAssertEqual(LibraryPinchZoom.fingerWidth(startColumns: 4, magnification: 0.8, steps: steps, gridWidth: grid), width(4) * 0.8, accuracy: 1e-9)
        XCTAssertEqual(LibraryPinchZoom.fingerWidth(startColumns: 4, magnification: 1, steps: steps, gridWidth: grid), width(4), accuracy: 1e-9)
        // A degenerate magnification never divides by zero.
        XCTAssertTrue(LibraryPinchZoom.fingerWidth(startColumns: 4, magnification: 0, steps: steps, gridWidth: grid).isFinite)
    }

    func testPastEitherEndThePhotosStretchOnlyALittle() {
        let far = LibraryPinchZoom.fingerWidth(startColumns: 3, magnification: 5, steps: steps, gridWidth: grid)
        XCTAssertGreaterThan(far, width(3))
        XCTAssertLessThanOrEqual(far, width(3) * (1 + LibraryPinchZoom.overshoot))
        let near = LibraryPinchZoom.fingerWidth(startColumns: 3, magnification: 1.02, steps: steps, gridWidth: grid)
        XCTAssertGreaterThan(near, width(3))
        XCTAssertLessThan(near, far)
        let dense = LibraryPinchZoom.fingerWidth(startColumns: 10, magnification: 0.1, steps: steps, gridWidth: grid)
        XCTAssertLessThan(dense, width(10))
        XCTAssertGreaterThanOrEqual(dense, width(10) / (1 + LibraryPinchZoom.overshoot))
    }

    func testTheGridIsLaidOutInTheDenserStepAndOnlyDrawnLarger() {
        // Between 3 and 4 photos per row, the grid lays out 4 and draws them larger.
        let between = (width(3) + width(4)) / 2
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: between, current: 4, steps: steps, gridWidth: grid), 4)
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: between, current: 3, steps: steps, gridWidth: grid), 4)
        // As wide as a step: that step.
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: width(3), current: 4, steps: steps, gridWidth: grid), 3)
        // Several steps in one event, either way.
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: width(8) * 1.01, current: 3, steps: steps, gridWidth: grid), 8)
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: width(4) * 1.01, current: 10, steps: steps, gridWidth: grid), 4)
        // Wherever the fingers are, the layout's photos are no wider than asked
        // (the grid is drawn larger, never smaller, so it shows no empty edge),
        // except within the damping just after the fingers start to close.
        var current = 4
        var asked = width(3) * 1.05
        while asked > width(10) {
            current = LibraryPinchZoom.layoutStep(forWidth: asked, current: current, steps: steps, gridWidth: grid)
            XCTAssertGreaterThanOrEqual(asked / width(current), 1 - LibraryPinchZoom.denserLayoutDamping - 1e-9)
            asked *= 0.99
        }
    }

    func testAPinchThatBarelyClosesDoesNotReflowTheGrid() {
        let start = width(4)
        // Closing less than the damping: still 4, drawn a little smaller.
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: start * 0.98, current: 4, steps: steps, gridWidth: grid), 4)
        // Past it: 5.
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: start * 0.96, current: 4, steps: steps, gridWidth: grid), 5)
        // Back again: 4 only once the photos are as wide as 4's.
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: start * 0.99, current: 5, steps: steps, gridWidth: grid), 5)
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: start, current: 5, steps: steps, gridWidth: grid), 4)
    }

    func testTheRangeIsTheSlidersOwn() {
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: width(3) * 3, current: 4, steps: steps, gridWidth: grid), 3)
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: width(10) / 3, current: 4, steps: steps, gridWidth: grid), 10)
        // Steps in any order.
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: width(10) / 3, current: 4, steps: steps.reversed(), gridWidth: grid), 10)
        // A count the window has no room for goes to the step that fits.
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: width(6), current: 30, steps: steps, gridWidth: grid), 6)
        XCTAssertEqual(LibraryPinchZoom.layoutStep(forWidth: 100, current: 7, steps: [], gridWidth: grid), 7)
    }

    func testTheGridSettlesOnTheNearestStep() {
        // Nearest by ratio: just wider than 4's photos is 4, most of the way to 3's is 3.
        XCTAssertEqual(LibraryPinchZoom.restingStep(forWidth: width(4) * 1.02, steps: steps, gridWidth: grid), 4)
        XCTAssertEqual(LibraryPinchZoom.restingStep(forWidth: width(3) * 0.97, steps: steps, gridWidth: grid), 3)
        let midpoint = (width(5) * width(6)).squareRoot()
        XCTAssertEqual(LibraryPinchZoom.restingStep(forWidth: midpoint * 1.01, steps: steps, gridWidth: grid), 5)
        XCTAssertEqual(LibraryPinchZoom.restingStep(forWidth: midpoint * 0.99, steps: steps, gridWidth: grid), 6)
        // Past either end: the end.
        XCTAssertEqual(LibraryPinchZoom.restingStep(forWidth: width(3) * 1.08, steps: steps, gridWidth: grid), 3)
        XCTAssertEqual(LibraryPinchZoom.restingStep(forWidth: width(10) * 0.92, steps: steps, gridWidth: grid), 10)
        XCTAssertNil(LibraryPinchZoom.restingStep(forWidth: 100, steps: [], gridWidth: grid))
    }

    func testThumbnailHeightsMatchTheGrid() {
        // Dense grid: squares, 6 pt apart.
        XCTAssertEqual(LibraryPinchZoom.thumbnailHeight(columns: 8, gridWidth: 8 * 100 + 7 * 6), 100, accuracy: 1e-9)
        // Prints: 24 pt apart, a 4:3 photo on a 5 pt mat.
        let width = 200.0
        let gridWidth = 4 * width + 3 * 24
        XCTAssertEqual(LibraryPinchZoom.thumbnailHeight(columns: 4, gridWidth: gridWidth), (width - 10) / 1.33 + 10, accuracy: 1e-9)
    }

    func testTheScrollAnchorKeepsThePointUnderThePointer() {
        let viewport = 600.0
        let photo = 200.0
        for (pointer, fraction) in [(300.0, 0.5), (100.0, 0.1), (550.0, 0.9), (20.0, 0.0)] {
            let a = LibraryPinchZoom.scrollAnchorY(pointerY: pointer, viewportHeight: viewport, photoHeight: photo, fractionInPhoto: fraction)
            // scrollTo puts the photo's point a at the window's point a.
            let top = a * viewport - a * photo
            XCTAssertEqual(top + fraction * photo, pointer, accuracy: 1e-9)
        }
        // A photo as tall as the window does not divide by zero.
        XCTAssertTrue(LibraryPinchZoom.scrollAnchorY(pointerY: 10, viewportHeight: 300, photoHeight: 300, fractionInPhoto: 0.4).isFinite)
    }
}
