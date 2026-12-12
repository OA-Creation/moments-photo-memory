import MomentsCore
import XCTest

final class LibraryPinchZoomTests: XCTestCase {
    /// The slider's steps at the smallest window.
    private let steps = [3, 4, 5, 6, 8, 10]

    func testSpreadingTheFingersAsksForFewerPhotosPerRow() {
        XCTAssertEqual(LibraryPinchZoom.wantedColumns(start: 4, magnification: 2), 2, accuracy: 1e-9)
        XCTAssertEqual(LibraryPinchZoom.wantedColumns(start: 4, magnification: 0.5), 8, accuracy: 1e-9)
        XCTAssertEqual(LibraryPinchZoom.wantedColumns(start: 4, magnification: 1), 4, accuracy: 1e-9)
        // A degenerate magnification never divides by zero.
        XCTAssertTrue(LibraryPinchZoom.wantedColumns(start: 4, magnification: 0).isFinite)
    }

    func testThePinchLandsOnTheNearestStepOnALogScale() {
        // Midpoint between 4 and 5 on a log scale is √20 ≈ 4.47.
        XCTAssertEqual(LibraryPinchZoom.step(for: 4.3, current: 4, steps: steps), 4)
        XCTAssertEqual(LibraryPinchZoom.step(for: 4.8, current: 4, steps: steps), 5)
        XCTAssertEqual(LibraryPinchZoom.step(for: 3.2, current: 4, steps: steps), 3)
        // Several steps in one event.
        XCTAssertEqual(LibraryPinchZoom.step(for: 9.5, current: 4, steps: steps), 10)
        XCTAssertEqual(LibraryPinchZoom.step(for: 6.9, current: 4, steps: steps), 6)
        XCTAssertEqual(LibraryPinchZoom.step(for: 7.4, current: 4, steps: steps), 8)
    }

    func testTheRangeIsTheSlidersOwn() {
        XCTAssertEqual(LibraryPinchZoom.step(for: 1, current: 4, steps: steps), 3)
        XCTAssertEqual(LibraryPinchZoom.step(for: 50, current: 4, steps: steps), 10)
        XCTAssertEqual(LibraryPinchZoom.step(for: 0.1, current: 3, steps: steps), 3)
        // Steps in any order.
        XCTAssertEqual(LibraryPinchZoom.step(for: 50, current: 4, steps: steps.reversed()), 10)
    }

    func testFingersRestingNearAMidpointDoNotFlipTheGrid() {
        let midpoint = (4.0 * 5.0).squareRoot()
        // Just past the midpoint either way: stays where it is.
        XCTAssertEqual(LibraryPinchZoom.step(for: midpoint * 1.01, current: 4, steps: steps), 4)
        XCTAssertEqual(LibraryPinchZoom.step(for: midpoint / 1.01, current: 5, steps: steps), 5)
        // Clearly past it: moves.
        XCTAssertEqual(LibraryPinchZoom.step(for: midpoint * 1.06, current: 4, steps: steps), 5)
        XCTAssertEqual(LibraryPinchZoom.step(for: midpoint / 1.06, current: 5, steps: steps), 4)
    }

    func testACountTheWindowHasNoRoomForGoesToTheNearestStep() {
        XCTAssertEqual(LibraryPinchZoom.step(for: 30, current: 30, steps: steps), 10)
        XCTAssertEqual(LibraryPinchZoom.step(for: 4, current: 7, steps: []), 7)
    }

    func testTheLiveScaleFollowsTheFingersBetweenSteps() {
        // At rest on a step: no scale.
        XCTAssertEqual(LibraryPinchZoom.liveScale(wanted: 4, shown: 4, steps: steps), 1, accuracy: 1e-9)
        // Halfway to 3 from 4, still showing 4: photos a bit larger.
        XCTAssertEqual(LibraryPinchZoom.liveScale(wanted: 3.5, shown: 4, steps: steps), 4 / 3.5, accuracy: 1e-9)
        // Just switched to 3 while asking for 3.4: slightly smaller than 3's size,
        // so the photos' size is continuous across the switch.
        XCTAssertEqual(LibraryPinchZoom.liveScale(wanted: 3.4, shown: 3, steps: steps), 3 / 3.4, accuracy: 1e-9)
    }

    func testPastEitherEndTheGridStretchesOnlyALittle() {
        let far = LibraryPinchZoom.liveScale(wanted: 0.5, shown: 3, steps: steps)
        XCTAssertGreaterThan(far, 1)
        XCTAssertLessThanOrEqual(far, 1 + LibraryPinchZoom.overshoot)
        let near = LibraryPinchZoom.liveScale(wanted: 2.9, shown: 3, steps: steps)
        XCTAssertGreaterThan(near, 1)
        XCTAssertLessThan(near, far)
        let dense = LibraryPinchZoom.liveScale(wanted: 100, shown: 10, steps: steps)
        XCTAssertLessThan(dense, 1)
        XCTAssertGreaterThanOrEqual(dense, 1 / (1 + LibraryPinchZoom.overshoot))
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
