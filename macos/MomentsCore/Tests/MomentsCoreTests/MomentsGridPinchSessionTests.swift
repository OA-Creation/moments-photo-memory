import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import XCTest
@testable import MomentsCore

/// One pinch on the iPhone Moments grid, from the fingers to the grid at
/// rest (maple 2026-12-12; PR #583 review M1): the page always settles in
/// the tier it was last asked for, and the photo under the fingers ends
/// under them, however early the fingers lift or a new pinch begins.
final class MomentsGridPinchSessionTests: XCTestCase {
    private let width: Double = 402
    private let viewport = CGRect(x: 0, y: 100, width: 402, height: 700)
    private let fingers = CGPoint(x: 60, y: 450)
    private let scroll = MomentsGridScrollRange(offset: 2_000, minOffset: -100, maxOffset: 50_000)

    /// Where photo `A` is laid out in `tier`: in the first column, its top
    /// `top` points down the window.
    private func frameOfA(in tier: MomentsGridZoomTier, top: CGFloat = 400) -> CGRect {
        let side = CGFloat(tier.tileSide(gridWidth: width))
        return CGRect(x: CGFloat(tier.horizontalInset), y: top, width: side, height: side)
    }

    /// A pinch begun at three columns, with photo `A` under the fingers.
    private func begun() -> MomentsGridPinchSession {
        var session = MomentsGridPinchSession()
        XCTAssertEqual(session.begin(tier: .threeColumns, gridWidth: width, viewport: viewport, at: fingers), [.began, .draw])
        XCTAssertEqual(session.frameReported("A", frame: frameOfA(in: .threeColumns), scroll: scroll), [.draw])
        XCTAssertEqual(session.anchorID, "A")
        return session
    }

    private func layoutTier(in effects: [MomentsGridPinchSession.Effect]) -> MomentsGridZoomTier? {
        for effect in effects {
            if case .layout(let tier, let id, _) = effect {
                XCTAssertEqual(id, "A")
                return tier
            }
        }
        return nil
    }

    private func settled(in effects: [MomentsGridPinchSession.Effect])
        -> (tier: MomentsGridZoomTier, start: MomentsGridZoomTier, anchor: String?)? {
        for effect in effects {
            if case .settled(let tier, let start, let anchor, _) = effect {
                return (tier, start, anchor)
            }
        }
        return nil
    }

    // MARK: The three ways a pinch used to fall back to an older tier

    /// Lifting right after the grid was asked for five columns, before the
    /// photo reported its place there, and closer to three: the page is
    /// asked for three again and waits for the photo, instead of
    /// settling on three without scrolling while it shows five.
    func testLiftingRightAfterCrossingATierAsksForTheNearestTierAgain() {
        var session = begun()
        let crossing = session.follow(scale: 0.95, at: fingers)
        XCTAssertEqual(layoutTier(in: crossing), .fiveColumns, "closing past the damping lays out five columns")
        XCTAssertTrue(session.isAwaitingReport)

        let lifted = session.release(velocity: 0, scroll: scroll)
        XCTAssertEqual(lifted.first, .startTimeout, "the timeout is armed before the page is asked (it may report at once)")
        XCTAssertEqual(layoutTier(in: lifted), .threeColumns, "three is nearest: the page, now at five, is asked for three")
        XCTAssertNil(settled(in: lifted), "nothing settles before the photo reports")

        // A late report from the five-column layout is not taken for three.
        XCTAssertEqual(session.frameReported("A", frame: frameOfA(in: .fiveColumns), scroll: scroll), [])
        XCTAssertEqual(session.phase, .settling)

        let reported = session.frameReported("A", frame: frameOfA(in: .threeColumns, top: 520), scroll: scroll)
        XCTAssertEqual(reported.first, .cancelTimeout)
        XCTAssertTrue(reported.contains(.scroll(by: 520 - 400)), "the photo is scrolled back under the fingers")
        XCTAssertEqual(Array(reported.suffix(2)), [.draw, .spring])
        XCTAssertEqual(settled(in: session.springEnded())?.tier, .threeColumns)
    }

    /// Lifting right after the crossing, nearer the new tier: the page has
    /// it already, so the pinch only waits for the photo's report.
    func testLiftingRightAfterCrossingWaitsForTheTierThePageHas() {
        var session = begun()
        XCTAssertEqual(layoutTier(in: session.follow(scale: 0.75, at: fingers)), .fiveColumns)
        XCTAssertEqual(session.release(velocity: 0, scroll: scroll), [.startTimeout], "five is nearest and was asked for")
        let reported = session.frameReported("A", frame: frameOfA(in: .fiveColumns), scroll: scroll)
        XCTAssertEqual(reported.last, .spring)
        let end = settled(in: session.springEnded())
        XCTAssertEqual(end?.tier, .fiveColumns)
        XCTAssertEqual(end?.start, .threeColumns)
        XCTAssertNil(end?.anchor, "the photo reported its place: the page need not scroll")
    }

    /// The photo never reports in time (a large library lays out slowly):
    /// the grid rests in the tier the page was asked for, and the page
    /// brings the photo under the fingers itself.
    func testATimeoutSettlesInTheTierThePageWasAskedFor() {
        var session = begun()
        XCTAssertEqual(layoutTier(in: session.follow(scale: 0.75, at: fingers)), .fiveColumns)
        XCTAssertEqual(session.frameReported("A", frame: frameOfA(in: .fiveColumns), scroll: scroll).last, .draw)
        XCTAssertFalse(session.isAwaitingReport)

        // Spreading again past three: the page is asked for three, then the
        // fingers lift quickly, on towards one column.
        _ = session.follow(scale: 1.9, at: fingers)
        let lifted = session.release(velocity: 1, scroll: scroll)
        XCTAssertEqual(lifted.first, .startTimeout)
        XCTAssertEqual(layoutTier(in: lifted), .oneColumn)

        let timedOut = session.timeout()
        XCTAssertEqual(timedOut.first, .resetDrawing)
        let end = settled(in: timedOut)
        XCTAssertEqual(end?.tier, .oneColumn, "never back to the five columns the photo last reported")
        XCTAssertEqual(end?.start, .threeColumns)
        XCTAssertEqual(end?.anchor, "A", "the page scrolls the photo under the fingers")
        if case .settled(_, _, _, let anchorY)? = timedOut.last {
            XCTAssertEqual(anchorY, Double((fingers.y - viewport.minY) / viewport.height), accuracy: 0.0001)
        } else {
            XCTFail("the last effect is not settled")
        }
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(session.timeout(), [], "a second timeout does nothing")
    }

    /// A new pinch begins while the last one springs back, or while it
    /// still waits for the photo: the last one settles in the tier the page
    /// was asked for, at once.
    func testANewPinchDuringTheSpringOrTheWaitSettlesTheLastOne() {
        var springing = begun()
        _ = springing.follow(scale: 0.75, at: fingers)
        _ = springing.frameReported("A", frame: frameOfA(in: .fiveColumns), scroll: scroll)
        _ = springing.release(velocity: 0, scroll: scroll)
        XCTAssertEqual(springing.phase, .springing)
        let interrupted = springing.interrupt()
        XCTAssertEqual(Array(interrupted.prefix(2)), [.cancelTimeout, .resetDrawing])
        XCTAssertEqual(settled(in: interrupted)?.tier, .fiveColumns)
        XCTAssertNil(settled(in: interrupted)?.anchor)
        XCTAssertEqual(springing.springEnded(), [], "the old spring's end changes nothing")
        XCTAssertEqual(springing.begin(tier: .fiveColumns, gridWidth: width, viewport: viewport, at: fingers), [.began, .draw])

        var waiting = begun()
        _ = waiting.follow(scale: 0.75, at: fingers)
        XCTAssertEqual(waiting.release(velocity: 0, scroll: scroll), [.startTimeout])
        let end = settled(in: waiting.interrupt())
        XCTAssertEqual(end?.tier, .fiveColumns, "not the three columns the photo last reported")
        XCTAssertEqual(end?.anchor, "A")
        XCTAssertEqual(waiting.timeout(), [], "the old timeout changes nothing")
    }

    /// The page may lay the grid out and the photo report its place while
    /// `layout` is being carried out, before the effects after it run
    /// (seen on the simulator: the timeout then fired after the spring had
    /// begun). Carried out in order, the report cancels the timeout.
    func testAReportDuringTheLayoutItselfCancelsTheTimeout() {
        var session = begun()
        var timeoutArmed = false
        var springs = 0
        func run(_ effects: [MomentsGridPinchSession.Effect]) {
            for effect in effects {
                switch effect {
                case .startTimeout: timeoutArmed = true
                case .cancelTimeout: timeoutArmed = false
                case .spring: springs += 1
                case .layout(let tier, _, _):
                    // The page lays the grid out and the photo reports at once.
                    run(session.frameReported("A", frame: frameOfA(in: tier), scroll: scroll))
                default: break
                }
            }
        }
        run(session.follow(scale: 0.75, at: fingers))
        XCTAssertFalse(session.isAwaitingReport)
        run(session.release(velocity: 0.1, scroll: scroll))
        XCTAssertEqual(session.phase, .springing, "five is laid out: it springs at once")
        XCTAssertFalse(timeoutArmed)

        session = begun()
        run(session.follow(scale: 0.95, at: fingers))
        run(session.release(velocity: 0, scroll: scroll))
        XCTAssertEqual(session.phase, .springing, "three was laid out again during the layout itself")
        XCTAssertFalse(timeoutArmed, "the timeout armed before the layout was cancelled by the report")
        XCTAssertEqual(springs, 2)
        XCTAssertEqual(settled(in: session.springEnded())?.tier, .threeColumns)
    }

    // MARK: Frames, warming and the spring

    func testImplausibleFramesAreNeverKept() {
        var session = MomentsGridPinchSession()
        _ = session.begin(tier: .threeColumns, gridWidth: width, viewport: viewport, at: fingers)
        let between = CGRect(x: -233, y: 400, width: 118, height: 118)
        XCTAssertEqual(session.frameReported("A", frame: between, scroll: scroll), [])
        XCTAssertNil(session.frames["A"])
        XCTAssertNil(session.anchorID)
        let wide = CGRect(x: 380, y: 400, width: 118, height: 118)
        XCTAssertEqual(session.frameReported("B", frame: wide, scroll: scroll), [])
        XCTAssertTrue(session.frames.isEmpty)
    }

    /// SwiftUI can report the photo once at a place between two layouts
    /// and nothing more: the tiles are asked to report again (twice at
    /// most).
    func testAPlaceBetweenTwoLayoutsAsksThePageAgain() {
        var session = begun()
        _ = session.follow(scale: 0.75, at: fingers)
        XCTAssertEqual(session.release(velocity: 0, scroll: scroll), [.startTimeout])
        let between = CGRect(x: -248, y: 1_788, width: 78, height: 78)
        XCTAssertEqual(session.frameReported("A", frame: between, scroll: scroll), [.remeasure])
        XCTAssertEqual(session.frameReported("A", frame: between, scroll: scroll), [.remeasure])
        XCTAssertEqual(session.frameReported("A", frame: between, scroll: scroll), [], "twice at most")
        XCTAssertEqual(session.frameReported("B", frame: between, scroll: scroll), [], "only the photo under the fingers")
        XCTAssertNotEqual(session.frames["A"], between, "a place between two layouts is never kept")
        XCTAssertEqual(session.frameReported("A", frame: frameOfA(in: .fiveColumns), scroll: scroll).last, .spring)

        // Within the grid's width but far off screen is real: the grid was
        // laid out again at the same scroll offset, and it is scrolled
        // back under the fingers (on the simulator at 4,000 photos,
        // rejecting such places left the grid hundreds of photos away).
        var following = begun()
        _ = following.follow(scale: 0.75, at: fingers)
        let offScreen = frameOfA(in: .fiveColumns, top: -3_583)
        XCTAssertEqual(following.frameReported("A", frame: offScreen, scroll: scroll), [.scroll(by: -2_100), .draw], "as far as the scroll range allows")
        XCTAssertFalse(following.isAwaitingReport)
    }

    func testWithoutThePhotoUnderTheFingersTheGridIsNotLaidOutAgain() {
        var session = MomentsGridPinchSession()
        _ = session.begin(tier: .threeColumns, gridWidth: width, viewport: viewport, at: fingers)
        let closing = session.follow(scale: 0.5, at: fingers)
        XCTAssertNil(layoutTier(in: closing))
        let lifted = session.release(velocity: -2, scroll: scroll)
        XCTAssertEqual(lifted.last, .spring, "nothing to wait for")
        XCTAssertEqual(settled(in: session.springEnded())?.tier, .threeColumns)
    }

    func testWarmingStartsOnceTheFingersCloseAndOnlyThen() {
        var session = begun()
        XCTAssertFalse(session.follow(scale: 1.3, at: fingers).contains(.warm(anchorPhotoID: "A")), "spreading warms nothing")
        XCTAssertTrue(session.follow(scale: 0.99, at: fingers).contains(.warm(anchorPhotoID: "A")))
        XCTAssertFalse(session.follow(scale: 0.98, at: fingers).contains(.warm(anchorPhotoID: "A")), "once a pinch")

        var dense = MomentsGridPinchSession()
        _ = dense.begin(tier: .nineColumns, gridWidth: width, viewport: viewport, at: fingers)
        XCTAssertEqual(dense.follow(scale: 0.8, at: fingers).filter {
            if case .warm = $0 { return true } else { return false }
        }, [], "nothing denser than nine columns")
    }

    func testCorrectionsDuringTheSpringShiftItSoNothingMoves() {
        var session = begun()
        _ = session.release(velocity: 0, scroll: scroll)
        XCTAssertEqual(session.phase, .springing)
        var corrections = 0
        for step in 1...6 {
            let effects = session.frameReported("A", frame: frameOfA(in: .threeColumns, top: 400 + CGFloat(step) * 10), scroll: scroll)
            if !effects.isEmpty {
                corrections += 1
                XCTAssertEqual(effects, [.scroll(by: 10 * Double(step)), .shiftSpring(by: 10 * Double(step))])
            }
        }
        XCTAssertEqual(corrections, MomentsGridPinchSession.maxSpringCorrections)
    }

    func testTheDrawingKeepsTheFocusUnderTheFingers() {
        var session = begun()
        _ = session.follow(scale: 1.4, at: CGPoint(x: 70, y: 470))
        let drawing = session.drawing
        XCTAssertEqual(drawing.scale, 1.4, accuracy: 0.0001)
        XCTAssertEqual(drawing.fingers, CGPoint(x: 70, y: 470))
        XCTAssertEqual(drawing.focus, fingers, "the point laid out under the fingers when they came down")
    }
}
