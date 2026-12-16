import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// The photo viewer's system zoom container (`PhoneNativeZoomScrollView`,
/// maple 2026-12-12): fitting, double tap around the tapped point, the
/// one-finger pan left to the pager / pull-down / back swipe at the fitted
/// scale, and a thumbnail → sharp aspect change that keeps the photo centred.
@MainActor
final class PhoneNativeZoomScrollViewTests: XCTestCase {
    private let viewport = CGSize(width: 402, height: 874)

    // MARK: Geometry

    func testAspectFitSizeFitsLandscapeAndPortraitWholeAndFillsWithoutImage() {
        let landscape: CGSize = PhoneMediaViewerGesturePolicy.aspectFitSize(
            imageSize: CGSize(width: 4000, height: 3000),
            in: viewport
        )
        XCTAssertEqual(landscape.width, 402, accuracy: 0.01)
        XCTAssertEqual(landscape.height, 301.5, accuracy: 0.01)

        let portrait: CGSize = PhoneMediaViewerGesturePolicy.aspectFitSize(
            imageSize: CGSize(width: 1000, height: 3000),
            in: viewport
        )
        XCTAssertEqual(portrait.height, 874, accuracy: 0.01)
        XCTAssertEqual(portrait.width, 874.0 / 3.0, accuracy: 0.01)

        XCTAssertEqual(PhoneMediaViewerGesturePolicy.aspectFitSize(imageSize: .zero, in: viewport), viewport)
        XCTAssertEqual(PhoneMediaViewerGesturePolicy.aspectFitSize(imageSize: CGSize(width: 10, height: 10), in: .zero), .zero)
    }

    func testCenteredContentCenterKeepsLetterboxEvenAndPansEdgeToEdgeWhenLarger() {
        let fitted = CGSize(width: 402, height: 301.5)
        let centre: CGPoint = PhoneMediaViewerGesturePolicy.centeredContentCenter(contentSize: fitted, viewportSize: viewport)
        XCTAssertEqual(centre.x, 201, accuracy: 0.01)
        XCTAssertEqual(centre.y, 437, accuracy: 0.01)

        let zoomed = CGSize(width: 1005, height: 753.75)
        let zoomedCentre: CGPoint = PhoneMediaViewerGesturePolicy.centeredContentCenter(contentSize: zoomed, viewportSize: viewport)
        XCTAssertEqual(zoomedCentre.x, 502.5, accuracy: 0.01, "wider than the viewport: no horizontal inset")
        XCTAssertEqual(zoomedCentre.y, 437, accuracy: 0.01, "still shorter than the viewport: centred vertically")

        // Resting vertical offset shifts fitted content inside the viewport while clamping to letterbox inset.
        let shifted: CGPoint = PhoneMediaViewerGesturePolicy.centeredContentCenter(
            contentSize: fitted,
            viewportSize: viewport,
            verticalOffset: -64
        )
        XCTAssertEqual(shifted.x, 201, accuracy: 0.01)
        XCTAssertEqual(shifted.y, 373, accuracy: 0.01)

        let fullHeight = CGSize(width: 402, height: 874)
        let unclampedFull: CGPoint = PhoneMediaViewerGesturePolicy.centeredContentCenter(
            contentSize: fullHeight,
            viewportSize: viewport,
            verticalOffset: -64
        )
        XCTAssertEqual(unclampedFull.y, 437, accuracy: 0.01, "full-height content ignores verticalOffset so panning stays edge-to-edge")
    }

    func testRestingVerticalOffsetShiftsFittedPhotoInsideFullScreenScrollViewWithoutShrinkingHitBounds() {
        let (_, scrollView, _) = makeContainer(image: image(width: 600, height: 600))
        XCTAssertEqual(scrollView.frame, CGRect(origin: .zero, size: viewport))
        XCTAssertEqual(scrollView.zoomContainerView.center.y, viewport.height / 2, accuracy: 0.5)

        // Applying safe-area offset moves only zoomContainerView.center.y; scrollView keeps full-screen hit bounds.
        scrollView.setRestingVerticalOffset(-72, animated: false)
        XCTAssertEqual(scrollView.frame, CGRect(origin: .zero, size: viewport), "scroll view frame must stay full-screen for bottom-edge pinches")
        XCTAssertEqual(scrollView.zoomContainerView.center.y, viewport.height / 2 - 72, accuracy: 0.5)

        // Zooming in smoothly returns content center to the viewport middle.
        scrollView.setZoomScale(2.0, animated: false)
        scrollView.centerZoomContainer()
        XCTAssertEqual(scrollView.zoomContainerView.center.y, viewport.height / 2, accuracy: 0.5)

        // Resetting back to fit restores the resting safe-area center.
        scrollView.setZoomScale(1.0, animated: false)
        scrollView.centerZoomContainer()
        XCTAssertEqual(scrollView.zoomContainerView.center.y, viewport.height / 2 - 72, accuracy: 0.5)
    }

    func testDoubleTapZoomRectCentresTheTappedPointAndClampsLetterboxTaps() {
        let content = CGSize(width: 402, height: 301.5)
        let rect: CGRect = PhoneMediaViewerGesturePolicy.doubleTapZoomRect(
            around: CGPoint(x: 300, y: 100),
            contentSize: content,
            viewportSize: viewport,
            scale: 2.5
        )
        XCTAssertEqual(rect.midX, 300, accuracy: 0.01)
        XCTAssertEqual(rect.midY, 100, accuracy: 0.01)
        XCTAssertEqual(rect.width, 402 / 2.5, accuracy: 0.01)
        XCTAssertEqual(rect.height, 874 / 2.5, accuracy: 0.01)

        let belowPhoto: CGRect = PhoneMediaViewerGesturePolicy.doubleTapZoomRect(
            around: CGPoint(x: -20, y: 600),
            contentSize: content,
            viewportSize: viewport,
            scale: 2.5
        )
        XCTAssertEqual(belowPhoto.midX, 0, accuracy: 0.01)
        XCTAssertEqual(belowPhoto.midY, 301.5, accuracy: 0.01)
    }

    // MARK: The UIKit container

    func testDoubleTapZoomsInAroundThePointAndBackToFit() throws {
        let (coordinator, scrollView, zoomStates) = makeContainer(image: image(width: 400, height: 300))
        XCTAssertEqual(scrollView.zoomScale, 1, accuracy: 0.001)
        XCTAssertFalse(scrollView.gestureRecognizerShouldBegin(scrollView.panGestureRecognizer),
                       "fitted: one-finger drags belong to the pager, pull-down and back swipe")

        // A tap right of centre on the fitted landscape photo.
        let tap = CGPoint(x: 300, y: 150)
        coordinator.toggleZoom(at: tap, animated: false)
        XCTAssertEqual(scrollView.zoomScale, PhoneMediaViewerGesturePolicy.doubleTapZoomScale, accuracy: 0.01)
        XCTAssertTrue(scrollView.gestureRecognizerShouldBegin(scrollView.panGestureRecognizer),
                      "zoomed: one finger pans the photo")

        // The tapped spot moves towards the viewport's middle (UIKit keeps
        // the visible rectangle inside the photo, so the right edge stops it).
        let tappedInViewport: CGPoint = scrollView.zoomContainerView.convert(tap, to: scrollView)
        let onScreenX: CGFloat = tappedInViewport.x - scrollView.contentOffset.x
        XCTAssertGreaterThan(onScreenX, viewport.width / 2 - 1)
        XCTAssertLessThan(onScreenX, tap.x * PhoneMediaViewerGesturePolicy.doubleTapZoomScale)
        XCTAssertGreaterThan(scrollView.contentOffset.x, 0, "zoomed to the tapped side, not the centre")

        coordinator.toggleZoom(at: tap, animated: false)
        XCTAssertEqual(scrollView.zoomScale, 1, accuracy: 0.001)
        XCTAssertFalse(scrollView.gestureRecognizerShouldBegin(scrollView.panGestureRecognizer))

        drainMain()
        XCTAssertEqual(zoomStates.values, [true, false])
    }

    func testZoomIsRefusedWhileTypingOrOnAnInactivePage() {
        let (coordinator, scrollView, zoomStates) = makeContainer(image: image(width: 300, height: 400))
        scrollView.isZoomInteractionEnabled = false
        if let pinch = scrollView.pinchGestureRecognizer {
            XCTAssertFalse(scrollView.gestureRecognizerShouldBegin(pinch))
        }
        coordinator.toggleZoom(at: CGPoint(x: 100, y: 100), animated: false)
        XCTAssertEqual(scrollView.zoomScale, 1, accuracy: 0.001)
        drainMain()
        XCTAssertEqual(zoomStates.values, [])
    }

    func testResetAndNewPhotoReturnToFit() {
        let (coordinator, scrollView, zoomStates) = makeContainer(image: image(width: 400, height: 300))
        coordinator.toggleZoom(at: CGPoint(x: 200, y: 150), animated: false)
        XCTAssertGreaterThan(scrollView.zoomScale, 1.5)
        coordinator.resetZoom(animated: false)
        XCTAssertEqual(scrollView.zoomScale, 1, accuracy: 0.001)

        coordinator.toggleZoom(at: CGPoint(x: 200, y: 150), animated: false)
        coordinator.configure(
            photoID: "next",
            ramImage: image(width: 300, height: 400),
            sharpImage: nil,
            sharpVisible: false,
            viewportSize: viewport,
            animation: nil
        )
        XCTAssertEqual(scrollView.zoomScale, 1, accuracy: 0.001)
        assertFittedAndCentred(scrollView, imageSize: CGSize(width: 300, height: 400))
        drainMain()
        XCTAssertEqual(zoomStates.values, [true, false, true, false])
    }

    func testThumbnailToSharpAspectChangeRefitsAroundTheSameCentre() {
        // A square grid thumbnail first, then the portrait original.
        let thumbnail: UIImage = image(width: 300, height: 300)
        let (coordinator, scrollView, _) = makeContainer(image: thumbnail)
        assertFittedAndCentred(scrollView, imageSize: thumbnail.size)
        let centreBefore: CGPoint = scrollView.zoomContainerView.center

        let sharp: UIImage = image(width: 300, height: 450)
        coordinator.configure(
            photoID: "photo",
            ramImage: thumbnail,
            sharpImage: sharp,
            sharpVisible: true,
            viewportSize: viewport,
            animation: nil
        )
        assertFittedAndCentred(scrollView, imageSize: sharp.size)
        XCTAssertEqual(scrollView.zoomContainerView.center.x, centreBefore.x, accuracy: 0.01)
        XCTAssertEqual(scrollView.zoomContainerView.center.y, centreBefore.y, accuracy: 0.01)
        XCTAssertEqual(scrollView.sharpImageView.alpha, 1, accuracy: 0.001)
    }

    func testAspectChangeWhileZoomedWaitsAndKeepsTheZoom() {
        let thumbnail: UIImage = image(width: 300, height: 300)
        let (coordinator, scrollView, _) = makeContainer(image: thumbnail)
        coordinator.toggleZoom(at: CGPoint(x: 100, y: 100), animated: false)
        let zoomedScale: CGFloat = scrollView.zoomScale
        coordinator.configure(
            photoID: "photo",
            ramImage: thumbnail,
            sharpImage: image(width: 300, height: 450),
            sharpVisible: true,
            viewportSize: viewport,
            animation: nil
        )
        XCTAssertEqual(scrollView.zoomScale, zoomedScale, accuracy: 0.001, "the photo under the fingers does not jump")
    }

    func testOverlayIsHostedInsideTheZoomedLayer() {
        let (coordinator, scrollView, _) = makeContainer(image: image(width: 400, height: 300))
        coordinator.setOverlay(AnyView(Color.clear))
        let hosted: UIView? = scrollView.zoomContainerView.subviews.last
        XCTAssertNotNil(hosted)
        XCTAssertFalse(hosted === scrollView.sharpImageView)
        XCTAssertEqual(hosted?.frame.size ?? .zero, scrollView.zoomContainerView.bounds.size)
        coordinator.setOverlay(nil)
        XCTAssertTrue(scrollView.zoomContainerView.subviews.last === scrollView.sharpImageView)
    }

    // MARK: Apple Photos parity (items #7 & #8)

    func testDoubleTapScaleAndInterPageSpacingMatchApplePhotosMeasurements() {
        XCTAssertEqual(PhoneMediaViewerGesturePolicy.doubleTapZoomScale, 2.0, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(PhoneMediaViewerGesturePolicy.interPageSpacing, 38.0)
        XCTAssertLessThanOrEqual(PhoneMediaViewerGesturePolicy.interPageSpacing, 40.0)
        XCTAssertEqual(PhoneMediaViewerGesturePolicy.interPageSpacing, 40.0, accuracy: 0.001)

        let (coordinator, scrollView, _) = makeContainer(image: image(width: 400, height: 300))
        XCTAssertEqual(scrollView.accessibilityValue, "100%")
        coordinator.toggleZoom(at: CGPoint(x: 200, y: 150), animated: false)
        XCTAssertEqual(scrollView.zoomScale, 2.0, accuracy: 0.01)
        XCTAssertEqual(scrollView.accessibilityValue, "200%")
    }

    func testPinchBelowFitDoesNotHideChromeAndRestoresChromeOnRelease() {
        var beganCount = 0
        var willZoomInCount = 0
        var restoreCount = 0
        let scrollView = PhoneZoomingScrollView(frame: CGRect(origin: .zero, size: viewport))
        let coordinator = PhoneNativeZoomScrollView.Coordinator(
            onZoomStateChange: { _ in },
            onZoomGestureBegan: { beganCount += 1 },
            onWillZoomIn: { willZoomInCount += 1 },
            onPinchBelowFitRelease: { restoreCount += 1 },
            onSingleTap: {}
        )
        scrollView.delegate = coordinator
        coordinator.scrollView = scrollView
        coordinator.configure(
            photoID: "photo",
            ramImage: image(width: 400, height: 300),
            sharpImage: nil,
            sharpVisible: false,
            viewportSize: viewport,
            animation: nil
        )
        scrollView.layoutIfNeeded()

        // Simulate pinching below fit to 0.68x (Apple Photos rubber-band floor)
        // and releasing back to 1.0x.
        coordinator.scrollViewWillBeginZooming(scrollView, with: scrollView.zoomContainerView)
        scrollView.minimumZoomScale = 0.5
        scrollView.zoomScale = 0.68
        coordinator.scrollViewDidZoom(scrollView)
        scrollView.minimumZoomScale = PhoneMediaViewerGesturePolicy.minimumZoomScale
        scrollView.zoomScale = 1.0
        coordinator.scrollViewDidEndZooming(scrollView, with: scrollView.zoomContainerView, atScale: 1.0)
        drainMain()

        XCTAssertEqual(beganCount, 1, "pinch start should cancel any in-progress pull-down drag")
        XCTAssertEqual(willZoomInCount, 0, "pinching below 1.0x must never hide chrome")
        XCTAssertEqual(restoreCount, 1, "releasing after pinching below 0.92x should restore chrome from immersive mode")
        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001)
    }

    func testPinchZoomInHidesChromeAndReturningToFitWithoutUndershootKeepsImmersive() {
        var willZoomInCount = 0
        var restoreCount = 0
        let scrollView = PhoneZoomingScrollView(frame: CGRect(origin: .zero, size: viewport))
        let coordinator = PhoneNativeZoomScrollView.Coordinator(
            onZoomStateChange: { _ in },
            onZoomGestureBegan: {},
            onWillZoomIn: { willZoomInCount += 1 },
            onPinchBelowFitRelease: { restoreCount += 1 },
            onSingleTap: {}
        )
        scrollView.delegate = coordinator
        coordinator.scrollView = scrollView
        coordinator.configure(
            photoID: "photo",
            ramImage: image(width: 400, height: 300),
            sharpImage: nil,
            sharpVisible: false,
            viewportSize: viewport,
            animation: nil
        )
        scrollView.layoutIfNeeded()

        // Pinch in to 2.4x -> hides chrome.
        coordinator.scrollViewWillBeginZooming(scrollView, with: scrollView.zoomContainerView)
        scrollView.zoomScale = 2.4
        coordinator.scrollViewDidZoom(scrollView)
        coordinator.scrollViewDidEndZooming(scrollView, with: scrollView.zoomContainerView, atScale: 2.4)
        drainMain()
        XCTAssertEqual(willZoomInCount, 1)
        XCTAssertEqual(restoreCount, 0)

        // Pinch back to 1.0x without going below 0.92x -> keeps black immersive mode.
        coordinator.scrollViewWillBeginZooming(scrollView, with: scrollView.zoomContainerView)
        scrollView.zoomScale = 1.0
        coordinator.scrollViewDidZoom(scrollView)
        coordinator.scrollViewDidEndZooming(scrollView, with: scrollView.zoomContainerView, atScale: 1.0)
        drainMain()
        XCTAssertEqual(restoreCount, 0, "returning smoothly to 1.0x must keep immersive mode until single tap or below-fit pinch")
    }

    func testUIKitPagerLandsOnInitialPageHas40PtGapAndSwitchesAtMidpoint() throws {
        let stride: CGFloat = PhoneMediaViewerGesturePolicy.pageStride(viewportWidth: viewport.width)
        XCTAssertEqual(stride, viewport.width + 40.0, accuracy: 0.01)

        // 40% drag stays on page 1; 51% drag switches immediately to page 2.
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.activePageIndex(
                contentOffsetX: stride * 1.40,
                viewportWidth: viewport.width,
                pageCount: 5
            ),
            1
        )
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.activePageIndex(
                contentOffsetX: stride * 1.51,
                viewportWidth: viewport.width,
                pageCount: 5
            ),
            2
        )
        // Logical page offset and midpoint switching stay consistent (UIKit's
        // `flipsHorizontallyInOppositeLayoutDirection` handles RTL rendering).
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.pageOffsetX(
                forIndex: 2,
                viewportWidth: viewport.width,
                pageCount: 5
            ),
            stride * 2,
            accuracy: 0.01
        )
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.activePageIndex(
                contentOffsetX: stride * 2.49,
                viewportWidth: viewport.width,
                pageCount: 5
            ),
            2
        )
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.activePageIndex(
                contentOffsetX: stride * 2.51,
                viewportWidth: viewport.width,
                pageCount: 5
            ),
            3
        )

        // Real UIKit pager container: lands on page index 2 on Frame 0 with
        // exact 40pt inter-page gap between adjacent zoom scroll views.
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let ids = ["p0", "p1", "p2", "p3", "p4"]
        let container = PhonePhotoPagerContainerView(frame: CGRect(origin: .zero, size: viewport))
        container.apply(makePagerConfig(ids: ids, activeID: "p2", thumbnails: session.thumbnails))

        XCTAssertEqual(container.currentIndex, 2)
        XCTAssertEqual(container.collectionView.contentOffset.x, stride * 2, accuracy: 0.5)
        XCTAssertEqual(container.activeCell?.photoID, "p2")
        XCTAssertEqual(container.collectionView.accessibilityValue, "3/5|gap=40")

        // Scroll halfway between page 2 and page 3 and measure the real rendered
        // gap between their PhoneZoomingScrollView frames in container coordinates.
        container.collectionView.contentOffset = CGPoint(x: stride * 2.5, y: 0)
        container.collectionView.layoutIfNeeded()
        let cell2 = try XCTUnwrap(container.collectionView.cellForItem(at: IndexPath(item: 2, section: 0)) as? PhonePhotoPagerCell)
        let cell3 = try XCTUnwrap(container.collectionView.cellForItem(at: IndexPath(item: 3, section: 0)) as? PhonePhotoPagerCell)
        let frame2: CGRect = cell2.scrollView.convert(cell2.scrollView.bounds, to: container)
        let frame3: CGRect = cell3.scrollView.convert(cell3.scrollView.bounds, to: container)
        XCTAssertEqual(frame2.width, viewport.width, accuracy: 0.5)
        XCTAssertEqual(frame3.width, viewport.width, accuracy: 0.5)
        XCTAssertEqual(frame3.minX - frame2.maxX, 40.0, accuracy: 0.5, "adjacent pages must have a 40pt inter-page gap")
    }

    // MARK: Review regression tests (M2, M3, M4, M5, M7, S2, S4)

    /// M2 regression: RTL layout must not double-flip offsets or land on the wrong photo.
    func testUIKitPagerRTLOpensRequestedPhotoWithoutDoubleFlip() throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let stride: CGFloat = PhoneMediaViewerGesturePolicy.pageStride(viewportWidth: viewport.width)
        let ids = ["p0", "p1", "p2", "p3", "p4"]
        let container = PhonePhotoPagerContainerView(frame: CGRect(origin: .zero, size: viewport))
        container.apply(makePagerConfig(ids: ids, activeID: "p1", thumbnails: session.thumbnails, isRightToLeft: true))

        XCTAssertEqual(container.currentIndex, 1)
        XCTAssertEqual(container.collectionView.contentOffset.x, stride, accuracy: 0.5)
        XCTAssertEqual(container.collectionView.indexPathsForVisibleItems.map(\.item), [1])
        XCTAssertEqual(container.activeCell?.photoID, "p1", "RTL must display the requested photo, not its mirror index")
    }

    /// M3 regression: replacing a square thumbnail with a portrait sharp image
    /// under animation must keep `zoomContainerView` centred and never jump to `y = 0`.
    func testAnimatedAspectChangeKeepsZoomContainerCenteredWithoutTopJump() {
        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window: UIWindow = windowScene.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: CGRect(origin: .zero, size: viewport))
        window.frame = CGRect(origin: .zero, size: viewport)
        window.isHidden = false
        let hostVC = UIViewController()
        hostVC.view.frame = CGRect(origin: .zero, size: viewport)
        window.rootViewController = hostVC

        let thumbnail: UIImage = image(width: 300, height: 300)
        let (coordinator, scrollView, _) = makeContainer(image: thumbnail)
        hostVC.view.addSubview(scrollView)
        window.layoutIfNeeded()

        XCTAssertEqual(scrollView.zoomContainerView.center.y, viewport.height / 2, accuracy: 0.5)
        let sharp: UIImage = image(width: 300, height: 450)
        coordinator.configure(
            photoID: "photo",
            ramImage: thumbnail,
            sharpImage: sharp,
            sharpVisible: true,
            viewportSize: viewport,
            animation: Motion.fadeIn
        )

        XCTAssertEqual(scrollView.zoomContainerView.center.y, viewport.height / 2, accuracy: 0.5)
        XCTAssertGreaterThan(scrollView.zoomContainerView.frame.minY, 100, "portrait fit must remain vertically centred, never y=0")
        if let presentation = scrollView.zoomContainerView.layer.presentation() {
            XCTAssertEqual(presentation.position.y, viewport.height / 2, accuracy: 1.0, "animated presentation layer must not jump to y=0")
        }
        scrollView.removeFromSuperview()
        window.isHidden = true
    }

    /// M4 regression: crossing 50% midpoint must never attach the previous page's
    /// video/Live Photo overlay onto the incoming page before SwiftUI updates.
    func testCrossingMidpointDoesNotLeakPreviousPlaybackOverlayOntoNextCell() throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let stride: CGFloat = PhoneMediaViewerGesturePolicy.pageStride(viewportWidth: viewport.width)
        let ids = ["p0", "p1", "p2"]
        var emitted: [String] = []
        let container = PhonePhotoPagerContainerView(frame: CGRect(origin: .zero, size: viewport))
        container.apply(makePagerConfig(
            ids: ids,
            activeID: "p0",
            thumbnails: session.thumbnails,
            activePlaybackOverlay: AnyView(Color.clear),
            onActivePhotoIDChange: { emitted.append($0) }
        ))

        let cell0 = try XCTUnwrap(container.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) as? PhonePhotoPagerCell)
        XCTAssertEqual(cell0.scrollView.zoomContainerView.subviews.count, 3, "p0 should host its active playback overlay")

        container.collectionView.contentOffset = CGPoint(x: stride * 0.60, y: 0)
        container.collectionView.layoutIfNeeded()
        container.scrollViewDidEndDecelerating(container.collectionView)

        let cell1 = try XCTUnwrap(container.collectionView.cellForItem(at: IndexPath(item: 1, section: 0)) as? PhonePhotoPagerCell)
        XCTAssertEqual(cell1.scrollView.zoomContainerView.subviews.count, 2, "p1 must NOT inherit p0's playback overlay before SwiftUI updates")
        XCTAssertTrue(emitted.isEmpty, "callback is dispatched asynchronously on next turn")
        drainMain()
        XCTAssertEqual(emitted, ["p1"])
    }

    /// M5 regression: an unrelated `updateUIView` (`apply`) arriving before the
    /// async `onActivePhotoIDChange` settles must not snap the pager back.
    func testStaleApplyBeforeAsyncCallbackDoesNotSnapPagerBackToPreviousPage() throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let stride: CGFloat = PhoneMediaViewerGesturePolicy.pageStride(viewportWidth: viewport.width)
        let ids = ["p0", "p1", "p2", "p3"]
        var emitted: [String] = []
        let container = PhonePhotoPagerContainerView(frame: CGRect(origin: .zero, size: viewport))
        container.apply(makePagerConfig(
            ids: ids,
            activeID: "p0",
            thumbnails: session.thumbnails,
            onActivePhotoIDChange: { emitted.append($0) }
        ))

        // User finishes swiping from p0 to p1.
        container.collectionView.contentOffset = CGPoint(x: stride, y: 0)
        container.collectionView.layoutIfNeeded()
        container.scrollViewDidEndDecelerating(container.collectionView)
        XCTAssertEqual(container.currentIndex, 1)

        // Before DispatchQueue.main.async runs, an unrelated SwiftUI body triggers
        // `apply` with the still-stale `activePhotoID == "p0"`.
        container.apply(makePagerConfig(
            ids: ids,
            activeID: "p0",
            thumbnails: session.thumbnails,
            onActivePhotoIDChange: { emitted.append($0) }
        ))
        XCTAssertEqual(container.currentIndex, 1, "stale apply must not revert currentIndex to p0")
        XCTAssertEqual(container.collectionView.contentOffset.x, stride, accuracy: 0.5, "stale apply must not snap contentOffset back to p0")

        // Once SwiftUI catches up with p1, a subsequent genuine programmatic jump to p3 works.
        drainMain()
        XCTAssertEqual(emitted, ["p1"])
        container.apply(makePagerConfig(ids: ids, activeID: "p1", thumbnails: session.thumbnails))
        container.apply(makePagerConfig(ids: ids, activeID: "p3", thumbnails: session.thumbnails))
        XCTAssertEqual(container.currentIndex, 3)
        XCTAssertEqual(container.collectionView.contentOffset.x, stride * 3, accuracy: 0.5)
    }

    /// M7 regression: opening index K=2000 in a 4,033-photo library must
    /// materialize only page 2000 immediately and never dequeue or decode page 0.
    func testOpeningDeepIndexLandsDirectlyWithoutDequeuingOrDecodingIndexZero() throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: false)
        let ids: [String] = (0..<4033).map { "bulk-\($0)" }
        let stride: CGFloat = PhoneMediaViewerGesturePolicy.pageStride(viewportWidth: viewport.width)
        let container = PhonePhotoPagerContainerView(frame: CGRect(origin: .zero, size: viewport))
        container.apply(makePagerConfig(ids: ids, activeID: ids[2000], thumbnails: session.thumbnails))

        // Immediately upon `apply` returning (without any extra layout pass):
        XCTAssertEqual(container.currentIndex, 2000)
        XCTAssertEqual(container.collectionView.contentOffset.x, stride * 2000, accuracy: 0.5)
        XCTAssertEqual(container.activeCell?.photoID, ids[2000], "activeCell must already be materialized at K=2000")
        XCTAssertEqual(container.collectionView.indexPathsForVisibleItems.map(\.item), [2000], "page 0 must never be dequeued")

        drainMain()
        let longEdge: Int = PhoneThumbnails.quantizedScreenLongEdge(for: viewport, scale: 3)
        XCTAssertNil(
            session.thumbnails.cachedImage(for: ids[0], longEdgePixels: longEdge),
            "page 0 must not be decoded when opening page 2000"
        )
    }

    /// S2 regression: a neighbor cell preloaded while inactive must still sample
    /// and report `photoBrightness` once the user pages onto it.
    func testPreloadedNeighborResamplesBrightnessWhenActivated() throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let stride: CGFloat = PhoneMediaViewerGesturePolicy.pageStride(viewportWidth: viewport.width)
        let brightImage = solidImage(color: .white, width: 200, height: 200)
        let darkImage = solidImage(color: .black, width: 200, height: 200)
        session.thumbnails.registerHotTexture(for: "p0", image: brightImage)
        session.thumbnails.registerHotTexture(for: "p1", image: darkImage)

        var reportedBrightness: [Double] = []
        let container = PhonePhotoPagerContainerView(frame: CGRect(origin: .zero, size: viewport))
        container.apply(makePagerConfig(
            ids: ["p0", "p1"],
            activeID: "p0",
            thumbnails: session.thumbnails,
            onBrightnessChange: { if let v = $0 { reportedBrightness.append(v) } }
        ))
        // Bring p1 partially on screen so its cell configures while inactive.
        container.collectionView.contentOffset = CGPoint(x: stride * 0.30, y: 0)
        container.collectionView.layoutIfNeeded()
        drainMain()
        let countBeforeActivation = reportedBrightness.count

        // Now activate p1: brightness must be sampled for p1 even though its loadKey already matched.
        container.apply(makePagerConfig(
            ids: ["p0", "p1"],
            activeID: "p1",
            thumbnails: session.thumbnails,
            onBrightnessChange: { if let v = $0 { reportedBrightness.append(v) } }
        ))
        drainMain()
        XCTAssertGreaterThan(reportedBrightness.count, countBeforeActivation, "activating a preloaded neighbor must sample its brightness")
        XCTAssertLessThan(reportedBrightness.last ?? 1.0, 0.2, "dark p1 photo should report low luminance")
    }

    /// S4 regression: an upper-bound >4x zoom bounce after a brief early
    /// undershoot must not trigger `onPinchBelowFitRelease`.
    func testUpperZoomBounceAfterEarlyUndershootDoesNotRestoreChrome() {
        var restoreCount = 0
        let scrollView = PhoneZoomingScrollView(frame: CGRect(origin: .zero, size: viewport))
        let coordinator = PhoneNativeZoomScrollView.Coordinator(
            onZoomStateChange: { _ in },
            onZoomGestureBegan: {},
            onWillZoomIn: {},
            onPinchBelowFitRelease: { restoreCount += 1 },
            onSingleTap: {}
        )
        scrollView.delegate = coordinator
        coordinator.scrollView = scrollView
        coordinator.configure(
            photoID: "photo",
            ramImage: image(width: 400, height: 300),
            sharpImage: nil,
            sharpVisible: false,
            viewportSize: viewport,
            animation: nil
        )
        scrollView.layoutIfNeeded()

        coordinator.scrollViewWillBeginZooming(scrollView, with: scrollView.zoomContainerView)
        scrollView.minimumZoomScale = 0.5
        scrollView.zoomScale = 0.90
        coordinator.scrollViewDidZoom(scrollView)
        scrollView.minimumZoomScale = PhoneMediaViewerGesturePolicy.minimumZoomScale
        scrollView.zoomScale = 4.0
        coordinator.scrollViewDidZoom(scrollView)
        coordinator.scrollViewDidEndZooming(scrollView, with: scrollView.zoomContainerView, atScale: 4.0)
        drainMain()

        XCTAssertEqual(restoreCount, 0, "zooming past 4x after a slight initial undershoot must never restore chrome")
    }

    /// P3-1 regression: `zoomedThreshold` aligns with the `settledScale` snap
    /// boundary (1.05x) so slight two-finger jitter inside 1.0–1.05x neither
    /// hides chrome nor sticks zoomed on release, while real zoom >= 1.05x
    /// enters zoomed/immersive mode normally.
    func testMicroPinchWithinDeadzoneDoesNotHideChromeOrStickZoomed() {
        for scale: CGFloat in [0.90, 1.00, 1.01, 1.03, 1.049, 1.05, 1.20, 2.0] {
            let zoomed: Bool = PhoneMediaViewerGesturePolicy.isZoomed(scale)
            let settled: CGFloat = PhoneMediaViewerGesturePolicy.settledScale(scale)
            XCTAssertEqual(
                zoomed,
                settled > PhoneMediaViewerGesturePolicy.minimumZoomScale,
                "isZoomed(\(scale)) must agree with settledScale(\(scale)) == \(settled)"
            )
        }

        var zoomStates: [Bool] = []
        var willZoomInCount = 0
        var restoreCount = 0
        let scrollView = PhoneZoomingScrollView(frame: CGRect(origin: .zero, size: viewport))
        let coordinator = PhoneNativeZoomScrollView.Coordinator(
            onZoomStateChange: { zoomStates.append($0) },
            onZoomGestureBegan: {},
            onWillZoomIn: { willZoomInCount += 1 },
            onPinchBelowFitRelease: { restoreCount += 1 },
            onSingleTap: {}
        )
        scrollView.delegate = coordinator
        coordinator.scrollView = scrollView
        coordinator.configure(
            photoID: "photo",
            ramImage: image(width: 400, height: 300),
            sharpImage: nil,
            sharpVisible: false,
            viewportSize: viewport,
            animation: nil
        )
        scrollView.layoutIfNeeded()

        // Slight two-finger jitter into 1.02–1.04x then release -> snaps back to
        // 1.0x without hiding chrome or entering zoomed state.
        coordinator.scrollViewWillBeginZooming(scrollView, with: scrollView.zoomContainerView)
        scrollView.zoomScale = 1.02
        coordinator.scrollViewDidZoom(scrollView)
        scrollView.zoomScale = 1.04
        coordinator.scrollViewDidZoom(scrollView)
        coordinator.scrollViewDidEndZooming(scrollView, with: scrollView.zoomContainerView, atScale: 1.04)
        drainMain()

        XCTAssertEqual(willZoomInCount, 0, "micro-pinch below 1.05x must never hide chrome")
        XCTAssertEqual(restoreCount, 0)
        XCTAssertEqual(zoomStates, [], "micro-pinch below 1.05x must not report zoomed")
        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001, "micro-pinch must snap back to 1.0x")

        // Slight outward jitter followed by slight inward jitter (1.03x -> 0.95x)
        // never flashes/hides chrome.
        coordinator.scrollViewWillBeginZooming(scrollView, with: scrollView.zoomContainerView)
        scrollView.zoomScale = 1.03
        coordinator.scrollViewDidZoom(scrollView)
        scrollView.minimumZoomScale = 0.5
        scrollView.zoomScale = 0.95
        coordinator.scrollViewDidZoom(scrollView)
        scrollView.minimumZoomScale = PhoneMediaViewerGesturePolicy.minimumZoomScale
        scrollView.zoomScale = 1.0
        coordinator.scrollViewDidEndZooming(scrollView, with: scrollView.zoomContainerView, atScale: 1.0)
        drainMain()

        XCTAssertEqual(willZoomInCount, 0, "1.03x -> 0.95x jitter must never hide chrome")
        XCTAssertEqual(restoreCount, 0)
        XCTAssertEqual(zoomStates, [])

        // resetZoom resets even a sub-threshold scale cleanly back to 1.0x.
        scrollView.zoomScale = 1.03
        coordinator.resetZoom(animated: false)
        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001)

        // Real zoom past 1.05x enters zoomed/immersive mode as expected.
        coordinator.scrollViewWillBeginZooming(scrollView, with: scrollView.zoomContainerView)
        scrollView.zoomScale = 1.12
        coordinator.scrollViewDidZoom(scrollView)
        coordinator.scrollViewDidEndZooming(scrollView, with: scrollView.zoomContainerView, atScale: 1.12)
        drainMain()

        XCTAssertEqual(willZoomInCount, 1, "zooming past 1.05x must hide chrome")
        XCTAssertEqual(zoomStates, [true])
        XCTAssertEqual(scrollView.zoomScale, 1.12, accuracy: 0.001)
    }

    private func makePagerConfig(
        ids: [String],
        activeID: String,
        thumbnails: PhoneThumbnails,
        isRightToLeft: Bool = false,
        activePlaybackOverlay: AnyView? = nil,
        onActivePhotoIDChange: @escaping (String) -> Void = { _ in },
        onBrightnessChange: @escaping (Double?) -> Void = { _ in }
    ) -> PhonePhotoPagerConfiguration {
        PhonePhotoPagerConfiguration(
            photoIDs: ids,
            activePhotoID: activeID,
            viewportSize: viewport,
            displayScale: 3,
            activeThumbnailEdition: 0,
            isScrollEnabled: true,
            isZoomEnabled: true,
            reduceMotion: false,
            resetZoomToken: 0,
            isRightToLeft: isRightToLeft,
            thumbnails: thumbnails,
            activePlaybackOverlay: activePlaybackOverlay,
            onActivePhotoIDChange: onActivePhotoIDChange,
            onBrightnessChange: onBrightnessChange,
            onAspectRatioChange: { _, _ in },
            onZoomStateChange: { _ in },
            onZoomGestureBegan: {},
            onWillZoomIn: {},
            onPinchBelowFitRelease: {},
            onSingleTap: {}
        )
    }

    private func solidImage(color: UIColor, width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    // MARK: Helpers

    private final class Recorder {
        var values: [Bool] = []
    }

    private func makeContainer(image: UIImage) -> (PhoneNativeZoomScrollView.Coordinator, PhoneZoomingScrollView, Recorder) {
        let recorder = Recorder()
        let scrollView = PhoneZoomingScrollView(frame: CGRect(origin: .zero, size: viewport))
        let coordinator = PhoneNativeZoomScrollView.Coordinator(
            onZoomStateChange: { recorder.values.append($0) },
            onWillZoomIn: {},
            onSingleTap: {}
        )
        scrollView.delegate = coordinator
        coordinator.scrollView = scrollView
        coordinator.configure(
            photoID: "photo",
            ramImage: image,
            sharpImage: nil,
            sharpVisible: false,
            viewportSize: viewport,
            animation: nil
        )
        scrollView.layoutIfNeeded()
        addTeardownBlock { _ = coordinator }
        return (coordinator, scrollView, recorder)
    }

    private func assertFittedAndCentred(_ scrollView: PhoneZoomingScrollView, imageSize: CGSize, file: StaticString = #filePath, line: UInt = #line) {
        let fitted: CGSize = PhoneMediaViewerGesturePolicy.aspectFitSize(imageSize: imageSize, in: viewport)
        let frame: CGRect = scrollView.zoomContainerView.frame
        XCTAssertEqual(frame.width, fitted.width, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(frame.height, fitted.height, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(frame.midX, viewport.width / 2, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(frame.midY, viewport.height / 2, accuracy: 0.01, file: file, line: line)
    }

    private func image(width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { _ in }
    }

    private func drainMain() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
}
