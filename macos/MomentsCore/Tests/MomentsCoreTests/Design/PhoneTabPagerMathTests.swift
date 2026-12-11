import MomentsCore
import XCTest

final class PhoneTabPagerMathTests: XCTestCase {
    func testNormalizedProgressLTRAndOverscrollClamping() {
        let width = 393.0
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: 0, pageWidth: width, pageCount: 3, isRightToLeft: false),
            0.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: width * 0.5, pageWidth: width, pageCount: 3, isRightToLeft: false),
            0.5,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: width, pageWidth: width, pageCount: 3, isRightToLeft: false),
            1.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: width * 1.5, pageWidth: width, pageCount: 3, isRightToLeft: false),
            1.5,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: width * 2.0, pageWidth: width, pageCount: 3, isRightToLeft: false),
            2.0,
            accuracy: 0.0001
        )
        // Rubber-band overscroll clamps cleanly to [0, 2].
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: -48, pageWidth: width, pageCount: 3, isRightToLeft: false),
            0.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: width * 2.0 + 64, pageWidth: width, pageCount: 3, isRightToLeft: false),
            2.0,
            accuracy: 0.0001
        )
    }

    func testNormalizedProgressRTLInvertsRawContentOffset() {
        let width = 393.0
        // In RTL, page 0 (Recent) is rightmost at offset = 2 * width, page 2 (Moments) is at 0.
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: width * 2.0, pageWidth: width, pageCount: 3, isRightToLeft: true),
            0.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: width * 1.5, pageWidth: width, pageCount: 3, isRightToLeft: true),
            0.5,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: width, pageWidth: width, pageCount: 3, isRightToLeft: true),
            1.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: 0, pageWidth: width, pageCount: 3, isRightToLeft: true),
            2.0,
            accuracy: 0.0001
        )
    }

    func testNormalizedProgressGuardsInvalidDimensionsAndNonFiniteValues() {
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: 100, pageWidth: 0, pageCount: 3, isRightToLeft: false),
            0.0
        )
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: .nan, pageWidth: 393, pageCount: 3, isRightToLeft: false),
            0.0
        )
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: .infinity, pageWidth: 393, pageCount: 3, isRightToLeft: false),
            0.0
        )
        XCTAssertEqual(
            PhoneTabPagerMath.normalizedProgress(contentOffsetX: 100, pageWidth: 393, pageCount: 1, isRightToLeft: false),
            0.0
        )
    }

    func testPillOffsetXFollowsContinuousProgressInLTRAndRTL() {
        let slotWidth = 114.0
        XCTAssertEqual(PhoneTabPagerMath.pillOffsetX(progress: 0.0, slotWidth: slotWidth, pageCount: 3, isRightToLeft: false), 0.0, accuracy: 0.001)
        XCTAssertEqual(PhoneTabPagerMath.pillOffsetX(progress: 0.5, slotWidth: slotWidth, pageCount: 3, isRightToLeft: false), 57.0, accuracy: 0.001)
        XCTAssertEqual(PhoneTabPagerMath.pillOffsetX(progress: 1.0, slotWidth: slotWidth, pageCount: 3, isRightToLeft: false), 114.0, accuracy: 0.001)
        XCTAssertEqual(PhoneTabPagerMath.pillOffsetX(progress: 2.0, slotWidth: slotWidth, pageCount: 3, isRightToLeft: false), 228.0, accuracy: 0.001)

        // RTL translates leftward (negative X) from leading-anchored right edge.
        XCTAssertEqual(PhoneTabPagerMath.pillOffsetX(progress: 0.0, slotWidth: slotWidth, pageCount: 3, isRightToLeft: true), 0.0, accuracy: 0.001)
        XCTAssertEqual(PhoneTabPagerMath.pillOffsetX(progress: 0.5, slotWidth: slotWidth, pageCount: 3, isRightToLeft: true), -57.0, accuracy: 0.001)
        XCTAssertEqual(PhoneTabPagerMath.pillOffsetX(progress: 2.0, slotWidth: slotWidth, pageCount: 3, isRightToLeft: true), -228.0, accuracy: 0.001)
    }

    func testActiveWeightInterpolatesSmoothlyAcrossAdjacentTabs() {
        // At progress = 0.0 (Recent)
        XCTAssertEqual(PhoneTabPagerMath.activeWeight(forTabIndex: 0, progress: 0.0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(PhoneTabPagerMath.activeWeight(forTabIndex: 1, progress: 0.0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(PhoneTabPagerMath.activeWeight(forTabIndex: 2, progress: 0.0), 0.0, accuracy: 0.0001)

        // Mid-swipe at progress = 0.5 (halfway between Recent and Chapters)
        XCTAssertEqual(PhoneTabPagerMath.activeWeight(forTabIndex: 0, progress: 0.5), 0.5, accuracy: 0.0001)
        XCTAssertEqual(PhoneTabPagerMath.activeWeight(forTabIndex: 1, progress: 0.5), 0.5, accuracy: 0.0001)
        XCTAssertEqual(PhoneTabPagerMath.activeWeight(forTabIndex: 2, progress: 0.5), 0.0, accuracy: 0.0001)

        // Quarter-way between Chapters and Moments (progress = 1.25)
        XCTAssertEqual(PhoneTabPagerMath.activeWeight(forTabIndex: 1, progress: 1.25), 0.75, accuracy: 0.0001)
        XCTAssertEqual(PhoneTabPagerMath.activeWeight(forTabIndex: 2, progress: 1.25), 0.25, accuracy: 0.0001)
    }

    func testNearestTabIndexAndEpsilonFilter() {
        XCTAssertEqual(PhoneTabPagerMath.nearestTabIndex(forProgress: 0.49, pageCount: 3), 0)
        XCTAssertEqual(PhoneTabPagerMath.nearestTabIndex(forProgress: 0.51, pageCount: 3), 1)
        XCTAssertEqual(PhoneTabPagerMath.nearestTabIndex(forProgress: 1.51, pageCount: 3), 2)
        XCTAssertEqual(PhoneTabPagerMath.nearestTabIndex(forProgress: 99, pageCount: 3), 2)
        XCTAssertEqual(PhoneTabPagerMath.nearestTabIndex(forProgress: -5, pageCount: 3), 0)

        XCTAssertFalse(PhoneTabPagerMath.shouldCommitProgressUpdate(current: 1.0, candidate: 1.0001))
        XCTAssertTrue(PhoneTabPagerMath.shouldCommitProgressUpdate(current: 1.0, candidate: 1.001))
        XCTAssertFalse(PhoneTabPagerMath.shouldCommitProgressUpdate(current: 1.0, candidate: .nan))
    }

    func testTabBarScrollStateCollapsesOnDownwardScrollAndExpandsMidListOnUpwardScroll() {
        var state = PhoneTabBarScrollState()
        XCTAssertFalse(state.isCollapsed)

        // Resting at top (<= 12pt) or top rubber-band stays expanded.
        XCTAssertFalse(state.update(scrollOffsetY: -24))
        XCTAssertFalse(state.update(scrollOffsetY: 0))
        XCTAssertFalse(state.update(scrollOffsetY: 12))
        XCTAssertFalse(state.isCollapsed)

        // Small downward scroll (<= 20pt from top threshold) stays expanded.
        XCTAssertFalse(state.update(scrollOffsetY: 28))
        XCTAssertFalse(state.isCollapsed)

        // Crossing > 20pt downward scroll collapses into bottom-left orb.
        XCTAssertTrue(state.update(scrollOffsetY: 36))
        XCTAssertTrue(state.isCollapsed)

        // Continuing downward deep into the list stays collapsed.
        XCTAssertFalse(state.update(scrollOffsetY: 420))
        XCTAssertTrue(state.isCollapsed)

        // Small upward wiggle (<= 16pt) does not jitter open.
        XCTAssertFalse(state.update(scrollOffsetY: 408))
        XCTAssertTrue(state.isCollapsed)

        // Upward scroll > 16pt anywhere mid-list (still far from top at 398pt!) expands immediately.
        XCTAssertTrue(state.update(scrollOffsetY: 398))
        XCTAssertFalse(state.isCollapsed)

        // Scrolling back down > 20pt from mid-list re-collapses cleanly.
        XCTAssertFalse(state.update(scrollOffsetY: 410))
        XCTAssertTrue(state.update(scrollOffsetY: 430))
        XCTAssertTrue(state.isCollapsed)

        // Tapping orb expands immediately and stays expanded until > 20pt further downward scroll.
        XCTAssertTrue(state.expand())
        XCTAssertFalse(state.isCollapsed)
        XCTAssertFalse(state.update(scrollOffsetY: 445))
        XCTAssertFalse(state.isCollapsed)
        XCTAssertTrue(state.update(scrollOffsetY: 455))
        XCTAssertTrue(state.isCollapsed)

        // Reaching top always expands.
        XCTAssertTrue(state.update(scrollOffsetY: 8))
        XCTAssertFalse(state.isCollapsed)

        // Switching tabs resets to expanded.
        _ = state.update(scrollOffsetY: 50)
        XCTAssertTrue(state.isCollapsed)
        state.resetForTabSwitch(initialOffsetY: 200)
        XCTAssertFalse(state.isCollapsed)
    }
}
