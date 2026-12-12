import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import XCTest
@testable import MomentsCore

final class PhotoZoomGeometryTests: XCTestCase {
    // A 400×300 photo fitted into a 500×500 window: smaller than the window
    // up and down until about 1.67×.
    private let content = CGSize(width: 400, height: 300)
    private let viewport = CGSize(width: 500, height: 500)

    private func visible(_ scale: Double) -> CGSize {
        CGSize(width: viewport.width / CGFloat(scale), height: viewport.height / CGFloat(scale))
    }

    /// Where the photo's point `anchor` is in the window, in window points.
    private func onScreen(_ anchor: CGPoint, origin: CGPoint, scale: Double) -> CGPoint {
        CGPoint(x: (anchor.x - origin.x) * CGFloat(scale), y: (anchor.y - origin.y) * CGFloat(scale))
    }

    func testAtFitThePhotoIsCentredBothWays() {
        let origin = PhotoZoomGeometry.clampedOrigin(CGPoint(x: 37, y: -80), visible: visible(1), content: content)
        XCTAssertEqual(origin.x, -50, accuracy: 0.001)
        XCTAssertEqual(origin.y, -100, accuracy: 0.001)
    }

    func testAPinchKeepsThePointUnderTheFingers() {
        // The fingers rest on the photo's upper left, as in the recording.
        let start = PhotoZoomGeometry.clampedOrigin(.zero, visible: visible(1), content: content)
        let anchor = CGPoint(x: 120, y: 100)
        let finger = onScreen(anchor, origin: start, scale: 1)
        // Step by step, each step clamped, as the scroll view does it.
        var origin = start
        var scale = 1.0
        while scale < 2.5 {
            scale = min(2.5, scale * 1.04)
            let free = PhotoZoomGeometry.anchoredOrigin(anchor: anchor, startOrigin: start, startScale: 1, scale: scale)
            origin = PhotoZoomGeometry.clampedOrigin(free, visible: visible(scale), content: content)
        }
        let end = onScreen(anchor, origin: origin, scale: scale)
        XCTAssertEqual(end.x, finger.x, accuracy: 0.5, "The point moved away across")
        XCTAssertEqual(end.y, finger.y, accuracy: 0.5, "The point moved away up or down")
    }

    func testStepByStepFromTheClampedPlaceWouldDrift() {
        // What the prototype did: each step zooms around the point from where
        // the previous step was clamped to. Up and down it loses the point.
        let start = PhotoZoomGeometry.clampedOrigin(.zero, visible: visible(1), content: content)
        let anchor = CGPoint(x: 120, y: 100)
        let finger = onScreen(anchor, origin: start, scale: 1)
        var origin = start
        var scale = 1.0
        while scale < 2.5 {
            let next = min(2.5, scale * 1.04)
            let free = PhotoZoomGeometry.anchoredOrigin(anchor: anchor, startOrigin: origin, startScale: scale, scale: next)
            origin = PhotoZoomGeometry.clampedOrigin(free, visible: visible(next), content: content)
            scale = next
        }
        let end = onScreen(anchor, origin: origin, scale: scale)
        XCTAssertGreaterThan(abs(end.y - finger.y), 20, "The test no longer shows the drift it guards against")
    }

    func testZoomingOutStaysCentredAllTheWay() {
        // From 3× at the corner, pinching back to fit: each step the photo is
        // centred in every direction where it is smaller than the window.
        let anchor = CGPoint(x: 380, y: 20)
        var scale = 3.0
        let start = PhotoZoomGeometry.clampedOrigin(CGPoint(x: 300, y: 0), visible: visible(scale), content: content)
        let startScale = scale
        while scale > 1 {
            scale = max(1, scale / 1.06)
            let free = PhotoZoomGeometry.anchoredOrigin(anchor: anchor, startOrigin: start, startScale: startScale, scale: scale)
            let origin = PhotoZoomGeometry.clampedOrigin(free, visible: visible(scale), content: content)
            let size = visible(scale)
            if size.width >= content.width {
                XCTAssertEqual(origin.x + size.width / 2, content.width / 2, accuracy: 0.001, "Off centre across at \(scale)")
            }
            if size.height >= content.height {
                XCTAssertEqual(origin.y + size.height / 2, content.height / 2, accuracy: 0.001, "Off centre up and down at \(scale)")
            }
            XCTAssertGreaterThanOrEqual(origin.x, min(0, (content.width - size.width) / 2) - 0.001)
            XCTAssertLessThanOrEqual(origin.x + size.width, max(content.width, (content.width + size.width) / 2) + 0.001)
        }
        XCTAssertEqual(scale, 1)
    }

    func testTheWindowStaysOnThePhotoWhenZoomed() {
        let size = visible(4)
        let far = PhotoZoomGeometry.clampedOrigin(CGPoint(x: 1000, y: -1000), visible: size, content: content)
        XCTAssertEqual(far.x, content.width - size.width, accuracy: 0.001)
        XCTAssertEqual(far.y, 0, accuracy: 0.001)
    }

    func testScalesAndReadout() {
        XCTAssertEqual(PhotoZoomGeometry.clampedScale(40), 5)
        XCTAssertEqual(PhotoZoomGeometry.clampedScale(0.2), 1)
        XCTAssertEqual(PhotoZoomGeometry.settledScale(afterPinch: 1.02), 1)
        XCTAssertEqual(PhotoZoomGeometry.settledScale(afterPinch: 2.4), 2.4)
        XCTAssertEqual(PhotoZoomGeometry.doubleClickTarget(from: 1), 2)
        XCTAssertEqual(PhotoZoomGeometry.doubleClickTarget(from: 2.6), 1)
        XCTAssertEqual(PhotoZoomGeometry.percent(2.5), "250%")
        XCTAssertEqual(PhotoZoomGeometry.percent(1), "100%")
    }
}
