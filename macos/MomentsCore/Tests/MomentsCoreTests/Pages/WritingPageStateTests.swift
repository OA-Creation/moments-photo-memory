import MomentsCore
import XCTest

final class WritingPageStateTests: XCTestCase {
    // MARK: Initial mode

    func testInitialModeOpensTypingWhenUnwrittenAndNoLink() {
        XCTAssertEqual(
            WritingPageLayout.initialMode(openedMemoryID: nil, hasActiveDraft: false, hasOwnMemory: false),
            .typing
        )
    }

    func testInitialModeOpensReadingWhenOwnMemoryExists() {
        XCTAssertEqual(
            WritingPageLayout.initialMode(openedMemoryID: nil, hasActiveDraft: false, hasOwnMemory: true),
            .reading
        )
    }

    func testInitialModeResumesTypingWhenActiveDraftExists() {
        XCTAssertEqual(
            WritingPageLayout.initialMode(openedMemoryID: nil, hasActiveDraft: true, hasOwnMemory: true),
            .typing
        )
    }

    func testInitialModeOpensReadingWhenOpenedFromMemoryNotification() {
        XCTAssertEqual(
            WritingPageLayout.initialMode(openedMemoryID: "demo-memory-D0017-me", hasActiveDraft: true, hasOwnMemory: false),
            .reading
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
}
