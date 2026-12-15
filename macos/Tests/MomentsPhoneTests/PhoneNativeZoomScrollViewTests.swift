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
        // RTL symmetry.
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.pageOffsetX(
                forIndex: 0,
                viewportWidth: viewport.width,
                pageCount: 5,
                isRightToLeft: true
            ),
            stride * 4,
            accuracy: 0.01
        )
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.activePageIndex(
                contentOffsetX: stride * 2.49,
                viewportWidth: viewport.width,
                pageCount: 5,
                isRightToLeft: true
            ),
            2
        )
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.activePageIndex(
                contentOffsetX: stride * 3.49,
                viewportWidth: viewport.width,
                pageCount: 5,
                isRightToLeft: true
            ),
            1
        )

        // Real UIKit pager container: lands on page index 2 on Frame 0 with
        // exact 40pt inter-page gap between adjacent zoom scroll views.
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let ids = ["p0", "p1", "p2", "p3", "p4"]
        let container = PhonePhotoPagerContainerView(frame: CGRect(origin: .zero, size: viewport))
        container.apply(PhonePhotoPagerConfiguration(
            photoIDs: ids,
            activePhotoID: "p2",
            viewportSize: viewport,
            displayScale: 3,
            activeThumbnailEdition: 0,
            isScrollEnabled: true,
            isZoomEnabled: true,
            reduceMotion: false,
            resetZoomToken: 0,
            isRightToLeft: false,
            thumbnails: session.thumbnails,
            activePlaybackOverlay: nil,
            onActivePhotoIDChange: { _ in },
            onBrightnessChange: { _ in },
            onAspectRatioChange: { _, _ in },
            onZoomStateChange: { _ in },
            onZoomGestureBegan: {},
            onWillZoomIn: {},
            onPinchBelowFitRelease: {},
            onSingleTap: {}
        ))
        container.layoutIfNeeded()
        container.collectionView.layoutIfNeeded()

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
