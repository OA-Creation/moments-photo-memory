import MomentsCore
import XCTest

final class WritingComposerMetricsM2Tests: XCTestCase {
    func testClaudeCapsuleLineLimitsAndInitialAutoFocusPolicy() {
        XCTAssertEqual(WritingComposerMetrics.initialLineLimit, 1)
        XCTAssertEqual(WritingComposerMetrics.maximumLineLimit, 9)
        XCTAssertEqual(WritingComposerMetrics.lineLimitRange, 1...9)
        XCTAssertFalse(
            WritingComposerMetrics.autoFocusOnInitialOpen,
            "initial open keeps keyboard closed for 120Hz push and >90% unobstructed photo"
        )
    }

    func testTypingPhotoVerticalOffsetGlidesFullWidthPhotosUnderTopBarWithoutSlidingPortraitsDown() {
        let windowW = 393.0
        let windowH = 852.0
        let topClearance = 119.0 // safeTop 59 + control 44 + 16

        // 4:3 landscape photo: fittedH = 294.75, restingTopY = 278.625 -> glides up to y = 119 (-159.625)
        let landscapeOffset = WritingComposerMetrics.typingPhotoVerticalOffset(
            windowWidth: windowW,
            windowHeight: windowH,
            imageAspectRatio: 4.0 / 3.0,
            topClearance: topClearance
        )
        XCTAssertEqual(landscapeOffset, -159.625, accuracy: 0.01)

        // Nil aspect ratio falls back to 4:3
        let fallbackOffset = WritingComposerMetrics.typingPhotoVerticalOffset(
            windowWidth: windowW,
            windowHeight: windowH,
            imageAspectRatio: nil,
            topClearance: topClearance
        )
        XCTAssertEqual(fallbackOffset, landscapeOffset, accuracy: 0.001)

        // 3:4 portrait photo: fittedH = 524, restingTopY = 164 -> glides up by -45pt
        let portrait34Offset = WritingComposerMetrics.typingPhotoVerticalOffset(
            windowWidth: windowW,
            windowHeight: windowH,
            imageAspectRatio: 3.0 / 4.0,
            topClearance: topClearance
        )
        XCTAssertEqual(portrait34Offset, -45.0, accuracy: 0.01)

        // 9:16 tall portrait photo: fittedH = 698.67, restingTopY = 76.67 < 119 -> stays at 0 (never slides down)
        let tallPortraitOffset = WritingComposerMetrics.typingPhotoVerticalOffset(
            windowWidth: windowW,
            windowHeight: windowH,
            imageAspectRatio: 9.0 / 16.0,
            topClearance: topClearance
        )
        XCTAssertEqual(tallPortraitOffset, 0.0, accuracy: 0.001)

        // Invalid inputs return 0 cleanly
        XCTAssertEqual(
            WritingComposerMetrics.typingPhotoVerticalOffset(
                windowWidth: .nan,
                windowHeight: windowH,
                imageAspectRatio: 4.0 / 3.0,
                topClearance: topClearance
            ),
            0.0
        )
        XCTAssertEqual(
            WritingComposerMetrics.typingPhotoVerticalOffset(
                windowWidth: 0,
                windowHeight: windowH,
                imageAspectRatio: 4.0 / 3.0,
                topClearance: topClearance
            ),
            0.0
        )
    }

    func testTypingOverlayMaxHeightRespectsTopClearanceAndMinimumFloor() {
        XCTAssertEqual(
            WritingComposerMetrics.typingOverlayMaxHeight(availableAboveKeyboard: 516, topClearance: 119),
            397,
            accuracy: 0.01
        )
        XCTAssertEqual(
            WritingComposerMetrics.typingOverlayMaxHeight(availableAboveKeyboard: 200, topClearance: 119),
            140,
            accuracy: 0.01
        )
        XCTAssertEqual(
            WritingComposerMetrics.typingOverlayMaxHeight(availableAboveKeyboard: .nan, topClearance: 119),
            140,
            accuracy: 0.01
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

    func testReadingPhotoVerticalOffsetCentersInVisibleSafeBandAndClampsToTopClearance() {
        let windowW = 402.0
        let windowH = 874.0
        let topClearance = 122.0 // safeTop 62 + control 44 + 16
        let bottomOverlay = 250.0

        // Visible band [122, 624] -> visible center = 373 vs resting center 437 -> -64pt
        let squareOffset = WritingComposerMetrics.readingPhotoVerticalOffset(
            windowWidth: windowW,
            windowHeight: windowH,
            imageAspectRatio: 1.0,
            topClearance: topClearance,
            bottomOverlayHeight: bottomOverlay
        )
        XCTAssertEqual(squareOffset, -64.0, accuracy: 0.01)

        // 4:3 landscape photo also centers cleanly at -64pt
        let landscapeOffset = WritingComposerMetrics.readingPhotoVerticalOffset(
            windowWidth: windowW,
            windowHeight: windowH,
            imageAspectRatio: 4.0 / 3.0,
            topClearance: topClearance,
            bottomOverlayHeight: bottomOverlay
        )
        XCTAssertEqual(landscapeOffset, -64.0, accuracy: 0.01)

        // 3:4 portrait photo: fittedH = 536, restingTopY = 169 -> clamped so top sits at topClearance (-47pt)
        let portrait34Offset = WritingComposerMetrics.readingPhotoVerticalOffset(
            windowWidth: windowW,
            windowHeight: windowH,
            imageAspectRatio: 3.0 / 4.0,
            topClearance: topClearance,
            bottomOverlayHeight: bottomOverlay
        )
        XCTAssertEqual(portrait34Offset, -47.0, accuracy: 0.01)

        // 9:16 tall portrait photo: restingTopY = 79.7 < 122 -> stays at 0 (never pushed down)
        let tallPortraitOffset = WritingComposerMetrics.readingPhotoVerticalOffset(
            windowWidth: windowW,
            windowHeight: windowH,
            imageAspectRatio: 9.0 / 16.0,
            topClearance: topClearance,
            bottomOverlayHeight: bottomOverlay
        )
        XCTAssertEqual(tallPortraitOffset, 0.0, accuracy: 0.001)

        // Zero or invalid bottom overlay returns 0 cleanly
        XCTAssertEqual(
            WritingComposerMetrics.readingPhotoVerticalOffset(
                windowWidth: windowW,
                windowHeight: windowH,
                imageAspectRatio: 1.0,
                topClearance: topClearance,
                bottomOverlayHeight: 0
            ),
            0.0
        )
    }

    func testTopBarOverlapsPhotoDetectsTallPortraitsAndRespectsPhotoOffset() {
        let windowW = 402.0
        let windowH = 874.0
        let topBarBottomY = 114.0 // safeTop 62 + 8 + control 44

        // Landscape & square resting/safe-centered stay below the top bar
        XCTAssertFalse(WritingComposerMetrics.topBarOverlapsPhoto(
            windowWidth: windowW,
            windowHeight: windowH,
            imageAspectRatio: 4.0 / 3.0,
            photoOffsetY: -64,
            topBarBottomY: topBarBottomY
        ))
        XCTAssertFalse(WritingComposerMetrics.topBarOverlapsPhoto(
            windowWidth: windowW,
            windowHeight: windowH,
            imageAspectRatio: 1.0,
            photoOffsetY: -64,
            topBarBottomY: topBarBottomY
        ))

        // Tall 9:16 portrait extends behind the top bar -> uses .onPhoto contrast glass
        XCTAssertTrue(WritingComposerMetrics.topBarOverlapsPhoto(
            windowWidth: windowW,
            windowHeight: windowH,
            imageAspectRatio: 9.0 / 16.0,
            photoOffsetY: 0,
            topBarBottomY: topBarBottomY
        ))

        // Invalid dimensions return false cleanly
        XCTAssertFalse(WritingComposerMetrics.topBarOverlapsPhoto(
            windowWidth: 0,
            windowHeight: windowH,
            imageAspectRatio: 9.0 / 16.0,
            photoOffsetY: 0,
            topBarBottomY: topBarBottomY
        ))
    }

    func testTypingAndDeletingAtTheEndIsToldFromACorrectionFurtherUp() {
        XCTAssertTrue(WritingComposerMetrics.changedAtTheEnd(from: "", to: "B"))
        XCTAssertTrue(WritingComposerMetrics.changedAtTheEnd(from: "By the sea", to: "By the sea\n"))
        XCTAssertTrue(WritingComposerMetrics.changedAtTheEnd(from: "By the sea", to: "By the"))
        XCTAssertTrue(WritingComposerMetrics.changedAtTheEnd(from: "海边 ni", to: "海边你"))
        XCTAssertFalse(WritingComposerMetrics.changedAtTheEnd(from: "By the sea", to: "Down by the sea"))
        XCTAssertFalse(WritingComposerMetrics.changedAtTheEnd(from: "By the big sea", to: "By the sea"))
    }
}
