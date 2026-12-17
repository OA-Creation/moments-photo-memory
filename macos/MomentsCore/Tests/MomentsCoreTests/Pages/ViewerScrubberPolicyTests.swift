import MomentsCore
import XCTest

final class ViewerScrubberPolicyTests: XCTestCase {
    func testApprovedDefaultsShowScrubberForMultiPhotoReadingMode() {
        let decision = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 8, mode: .reading)
        )

        XCTAssertTrue(decision.isVisible)
        XCTAssertTrue(decision.hiddenReasons.isEmpty)
        XCTAssertTrue(decision.allowsInteraction)
        XCTAssertEqual(
            decision.reservedBottomHeight,
            PhotoFilmstripLayout.Metrics.phone.barHeight + ViewerScrubberPolicy.Configuration.approved.spacingAboveMemoryCard,
            accuracy: 0.001
        )
        XCTAssertEqual(decision.reservedBottomHeight, 50, accuracy: 0.001)
    }

    func testHidesForSingleOrZeroPhotos() {
        let zero = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 0)
        )
        XCTAssertFalse(zero.isVisible)
        XCTAssertEqual(zero.hiddenReasons, [.tooFewPhotos])
        XCTAssertEqual(zero.reservedBottomHeight, 0)
        XCTAssertFalse(zero.allowsInteraction)

        let single = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 1)
        )
        XCTAssertFalse(single.isVisible)
        XCTAssertEqual(single.hiddenReasons, [.tooFewPhotos])
        XCTAssertEqual(single.reservedBottomHeight, 0)

        let pair = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 2)
        )
        XCTAssertTrue(pair.isVisible)
    }

    func testHidesInTypingFocusedImmersiveZoomedSheetDismissingAndPanelHiddenStates() {
        let typing = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 5, mode: .typing)
        )
        XCTAssertFalse(typing.isVisible)
        XCTAssertEqual(typing.hiddenReasons, [.typingMode])

        let focused = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 5, mode: .reading, isInputFocused: true)
        )
        XCTAssertFalse(focused.isVisible)
        XCTAssertEqual(focused.hiddenReasons, [.inputFocused])

        let immersive = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 5, isChromeHidden: true)
        )
        XCTAssertFalse(immersive.isVisible)
        XCTAssertEqual(immersive.hiddenReasons, [.immersiveFullscreen])

        let zoomed = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 5, isPhotoZoomed: true)
        )
        XCTAssertFalse(zoomed.isVisible)
        XCTAssertEqual(zoomed.hiddenReasons, [.photoZoomed])

        let sheet = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 5, hasPresentedSheet: true)
        )
        XCTAssertFalse(sheet.isVisible)
        XCTAssertEqual(sheet.hiddenReasons, [.presentedSheet])

        let dismissing = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 5, isDismissing: true)
        )
        XCTAssertFalse(dismissing.isVisible)
        XCTAssertEqual(dismissing.hiddenReasons, [.dismissing])

        let panelHidden = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 5, isPanelShown: false)
        )
        XCTAssertFalse(panelHidden.isVisible)
        XCTAssertEqual(panelHidden.hiddenReasons, [.panelHidden])

        let placeExpanded = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 5, isShowingPlaceDescription: true)
        )
        XCTAssertFalse(placeExpanded.isVisible)
        XCTAssertEqual(placeExpanded.hiddenReasons, [.placeDescriptionExpanded])
    }

    func testVerticalDismissDragKeepsVisibleForFadeByDefaultButDisablesInteraction() {
        let defaultDecision = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 5, isDraggingToDismiss: true)
        )
        XCTAssertTrue(defaultDecision.isVisible)
        XCTAssertFalse(defaultDecision.allowsInteraction)

        var hideOnDragConfig = ViewerScrubberPolicy.Configuration.approved
        hideOnDragConfig.hidesDuringVerticalDismissDrag = true
        let hiddenDecision = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 5, isDraggingToDismiss: true),
            configuration: hideOnDragConfig
        )
        XCTAssertFalse(hiddenDecision.isVisible)
        XCTAssertEqual(hiddenDecision.hiddenReasons, [.verticalDismissDrag])
    }

    func testAggregatesMultipleHideReasonsAndSupportsCheapConfigurationFlips() {
        // Alternative Q2 Option B: auto-hide after 2.0 s of inactivity unless paging or scrubbing.
        let idleConfig = ViewerScrubberPolicy.Configuration(
            presentationMode: .autoHideWhenIdle(idleTimeoutSeconds: 2.0),
            coexistenceStyle: .aboveCollapsedPill,
            hidesWhenPlaceDescriptionExpanded: false
        )

        let activeWhilePaging = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(
                photoCount: 6,
                isShowingPlaceDescription: true,
                isPaging: true,
                secondsSinceLastInteraction: 5.0
            ),
            configuration: idleConfig
        )
        XCTAssertTrue(activeWhilePaging.isVisible)

        let activeWhileScrubbing = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(
                photoCount: 6,
                isScrubbing: true,
                secondsSinceLastInteraction: 5.0
            ),
            configuration: idleConfig
        )
        XCTAssertTrue(activeWhileScrubbing.isVisible)

        let hiddenWhenIdleAndExpanded = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(
                photoCount: 6,
                isMemoryCardExpanded: true,
                secondsSinceLastInteraction: 2.0
            ),
            configuration: idleConfig
        )
        XCTAssertFalse(hiddenWhenIdleAndExpanded.isVisible)
        XCTAssertEqual(hiddenWhenIdleAndExpanded.hiddenReasons, [.expandedMemoryCard, .idleAutoHidden])
    }

    func testBottomOverlayHeightExternalSyncGuardAndVoiceOverStepping() {
        XCTAssertEqual(
            ViewerScrubberPolicy.effectiveBottomOverlayHeight(memoryCardHeight: 112, isScrubberVisible: true),
            162,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ViewerScrubberPolicy.effectiveBottomOverlayHeight(memoryCardHeight: 112, isScrubberVisible: false),
            112,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ViewerScrubberPolicy.effectiveBottomOverlayHeight(memoryCardHeight: .nan, isScrubberVisible: true),
            50,
            accuracy: 0.001
        )

        XCTAssertTrue(ViewerScrubberPolicy.shouldFollowExternalPhotoChange(isScrubbing: false))
        XCTAssertFalse(ViewerScrubberPolicy.shouldFollowExternalPhotoChange(isScrubbing: true))

        XCTAssertNil(ViewerScrubberPolicy.steppedIndex(from: 0, delta: -1, count: 5))
        XCTAssertEqual(ViewerScrubberPolicy.steppedIndex(from: 0, delta: 1, count: 5), 1)
        XCTAssertEqual(ViewerScrubberPolicy.steppedIndex(from: 4, delta: -1, count: 5), 3)
        XCTAssertNil(ViewerScrubberPolicy.steppedIndex(from: 4, delta: 1, count: 5))
        XCTAssertNil(ViewerScrubberPolicy.steppedIndex(from: 0, delta: 1, count: 0))
    }

    func testScrubSessionDisablesHapticsUnderApprovedConfiguration() throws {
        XCTAssertFalse(
            ViewerScrubberPolicy.Configuration.approved.enablesSelectionHaptics,
            "filmstrip scrubbing haptics must stay off by default per docs/design/motion.md 6.7"
        )
        let ids: [String] = ["p0", "p1", "p2", "p3", "p4"]
        var session = ViewerScrubberPolicy.ScrubSession(initialPhotoID: "p1")
        XCTAssertFalse(session.enablesSelectionHaptics)

        // Hitting the already-active photo emits nothing and plays no haptic.
        let same = try XCTUnwrap(session.step(toIndex: 1, in: ids, timestamp: 1.00))
        XCTAssertEqual(same.photoID, "p1")
        XCTAssertFalse(same.shouldEmitSelection)
        XCTAssertFalse(same.shouldPlaySelectionHaptic)

        // Moving across distinct photos emits selection but never triggers haptics under approved config.
        let move1 = try XCTUnwrap(session.step(toIndex: 2, in: ids, timestamp: 1.02))
        XCTAssertEqual(move1.index, 2)
        XCTAssertEqual(move1.photoID, "p2")
        XCTAssertTrue(move1.shouldEmitSelection)
        XCTAssertFalse(move1.shouldPlaySelectionHaptic)
        XCTAssertNil(session.lastHapticTimestamp)

        let move2 = try XCTUnwrap(session.step(toIndex: 99, in: ids, timestamp: 1.20))
        XCTAssertEqual(move2.index, 4, "out-of-range index must clamp safely")
        XCTAssertEqual(move2.photoID, "p4")
        XCTAssertTrue(move2.shouldEmitSelection)
        XCTAssertFalse(move2.shouldPlaySelectionHaptic)
        XCTAssertNil(session.lastHapticTimestamp)

        // Empty list returns nil safely; reset keeps haptics disabled.
        XCTAssertNil(session.step(toIndex: 0, in: [], timestamp: 2.0))
        session.reset(currentPhotoID: "p4")
        let afterReset = try XCTUnwrap(session.step(toIndex: 0, in: ids, timestamp: 2.50))
        XCTAssertTrue(afterReset.shouldEmitSelection)
        XCTAssertFalse(afterReset.shouldPlaySelectionHaptic)
    }

    func testScrubSessionThrottlesHapticsWhenOptedInThroughConfiguration() throws {
        let ids: [String] = ["p0", "p1", "p2", "p3", "p4"]
        var hapticConfig = ViewerScrubberPolicy.Configuration.approved
        hapticConfig.enablesSelectionHaptics = true
        hapticConfig.minimumHapticIntervalSeconds = 0.05
        var session = ViewerScrubberPolicy.ScrubSession(initialPhotoID: "p1", configuration: hapticConfig)
        XCTAssertTrue(session.enablesSelectionHaptics)

        // First move emits selection and plays haptic.
        let move1 = try XCTUnwrap(session.step(toIndex: 2, in: ids, timestamp: 1.02))
        XCTAssertTrue(move1.shouldEmitSelection)
        XCTAssertTrue(move1.shouldPlaySelectionHaptic)

        // Fast move 20 ms later emits selection but suppresses haptic until 50 ms elapsed.
        let move2 = try XCTUnwrap(session.step(toIndex: 3, in: ids, timestamp: 1.04))
        XCTAssertEqual(move2.photoID, "p3")
        XCTAssertTrue(move2.shouldEmitSelection)
        XCTAssertFalse(move2.shouldPlaySelectionHaptic)

        // Move >= 50 ms after the last haptic plays haptic again.
        let move3 = try XCTUnwrap(session.step(toIndex: 4, in: ids, timestamp: 1.075))
        XCTAssertTrue(move3.shouldEmitSelection)
        XCTAssertTrue(move3.shouldPlaySelectionHaptic)

        // Reset clears last haptic timestamp so the next scrub triggers cleanly.
        session.reset(currentPhotoID: "p4")
        XCTAssertNil(session.lastHapticTimestamp)
        let afterReset = try XCTUnwrap(session.step(toIndex: 0, in: ids, timestamp: 1.08))
        XCTAssertTrue(afterReset.shouldEmitSelection)
        XCTAssertTrue(afterReset.shouldPlaySelectionHaptic)
    }
}
