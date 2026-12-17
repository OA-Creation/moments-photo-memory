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
        app.terminate()

        // While viewing a non-cover burst shot: double click routes through PhotoViewer.close()
        // and flies back into the stack's grid cell.
        let burstApp = XCUIApplication()
        burstApp.launchArguments = ["-MomentsUITesting", "-MomentsUITestGestures", "-MomentsUITestForceMotion",
                                    "-MomentsUITestBurst", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        burstApp.launch()
        burstApp.activate()
        XCTAssertTrue(burstApp.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(burstApp.windows.firstMatch.waitForExistence(timeout: timeout))
        burstApp.openMomentsLibrary(timeout: timeout)
        let burstTrace = burstApp.descendants(matching: .any).matching(identifier: "debug.viewerFlight").firstMatch
        XCTAssertTrue(burstTrace.waitForExistence(timeout: timeout))
        let burstPhoto = burstApp.descendants(matching: .any).matching(identifier: "library.photo.demo-burst-1").firstMatch
        XCTAssertTrue(burstPhoto.waitForExistence(timeout: timeout))
        burstPhoto.doubleClick()
        let burstImage = burstApp.descendants(matching: .any).matching(identifier: "viewer.image").firstMatch
        XCTAssertTrue(burstImage.waitForExistence(timeout: timeout))
        settle(1.0)
        // Advance to shot 2 of the burst (not the cover cell in the grid), then double-click close.
        burstApp.typeKey(.rightArrow, modifierFlags: [])
        settle(0.4)
        burstImage.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleClick()
        let burstViewer = burstApp.descendants(matching: .any).matching(identifier: "viewer").firstMatch
        XCTAssertTrue(burstViewer.waitForNonExistence(timeout: timeout), "Double click on burst shot did not close viewer")
        XCTAssertTrue(wait(for: burstTrace, NSPredicate(format: "label CONTAINS %@", "close:landed")),
                      "Double-click close on burst shot did not fly back to the stack cell: \(burstTrace.label)")
        XCTAssertTrue(burstTrace.label.contains("close:flew "), "Expected close:flew for burst shot in \(burstTrace.label)")
        burstApp.terminate()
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

    /// Regression test for maple's double-click open stutter on a large 2,500+
    /// library: verifies opening both an already-selected photo (whose first
    /// click deselects it) and a warm photo completes in a single hero flight
    /// leg (`retargets == 1`, `photoMoved == 1`) without mid-flight restarts,
    /// long main-thread stalls, or dropped frames, and upgrades interactive
    /// controls cleanly after landing.
    func testDoubleClickOpenOnLargeLibraryStaysSmoothWithoutMidFlightRetargets() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-MomentsUITestGestures",
            "-MomentsUITestForceMotion",
            "-MomentsUITestStressCount", "2500",
            "-MomentsUITestChapters", "30",
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN"
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: timeout))
        app.openMomentsLibrary(timeout: timeout)

        let photos = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
        XCTAssertTrue(photos.element(boundBy: 0).waitForExistence(timeout: 30), "2,500-photo synthetic library did not load")
        let viewer = app.descendants(matching: .any).matching(identifier: "viewer").firstMatch
        let selectionCount = app.descendants(matching: .any).matching(identifier: "library.selectionCount").firstMatch
        XCTAssertTrue(selectionCount.waitForExistence(timeout: timeout), "Library selection count probe missing")
        // Allow initial background grid warm-up to settle before timing opens.
        settle(2.5)

        // Capture click coordinates ahead of time and deliver clicks via
        // `UITestGestures` (`NSApp.postEvent`) so XCUITest's post-click
        // idle-wait accessibility walk does not stall the app mid-flight.
        let p0 = photos.element(boundBy: 0).frame
        let p1 = photos.element(boundBy: 1).frame
        let p2 = photos.element(boundBy: 2).frame

        // 1. Cold open warm-up (photo 0): verify single-leg flight, then close.
        send("doubleClick \(p0.midX) \(p0.midY)")
        let coldMetrics = try waitForOpenMetrics(app, afterSequence: 0)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(viewer.waitForNonExistence(timeout: timeout), "Viewer did not close after cold open")
        settle(0.3)

        // 2. Already-selected photo double-click (exact recording scenario):
        // first click deselects photo 1; second click must still launch on Frame 0.
        send("click \(p1.midX) \(p1.midY)")
        XCTAssertTrue(wait(for: selectionCount, value: "1"), "Clicking photo 1 did not select it before double-click")
        send("doubleClick \(p1.midX) \(p1.midY)")
        let selectedMetrics = try waitForOpenMetrics(app, afterSequence: coldMetrics.sequence)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(viewer.waitForNonExistence(timeout: timeout), "Viewer did not close after selected-photo open")
        settle(0.3)

        // 3. Warm open (photo 2): verify smooth single-leg open and interactive upgrade after landing.
        send("doubleClick \(p2.midX) \(p2.midY)")
        let warmMetrics = try waitForOpenMetrics(app, afterSequence: selectedMetrics.sequence)

        let summary = "cold=\(coldMetrics.raw) | selected=\(selectedMetrics.raw) | warm=\(warmMetrics.raw)"
        print("VIEWER-OPEN-METRICS " + summary)
        let note = XCTAttachment(string: summary)
        note.name = "viewer-open-metrics-2500"
        note.lifetime = .keepAlways
        add(note)

        let strict = ProcessInfo.processInfo.environment["MOMENTS_VIEWER_OPEN_BENCH_STRICT"] == "1"

        // Structural guarantees: single GPU flight leg, single geometry report, no cell-remount stall.
        XCTAssertEqual(coldMetrics.kind, "OPEN")
        XCTAssertEqual(coldMetrics.retargets, 1, "Cold open triggered mid-flight hero retargets: \(coldMetrics.raw)")
        XCTAssertEqual(coldMetrics.photoMoved, 1, "Cold open spammed photoMoved during card scale transition: \(coldMetrics.raw)")

        XCTAssertGreaterThan(selectedMetrics.sequence, coldMetrics.sequence)
        XCTAssertEqual(selectedMetrics.kind, "OPEN")
        XCTAssertEqual(selectedMetrics.retargets, 1, "Selected-photo open retargeted mid-flight: \(selectedMetrics.raw)")
        XCTAssertEqual(selectedMetrics.photoMoved, 1, "Selected-photo open spammed photoMoved: \(selectedMetrics.raw)")
        XCTAssertLessThan(selectedMetrics.landMs, 750, "Selected-photo open waited for cell remount or restarted: \(selectedMetrics.raw)")

        XCTAssertGreaterThan(warmMetrics.sequence, selectedMetrics.sequence)
        XCTAssertEqual(warmMetrics.kind, "OPEN")
        XCTAssertEqual(warmMetrics.retargets, 1, "Warm open retargeted mid-flight: \(warmMetrics.raw)")
        XCTAssertEqual(warmMetrics.photoMoved, 1, "Warm open spammed photoMoved: \(warmMetrics.raw)")
        XCTAssertLessThan(warmMetrics.landMs, 700, "Warm open flight stretched past settling duration: \(warmMetrics.raw)")

        // Strict frame & stall targets (≤ 33 ms frame, ≤ 50 ms main-thread stall) are
        // enforced in dedicated uncontended benchmark runs; regular shared-VM CI runs
        // keep a generous stall ceiling to catch regressions without host-load flakes.
        if strict {
            XCTAssertLessThanOrEqual(selectedMetrics.maxStallMs, 50, "Selected-photo open stalled main thread > 50 ms: \(selectedMetrics.raw)")
            XCTAssertLessThanOrEqual(selectedMetrics.maxFrameMs, 33.5, "Selected-photo open exceeded 33 ms frame budget: \(selectedMetrics.raw)")
            XCTAssertLessThanOrEqual(warmMetrics.maxStallMs, 50, "Warm open stalled main thread > 50 ms: \(warmMetrics.raw)")
            XCTAssertLessThanOrEqual(warmMetrics.maxFrameMs, 33.5, "Warm open exceeded 33 ms frame budget: \(warmMetrics.raw)")
        } else {
            XCTAssertLessThanOrEqual(selectedMetrics.maxStallMs, 150, "Selected-photo open stalled main thread severely: \(selectedMetrics.raw)")
            XCTAssertLessThanOrEqual(warmMetrics.maxStallMs, 150, "Warm open stalled main thread severely: \(warmMetrics.raw)")
        }

        let placeField = app.textFields["viewer.place"]
        XCTAssertTrue(placeField.waitForExistence(timeout: 5), "Interactive PhotoInfoPanel did not upgrade after landing")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(viewer.waitForNonExistence(timeout: timeout), "Viewer did not close after Esc")
        app.terminate()
    }

    /// Verifies product #6 (proportional HUD-blurred backdrop, click-outside close)
    /// and product #7 (postcard frame button, zoom bar collapsed at 1.0× and
    /// persistent while zoomed), and captures light + system-dark synthetic shots.
    func testBackdropInsetClickOutsideAndZoomBarCollapseBehavior() throws {
        // 1. Light mode (default window): inset, collapsed zoom bar at 1.0×, persistent when zoomed, click-outside close.
        let app = launch()
        let window = app.windows.firstMatch
        let viewer = app.descendants(matching: .any).matching(identifier: "viewer").firstMatch
        let zoomOut = app.buttons["viewer.zoomOut"]
        let zoomIn = app.buttons["viewer.zoomIn"]
        let closeButton = app.buttons["viewer.close"]
        let postcard = app.descendants(matching: .any).matching(identifier: "viewer.postcard").firstMatch

        let image = openFirstPhoto(app)
        XCTAssertTrue(viewer.waitForExistence(timeout: timeout))
        XCTAssertTrue(postcard.waitForExistence(timeout: timeout), "Postcard button missing in viewer header")
        XCTAssertTrue(closeButton.waitForExistence(timeout: timeout), "Close button missing in viewer header")
        XCTAssertEqual(image.value as? String, "100%")
        XCTAssertFalse(zoomOut.exists, "Zoom out button should stay collapsed at 1.0× fit")
        XCTAssertFalse(zoomIn.exists, "Zoom in button should stay collapsed at 1.0× fit")

        let winFrame = window.frame
        let imageFrame = image.frame
        let leftInset = imageFrame.minX - winFrame.minX
        let bottomInset = winFrame.maxY - imageFrame.maxY
        let rightEdgeInset = winFrame.maxX - closeButton.frame.maxX
        XCTAssertGreaterThanOrEqual(leftInset, 11, "Viewer card left inset too small: \(leftInset) (image=\(imageFrame), win=\(winFrame))")
        XCTAssertLessThanOrEqual(leftInset, 41, "Viewer card left inset exceeded 40 pt clamp: \(leftInset)")
        XCTAssertGreaterThanOrEqual(bottomInset, 11, "Viewer card bottom inset too small: \(bottomInset)")
        XCTAssertGreaterThanOrEqual(rightEdgeInset, 21, "Viewer card right inset + header trailing padding too small: \(rightEdgeInset)")

        // Move pointer away from the photo so the fit screenshot shows the clean card without hover chevrons.
        postcard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        settle(0.4)
        capture(app, "viewer-2b2p1-01-light-fit")

        // ⌘= works even while zoom bar is collapsed at 1.0×, and brings up the persistent zoom bar.
        app.typeKey("=", modifierFlags: .command)
        XCTAssertTrue(wait(for: image, valueNot: "100%"), "⌘= did not zoom in while zoom bar was collapsed")
        XCTAssertTrue(zoomOut.waitForExistence(timeout: timeout), "Zoom bar did not appear after zooming in")
        XCTAssertTrue(zoomIn.exists, "Zoom in button missing when zoom bar appeared")
        // Hover away from the photo: zoom bar must stay persistently visible while zoomed.
        postcard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        settle(0.5)
        XCTAssertTrue(zoomOut.exists, "Zoom bar did not stay persistently visible while zoomed")
        capture(app, "viewer-2b2p1-02-light-zoomed")

        // Clicking zoom out returns to 1.0× and collapses the zoom bar again.
        zoomOut.click()
        XCTAssertTrue(wait(for: image, value: "100%"), "Zoom out button did not return photo to 100%")
        XCTAssertTrue(zoomOut.waitForNonExistence(timeout: timeout), "Zoom bar did not collapse after returning to 1.0×")
        XCTAssertFalse(zoomIn.exists, "Zoom in button remained visible at 1.0×")

        // ⌘= then ⌘- via keyboard also shows and collapses the zoom bar cleanly.
        app.typeKey("=", modifierFlags: .command)
        XCTAssertTrue(wait(for: image, valueNot: "100%"), "Second ⌘= did not zoom in")
        XCTAssertTrue(zoomOut.waitForExistence(timeout: timeout), "Zoom bar did not reappear on second ⌘=")
        app.typeKey("-", modifierFlags: .command)
        XCTAssertTrue(wait(for: image, value: "100%"), "⌘- did not return photo to 100%")
        XCTAssertTrue(zoomOut.waitForNonExistence(timeout: timeout), "Zoom bar did not collapse after ⌘- back to 1.0×")

        // Clicking the blurred backdrop margin outside the floating card closes the viewer.
        let marginX = max(4, leftInset / 2)
        let marginPoint = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: marginX, dy: 0))
        marginPoint.click()
        XCTAssertTrue(viewer.waitForNonExistence(timeout: timeout), "Clicking the blurred backdrop margin did not close the viewer")
        app.terminate()

        // 2. macOS System Dark Mode (-MomentsUITestDarkMode): light warm-paper card + matching light HUD blur (no dark-frost clash).
        let darkApp = XCUIApplication()
        darkApp.launchArguments = ["-MomentsUITesting", "-MomentsUITestDarkMode", "-MomentsUITestGestures",
                                   "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        darkApp.launch()
        darkApp.activate()
        XCTAssertTrue(darkApp.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(darkApp.windows.firstMatch.waitForExistence(timeout: timeout))
        darkApp.openMomentsLibrary(timeout: timeout)
        let darkImage = openFirstPhoto(darkApp)
        let darkZoomOut = darkApp.buttons["viewer.zoomOut"]
        let darkPostcard = darkApp.descendants(matching: .any).matching(identifier: "viewer.postcard").firstMatch
        XCTAssertTrue(darkPostcard.waitForExistence(timeout: timeout))
        XCTAssertFalse(darkZoomOut.exists, "Zoom bar should stay collapsed at 1.0× in system dark mode")
        darkPostcard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        settle(0.4)
        capture(darkApp, "viewer-2b2p1-03-dark-system-fit")
        darkApp.typeKey("=", modifierFlags: .command)
        XCTAssertTrue(wait(for: darkImage, valueNot: "100%"), "⌘= did not zoom in under system dark mode")
        XCTAssertTrue(darkZoomOut.waitForExistence(timeout: timeout), "Zoom bar did not appear under system dark mode")
        darkPostcard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        settle(0.4)
        capture(darkApp, "viewer-2b2p1-04-dark-system-zoomed")
        darkApp.terminate()

        // 3. Small 900×600 window: verifies proportional 18 pt inset and clean fit.
        let smallApp = XCUIApplication()
        smallApp.launchArguments = ["-MomentsUITesting", "-MomentsUITestSmallWindow", "-MomentsUITestGestures",
                                    "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        smallApp.launch()
        smallApp.activate()
        XCTAssertTrue(smallApp.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(smallApp.windows.firstMatch.waitForExistence(timeout: timeout))
        smallApp.openMomentsLibrary(timeout: timeout)
        let smallImage = openFirstPhoto(smallApp)
        let smallPostcard = smallApp.descendants(matching: .any).matching(identifier: "viewer.postcard").firstMatch
        XCTAssertTrue(smallPostcard.waitForExistence(timeout: timeout))
        let smallLeftInset = smallImage.frame.minX - smallApp.windows.firstMatch.frame.minX
        XCTAssertEqual(smallLeftInset, 18, accuracy: 2, "Expected 18 pt inset (3% of 600) in 900×600 window, got \(smallLeftInset)")
        smallPostcard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        settle(0.4)
        capture(smallApp, "viewer-2b2p1-05-light-small-900x600")
        smallApp.terminate()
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
        app.openMomentsLibrary(timeout: timeout)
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

    private func waitForOpenMetrics(_ app: XCUIApplication, afterSequence previous: Int) throws -> OpenMetrics {
        // Keep XCUITest quiet during the ~0.4 s open flight so AX tree walks do
        // not distort frame timing, then wait deterministically for the new report.
        settle(0.8)
        let debug = app.descendants(matching: .any).matching(identifier: "debug.viewerOpenMetrics").firstMatch
        XCTAssertTrue(debug.waitForExistence(timeout: timeout), "No debug.viewerOpenMetrics (a DEBUG build with -MomentsUITestForceMotion is needed)")
        let advanced = NSPredicate { object, _ in
            guard let element = object as? XCUIElement,
                  let parsed = OpenMetrics(element.label) else { return false }
            return parsed.kind == "OPEN" && parsed.sequence > previous
        }
        XCTAssertTrue(wait(for: debug, advanced), "Open metrics did not advance past seq=\(previous): \(debug.label)")
        return try XCTUnwrap(OpenMetrics(debug.label), "Could not read \(debug.label)")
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

/// `debug.viewerOpenMetrics`'s label:
/// "seq=… kind=OPEN maxFrame=… maxStall=… land=… retargets=… photoMoved=… frames=…".
private struct OpenMetrics {
    let raw: String
    let sequence: Int
    let kind: String
    let maxFrameMs: Double
    let maxStallMs: Double
    let landMs: Double
    let retargets: Int
    let photoMoved: Int
    let frames: Int

    init?(_ label: String) {
        var fields: [String: String] = [:]
        for part in label.split(separator: " ") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            fields[String(pair[0])] = String(pair[1])
        }
        guard let seq = fields["seq"].flatMap(Int.init),
              let kind = fields["kind"],
              let maxFrame = fields["maxFrame"].flatMap(Double.init),
              let maxStall = fields["maxStall"].flatMap(Double.init),
              let land = fields["land"].flatMap(Double.init),
              let retargets = fields["retargets"].flatMap(Int.init),
              let photoMoved = fields["photoMoved"].flatMap(Int.init),
              let frames = fields["frames"].flatMap(Int.init) else { return nil }
        self.raw = label
        self.sequence = seq
        self.kind = kind
        self.maxFrameMs = maxFrame
        self.maxStallMs = maxStall
        self.landMs = land
        self.retargets = retargets
        self.photoMoved = photoMoved
        self.frames = frames
    }
}
