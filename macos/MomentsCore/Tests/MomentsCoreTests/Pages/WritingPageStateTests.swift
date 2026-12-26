import MomentsCore
import XCTest

final class WritingPageStateTests: XCTestCase {
    // MARK: Initial mode

    func testInitialModeOpensCleanReadingByDefaultForUnwrittenPhoto() {
        XCTAssertEqual(
            WritingPageLayout.initialMode(openedMemoryID: nil, hasActiveDraft: false, hasOwnMemory: false),
            .reading
        )
        XCTAssertFalse(
            WritingPageLayout.shouldAutoFocusOnOpen(initialMode: .reading, opensForWriting: false)
        )
    }

    func testInitialModeOpensTypingAndAutoFocusesForExplicitWriteEntry() {
        let mode = WritingPageLayout.initialMode(
            openedMemoryID: nil,
            hasActiveDraft: false,
            hasOwnMemory: false,
            opensForWriting: true
        )
        XCTAssertEqual(mode, .typing)
        XCTAssertTrue(
            WritingPageLayout.shouldAutoFocusOnOpen(initialMode: mode, opensForWriting: true)
        )
    }

    func testInitialModeOpensReadingWhenOwnMemoryExistsEvenFromWriteEntry() {
        XCTAssertEqual(
            WritingPageLayout.initialMode(openedMemoryID: nil, hasActiveDraft: false, hasOwnMemory: true),
            .reading
        )
        let explicitWritten = WritingPageLayout.initialMode(
            openedMemoryID: nil,
            hasActiveDraft: false,
            hasOwnMemory: true,
            opensForWriting: true
        )
        XCTAssertEqual(explicitWritten, .reading)
        XCTAssertFalse(
            WritingPageLayout.shouldAutoFocusOnOpen(initialMode: explicitWritten, opensForWriting: true)
        )
    }

    /// Undo Send on a photo with a memory shows the words in the box again;
    /// merely browsing to it does not.
    func testInitialModeOpensTypingOnAWrittenPhotoWhenUnsentWordsWait() {
        let undone = WritingPageLayout.initialMode(
            openedMemoryID: nil, hasActiveDraft: false, hasOwnMemory: true, opensForWriting: true, hasUnsentWords: true
        )
        XCTAssertEqual(undone, .typing)
        XCTAssertTrue(WritingPageLayout.shouldAutoFocusOnOpen(initialMode: undone, opensForWriting: true))
        XCTAssertEqual(
            WritingPageLayout.initialMode(openedMemoryID: nil, hasActiveDraft: false, hasOwnMemory: true, hasUnsentWords: true),
            .reading
        )
    }

    func testInitialModeResumesTypingWithoutAutoFocusWhenActiveDraftExists() {
        let mode = WritingPageLayout.initialMode(openedMemoryID: nil, hasActiveDraft: true, hasOwnMemory: true)
        XCTAssertEqual(mode, .typing)
        XCTAssertFalse(
            WritingPageLayout.shouldAutoFocusOnOpen(initialMode: mode, opensForWriting: false)
        )
    }

    func testInitialModeOpensReadingWhenOpenedFromMemoryNotification() {
        XCTAssertEqual(
            WritingPageLayout.initialMode(
                openedMemoryID: "demo-memory-D0017-me",
                hasActiveDraft: true,
                hasOwnMemory: false,
                opensForWriting: true
            ),
            .reading
        )
    }

    func testEffectiveOpensForWritingIsConsumedOnceAndNeverRefiresOnReturn() {
        // First open of the initial photo from an explicit write entry honors opensForWriting.
        XCTAssertTrue(
            WritingPageLayout.effectiveOpensForWriting(
                routeOpensForWriting: true,
                isInitialPhoto: true,
                hasConsumedInitialWriteEntry: false
            )
        )
        // Paging to a neighbor photo never treats the neighbor as an explicit write entry.
        XCTAssertFalse(
            WritingPageLayout.effectiveOpensForWriting(
                routeOpensForWriting: true,
                isInitialPhoto: false,
                hasConsumedInitialWriteEntry: true
            )
        )
        // Returning to the initial photo after consuming the initial write entry stays in browse mode.
        XCTAssertFalse(
            WritingPageLayout.effectiveOpensForWriting(
                routeOpensForWriting: true,
                isInitialPhoto: true,
                hasConsumedInitialWriteEntry: true
            )
        )
        // Browse routes never enable opensForWriting.
        XCTAssertFalse(
            WritingPageLayout.effectiveOpensForWriting(
                routeOpensForWriting: false,
                isInitialPhoto: true,
                hasConsumedInitialWriteEntry: false
            )
        )
    }

    // MARK: Ordered memories

    func testOrderedMemoriesPlacesPartnerAboveOwnAndMarksUnsentAndOpened() {
        let stored: [WritingMemoryInput] = [
            WritingMemoryInput(memoryID: "m-me", text: "My note", isOwn: true),
            WritingMemoryInput(memoryID: "m-partner", text: "Partner note", isOwn: false),
        ]

        let items: [WritingMemoryItem] = WritingPageLayout.orderedMemories(
            from: stored,
            ownMemoryText: "My note",
            unsentMemoryIDs: ["m-me"],
            openedMemoryID: "m-me"
        )

        XCTAssertEqual(items.count, 2)
        XCTAssertFalse(items[0].isOwn)
        XCTAssertEqual(items[0].text, "Partner note")
        XCTAssertFalse(items[0].isUnsent)
        XCTAssertFalse(items[0].isOpened)

        XCTAssertTrue(items[1].isOwn)
        XCTAssertEqual(items[1].text, "My note")
        XCTAssertTrue(items[1].isUnsent)
        XCTAssertTrue(items[1].isOpened)
    }

    func testOrderedMemoriesShowsNewlySavedOwnTextBeforeShelfRefreshes() {
        let stored: [WritingMemoryInput] = [
            WritingMemoryInput(memoryID: "m-partner", text: "Partner note", isOwn: false),
        ]

        let items: [WritingMemoryItem] = WritingPageLayout.orderedMemories(
            from: stored,
            ownMemoryText: "Just typed offline.",
            unsentMemoryIDs: [],
            openedMemoryID: nil
        )

        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].text, "Partner note")
        XCTAssertTrue(items[1].isOwn)
        XCTAssertEqual(items[1].text, "Just typed offline.")
        XCTAssertEqual(items[1].memoryID, WritingPageLayout.pendingOwnMemoryID)
    }

    func testOrderedMemoriesDropsBlankEntriesAndClearedOwnText() {
        let stored: [WritingMemoryInput] = [
            WritingMemoryInput(memoryID: "m-partner", text: "   \n ", isOwn: false),
            WritingMemoryInput(memoryID: "m-me", text: "Old text", isOwn: true),
        ]

        let items: [WritingMemoryItem] = WritingPageLayout.orderedMemories(
            from: stored,
            ownMemoryText: "   ",
            unsentMemoryIDs: ["m-me"],
            openedMemoryID: nil
        )

        XCTAssertTrue(items.isEmpty)
    }

    // MARK: Luminance and reveal delay

    func testMeanLuminanceMeasuresBlackWhiteAndEmpty() {
        XCTAssertNil(WritingPageLayout.meanLuminance(rgbaBytes: []))
        XCTAssertNil(WritingPageLayout.meanLuminance(rgbaBytes: [255, 255]))

        let black: Double = WritingPageLayout.meanLuminance(rgbaBytes: [0, 0, 0, 255, 0, 0, 0, 255]) ?? -1
        XCTAssertEqual(black, 0.0, accuracy: 0.0001)
        XCTAssertFalse(PaperPlaneIntro.drawsLight(onPhotoOfBrightness: black))

        let white: Double = WritingPageLayout.meanLuminance(rgbaBytes: [255, 255, 255, 255]) ?? -1
        XCTAssertEqual(white, 1.0, accuracy: 0.0001)
        XCTAssertTrue(PaperPlaneIntro.drawsLight(onPhotoOfBrightness: white))
    }

    func testSharpRevealDelayWaitsUntilEarliest() {
        XCTAssertEqual(WritingPageLayout.sharpRevealDelay(elapsed: 0), 0.18, accuracy: 0.0001)
        XCTAssertEqual(WritingPageLayout.sharpRevealDelay(elapsed: 0.10), 0.08, accuracy: 0.0001)
        XCTAssertEqual(WritingPageLayout.sharpRevealDelay(elapsed: 0.25), 0.0, accuracy: 0.0001)
    }

    // MARK: Pull-down dismiss geometry

    func testDismissDragScaleClampsBetweenOneAndMinimum() {
        XCTAssertEqual(PhotoDismissDrag.scale(for: -50), 1.0, accuracy: 0.0001)
        XCTAssertEqual(PhotoDismissDrag.scale(for: 0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(PhotoDismissDrag.scale(for: 170), 0.85, accuracy: 0.0001)
        XCTAssertEqual(PhotoDismissDrag.scale(for: 340), 0.7, accuracy: 0.0001)
        XCTAssertEqual(PhotoDismissDrag.scale(for: 600), 0.7, accuracy: 0.0001)
    }

    func testDismissDragThresholdAndVelocity() {
        XCTAssertFalse(PhotoDismissDrag.crossedThreshold(for: 109.9))
        XCTAssertTrue(PhotoDismissDrag.crossedThreshold(for: 110.0))

        XCTAssertFalse(PhotoDismissDrag.shouldDismiss(translationY: 0, velocityY: 1200))
        XCTAssertFalse(PhotoDismissDrag.shouldDismiss(translationY: 60, velocityY: 300))
        XCTAssertTrue(PhotoDismissDrag.shouldDismiss(translationY: 110, velocityY: 0))
        XCTAssertTrue(PhotoDismissDrag.shouldDismiss(translationY: 40, velocityY: 650))
    }

    func testDismissDragBackdropOpacity() {
        XCTAssertEqual(PhotoDismissDrag.backdropOpacity(for: 0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(PhotoDismissDrag.backdropOpacity(for: 340), 0.5, accuracy: 0.0001)
        XCTAssertEqual(PhotoDismissDrag.backdropOpacity(for: 700), 0.5, accuracy: 0.0001)
    }

    // MARK: System zoom alignment rect, scroll-to-cell, and interactive dismiss policy

    func testZoomAlignmentRectCentersLandscapePortraitAndSquarePhotos() {
        // 4:3 landscape photo inside 402×874 viewport -> full width, centered vertically.
        let landscape = PhotoZoomTransitionGeometry.alignmentRect(
            viewportWidth: 402,
            viewportHeight: 874,
            aspectRatio: 4.0 / 3.0
        )
        XCTAssertEqual(landscape?.x ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(landscape?.width ?? -1, 402, accuracy: 0.01)
        XCTAssertEqual(landscape?.height ?? -1, 301.5, accuracy: 0.01)
        XCTAssertEqual(landscape?.y ?? -1, 286.25, accuracy: 0.01)

        // Very tall 1:3 panorama inside 402×874 -> full height, centered horizontally.
        let tall = PhotoZoomTransitionGeometry.alignmentRect(
            viewportWidth: 402,
            viewportHeight: 874,
            aspectRatio: 1.0 / 3.0
        )
        XCTAssertEqual(tall?.y ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(tall?.height ?? -1, 874, accuracy: 0.01)
        XCTAssertEqual(tall?.width ?? -1, 874.0 / 3.0, accuracy: 0.01)
        XCTAssertEqual(tall?.x ?? -1, (402 - 874.0 / 3.0) * 0.5, accuracy: 0.01)

        // Fallback aspect ratio used when nil or invalid; non-positive viewport returns nil.
        let fallback = PhotoZoomTransitionGeometry.alignmentRect(
            viewportWidth: 400,
            viewportHeight: 800,
            aspectRatio: nil
        )
        XCTAssertEqual(fallback?.width ?? -1, 400, accuracy: 0.01)
        XCTAssertEqual(fallback?.height ?? -1, 300, accuracy: 0.01)
        XCTAssertNil(PhotoZoomTransitionGeometry.alignmentRect(viewportWidth: 0, viewportHeight: 800, aspectRatio: 1.33))
    }

    func testZoomScrollIntoViewPolicyAndClampedOffset() {
        // Initial tile mostly visible (70%) -> no scroll needed.
        XCTAssertFalse(PhotoZoomTransitionGeometry.shouldScrollSourceCellIntoView(
            cellMinY: 160,
            cellMaxY: 260,
            visibleMinY: 190,
            visibleMaxY: 760,
            isPagedAwayFromInitial: false
        ))
        // Paged-to photo N partially tucked under top bar (70% visible) -> scroll so it lands clearly visible.
        XCTAssertTrue(PhotoZoomTransitionGeometry.shouldScrollSourceCellIntoView(
            cellMinY: 160,
            cellMaxY: 260,
            visibleMinY: 190,
            visibleMaxY: 760,
            isPagedAwayFromInitial: true
        ))
        // Off-screen tile -> always scroll.
        XCTAssertTrue(PhotoZoomTransitionGeometry.shouldScrollSourceCellIntoView(
            cellMinY: 1400,
            cellMaxY: 1530,
            visibleMinY: 140,
            visibleMaxY: 780,
            isPagedAwayFromInitial: false
        ))
        // Fully visible paged-to tile -> no scroll needed.
        XCTAssertFalse(PhotoZoomTransitionGeometry.shouldScrollSourceCellIntoView(
            cellMinY: 300,
            cellMaxY: 430,
            visibleMinY: 140,
            visibleMaxY: 780,
            isPagedAwayFromInitial: true
        ))

        // Centered offset clamps cleanly at top, middle, and bottom.
        XCTAssertEqual(
            PhotoZoomTransitionGeometry.centeredScrollOffsetY(
                cellMidY: 50, viewportHeight: 874, insetTop: 110, insetBottom: 83, contentHeight: 3000
            ),
            -110,
            accuracy: 0.01
        )
        XCTAssertEqual(
            PhotoZoomTransitionGeometry.centeredScrollOffsetY(
                cellMidY: 1500, viewportHeight: 874, insetTop: 110, insetBottom: 83, contentHeight: 3000
            ),
            1500 - (110 + (874 - 110 - 83) * 0.5),
            accuracy: 0.01
        )
        XCTAssertEqual(
            PhotoZoomTransitionGeometry.centeredScrollOffsetY(
                cellMidY: 2950, viewportHeight: 874, insetTop: 110, insetBottom: 83, contentHeight: 3000
            ),
            3000 + 83 - 874,
            accuracy: 0.01
        )

        // Interactive pull-down backdrop fades linearly 1.0 -> 0.0 over 180pt.
        XCTAssertEqual(PhotoZoomTransitionGeometry.interactiveBackdropOpacity(forDragDistance: 0), 1.0, accuracy: 0.001)
        XCTAssertEqual(PhotoZoomTransitionGeometry.interactiveBackdropOpacity(forDragDistance: -20), 1.0, accuracy: 0.001)
        XCTAssertEqual(PhotoZoomTransitionGeometry.interactiveBackdropOpacity(forDragDistance: 90), 0.5, accuracy: 0.001)
        XCTAssertEqual(PhotoZoomTransitionGeometry.interactiveBackdropOpacity(forDragDistance: 180), 0.0, accuracy: 0.001)
        XCTAssertEqual(PhotoZoomTransitionGeometry.interactiveBackdropOpacity(forDragDistance: 260), 0.0, accuracy: 0.001)
    }

    func testZoomDismissPolicyProtectsZoomPinchKeyboardPagingAndAllowsPullDownAndEdgeBack() {
        // Blocked when zoomed, pinching, typing with keyboard, sheet open, or UIKit refuses.
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: false, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: 0, velocityY: 400, isRightToLeft: false, hasMultiplePages: true
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: true, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: 0, velocityY: 400, isRightToLeft: false, hasMultiplePages: true
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: true, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: 0, velocityY: 0, isRightToLeft: false, hasMultiplePages: true
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: true,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: 0, velocityY: 400, isRightToLeft: false, hasMultiplePages: true
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: true, locationX: 200, viewportWidth: 402,
            velocityX: 0, velocityY: 400, isRightToLeft: false, hasMultiplePages: true
        ))

        // Zero translational velocity (UIKit's pinch-to-dismiss gesture) never closes the viewer.
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: 0, velocityY: 0, isRightToLeft: false, hasMultiplePages: true
        ))
        // Downward and diagonal downward pulls dismiss cleanly.
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: 120, velocityY: 300, isRightToLeft: false, hasMultiplePages: true
        ))
        // Upward drag never dismisses.
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: 20, velocityY: -350, isRightToLeft: false, hasMultiplePages: true
        ))
        // Mid-screen horizontal drag belongs to pager when multiple pages exist.
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: 400, velocityY: 20, isRightToLeft: false, hasMultiplePages: true
        ))
        // Leading-edge swipe right (LTR) and trailing-edge swipe left (RTL) dismiss even with multiple pages.
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 8, viewportWidth: 402,
            velocityX: 400, velocityY: 15, isRightToLeft: false, hasMultiplePages: true
        ))
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 394, viewportWidth: 402,
            velocityX: -400, velocityY: 15, isRightToLeft: true, hasMultiplePages: true
        ))

        // Exact `downwardAxisRatio` (0.75) boundary on multi-page diagonal pull-down.
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: 100, velocityY: 74, isRightToLeft: false, hasMultiplePages: true
        ))
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: 100, velocityY: 75, isRightToLeft: false, hasMultiplePages: true
        ))

        // Single-page horizontal swipe: back-direction dismisses, forward-direction does not.
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: 400, velocityY: 0, isRightToLeft: false, hasMultiplePages: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBegin(
            willBegin: true, isZoomed: false, isPinching: false, isEditorFocused: false,
            hasPresentedSheet: false, locationX: 200, viewportWidth: 402,
            velocityX: -400, velocityY: 0, isRightToLeft: false, hasMultiplePages: false
        ))
    }

    // MARK: Autosave debounce & commit-on-leave rules

    func testAutosaveDraftPauseIsWithinOneToTwoSeconds() {
        XCTAssertGreaterThanOrEqual(WritingAutosavePolicy.draftPauseSeconds, 1.0)
        XCTAssertLessThanOrEqual(WritingAutosavePolicy.draftPauseSeconds, 2.0)
        XCTAssertEqual(WritingAutosavePolicy.draftPauseMilliseconds, 1_200)
    }

    func testCommitActionSkipsUnchangedDetectsClearedAndSendsOnlyChangedWords() {
        XCTAssertEqual(WritingCommitAction.resolve(from: "", to: ""), .unchanged)
        XCTAssertEqual(WritingCommitAction.resolve(from: "Harbor walk", to: "  Harbor walk \n "), .unchanged)
        XCTAssertEqual(WritingCommitAction.resolve(from: "Harbor walk", to: "   \n"), .cleared)
        XCTAssertEqual(
            WritingCommitAction.resolve(from: "", to: "  Evening tea by the pier. "),
            .sendToAI(addedWords: "Evening tea by the pier.")
        )
        XCTAssertEqual(
            WritingCommitAction.resolve(from: "Evening tea", to: "Evening tea\nWarm breeze."),
            .sendToAI(addedWords: "Warm breeze.")
        )
        XCTAssertEqual(
            WritingCommitAction.resolve(from: "Old harbor", to: "New lakeside"),
            .sendToAI(addedWords: "New lakeside")
        )
    }

    func testLeaveOutcomeClosesQuietlyWhenUnchangedAndPlaysEffectsOnlyWhenChanged() {
        for (before, after) in [("", ""), ("", "   \n "), ("Harbor walk", "Harbor walk"), ("Harbor walk", "  Harbor walk \n ")] {
            let quiet: WritingLeaveOutcome = WritingLeaveOutcome.resolve(from: before, to: after)
            XCTAssertEqual(quiet.commitAction, .unchanged)
            XCTAssertFalse(quiet.shouldSave)
            XCTAssertFalse(quiet.shouldRequestAI)
            XCTAssertFalse(quiet.shouldPlayPaperPlaneAndHaptic)
            XCTAssertFalse(quiet.shouldShowStatusMark)
        }

        let cleared: WritingLeaveOutcome = WritingLeaveOutcome.resolve(from: "Harbor walk", to: "  ")
        XCTAssertEqual(cleared.commitAction, .cleared)
        XCTAssertTrue(cleared.shouldSave)
        XCTAssertFalse(cleared.shouldRequestAI)
        XCTAssertFalse(cleared.shouldPlayPaperPlaneAndHaptic)
        XCTAssertFalse(cleared.shouldShowStatusMark)

        let changed: WritingLeaveOutcome = WritingLeaveOutcome.resolve(from: "Harbor walk", to: "Harbor walk at dusk.")
        XCTAssertEqual(changed.commitAction, .sendToAI(addedWords: "at dusk."))
        XCTAssertTrue(changed.shouldSave)
        XCTAssertTrue(changed.shouldRequestAI)
        XCTAssertTrue(changed.shouldPlayPaperPlaneAndHaptic)
        XCTAssertTrue(changed.shouldShowStatusMark)
    }

    func testDraftSavedCounterOnlyTriggersForSamePhoto() {
        // S1: Swiping from a 0-count photo to another photo with a prior draft count must NOT trigger Draft saved.
        XCTAssertFalse(
            WritingAutosavePolicy.didSaveDraftForSamePhoto(
                previousPhotoID: "photo-a",
                previousCount: 0,
                currentPhotoID: "photo-b",
                currentCount: 2
            )
        )
        XCTAssertFalse(
            WritingAutosavePolicy.didSaveDraftForSamePhoto(
                previousPhotoID: "photo-a",
                previousCount: 2,
                currentPhotoID: "photo-a",
                currentCount: 2
            )
        )
        XCTAssertTrue(
            WritingAutosavePolicy.didSaveDraftForSamePhoto(
                previousPhotoID: "photo-a",
                previousCount: 0,
                currentPhotoID: "photo-a",
                currentCount: 1
            )
        )
    }

    func testSentFeedbackPolicySuppressesPaperPlaneOnDismissAndSubsequentFocusLoss() {
        // B3: Tapping Back or pulling down while keyboard is up commits with settleToReading == false,
        // advancing lastFinishedCount without playing the paper plane or haptic.
        let dismissTransition = WritingSentFeedbackPolicy.resolve(
            lastFinishedCount: 0,
            finishedNow: 1,
            settleToReading: false,
            hasOwnMemory: true
        )
        XCTAssertTrue(dismissTransition.didCommitChangedText)
        XCTAssertEqual(dismissTransition.nextLastFinishedCount, 1)
        XCTAssertFalse(dismissTransition.shouldPlayPaperPlaneAndHaptic)

        // When dismiss() resigns keyboard focus immediately afterwards, lastFinishedCount already matches
        // finishedNow, so no ghost paper plane or haptic fires during exit.
        let focusLossDuringDismiss = WritingSentFeedbackPolicy.resolve(
            lastFinishedCount: dismissTransition.nextLastFinishedCount,
            finishedNow: 1,
            settleToReading: true,
            hasOwnMemory: true
        )
        XCTAssertFalse(focusLossDuringDismiss.didCommitChangedText)
        XCTAssertEqual(focusLossDuringDismiss.nextLastFinishedCount, 1)
        XCTAssertFalse(focusLossDuringDismiss.shouldPlayPaperPlaneAndHaptic)

        // Settling into reading mode on changed non-empty text plays paper plane and haptic once.
        let normalSettle = WritingSentFeedbackPolicy.resolve(
            lastFinishedCount: 1,
            finishedNow: 2,
            settleToReading: true,
            hasOwnMemory: true
        )
        XCTAssertTrue(normalSettle.didCommitChangedText)
        XCTAssertEqual(normalSettle.nextLastFinishedCount, 2)
        XCTAssertTrue(normalSettle.shouldPlayPaperPlaneAndHaptic)
    }

    /// The numbers of a pull at 80 points a second, as the simulator reported
    /// them: a real pull down whose translation was still under one point.
    func testAVerySlowPullDownClosesInsteadOfPaging() {
        XCTAssertTrue(beginsClosing(translation: (0, 0.67), velocity: (0, 60)))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginPaging(translationX: 0, translationY: 0.67, velocityX: 0, velocityY: 60))
        // No velocity reported: the translation decides, however small.
        XCTAssertTrue(beginsClosing(translation: (0, 0.3), velocity: (0, 0)))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginPaging(translationX: 0, translationY: 0.3, velocityX: 0, velocityY: 0))
    }

    func testADragAwayFromTheEdgeEitherClosesOrPagesNeverBoth() {
        let drags: [(x: Double, y: Double, closes: Bool, pages: Bool)] = [
            (0, 60, true, false),
            (80, 60, true, false),
            (81, 60, false, true),
            (-181, 0, false, true),
            (40, -10, false, true),
            (0, -60, false, false),
        ]
        for drag in drags {
            let closes: Bool = beginsClosing(translation: (0, 0), velocity: (drag.x, drag.y))
            let pages: Bool = PhotoZoomDismissPolicy.shouldBeginPaging(
                translationX: 0, translationY: 0, velocityX: drag.x, velocityY: drag.y
            )
            XCTAssertEqual(closes, drag.closes, "\(drag)")
            XCTAssertEqual(pages, drag.pages, "\(drag)")
        }
    }

    private func beginsClosing(translation: (x: Double, y: Double), velocity: (x: Double, y: Double)) -> Bool {
        PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: translation.x, translationY: translation.y,
            velocityX: velocity.x, velocityY: velocity.y, isRightToLeft: false
        )
    }

    func testFallbackPanPolicyBlocksMultiTouchPinchZoomKeyboardSheetAndAllowsDownwardPull() {
        // Multi-touch, zero-touch, active touch-counter multi-touch, pinching, zoomed,
        // keyboard focus, and modal sheets all block fallback pull-down dismissal.
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 0, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: 0, translationY: 32, isRightToLeft: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 2, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: 0, translationY: 32, isRightToLeft: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: true, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: 0, translationY: 32, isRightToLeft: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: true,
            isEditorFocused: false, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: 0, translationY: 32, isRightToLeft: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: true, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: 0, translationY: 32, isRightToLeft: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: true, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: 0, translationY: 32, isRightToLeft: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: true, startX: 200, viewportWidth: 402,
            translationX: 0, translationY: 32, isRightToLeft: false
        ))

        // Leading-edge horizontal back swipes (LTR & RTL), horizontal paging, upward drags,
        // and near-zero translations never start fallback pull-down dismissal.
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 8, viewportWidth: 402,
            translationX: 24, translationY: 4, isRightToLeft: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 394, viewportWidth: 402,
            translationX: -24, translationY: 4, isRightToLeft: true
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: 40, translationY: 4, isRightToLeft: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: 0, translationY: -32, isRightToLeft: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: 0, translationY: 0, isRightToLeft: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: .nan, viewportWidth: 402,
            translationX: 0, translationY: 32, isRightToLeft: false
        ))

        // Single-finger downward and diagonal downward pulls begin cleanly.
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: 0, translationY: 24, isRightToLeft: false
        ))
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: false, hasPresentedSheet: false, startX: 200, viewportWidth: 402,
            translationX: 16, translationY: 20, isRightToLeft: false
        ))
    }

    func testFallbackPanPolicyBlocksKeyboardOnlyWhenRouteRequiresIt() {
        // Moments modal route (`blocksWhenEditorFocused == true`): keyboard focus blocks
        // both starting and continuing a fallback pull-down dismiss.
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: true, blocksWhenEditorFocused: true, hasPresentedSheet: false,
            startX: 200, viewportWidth: 402, translationX: 0, translationY: 32, isRightToLeft: false
        ))
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBlockFallbackPan(
            hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: true, blocksWhenEditorFocused: true, hasPresentedSheet: false
        ))

        // NavigationStack route (`blocksWhenEditorFocused == false`): pulling down while
        // typing stays allowed so WritingPage auto-saves and dismisses, while pinch,
        // multi-touch, zoom, and modal sheets remain blocked.
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: true, blocksWhenEditorFocused: false, hasPresentedSheet: false,
            startX: 200, viewportWidth: 402, translationX: 0, translationY: 32, isRightToLeft: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBlockFallbackPan(
            hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: true, blocksWhenEditorFocused: false, hasPresentedSheet: false
        ))
        XCTAssertFalse(PhotoZoomDismissPolicy.shouldBeginFallbackPan(
            touchCount: 1, hasMultipleTouches: false, isZoomed: false, isPinching: true,
            isEditorFocused: true, blocksWhenEditorFocused: false, hasPresentedSheet: false,
            startX: 200, viewportWidth: 402, translationX: 0, translationY: 32, isRightToLeft: false
        ))
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBlockFallbackPan(
            hasMultipleTouches: false, isZoomed: true, isPinching: false,
            isEditorFocused: true, blocksWhenEditorFocused: false, hasPresentedSheet: false
        ))
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBlockFallbackPan(
            hasMultipleTouches: true, isZoomed: false, isPinching: false,
            isEditorFocused: true, blocksWhenEditorFocused: false, hasPresentedSheet: false
        ))
        XCTAssertTrue(PhotoZoomDismissPolicy.shouldBlockFallbackPan(
            hasMultipleTouches: false, isZoomed: false, isPinching: false,
            isEditorFocused: true, blocksWhenEditorFocused: false, hasPresentedSheet: true
        ))
    }
}
