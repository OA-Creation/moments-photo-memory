import AppKit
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

    func testShouldHandleKeyEventFiltersOutPopoversAndSeparateTitledWindows() {
        let mainWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        let settingsWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        let popoverWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        XCTAssertTrue(PhotoViewer.shouldHandleKeyEvent(in: mainWindow, hostWindow: mainWindow))
        XCTAssertFalse(PhotoViewer.shouldHandleKeyEvent(in: settingsWindow, hostWindow: mainWindow))
        XCTAssertFalse(PhotoViewer.shouldHandleKeyEvent(in: popoverWindow, hostWindow: mainWindow))
        XCTAssertFalse(PhotoViewer.shouldHandleKeyEvent(in: nil, hostWindow: mainWindow))
        XCTAssertTrue(PhotoViewer.shouldHandleKeyEvent(in: mainWindow, hostWindow: nil))
    }

    func testViewerInitialFocusSetsOnOpenAndClearsOnDeletion() {
        let selection = SelectionModel()
        selection.openViewer("p1", in: ["p1", "p2"], initialFocus: .reply)
        XCTAssertEqual(selection.viewerRequest?.initialFocus, .reply)
        let afterDelete = selection.viewerRequest?.without(["p1"])
        XCTAssertEqual(afterDelete?.itemID, "p2")
        XCTAssertNil(afterDelete?.initialFocus)
    }

    func testViewerInitialFocusConsumesOnceAndAllowsRepeatedPartnerOpen() {
        let selection = SelectionModel()
        selection.openViewer("p1", in: ["p1", "p2"], showInfo: true, initialFocus: .reply)
        XCTAssertEqual(selection.viewerRequest?.showInfo, true)
        XCTAssertEqual(selection.viewerRequest?.initialFocus, .reply)
        XCTAssertEqual(selection.currentStop.viewerRequest?.showInfo, true)
        XCTAssertNil(selection.currentStop.viewerRequest?.initialFocus)

        // Consuming once clears ViewerRequest.initialFocus while preserving showInfo,
        // so a subsequent click from Partner Activity transitions nil -> .reply and triggers .onChange.
        XCTAssertEqual(selection.consumeViewerInitialFocus(), .reply)
        XCTAssertNil(selection.viewerRequest?.initialFocus)
        XCTAssertEqual(selection.viewerRequest?.showInfo, true)
        XCTAssertNil(selection.consumeViewerInitialFocus())

        selection.openViewer("p2", in: ["p1", "p2"], initialFocus: .reply)
        XCTAssertEqual(selection.viewerRequest?.showInfo, false)
        XCTAssertEqual(selection.viewerRequest?.initialFocus, .reply)
        XCTAssertEqual(selection.consumeViewerInitialFocus(), .reply)
        XCTAssertNil(selection.viewerRequest?.initialFocus)

        // PhotoViewer gates autoFocusReply on settled flight and matching loaded item,
        // and MemoryComments consumes pendingInitialFocus so ⌘I never reopens the reply box.
        var pending: ViewerInitialFocus? = .reply
        XCTAssertFalse(PhotoViewer.shouldAutoFocusReply(
            pendingInitialFocus: pending,
            hasSettledOpenFlight: false,
            loadedItemID: "p2",
            requestedItemID: "p2"
        ))
        XCTAssertFalse(PhotoViewer.shouldAutoFocusReply(
            pendingInitialFocus: pending,
            hasSettledOpenFlight: true,
            loadedItemID: "p1",
            requestedItemID: "p2"
        ))
        XCTAssertTrue(PhotoViewer.shouldAutoFocusReply(
            pendingInitialFocus: pending,
            hasSettledOpenFlight: true,
            loadedItemID: "p2",
            requestedItemID: "p2"
        ))

        var composingFor: String?
        MemoryComments.applyAutoFocusReply(
            PhotoViewer.shouldAutoFocusReply(
                pendingInitialFocus: pending,
                hasSettledOpenFlight: true,
                loadedItemID: "p2",
                requestedItemID: "p2"
            ),
            memoryID: "m-partner",
            composingFor: &composingFor,
            onConsume: { pending = nil }
        )
        XCTAssertEqual(composingFor, "m-partner")
        XCTAssertNil(pending)

        // After Esc/send clears composingFor and the user toggles ⌘I, reply stays closed.
        composingFor = nil
        let wantsOnRemount = PhotoViewer.shouldAutoFocusReply(
            pendingInitialFocus: pending,
            hasSettledOpenFlight: true,
            loadedItemID: "p2",
            requestedItemID: "p2"
        )
        XCTAssertFalse(wantsOnRemount)
        MemoryComments.applyAutoFocusReply(
            wantsOnRemount,
            memoryID: "m-partner",
            composingFor: &composingFor,
            onConsume: { XCTFail("Consumed reply focus must not fire again on remount") }
        )
        XCTAssertNil(composingFor)
    }

    func testAutoReplyTargetMemoryPrefersLatestPartnerMemoryThenFallsBackToOwn() {
        let own = Memory(id: "m-own", text: "My note", author: .me, mediaID: "p1")
        let partner1 = Memory(id: "m-partner-1", text: "First partner note", author: .partner, mediaID: "p1")
        let partner2 = Memory(id: "m-partner-2", text: "Latest partner note", author: .partner, mediaID: "p1")

        XCTAssertEqual(PhotoInfoPanel.autoReplyTargetMemoryID(orderedMemories: [own, partner1, partner2]), "m-partner-2")
        XCTAssertEqual(PhotoInfoPanel.autoReplyTargetMemoryID(orderedMemories: [own]), "m-own")
        XCTAssertNil(PhotoInfoPanel.autoReplyTargetMemoryID(orderedMemories: []))
    }

    func testImageCacheCancelsInFlightDecodeWhenLastWaiterCancels() async {
        let cancelled = expectation(description: "Underlying decode observed cancellation")
        let started = expectation(description: "Underlying decode started")
        let cache = PhotoViewerImageCache(maxConcurrentLoads: 2) { _, _ in
            started.fulfill()
            do {
                try await Task.sleep(for: .seconds(5))
                return nil
            } catch {
                cancelled.fulfill()
                return nil
            }
        }
        let item = MediaItem(id: "fast-page-1", kind: .photo)
        let waiter = Task { await cache.load(item, allowDownload: true) }
        await fulfillment(of: [started], timeout: 2)
        waiter.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        let result = await waiter.value
        XCTAssertNil(result)
    }

    func testImageCacheKeepsDecodeAliveUntilAllWaitersCancelAndPrioritizesActiveLoad() async {
        var startedOrder: [String] = []
        var continuations: [String: CheckedContinuation<PhotoViewerImageCache.DecodedImage?, Never>] = [:]
        let firstStarted = expectation(description: "p-first started")
        let highStarted = expectation(description: "p-high started")
        let cache = PhotoViewerImageCache(maxConcurrentLoads: 1) { item, _ in
            startedOrder.append(item.id)
            if item.id == "p-first" { firstStarted.fulfill() }
            if item.id == "p-high" { highStarted.fulfill() }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    continuations[item.id] = continuation
                }
            } onCancel: {
                Task { @MainActor in
                    continuations.removeValue(forKey: item.id)?.resume(returning: nil)
                }
            }
        }

        let first = MediaItem(id: "p-first", kind: .photo)
        let lowQueued = MediaItem(id: "p-low", kind: .photo)
        let highQueued = MediaItem(id: "p-high", kind: .photo)

        // Two waiters share `first`; cancelling one must keep decode alive for the other.
        let waiterA = Task { await cache.load(first, allowDownload: false) }
        let waiterB = Task { await cache.load(first, allowDownload: false) }
        await fulfillment(of: [firstStarted], timeout: 2)
        XCTAssertEqual(startedOrder, ["p-first"])

        // Queue a low-priority neighbour load first, then a high-priority active load.
        let lowTask = Task { await cache.load(lowQueued, allowDownload: false) }
        try? await Task.sleep(for: .milliseconds(20))
        let highTask = Task { await cache.load(highQueued, allowDownload: true) }
        try? await Task.sleep(for: .milliseconds(20))

        // Cancel one waiter of `first` and cancel the queued low-priority task before it starts.
        waiterA.cancel()
        lowTask.cancel()
        try? await Task.sleep(for: .milliseconds(20))

        // Finish `first`: waiterB must still receive the image, and `p-high` must start next (never `p-low`).
        let sample = NSImage(size: NSSize(width: 20, height: 20))
        continuations.removeValue(forKey: "p-first")?.resume(returning: .init(image: sample, shouldCache: true))
        let resultB = await waiterB.value
        XCTAssertNotNil(resultB)

        await fulfillment(of: [highStarted], timeout: 2)
        XCTAssertEqual(startedOrder, ["p-first", "p-high"])
        continuations.removeValue(forKey: "p-high")?.resume(returning: .init(image: sample, shouldCache: true))
        let highResult = await highTask.value
        XCTAssertNotNil(highResult)
        let lowResult = await lowTask.value
        XCTAssertNil(lowResult)
    }

    func testWhereaboutsAsyncResolvesWithoutBlockingMainActor() async {
        let item = MediaItem(id: "async-missing-1", kind: .video)
        let whereabouts = await OriginalAvailability.whereaboutsAsync(of: item)
        XCTAssertEqual(whereabouts, .nowhere)
    }
}
