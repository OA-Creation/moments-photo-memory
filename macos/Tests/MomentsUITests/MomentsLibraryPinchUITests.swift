import AppKit
import XCTest

/// Pinching the Library grid on a trackpad, like Photos (maple 2026-12-12):
/// spreading the fingers shows fewer, larger photos per row and pinching
/// more, moving the toolbar's slider and − and + with it; the photo under
/// the pointer stays under it; the grid settles on a step when the fingers
/// lift; and while the large viewer is open the pinch is the viewer's.
///
/// Pinches are made inside the app by the DEBUG-only `UITestGestures`
/// (`-MomentsUITestGestures`): XCUITest has no pinch on the Mac, and a
/// headless VM drops trackpad events posted from outside.
final class MomentsLibraryPinchUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testPinchingTheGridChangesPhotosPerRowAndKeepsThePhotoUnderThePointer() throws {
        let app = launch()
        let slider = app.sliders["library.zoom"]
        XCTAssertTrue(slider.waitForExistence(timeout: timeout))
        let startValue = sliderValue(slider)
        let startWidth = photoWidth(app)
        capture(app, "library-pinch-01-before")

        // A photo in the middle of the window, and a point on its lower half.
        let anchor = try middlePhoto(app)
        let anchorID = anchor.identifier
        let finger = CGPoint(x: anchor.frame.midX, y: anchor.frame.minY + anchor.frame.height * 0.7)
        hover(app, at: finger)

        // Spread: fewer, larger photos per row.
        pinch(total: 0.5, steps: 30, at: finger)
        let spreadValue = sliderValue(slider)
        XCTAssertGreaterThan(spreadValue, startValue, "Spreading the fingers did not move the slider towards larger photos")
        XCTAssertGreaterThan(photoWidth(app), startWidth * 1.15, "Spreading the fingers did not make the photos larger")
        let afterSpread = app.descendants(matching: .any)[anchorID]
        XCTAssertTrue(afterSpread.exists && afterSpread.isHittable, "The photo under the pointer left the window")
        XCTAssertTrue(
            afterSpread.frame.insetBy(dx: -8, dy: -8).minY <= finger.y && finger.y <= afterSpread.frame.insetBy(dx: -8, dy: -8).maxY,
            "The photo under the pointer moved off it vertically: pointer \(finger.y), photo \(afterSpread.frame)"
        )
        XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001, "The grid did not settle back to a step after the fingers lifted")
        // As Photos: the step change cross-faded (PinchCrossfade), it did
        // not fall back to gliding.
        XCTAssertGreaterThan(pinchFrames(app, "spread").crossfades, 0, "Changing step did not cross-fade")
        capture(app, "library-pinch-02-spread")

        // Pinch back a little: more, smaller photos, still under the pointer.
        pinch(total: -0.3, steps: 30, at: finger)
        XCTAssertLessThan(sliderValue(slider), spreadValue, "Pinching did not move the slider towards smaller photos")
        let afterPinch = app.descendants(matching: .any)[anchorID]
        XCTAssertTrue(afterPinch.exists && afterPinch.isHittable, "The photo under the pointer left the window")
        XCTAssertTrue(
            afterPinch.frame.insetBy(dx: -8, dy: -8).minY <= finger.y && finger.y <= afterPinch.frame.insetBy(dx: -8, dy: -8).maxY,
            "The photo under the pointer moved off it vertically: pointer \(finger.y), photo \(afterPinch.frame)"
        )
        XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001)

        // Further, past the start. The synthetic library is small, so the
        // dense grid fits the window and cannot scroll the photo back under
        // the pointer (Photos stops at the top too): it only has to stay shown.
        pinch(total: -0.4, steps: 30, at: finger)
        XCTAssertLessThan(sliderValue(slider), startValue, "Pinching did not move the slider towards smaller photos")
        XCTAssertLessThan(photoWidth(app), startWidth * 0.9, "Pinching did not make the photos smaller")
        XCTAssertTrue(app.descendants(matching: .any)[anchorID].isHittable, "The photo under the pointer left the window")
        XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001)
        capture(app, "library-pinch-03-pinched")

        // Far past either end: the slider's own range, nothing beyond.
        pinch(total: 6, steps: 40, at: finger)
        XCTAssertFalse(app.buttons["library.zoom-in"].isEnabled, "A wide spread did not reach the largest step")
        XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001, "The stretch past the end did not settle back")
        pinch(total: -0.95, steps: 60, at: finger)
        XCTAssertFalse(app.buttons["library.zoom-out"].isEnabled, "A tight pinch did not reach the smallest step")
        XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001)
    }

    func testTheGridScalesWithTheFingersBetweenSteps() throws {
        let app = launch()
        let anchor = try middlePhoto(app)
        let finger = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY)
        hover(app, at: finger)
        // A slow spread: read the grid mid-way, while the fingers are down.
        send("pinch 0.12 120 \(finger.x) \(finger.y)")
        settle(1.0)
        let live = pinchScale(app)
        capture(app, "library-pinch-04-mid-gesture")
        XCTAssertGreaterThan(live, 1.0, "The grid did not grow with the fingers between steps")
        settle(2.5)
        XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001)
    }

    /// maple 12-13, "it flickers": between two steps the grid was drawn
    /// smaller than the window, showing an empty edge round it that jumped
    /// away at the next step. Pinching now lays the grid out in the denser
    /// step and draws it larger, so the scale stays at 1 or above (less a
    /// hair before each change to a denser step, which waits until the
    /// fingers are 3% past the step the grid has).
    func testPinchingInNeverShowsAnEmptyEdgeRoundTheGrid() throws {
        let app = launch()
        let anchor = try middlePhoto(app)
        let finger = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY)
        hover(app, at: finger)
        // A slow pinch across a few steps: read the grid while the fingers
        // are down.
        send("pinch -0.5 200 \(finger.x) \(finger.y)")
        var lowest = Double.infinity
        for _ in 0..<6 {
            settle(0.5)
            lowest = min(lowest, pinchScale(app))
        }
        capture(app, "library-pinch-05-pinching-in")
        XCTAssertGreaterThanOrEqual(lowest, 0.97, "The grid was drawn smaller than the window while pinching in")
        settle(2.5)
        XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001)
        // How long the longest frame of a pinch across several steps was
        // (the limit is 100 ms, docs/design/motion.md 10): recorded for the
        // run's log, not judged here, as a VM is slower than a Mac.
        _ = pinchFrames(app, "pinching in")
    }

    /// Independent review 12-13: when the fingers lifted nearer a sparser
    /// step than the one the grid was laid out in, it was laid out in that
    /// step at once while still drawn at the fingers' smaller size, so the
    /// page shrank to 0.85 to 0.96 of the window, showing an empty edge
    /// round it, and grew back. It now grows to that step's size in the
    /// layout it has and changes step after. The app keeps the smallest
    /// scale the grid was drawn at, frame by frame, from the fingers
    /// lifting until it settled (which takes in the moment 0.1 s after).
    func testLiftingTheFingersNeverShowsAnEmptyEdgeRoundTheGrid() throws {
        let app = launch()
        let slider = app.sliders["library.zoom"]
        XCTAssertTrue(slider.waitForExistence(timeout: timeout))
        let start = sliderValue(slider)
        let anchor = try middlePhoto(app)
        let finger = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY)
        hover(app, at: finger)

        // Pinch in a little, past the damping: laid out in the next, denser
        // step; lifting goes back to the step it started on.
        var before = pinchReport(app)
        pinch(total: -0.045, steps: 10, at: finger)
        let back = pinchFrames(app, "lift back", after: before)
        XCTAssertEqual(sliderValue(slider), start, accuracy: 0.001, "Lifting after a small pinch did not go back to the step it started on")
        XCTAssertGreaterThanOrEqual(back.smallest, 0.999, "The grid was drawn smaller than the window after the fingers lifted (back to the step it started on)")
        XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001)
        capture(app, "library-pinch-06-lifted-back")

        // Spread most of the way to the next, sparser step: still laid out
        // in this one; lifting goes on to that one.
        before = pinchReport(app)
        pinch(total: 0.28, steps: 20, at: finger)
        let on = pinchFrames(app, "lift on", after: before)
        XCTAssertGreaterThan(sliderValue(slider), start, "Lifting nearer the sparser step did not go on to it")
        XCTAssertGreaterThanOrEqual(on.smallest, 0.999, "The grid was drawn smaller than the window after the fingers lifted (on to the sparser step)")
        XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001)
        // The fade found the page and not the whole window (sidebar and all).
        XCTAssertFalse(on.wholeWindow, "The cross-fade found no page of its own and faded the whole window")
        capture(app, "library-pinch-07-lifted-on")
    }

    func testThePinchIsTheViewersWhileAPhotoIsOpen() throws {
        let app = launch()
        let slider = app.sliders["library.zoom"]
        XCTAssertTrue(slider.waitForExistence(timeout: timeout))
        let startValue = sliderValue(slider)
        let photo = try middlePhoto(app)
        photo.doubleClick()
        let image = app.descendants(matching: .any).matching(identifier: "viewer.image").firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: timeout), "The photo did not open")
        settle(1.2)
        let centre = CGPoint(x: image.frame.midX, y: image.frame.midY)
        hover(app, at: centre)
        pinch(total: 1.0, steps: 30, at: centre)
        XCTAssertNotEqual(image.value as? String, "100%", "The viewer did not zoom the photo")
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(slider.waitForExistence(timeout: timeout))
        settle(1.0)
        XCTAssertEqual(sliderValue(slider), startValue, accuracy: 0.001, "Pinching in the viewer changed the grid")
    }

    /// Stress test on 2,000+ synthetic photos: 10 pinches smaller (into dense
    /// compact tiers) alternating with 10 spreads larger (into print tiers),
    /// logging the longest display frame and longest main-thread stall for
    /// each gesture without querying accessibility while the gesture runs.
    func testLargeSyntheticLibraryPinchesStaySmooth() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-MomentsUITestGestures",
            "-MomentsUITestForceMotion",
            "-MomentsUITestStressCount", "2100",
            "-MomentsUITestStressSpacing", "7200",
            "-MomentsUITestStressNoTrip",
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 30))
        let slider = app.sliders["library.zoom"]
        XCTAssertTrue(slider.waitForExistence(timeout: 30))
        let photo = photos(app).element(boundBy: 0)
        XCTAssertTrue(photo.waitForExistence(timeout: 30), "The Library shows no photos")
        app.assertForeground()
        settle(2.5)

        let countElement = app.descendants(matching: .any).matching(identifier: "library.photoCount").firstMatch
        let totalPhotos = Int(countElement.value as? String ?? "") ?? 0
        XCTAssertGreaterThanOrEqual(totalPhotos, 2_000, "Expected 2,000+ synthetic photos, got \(totalPhotos)")

        let anchor = try middlePhoto(app)
        let finger = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY)
        hover(app, at: finger)

        var largerFrames: [Double] = []
        var largerBusy: [Double] = []
        var smallerFrames: [Double] = []
        var smallerBusy: [Double] = []

        for round in 1...10 {
            let beforeSmaller = pinchReport(app)
            let sliderBeforeSmaller = sliderValue(slider)
            // Allow gesture + 1-cell/tick settle + post-reveal frame clock to finish
            // before XCUITest queries accessibility so AX snapshots never overlap measurement.
            pinch(total: -0.60, steps: 30, at: finger, waitAfter: 3.0)
            let smaller = pinchFrames(app, "bench-smaller-\(round)", after: beforeSmaller)
            let sliderAfterSmaller = sliderValue(slider)
            XCTAssertLessThan(sliderAfterSmaller, sliderBeforeSmaller, "Round \(round) smaller pinch did not zoom out")
            XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001)
            XCTAssertFalse(smaller.wholeWindow, "Smaller pinch faded whole window on round \(round)")
            smallerFrames.append(smaller.longest)
            smallerBusy.append(smaller.busy)

            let beforeLarger = pinchReport(app)
            let sliderBeforeLarger = sliderValue(slider)
            pinch(total: 1.40, steps: 30, at: finger, waitAfter: 3.0)
            let larger = pinchFrames(app, "bench-larger-\(round)", after: beforeLarger)
            let sliderAfterLarger = sliderValue(slider)
            XCTAssertGreaterThan(sliderAfterLarger, sliderBeforeLarger, "Round \(round) larger spread did not zoom in")
            XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001)
            XCTAssertFalse(larger.wholeWindow, "Larger spread faded whole window on round \(round)")
            largerFrames.append(larger.longest)
            largerBusy.append(larger.busy)
        }

        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return .nan }
            let mid = sorted.count / 2
            return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
        }

        let summary = String(
            format: "PINCH-BENCH-SUMMARY photos=%d | larger(10x) frame min=%.1f med=%.1f max=%.1f ms, busy min=%.1f med=%.1f max=%.1f ms | smaller(10x) frame min=%.1f med=%.1f max=%.1f ms, busy min=%.1f med=%.1f max=%.1f ms",
            totalPhotos,
            largerFrames.min() ?? .nan, median(largerFrames), largerFrames.max() ?? .nan,
            largerBusy.min() ?? .nan, median(largerBusy), largerBusy.max() ?? .nan,
            smallerFrames.min() ?? .nan, median(smallerFrames), smallerFrames.max() ?? .nan,
            smallerBusy.min() ?? .nan, median(smallerBusy), smallerBusy.max() ?? .nan
        )
        print(summary)
        let note = XCTAttachment(string: summary)
        note.name = "library-pinch-bench-summary"
        note.lifetime = .keepAlways
        add(note)

        if ProcessInfo.processInfo.environment["MOMENTS_PINCH_BENCH_STRICT"] == "1" {
            // 33.4 ms covers 2 × 16.67 ms 60 Hz display vSync quantization (30.0 FPS, formatted 33.3 ms).
            XCTAssertLessThanOrEqual(largerFrames.max() ?? .infinity, 33.4, "Larger spread longest frame exceeded 33 ms: \(summary)")
            XCTAssertLessThanOrEqual(smallerFrames.max() ?? .infinity, 33.4, "Smaller pinch longest frame exceeded 33 ms: \(summary)")
            XCTAssertLessThanOrEqual(largerBusy.max() ?? .infinity, 50.0, "Larger spread main-thread stall exceeded 50 ms: \(summary)")
            XCTAssertLessThanOrEqual(smallerBusy.max() ?? .infinity, 50.0, "Smaller pinch main-thread stall exceeded 50 ms: \(summary)")
        }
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
        let photo = photos(app).element(boundBy: 0)
        XCTAssertTrue(photo.waitForExistence(timeout: timeout), "The Library shows no photos")
        app.assertForeground()
        settle(1.0)
        return app
    }

    private func photos(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
    }

    /// The photo nearest the middle of the window that is wholly on screen.
    private func middlePhoto(_ app: XCUIApplication) throws -> XCUIElement {
        let window = app.windows.firstMatch.frame
        let middle = CGPoint(x: window.midX, y: window.midY)
        let all = photos(app).allElementsBoundByIndex.filter { window.contains($0.frame) }
        let nearest = all.min { distance($0.frame, middle) < distance($1.frame, middle) }
        return try XCTUnwrap(nearest, "No photo wholly on screen")
    }

    private func distance(_ frame: CGRect, _ point: CGPoint) -> CGFloat {
        hypot(frame.midX - point.x, frame.midY - point.y)
    }

    private func photoWidth(_ app: XCUIApplication) -> CGFloat {
        photos(app).element(boundBy: 0).frame.width
    }

    private func sliderValue(_ slider: XCUIElement) -> Double {
        if let number = slider.value as? NSNumber { return number.doubleValue }
        return Double(slider.value as? String ?? "") ?? .nan
    }

    private func pinchScale(_ app: XCUIApplication) -> Double {
        let debug = app.descendants(matching: .any).matching(identifier: "debug.libraryPinchScale").firstMatch
        XCTAssertTrue(debug.waitForExistence(timeout: timeout), "No debug.libraryPinchScale (a DEBUG build is needed)")
        return Double(debug.value as? String ?? "") ?? .nan
    }

    /// The app's report on the last pinch (`debug.libraryPinchFrames`).
    private func pinchReport(_ app: XCUIApplication) -> String {
        let debug = app.descendants(matching: .any).matching(identifier: "debug.libraryPinchFrames").firstMatch
        XCTAssertTrue(debug.waitForExistence(timeout: timeout), "No debug.libraryPinchFrames (a DEBUG build is needed)")
        return debug.value as? String ?? ""
    }

    /// Step changes cross-faded since launch; the longest frame and the
    /// main thread's longest stall in the last pinch, in ms; the smallest
    /// scale the grid was drawn at after the fingers lifted (not a number
    /// when nothing was drawn); and whether the cross-fade had only the
    /// whole window to fade. Waits, when given the report from before the
    /// pinch, until the pinch's own is in. Logged as `label`.
    private func pinchFrames(_ app: XCUIApplication, _ label: String, after previous: String? = nil)
        -> (crossfades: Int, longest: Double, busy: Double, smallest: Double, wholeWindow: Bool) {
        var report = pinchReport(app)
        if let previous {
            let deadline = Date().addingTimeInterval(timeout)
            while report == previous, Date() < deadline {
                settle(0.2)
                report = pinchReport(app)
            }
            XCTAssertNotEqual(report, previous, "The pinch did not report (\(label))")
        }
        let parts = report.split(separator: " ")
        func number(_ index: Int) -> Double { parts.count > index ? Double(parts[index]) ?? .nan : .nan }
        let crossfades = parts.first.flatMap { Int($0) } ?? 0
        let longest = number(1), busy = number(2), smallest = number(3)
        let wholeWindow = parts.count > 4 && parts[4] == "1"
        let detail = parts.count > 5 ? " [" + parts[5...].joined(separator: " ") + "]" : ""
        let line = "\(label): crossfades \(crossfades), longest frame \(longest) ms, main-thread stall \(busy) ms, "
            + "smallest after lifting \(smallest), whole window \(wholeWindow)\(detail)"
        print("PINCH-FRAMES " + line)
        let note = XCTAttachment(string: line)
        note.name = "library-pinch-frames-\(label)"
        note.lifetime = .keepAlways
        add(note)
        return (crossfades, longest, busy, smallest, wholeWindow)
    }

    private func hover(_ app: XCUIApplication, at point: CGPoint) {
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x - window.frame.minX, dy: point.y - window.frame.minY))
            .hover()
    }

    private func pinch(total: Double, steps: Int, at point: CGPoint, waitAfter: TimeInterval = 1.0) {
        send("pinch \(total) \(steps) \(point.x) \(point.y)")
        settle(Double(steps) * 0.02 + waitAfter)
    }

    private func send(_ command: String) {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("moments.uitest.gesture"), object: command, userInfo: nil, deliverImmediately: true)
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        // Only the app's window, never the rest of the desktop.
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
