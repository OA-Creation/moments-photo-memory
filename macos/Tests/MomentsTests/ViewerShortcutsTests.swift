import CoreGraphics
import MomentsCore
import XCTest
@testable import Moments

@MainActor
final class ViewerShortcutsTests: XCTestCase {
    func testActualSizeScaleComputesTruePixelScaleOnRetinaAndClampsToMaximum() {
        // 12MP photo fitted to 700x525 pt on a 2x Retina display -> 4032 / 1400 = 2.88x
        let retina = ViewerActualSizeZoom.actualSizeScale(
            pixelSize: CGSize(width: 4032, height: 3024),
            fittedSize: CGSize(width: 700, height: 525),
            backingScale: 2
        )
        XCTAssertEqual(retina, 2.88, accuracy: 0.001)

        // Very large photo clamps to PhotoZoomGeometry.maximumScale (5.0x)
        let clamped = ViewerActualSizeZoom.actualSizeScale(
            pixelSize: CGSize(width: 8000, height: 6000),
            fittedSize: CGSize(width: 500, height: 375),
            backingScale: 1
        )
        XCTAssertEqual(clamped, PhotoZoomGeometry.maximumScale, accuracy: 0.001)

        // Small photo already at >= 100% pixels falls back to doubleClickScale (2.0x)
        let smallFallback = ViewerActualSizeZoom.actualSizeScale(
            pixelSize: CGSize(width: 720, height: 540),
            fittedSize: CGSize(width: 700, height: 525),
            backingScale: 2
        )
        XCTAssertEqual(smallFallback, PhotoZoomGeometry.doubleClickScale, accuracy: 0.001)

        // Missing dimensions fall back cleanly
        let zeroFallback = ViewerActualSizeZoom.actualSizeScale(
            pixelSize: .zero,
            fittedSize: CGSize(width: 700, height: 525),
            backingScale: 2
        )
        XCTAssertEqual(zeroFallback, PhotoZoomGeometry.doubleClickScale, accuracy: 0.001)
    }

    func testToggleActualSizeRemembersAndRestoresPreviousZoomLevel() {
        let actual = 2.88

        // From fit (1.0) -> 100% actual size, remembering fit
        let toActual = ViewerActualSizeZoom.toggle(currentScale: 1.0, actualScale: actual, rememberedScale: nil)
        XCTAssertEqual(toActual.targetScale, actual, accuracy: 0.001)
        XCTAssertEqual(toActual.rememberedScale, 1.0)

        // Second press at 100% -> back to fit (1.0)
        let backToFit = ViewerActualSizeZoom.toggle(currentScale: actual, actualScale: actual, rememberedScale: toActual.rememberedScale)
        XCTAssertEqual(backToFit.targetScale, 1.0, accuracy: 0.001)
        XCTAssertNil(backToFit.rememberedScale)

        // From a custom zoom (1.5x) -> 100% actual size, remembering 1.5x
        let fromCustom = ViewerActualSizeZoom.toggle(currentScale: 1.5, actualScale: actual, rememberedScale: nil)
        XCTAssertEqual(fromCustom.targetScale, actual, accuracy: 0.001)
        XCTAssertEqual(fromCustom.rememberedScale, 1.5)

        // Second press -> back to 1.5x
        let backToCustom = ViewerActualSizeZoom.toggle(currentScale: actual, actualScale: actual, rememberedScale: fromCustom.rememberedScale)
        XCTAssertEqual(backToCustom.targetScale, 1.5, accuracy: 0.001)
        XCTAssertNil(backToCustom.rememberedScale)

        // Already manually zoomed to 100% with no remembered zoom -> returns to fit
        let manualAtActual = ViewerActualSizeZoom.toggle(currentScale: actual, actualScale: actual, rememberedScale: nil)
        XCTAssertEqual(manualAtActual.targetScale, 1.0, accuracy: 0.001)
        XCTAssertNil(manualAtActual.rememberedScale)
    }

    func testViewerCommandsEnablementFollowsOpenTypingAndModalState() {
        let commands = ViewerCommands()
        XCTAssertFalse(commands.canClose)
        XCTAssertFalse(commands.canZoom)
        XCTAssertFalse(commands.canFavorite)
        XCTAssertFalse(commands.canToggleInfo)
        XCTAssertFalse(commands.canToggleThumbnails)

        commands.isOpen = true
        commands.canZoomPhoto = true
        commands.canFavoritePhoto = true
        XCTAssertTrue(commands.canClose)
        XCTAssertTrue(commands.canZoom)
        XCTAssertTrue(commands.canFavorite)
        XCTAssertTrue(commands.canToggleInfo)
        XCTAssertTrue(commands.canToggleThumbnails)

        // While typing in a text field, ⌘I / ⌘↑ / Z / . / ⌥S all disable so the field keeps them.
        commands.isTyping = true
        XCTAssertFalse(commands.canClose)
        XCTAssertFalse(commands.canZoom)
        XCTAssertFalse(commands.canFavorite)
        XCTAssertFalse(commands.canToggleInfo)
        XCTAssertFalse(commands.canToggleThumbnails)

        // While a modal sheet or delete alert is open, none of the viewer shortcuts run.
        commands.isTyping = false
        commands.isModalPresented = true
        XCTAssertFalse(commands.canClose)
        XCTAssertFalse(commands.canZoom)
        XCTAssertFalse(commands.canFavorite)
        XCTAssertFalse(commands.canToggleInfo)
        XCTAssertFalse(commands.canToggleThumbnails)

        commands.reset()
        XCTAssertFalse(commands.isOpen)
        XCTAssertFalse(commands.isShowingInfo)
        XCTAssertFalse(commands.isShowingThumbnails)
        XCTAssertFalse(commands.isFavorite)
        XCTAssertFalse(commands.canClose)
        XCTAssertFalse(commands.canToggleInfo)
        XCTAssertFalse(commands.canToggleThumbnails)
    }

    func testHasModalOverlayAndSelectionViewerModalCoverAllSheetsAndAlerts() {
        let selection = SelectionModel()
        XCTAssertFalse(selection.hasViewerModal)

        selection.pendingDeletion = PendingDeletion(itemIDs: ["p1"], othersCount: 0)
        XCTAssertTrue(selection.hasViewerModal)
        selection.pendingDeletion = nil
        XCTAssertFalse(selection.hasViewerModal)

        selection.locationItemIDs = ["p1"]
        XCTAssertTrue(selection.hasViewerModal)
        selection.locationItemIDs = nil
        XCTAssertFalse(selection.hasViewerModal)

        selection.dateAdjustmentItemIDs = ["p1"]
        XCTAssertTrue(selection.hasViewerModal)
        selection.dateAdjustmentItemIDs = nil
        XCTAssertFalse(selection.hasViewerModal)

        XCTAssertFalse(PhotoViewer.hasModalOverlay(
            isMakingPostcard: false,
            hasPendingDeletion: false,
            hasLocationSheet: false,
            hasDateAdjustmentSheet: false,
            hasAttachedSheet: false
        ))
        XCTAssertTrue(PhotoViewer.hasModalOverlay(
            isMakingPostcard: true,
            hasPendingDeletion: false,
            hasLocationSheet: false,
            hasDateAdjustmentSheet: false
        ))
        XCTAssertTrue(PhotoViewer.hasModalOverlay(
            isMakingPostcard: false,
            hasPendingDeletion: true,
            hasLocationSheet: false,
            hasDateAdjustmentSheet: false
        ))
        XCTAssertTrue(PhotoViewer.hasModalOverlay(
            isMakingPostcard: false,
            hasPendingDeletion: false,
            hasLocationSheet: true,
            hasDateAdjustmentSheet: false
        ))
        XCTAssertTrue(PhotoViewer.hasModalOverlay(
            isMakingPostcard: false,
            hasPendingDeletion: false,
            hasLocationSheet: false,
            hasDateAdjustmentSheet: true
        ))
        XCTAssertTrue(PhotoViewer.hasModalOverlay(
            isMakingPostcard: false,
            hasPendingDeletion: false,
            hasLocationSheet: false,
            hasDateAdjustmentSheet: false,
            hasAttachedSheet: true
        ))
    }

    func testShowsStackStripHidesWhenFilmstripIsVisible() {
        XCTAssertTrue(PhotoViewer.showsStackStrip(hasMultipleStackMembers: true, showingFilmstrip: false))
        XCTAssertFalse(PhotoViewer.showsStackStrip(hasMultipleStackMembers: true, showingFilmstrip: true))
        XCTAssertFalse(PhotoViewer.showsStackStrip(hasMultipleStackMembers: false, showingFilmstrip: false))
        XCTAssertFalse(PhotoViewer.showsStackStrip(hasMultipleStackMembers: false, showingFilmstrip: true))
    }

    func testShouldRestoreFocusAfterTextResponderResigns() {
        XCTAssertTrue(PhotoViewer.shouldRestoreFocus(
            wasActive: true,
            isActive: false,
            isOtherEditingActive: false,
            hasModalOverlay: false
        ))
        XCTAssertFalse(PhotoViewer.shouldRestoreFocus(
            wasActive: false,
            isActive: false,
            isOtherEditingActive: false,
            hasModalOverlay: false
        ))
        XCTAssertFalse(PhotoViewer.shouldRestoreFocus(
            wasActive: true,
            isActive: true,
            isOtherEditingActive: false,
            hasModalOverlay: false
        ))
        XCTAssertFalse(PhotoViewer.shouldRestoreFocus(
            wasActive: true,
            isActive: false,
            isOtherEditingActive: true,
            hasModalOverlay: false
        ))
        XCTAssertFalse(PhotoViewer.shouldRestoreFocus(
            wasActive: true,
            isActive: false,
            isOtherEditingActive: false,
            hasModalOverlay: true
        ))
    }

    func testRollingDigitsRespectsReduceMotion() {
        XCTAssertTrue(RollingDigitsModifier<Int>.usesNumericTransition(reduceMotion: false))
        XCTAssertFalse(RollingDigitsModifier<Int>.usesNumericTransition(reduceMotion: true))
        XCTAssertNotNil(Motion.animation(Motion.quick, reduceMotion: false))
        XCTAssertNil(Motion.animation(Motion.quick, reduceMotion: true))
    }
}
