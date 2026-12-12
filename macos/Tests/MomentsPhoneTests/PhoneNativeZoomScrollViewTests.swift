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
