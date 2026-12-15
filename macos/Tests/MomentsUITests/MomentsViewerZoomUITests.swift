import AppKit
import XCTest

/// The viewer's photo in the system zoom container (maple 2026-12-12): a pinch
/// keeps the point under the fingers, zooming back out stays centred, a double
/// click closes back to the grid (aligned with Apple Photos), and at fit two
/// fingers sideways turn the page while a zoomed photo pans instead.
///
/// Pinches and two-finger scrolls are made inside the app by the DEBUG-only
/// `UITestGestures` (`-MomentsUITestGestures`): XCUITest has no pinch on the
/// Mac, and a headless VM drops trackpad events posted from outside. Where
/// the photo is comes from the DEBUG-only `debug.viewerZoom` element.
final class MomentsViewerZoomUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testPinchKeepsThePointUnderTheFingersAndZoomingOutStaysCentred() throws {
        let app = launch()
        let image = openFirstPhoto(app)
        let before = try state(app)
        XCTAssertEqual(image.value as? String, "100%")
        // A point on the photo's upper left, away from its edges.
        let finger = before.screenPoint(photoX: 0.35, photoY: 0.4, in: image.frame)

        pinch(app, total: 1.5, steps: 40, at: finger)
        let zoomed = try state(app)
        XCTAssertGreaterThan(zoomed.scale, 2, "The pinch did not zoom in")
        XCTAssertEqual(image.value as? String, percent(zoomed.scale), "VoiceOver does not hear the zoom")
        XCTAssertLessThan(zoomed.visible.width, 1, "The zoomed photo should be wider than the window")
        XCTAssertLessThan(zoomed.visible.height, 1, "The zoomed photo should be taller than the window")
        let under = zoomed.photoPoint(at: finger, in: image.frame)
        XCTAssertEqual(under.x, 0.35, accuracy: 0.01, "The point under the fingers moved away across")
        XCTAssertEqual(under.y, 0.4, accuracy: 0.01, "The point under the fingers moved away up or down")
        XCTAssertLessThan(zoomed.pinchDrift, 2, "The point under the fingers drifted by \(zoomed.pinchDrift) pt")
        capture(app, "viewer-zoom-01-pinched")

        // Far past the most: it stops at 500%.
        pinch(app, total: 4, steps: 50, at: finger)
        XCTAssertEqual(image.value as? String, "500%")

        // Far below fit: back to 100%, centred all the way, not off to a corner.
        pinch(app, total: -3, steps: 60, at: finger)
        let fitted = try state(app)
        XCTAssertEqual(image.value as? String, "100%")
        XCTAssertLessThan(fitted.pinchOffCentre, 1, "While zooming out the photo left the centre by \(fitted.pinchOffCentre) pt")
        XCTAssertEqual(fitted.visible.midX, 0.5, accuracy: 0.002, "At fit the photo is not centred across")
        XCTAssertEqual(fitted.visible.midY, 0.5, accuracy: 0.002, "At fit the photo is not centred up and down")
        capture(app, "viewer-zoom-02-back-to-fit")
    }

    func testDoubleClickClosesTheViewer() throws {
        let app = launch()
        let viewer = app.descendants(matching: .any).matching(identifier: "viewer").firstMatch
        let trace = app.descendants(matching: .any).matching(identifier: "debug.viewerFlight").firstMatch
        XCTAssertTrue(trace.waitForExistence(timeout: timeout))

        // At fit: double click closes back to the grid and flies back into the cell.
        let image = openFirstPhoto(app)
        XCTAssertEqual(image.value as? String, "100%")
        let centre = image.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        centre.doubleClick()
        XCTAssertTrue(viewer.waitForNonExistence(timeout: timeout), "A double click at fit did not close the viewer")
        XCTAssertTrue(wait(for: trace, NSPredicate(format: "label CONTAINS %@", "close:landed")),
                      "Double-click close at fit did not fly back to the grid: \(trace.label)")
        XCTAssertTrue(trace.label.contains("close:flew "), "Expected close:flew in \(trace.label)")
        capture(app, "viewer-zoom-03-double-click-closed")

        // While zoomed: double click also closes back to the grid.
        settle(NSEvent.doubleClickInterval + 0.3)
        let zoomedImage = openFirstPhoto(app)
        app.typeKey("=", modifierFlags: .command)
        XCTAssertTrue(wait(for: zoomedImage, valueNot: "100%"), "⌘= did not zoom in")
        settle(0.4)
        let zoomedCentre = zoomedImage.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        zoomedCentre.doubleClick()
        XCTAssertTrue(viewer.waitForNonExistence(timeout: timeout), "A double click while zoomed did not close the viewer")
        capture(app, "viewer-zoom-03b-double-click-zoomed-closed")
    }

    func testTwoFingersSidewaysTurnThePageAtFitAndPanAZoomedPhoto() throws {
        let app = launch()
        let image = openFirstPhoto(app)
        let counter = app.descendants(matching: .any).matching(identifier: "viewer.counter").firstMatch
        XCTAssertTrue(counter.waitForExistence(timeout: timeout))
        let first = counter.value as? String
        let centre = CGPoint(x: image.frame.midX, y: image.frame.midY)

        // At fit: fingers to the left show the next photo, to the right the one before.
        scroll(app, at: centre, steps: 14, dx: 18, dy: 0, momentum: false)
        XCTAssertTrue(wait(for: counter, valueNot: first), "Two fingers sideways at fit did not turn the page")
        XCTAssertEqual(image.value as? String, "100%", "The next photo should open at fit")
        settle(0.8)
        scroll(app, at: centre, steps: 14, dx: -18, dy: 0, momentum: false)
        XCTAssertTrue(wait(for: counter, value: first ?? ""), "Two fingers the other way did not come back")
        settle(0.8)

        // Zoomed: the same movement pans the photo and stays on it.
        app.typeKey("=", modifierFlags: .command)
        XCTAssertTrue(wait(for: image, valueNot: "100%"), "⌘= did not zoom in")
        settle(0.5)
        let before = try state(app)
        scroll(app, at: centre, steps: 10, dx: 20, dy: 0, momentum: true)
        settle(1.2)
        let after = try state(app)
        XCTAssertEqual(counter.value as? String, first, "A zoomed photo turned the page instead of panning")
        XCTAssertNotEqual(after.visible.minX, before.visible.minX, accuracy: 0.001, "Two fingers did not pan the zoomed photo")
        capture(app, "viewer-zoom-04-panned")
    }

    // MARK: Helpers

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-MomentsUITestGestures", "-MomentsUITestForceMotion",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout))
        return app
    }

    private func openFirstPhoto(_ app: XCUIApplication) -> XCUIElement {
        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo.")).element(boundBy: 0)
        XCTAssertTrue(photo.waitForExistence(timeout: timeout), "The Library shows no photos")
        app.assertForeground()
        photo.doubleClick()
        let image = app.descendants(matching: .any).matching(identifier: "viewer.image").firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: timeout), "The photo did not open")
        // Past the flight and the sharp image's fade.
        settle(1.2)
        image.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        return image
    }

    private func pinch(_ app: XCUIApplication, total: Double, steps: Int, at point: CGPoint) {
        send("pinch \(total) \(steps) \(point.x) \(point.y)")
        settle(Double(steps) * 0.02 + 0.8)
    }

    private func scroll(_ app: XCUIApplication, at point: CGPoint, steps: Int, dx: Double, dy: Double, momentum: Bool) {
        send("scroll \(point.x) \(point.y) \(steps) \(dx) \(dy) \(momentum ? 1 : 0)")
        settle(Double(steps) * 0.02 + (momentum ? 0.8 : 0.2))
    }

    private func send(_ command: String) {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("moments.uitest.gesture"), object: command, userInfo: nil, deliverImmediately: true)
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func wait(for element: XCUIElement, value: String) -> Bool {
        wait(for: element, NSPredicate(format: "value == %@", value))
    }

    private func wait(for element: XCUIElement, valueNot value: String?) -> Bool {
        wait(for: element, NSPredicate(format: "value != %@", value ?? ""))
    }

    private func wait(for element: XCUIElement, _ predicate: NSPredicate) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func percent(_ scale: Double) -> String { "\(Int((scale * 100).rounded()))%" }

    private func state(_ app: XCUIApplication) throws -> ZoomState {
        let debug = app.descendants(matching: .any).matching(identifier: "debug.viewerZoom").firstMatch
        XCTAssertTrue(debug.waitForExistence(timeout: timeout), "No debug.viewerZoom (a DEBUG build is needed)")
        return try XCTUnwrap(ZoomState(debug.label), "Could not read \(debug.label)")
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        // Only the app's window, never the rest of the desktop.
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// `debug.viewerZoom`'s label: "zoom s=… vis=x,y,w,h fit=x,y,w,h view=w,h
/// pinchOffCentre=… pinchDrift=…". `visible` is the part of the photo shown,
/// in 0…1 of its size from the top left; `fit` the photo's frame at fit and
/// `view` the zoom container's size, in its own points.
private struct ZoomState {
    let scale: Double
    let visible: CGRect
    let fit: CGRect
    let view: CGSize
    let pinchOffCentre: Double
    let pinchDrift: Double

    init?(_ label: String) {
        var fields: [String: [Double]] = [:]
        for part in label.split(separator: " ") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            fields[String(pair[0])] = pair[1].split(separator: ",").compactMap { Double($0) }
        }
        guard let s = fields["s"]?.first, let vis = fields["vis"], vis.count == 4,
              let fit = fields["fit"], fit.count == 4, let view = fields["view"], view.count == 2 else { return nil }
        scale = s
        visible = CGRect(x: vis[0], y: vis[1], width: vis[2], height: vis[3])
        self.fit = CGRect(x: fit[0], y: fit[1], width: fit[2], height: fit[3])
        self.view = CGSize(width: view[0], height: view[1])
        pinchOffCentre = fields["pinchOffCentre"]?.first ?? .infinity
        pinchDrift = fields["pinchDrift"]?.first ?? .infinity
    }

    /// The screen point over the photo's point (x, y in 0…1 of the photo).
    func screenPoint(photoX x: Double, photoY y: Double, in frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX + (frame.width / view.width) * (fit.minX + fit.width * x),
                y: frame.minY + (frame.height / view.height) * (fit.minY + fit.height * y))
    }

    /// The photo's point (0…1) under a screen point, from the part shown.
    func photoPoint(at point: CGPoint, in frame: CGRect) -> CGPoint {
        let u = (point.x - frame.minX) / frame.width
        let v = (point.y - frame.minY) / frame.height
        return CGPoint(x: visible.minX + u * visible.width, y: visible.minY + v * visible.height)
    }
}
