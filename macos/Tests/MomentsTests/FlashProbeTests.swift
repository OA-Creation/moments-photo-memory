import XCTest
@testable import Moments

@MainActor
final class FlashProbeTests: XCTestCase {
    private func grid(_ value: Float, count: Int = 100) -> [Float] {
        Array(repeating: value, count: count)
    }

    func testSmoothMonotonicCrossFadeScoresZeroAcrossSession() {
        let before = Array(repeating: Float(0.92), count: 60) + Array(repeating: Float(0.40), count: 40)
        let settled = Array(repeating: Float(0.25), count: 60) + Array(repeating: Float(0.85), count: 40)
        let alphas: [Float] = [0.25, 0.50, 0.75, 1.0]
        let frames: [[Float]] = alphas.map { alpha in
            zip(before, settled).map { b, s in b + alpha * (s - b) }
        }

        let scores = FlashProbe.sessionTransientScores(frames: frames, before: before)
        XCTAssertEqual(scores.count, frames.count)
        for score in scores {
            XCTAssertEqual(score, 0, accuracy: 0.001)
        }
    }

    func testSplitRegionTransitionScoresZeroAcrossSession() {
        let before = Array(repeating: Float(0.85), count: 50) + Array(repeating: Float(0.60), count: 50)
        let settled = Array(repeating: Float(0.45), count: 50) + Array(repeating: Float(0.90), count: 50)
        // Left half settles first while right half stays at before, then right settles.
        let splitFrame = Array(repeating: Float(0.45), count: 50) + Array(repeating: Float(0.60), count: 50)

        let scores = FlashProbe.sessionTransientScores(frames: [splitFrame, settled], before: before)
        XCTAssertEqual(scores, [0, 0])
    }

    func testGreyPlaceholderBetweenContrastingScreensIsCaughtAsFlash() {
        // Textured light/dark screens swapping contrast: background 0.95->0.20,
        // photo region 0.20->0.85. A solid dark-grey glitch (0.35) sits inside
        // every cell's [before, settled] interval yet cannot match any single alpha.
        let before = Array(repeating: Float(0.95), count: 50) + Array(repeating: Float(0.20), count: 50)
        let settled = Array(repeating: Float(0.20), count: 50) + Array(repeating: Float(0.85), count: 50)
        let greyGlitch = grid(0.35)

        let single = FlashProbe.transientShare(frame: greyGlitch, before: before, settled: settled)
        XCTAssertGreaterThan(single, 0.2)
        XCTAssertEqual(single, 1.0, accuracy: 0.001)

        let session = FlashProbe.sessionTransientScores(frames: [greyGlitch, settled], before: before)
        XCTAssertEqual(session[0], 1.0, accuracy: 0.001)
        XCTAssertEqual(session[1], 0.0, accuracy: 0.001)
    }

    func testPartialGreyPlaceholderOnContrastingScreensIsNotDilutedBelowThreshold() {
        // 35% of a contrasting 50/50 light-dark window turns solid grey (0.55)
        // while the rest stays at before; must score 0.35 (> 0.20), not ~0.175.
        let before = Array(repeating: Float(0.95), count: 50) + Array(repeating: Float(0.25), count: 50)
        let settled = Array(repeating: Float(0.25), count: 50) + Array(repeating: Float(0.95), count: 50)
        var partialGrey = before
        for i in 0..<18 { partialGrey[i] = 0.55 }
        for i in 50..<67 { partialGrey[i] = 0.55 }

        let score = FlashProbe.transientShare(frame: partialGrey, before: before, settled: settled)
        XCTAssertEqual(score, 0.35, accuracy: 0.001)
    }

    func testDarkLightDarkOscillationIsCaughtAsFlash() {
        // Same-endpoint dark -> light -> dark flash.
        let before = grid(0.20)
        let lightFlash = grid(0.90)
        let settled = grid(0.20)

        let sameEndpoint = FlashProbe.sessionTransientScores(frames: [lightFlash, settled], before: before)
        XCTAssertEqual(sameEndpoint[0], 1.0, accuracy: 0.001)
        XCTAssertEqual(sameEndpoint[1], 0.0, accuracy: 0.001)

        // Contrasting-endpoint non-monotonic bounce (0.95 -> 0.30 -> 0.85 -> 0.25):
        // frame 1 (0.85) stays inside [0.25, 0.95] yet reverses back toward before.
        let lightBefore = grid(0.95)
        let darkDip = grid(0.30)
        let bounceLight = grid(0.85)
        let darkSettled = grid(0.25)

        let bounce = FlashProbe.sessionTransientScores(
            frames: [darkDip, bounceLight, darkSettled],
            before: lightBefore
        )
        XCTAssertEqual(bounce[1], 1.0, accuracy: 0.001)
        XCTAssertEqual(bounce[2], 0.0, accuracy: 0.001)
    }

    func testBlankPaperGreyThumbnailAndEmptyViewerCardFlashesAreCaught() {
        XCTAssertEqual(
            FlashProbe.transientShare(frame: grid(0.95), before: grid(0.65), settled: grid(0.45)),
            1.0,
            accuracy: 0.001
        )
        XCTAssertEqual(
            FlashProbe.transientShare(frame: grid(0.50), before: grid(0.80), settled: grid(0.78)),
            1.0,
            accuracy: 0.001
        )
        let before = Array(repeating: Float(0.72), count: 50) + Array(repeating: Float(0.88), count: 50)
        let settled = Array(repeating: Float(0.85), count: 50) + Array(repeating: Float(0.88), count: 50)
        let emptyCard = Array(repeating: Float(0.96), count: 50) + Array(repeating: Float(0.88), count: 50)
        XCTAssertEqual(
            FlashProbe.transientShare(frame: emptyCard, before: before, settled: settled),
            0.5,
            accuracy: 0.001
        )
    }

    func testThresholdBoundaryEmptyAndMismatchedInputs() {
        // Exact threshold delta (0.08) passes; slightly over threshold flags.
        XCTAssertEqual(
            FlashProbe.transientShare(frame: grid(0.58), before: grid(0.50), settled: grid(0.50), threshold: 0.08),
            0.0,
            accuracy: 0.001
        )
        XCTAssertEqual(
            FlashProbe.transientShare(frame: grid(0.585), before: grid(0.50), settled: grid(0.50), threshold: 0.08),
            1.0,
            accuracy: 0.001
        )

        // Empty grids return 0 (never NaN), both with and without `before`.
        let emptyNil = FlashProbe.transientShare(frame: [], before: nil, settled: [])
        XCTAssertFalse(emptyNil.isNaN)
        XCTAssertEqual(emptyNil, 0.0)
        let emptyWithBefore = FlashProbe.transientShare(frame: [], before: [], settled: [])
        XCTAssertFalse(emptyWithBefore.isNaN)
        XCTAssertEqual(emptyWithBefore, 0.0)
        XCTAssertEqual(FlashProbe.sessionTransientScores(frames: [[]], before: []), [0.0])

        // Mismatched lengths return 1.0.
        XCTAssertEqual(FlashProbe.transientShare(frame: grid(0.5, count: 10), before: grid(0.5, count: 8), settled: grid(0.5, count: 10)), 1.0)
        XCTAssertEqual(FlashProbe.sessionTransientScores(frames: [grid(0.5, count: 8), grid(0.5, count: 10)], before: grid(0.5, count: 10)), [1.0, 0.0])

        // Missing `before` falls back to settled difference.
        let halfDifferent = Array(repeating: Float(0.20), count: 40) + Array(repeating: Float(0.85), count: 60)
        XCTAssertEqual(FlashProbe.transientShare(frame: halfDifferent, before: nil, settled: grid(0.85)), 0.4, accuracy: 0.001)
    }
}
