import XCTest
@testable import Moments

@MainActor
final class FlashProbeTests: XCTestCase {
    private func grid(_ value: Float, count: Int = 100) -> [Float] {
        Array(repeating: value, count: count)
    }

    func testMonotonicCrossFadeScoresZero() {
        let light = grid(0.92)
        let dark = grid(0.51)
        let midpoint = grid(0.72)

        XCTAssertEqual(FlashProbe.transientShare(frame: midpoint, before: light, settled: dark), 0)
        XCTAssertEqual(FlashProbe.transientShare(frame: midpoint, before: dark, settled: light), 0)
    }

    func testSplitRegionTransitionScoresZero() {
        let before = Array(repeating: Float(0.85), count: 50) + Array(repeating: Float(0.60), count: 50)
        let settled = Array(repeating: Float(0.45), count: 50) + Array(repeating: Float(0.90), count: 50)
        // Left half already settled while right half is still at before.
        let splitFrame = Array(repeating: Float(0.45), count: 50) + Array(repeating: Float(0.60), count: 50)

        XCTAssertEqual(FlashProbe.transientShare(frame: splitFrame, before: before, settled: settled), 0)
    }

    func testBlankPaperFlashBetweenDarkerStatesIsCaught() {
        let before = grid(0.65)
        let settled = grid(0.45)
        let blankPaper = grid(0.95)

        let score = FlashProbe.transientShare(frame: blankPaper, before: before, settled: settled)
        XCTAssertEqual(score, 1.0, accuracy: 0.001)
    }

    func testGreyThumbnailPlaceholderFlashIsCaught() {
        let before = grid(0.80)
        let settled = grid(0.78)
        let greyPlaceholder = grid(0.50)

        let score = FlashProbe.transientShare(frame: greyPlaceholder, before: before, settled: settled)
        XCTAssertEqual(score, 1.0, accuracy: 0.001)
    }

    func testEmptyViewerCardFlashOnCloseIsCaught() {
        // 50% of window is photo (0.72 -> 0.85) briefly flashing empty cream card (0.96).
        let before = Array(repeating: Float(0.72), count: 50) + Array(repeating: Float(0.88), count: 50)
        let settled = Array(repeating: Float(0.85), count: 50) + Array(repeating: Float(0.88), count: 50)
        let emptyCard = Array(repeating: Float(0.96), count: 50) + Array(repeating: Float(0.88), count: 50)

        let score = FlashProbe.transientShare(frame: emptyCard, before: before, settled: settled)
        XCTAssertEqual(score, 0.5, accuracy: 0.001)
    }

    func testMissingBeforeFrameFallsBackToSettledDifference() {
        let settled = grid(0.85)
        let halfDifferent = Array(repeating: Float(0.20), count: 40) + Array(repeating: Float(0.85), count: 60)

        let score = FlashProbe.transientShare(frame: halfDifferent, before: nil, settled: settled)
        XCTAssertEqual(score, 0.4, accuracy: 0.001)
    }
}
