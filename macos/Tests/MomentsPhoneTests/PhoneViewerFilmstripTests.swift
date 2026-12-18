import MomentsCore
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for Batch 5 P-Scrubber SC2 (`PhoneViewerFilmstripBar` +
/// `PhoneFilmstripContainerView`): visibility rules, layout reservation,
/// O(1) virtualization, LTR/RTL index mapping, VoiceOver stepping, haptic gate,
/// and interactive-pop yielding.
@MainActor
final class PhoneViewerFilmstripTests: XCTestCase {
    func testVisibilityRulesAndIndexMapping() {
        // 1. Approved visibility rules (maple Q1 Option A & Q2 Option A).
        let reading = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 6, mode: .reading)
        )
        XCTAssertTrue(reading.isVisible)
        XCTAssertTrue(reading.allowsInteraction)
        XCTAssertEqual(reading.reservedBottomHeight, 50, accuracy: 0.001)
        XCTAssertEqual(
            ViewerScrubberPolicy.effectiveBottomOverlayHeight(memoryCardHeight: 120, isScrubberVisible: reading.isVisible),
            170,
            accuracy: 0.001
        )

        // Single photo, typing, focused input, immersive, zoomed, sheet, place expanded, dismissing -> hidden.
        let hiddenCases: [(ViewerScrubberPolicy.VisibilityInput, ViewerScrubberPolicy.HideReason)] = [
            (ViewerScrubberPolicy.VisibilityInput(photoCount: 1, mode: .reading), .tooFewPhotos),
            (ViewerScrubberPolicy.VisibilityInput(photoCount: 0, mode: .reading), .tooFewPhotos),
            (ViewerScrubberPolicy.VisibilityInput(photoCount: 6, mode: .typing), .typingMode),
            (ViewerScrubberPolicy.VisibilityInput(photoCount: 6, isInputFocused: true), .inputFocused),
            (ViewerScrubberPolicy.VisibilityInput(photoCount: 6, isChromeHidden: true), .immersiveFullscreen),
            (ViewerScrubberPolicy.VisibilityInput(photoCount: 6, isPhotoZoomed: true), .photoZoomed),
            (ViewerScrubberPolicy.VisibilityInput(photoCount: 6, hasPresentedSheet: true), .presentedSheet),
            (ViewerScrubberPolicy.VisibilityInput(photoCount: 6, isShowingPlaceDescription: true), .placeDescriptionExpanded),
            (ViewerScrubberPolicy.VisibilityInput(photoCount: 6, isDismissing: true), .dismissing),
            (ViewerScrubberPolicy.VisibilityInput(photoCount: 6, isPanelShown: false), .panelHidden),
        ]
        for (input, expectedReason) in hiddenCases {
            let decision = ViewerScrubberPolicy.evaluate(input)
            XCTAssertFalse(decision.isVisible, "Expected hidden for reason \(expectedReason)")
            XCTAssertTrue(decision.hiddenReasons.contains(expectedReason))
            XCTAssertEqual(decision.reservedBottomHeight, 0)
            XCTAssertEqual(
                ViewerScrubberPolicy.effectiveBottomOverlayHeight(memoryCardHeight: 120, isScrubberVisible: decision.isVisible),
                120,
                accuracy: 0.001
            )
        }

        // Pull-down dismiss keeps strip visible to fade with chrome while blocking scrub touches.
        let pulling = ViewerScrubberPolicy.evaluate(
            ViewerScrubberPolicy.VisibilityInput(photoCount: 6, isDraggingToDismiss: true)
        )
        XCTAssertTrue(pulling.isVisible)
        XCTAssertFalse(pulling.allowsInteraction)

        // 2. Live UIKit container geometry, O(1) virtualization, centering, and index mapping.
        let ids: [String] = (0..<120).map { String(format: "p%03d", $0) }
        var selectedIDs: [String] = []
        let container = PhoneFilmstripContainerView(frame: CGRect(x: 0, y: 0, width: 393, height: 40))
        container.configure(
            PhoneFilmstripConfiguration(
                itemIDs: ids,
                currentID: "p050",
                activeAspectRatio: 4.0 / 3.0,
                reduceMotion: true,
                isRightToLeft: false,
                displayScale: 3,
                thumbnails: nil,
                customImageLoader: nil,
                onSelect: { selectedIDs.append($0) },
                onScrubbingChange: { _ in }
            )
        )
        container.layoutIfNeeded()

        XCTAssertTrue(
            container is UIControl,
            "filmstrip container must be a UIControl so full-content interactive pop yields cleanly"
        )
        XCTAssertFalse(
            PhoneInteractivePopPolicy.shouldReceiveTouch(
                isEdgePopRecognizer: false,
                isInsideHorizontalScrollView: false,
                isInsideTextInputOrControl: container is UIControl,
                hasActiveTextInputFirstResponder: false
            )
        )
        XCTAssertEqual(container.activeIndex, 50)
        XCTAssertLessThan(container.materializedTileCount, 40, "virtualization must materialize only the visible window + overscan")

        let activeTile = container.accessibleVisibleTiles.first { $0.photoID == "p050" }
        XCTAssertNotNil(activeTile)
        if let activeTile {
            XCTAssertEqual(activeTile.frame.height, 36, accuracy: 0.5)
            XCTAssertEqual(activeTile.frame.width, CGFloat(container.layoutModel.activeWidth), accuracy: 0.5)
            let visibleMidX: CGFloat = container.scrollView.contentOffset.x + container.bounds.width / 2
            XCTAssertEqual(activeTile.frame.midX, visibleMidX, accuracy: 1.5, "active thumbnail should be centered in viewport")
            XCTAssertTrue(activeTile.accessibilityTraits.contains(.selected))
        }

        // Verify viewport-X hit-testing maps visible tiles accurately and emits onSelect.
        let targetTile = container.accessibleVisibleTiles.first { $0.photoID == "p053" }
        XCTAssertNotNil(targetTile)
        if let targetTile {
            let viewportX: Double = Double(targetTile.frame.midX - container.scrollView.contentOffset.x)
            let picked: String? = container.selectAtViewportX(viewportX, timestamp: 1.0, shouldRecenter: true)
            XCTAssertEqual(picked, "p053")
            XCTAssertEqual(container.currentID, "p053")
            XCTAssertEqual(container.activeIndex, 53)
            XCTAssertEqual(selectedIDs, ["p053"])
        }

        container.tearDown()
    }

    func testRTLIndexMappingVoiceOverSteppingAndHapticPolicyGate() {
        let ids: [String] = ["p0", "p1", "p2", "p3", "p4", "p5"]
        var selectedIDs: [String] = []
        var hapticTicks = 0

        let container = PhoneFilmstripContainerView(frame: CGRect(x: 0, y: 0, width: 393, height: 40))
        container.onHapticTick = { hapticTicks += 1 }
        container.configure(
            PhoneFilmstripConfiguration(
                itemIDs: ids,
                currentID: "p2",
                activeAspectRatio: 1.0,
                reduceMotion: true,
                isRightToLeft: true,
                displayScale: 3,
                thumbnails: nil,
                customImageLoader: nil,
                policy: .approved,
                onSelect: { selectedIDs.append($0) },
                onScrubbingChange: { _ in }
            )
        )
        container.layoutIfNeeded()

        // In RTL, item 0 sits to the right of item 5 visually.
        let firstTile = container.accessibleVisibleTiles.first { $0.photoID == "p0" }
        let lastTile = container.accessibleVisibleTiles.first { $0.photoID == "p5" }
        XCTAssertNotNil(firstTile)
        XCTAssertNotNil(lastTile)
        if let firstTile, let lastTile {
            XCTAssertGreaterThan(firstTile.frame.minX, lastTile.frame.minX, "RTL strip must mirror visual order")
            let lastViewportX: Double = Double(lastTile.frame.midX - container.scrollView.contentOffset.x)
            XCTAssertEqual(container.selectAtViewportX(lastViewportX, timestamp: 1.0, shouldRecenter: true), "p5")
        }

        // Approved config keeps haptics off per motion.md 6.7.
        XCTAssertEqual(hapticTicks, 0)

        // VoiceOver stepping clamps cleanly at endpoints.
        XCTAssertNil(container.stepSelection(delta: 1, timestamp: 1.2))
        XCTAssertEqual(container.stepSelection(delta: -1, timestamp: 1.3), "p4")
        XCTAssertEqual(selectedIDs.last, "p4")

        // Opt-in haptic policy emits throttled selection ticks.
        var hapticPolicy = ViewerScrubberPolicy.Configuration.approved
        hapticPolicy.enablesSelectionHaptics = true
        hapticPolicy.minimumHapticIntervalSeconds = 0.05
        container.configure(
            PhoneFilmstripConfiguration(
                itemIDs: ids,
                currentID: "p4",
                activeAspectRatio: 1.0,
                reduceMotion: true,
                isRightToLeft: false,
                displayScale: 3,
                thumbnails: nil,
                customImageLoader: nil,
                policy: hapticPolicy,
                onSelect: { selectedIDs.append($0) },
                onScrubbingChange: { _ in }
            )
        )
        XCTAssertEqual(container.stepSelection(delta: -1, timestamp: 2.00), "p3")
        XCTAssertEqual(hapticTicks, 1)
        XCTAssertEqual(container.stepSelection(delta: -1, timestamp: 2.02), "p2")
        XCTAssertEqual(hapticTicks, 1, "sub-interval scrub step must throttle haptic tick")
        XCTAssertEqual(container.stepSelection(delta: -1, timestamp: 2.06), "p1")
        XCTAssertEqual(hapticTicks, 2)

        container.tearDown()
    }

    func testExternalPagerUpdateCentersActiveTileAndUpdatesAccessibility() {
        let ids: [String] = (0..<40).map { "item-\($0)" }
        let container = PhoneFilmstripContainerView(frame: CGRect(x: 0, y: 0, width: 393, height: 40))
        container.configure(
            PhoneFilmstripConfiguration(
                itemIDs: ids,
                currentID: "item-0",
                activeAspectRatio: 4.0 / 3.0,
                reduceMotion: true,
                isRightToLeft: false,
                displayScale: 3,
                thumbnails: nil,
                customImageLoader: nil,
                onSelect: { _ in },
                onScrubbingChange: { _ in }
            )
        )
        container.layoutIfNeeded()
        XCTAssertEqual(container.activeIndex, 0)

        // Simulate external pager swipe to item-25 -> filmstrip follows and centers item-25.
        container.configure(
            PhoneFilmstripConfiguration(
                itemIDs: ids,
                currentID: "item-25",
                activeAspectRatio: 3.0 / 4.0,
                reduceMotion: true,
                isRightToLeft: false,
                displayScale: 3,
                thumbnails: nil,
                customImageLoader: nil,
                onSelect: { _ in },
                onScrubbingChange: { _ in }
            )
        )
        XCTAssertEqual(container.activeIndex, 25)
        let activeTile = container.accessibleVisibleTiles.first { $0.photoID == "item-25" }
        XCTAssertNotNil(activeTile)
        if let activeTile {
            XCTAssertEqual(activeTile.accessibilityIdentifier, "writing.filmstrip.item.item-25")
            XCTAssertTrue(activeTile.accessibilityTraits.contains(.selected))
            let visibleMidX: CGFloat = container.scrollView.contentOffset.x + container.bounds.width / 2
            XCTAssertEqual(activeTile.frame.midX, visibleMidX, accuracy: 1.5)
        }
        container.tearDown()
    }
}
