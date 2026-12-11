import MomentsCore
import XCTest

final class WritingComposerMetricsM2Tests: XCTestCase {
    func testClaudeCapsuleLineLimitsAndInitialAutoFocusPolicy() {
        XCTAssertEqual(WritingComposerMetrics.initialLineLimit, 1)
        XCTAssertEqual(WritingComposerMetrics.maximumLineLimit, 6)
        XCTAssertEqual(WritingComposerMetrics.lineLimitRange, 1...6)
        XCTAssertFalse(
            WritingComposerMetrics.autoFocusOnInitialOpen,
            "initial open keeps keyboard closed for 120Hz push and >90% unobstructed photo"
        )
    }

    func testKeyboardDismissSwipeThresholdsIgnoreUpwardAndNonFiniteDrags() {
        XCTAssertFalse(WritingComposerMetrics.shouldDismissKeyboard(translationY: -40, velocityY: -600))
        XCTAssertFalse(WritingComposerMetrics.shouldDismissKeyboard(translationY: 0, velocityY: 800))
        XCTAssertFalse(WritingComposerMetrics.shouldDismissKeyboard(translationY: 12, velocityY: 120))
        XCTAssertFalse(WritingComposerMetrics.shouldDismissKeyboard(translationY: .nan, velocityY: .infinity))

        XCTAssertTrue(WritingComposerMetrics.shouldDismissKeyboard(translationY: 24, velocityY: 0))
        XCTAssertTrue(WritingComposerMetrics.shouldDismissKeyboard(translationY: 36, velocityY: 50))
        XCTAssertTrue(WritingComposerMetrics.shouldDismissKeyboard(translationY: 8, velocityY: 450))
    }

    func testFixedMediaViewportAndQuantizedLongEdgeRemainInvariant() {
        let viewport = WritingComposerMetrics.mediaViewportDimensions(screenWidth: 393, screenHeight: 852)
        XCTAssertEqual(viewport.width, 393, accuracy: 0.001)
        XCTAssertEqual(viewport.height, 852, accuracy: 0.001)

        let zeroed = WritingComposerMetrics.mediaViewportDimensions(screenWidth: .nan, screenHeight: -20)
        XCTAssertEqual(zeroed.width, 0)
        XCTAssertEqual(zeroed.height, 0)

        let longEdge = TextureSizeBucket.phoneFullScreenLongEdge(
            screenWidthPoints: viewport.width,
            screenHeightPoints: viewport.height,
            scale: 3
        )
        XCTAssertEqual(longEdge, 2048)
    }

    func testReadingOverlayCapStaysCompactNormallyAndExpandsSafelyBelowTopBar() {
        let screenHeight: Double = 852
        let normalCap = WritingComposerMetrics.readingOverlayMaxHeight(
            screenHeight: screenHeight,
            isShowingPlaceDescription: false,
            isAccessibilitySize: false
        )
        XCTAssertEqual(normalCap, screenHeight * 0.42, accuracy: 0.5)

        let expandedCap = WritingComposerMetrics.readingOverlayMaxHeight(
            screenHeight: screenHeight,
            isShowingPlaceDescription: true,
            isAccessibilitySize: false
        )
        XCTAssertGreaterThan(expandedCap, normalCap)
        XCTAssertLessThanOrEqual(expandedCap, screenHeight - WritingComposerMetrics.topBarClearance)

        let axCap = WritingComposerMetrics.readingOverlayMaxHeight(
            screenHeight: screenHeight,
            isShowingPlaceDescription: false,
            isAccessibilitySize: true
        )
        XCTAssertGreaterThan(axCap, normalCap)
        XCTAssertLessThanOrEqual(axCap, screenHeight - WritingComposerMetrics.topBarClearance)
        XCTAssertEqual(
            WritingComposerMetrics.readingOverlayMaxHeight(
                screenHeight: 0,
                isShowingPlaceDescription: false,
                isAccessibilitySize: false
            ),
            0
        )
    }

    func testNeighborPrefetchIDsPrioritizeNextThenPreviousWithoutDuplicates() {
        let ids = ["p0", "p1", "p2", "p3", "p4"]
        XCTAssertEqual(WritingComposerMetrics.neighborPrefetchIDs(around: "p2", in: ids, radius: 1), ["p3", "p1"])
        XCTAssertEqual(WritingComposerMetrics.neighborPrefetchIDs(around: "p2", in: ids, radius: 2), ["p3", "p1", "p4", "p0"])
        XCTAssertEqual(WritingComposerMetrics.neighborPrefetchIDs(around: "p0", in: ids, radius: 1), ["p1"])
        XCTAssertEqual(WritingComposerMetrics.neighborPrefetchIDs(around: "p4", in: ids, radius: 1), ["p3"])
        XCTAssertEqual(WritingComposerMetrics.neighborPrefetchIDs(around: "missing", in: ids, radius: 1), [])
        XCTAssertEqual(WritingComposerMetrics.neighborPrefetchIDs(around: "p2", in: ids, radius: 0), [])
    }
}
