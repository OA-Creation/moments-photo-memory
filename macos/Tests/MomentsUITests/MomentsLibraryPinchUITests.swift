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
        XCTAssertTrue(
            afterSpread.frame.insetBy(dx: -14, dy: 0).minX <= finger.x && finger.x <= afterSpread.frame.insetBy(dx: -14, dy: 0).maxX,
            "The photo under the pointer moved off it sideways: pointer \(finger.x), photo \(afterSpread.frame)"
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
        XCTAssertTrue(
            afterPinch.frame.insetBy(dx: -14, dy: 0).minX <= finger.x && finger.x <= afterPinch.frame.insetBy(dx: -14, dy: 0).maxX,
            "The photo under the pointer moved off it sideways: pointer \(finger.x), photo \(afterPinch.frame)"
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
        app.openMomentsLibrary(timeout: 30)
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
            // Allow gesture + visible-first settle (~0.35 s) + post-reveal frame clock to finish
            // before XCUITest queries accessibility so AX snapshots never overlap measurement.
            pinch(total: -0.60, steps: 30, at: finger, waitAfter: 1.0)
            let smaller = pinchFrames(app, "bench-smaller-\(round)", after: beforeSmaller)
            let sliderAfterSmaller = sliderValue(slider)
            XCTAssertLessThan(sliderAfterSmaller, sliderBeforeSmaller, "Round \(round) smaller pinch did not zoom out")
            XCTAssertEqual(pinchScale(app), 1, accuracy: 0.001)
            XCTAssertFalse(smaller.wholeWindow, "Smaller pinch faded whole window on round \(round)")
            smallerFrames.append(smaller.longest)
            smallerBusy.append(smaller.busy)

            let beforeLarger = pinchReport(app)
            let sliderBeforeLarger = sliderValue(slider)
            pinch(total: 1.40, steps: 30, at: finger, waitAfter: 1.0)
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

    /// Verifies M1/M2/M3/M5 visually pixel-by-pixel at 1.000x across print
    /// (4-col, 5-col, with People strip, section faces, chapter memory, partner
    /// memories, AI correction badge, and 2-line CJK wrapped memory) and
    /// compact (6-col, 8-col) tiers: the live CALayer pinch canvas must match
    /// the settled SwiftUI grid underneath with minimal pixel delta.
    func testCanvasMatchesSettledGridAtOneXAcrossPrintAndCompactTiers() throws {
        continueAfterFailure = true
        let app = launch(extraArguments: ["-MomentsUITestPeople", "-MomentsUITestPinchSamples"])
        let zoomOut = app.buttons["library.zoom-out"]
        XCTAssertTrue(zoomOut.waitForExistence(timeout: timeout))
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("pinch_verify_shots", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        // Ensure sidebar starts visible so crop aligns with the real detail pane.
        let sidebarTrips = app.descendants(matching: .any).matching(identifier: "sidebar.trips").firstMatch
        if !sidebarTrips.exists || !sidebarTrips.isHittable {
            send("toggle-sidebar")
            settle(0.6)
        }

        let tiers = ["4col-print", "5col-print", "6col-compact", "8col-compact"]
        for (idx, tier) in tiers.enumerated() {
            if idx > 0 {
                zoomOut.click()
                settle(0.8)
            }
            let anchor = try middlePhoto(app)
            let finger = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY)
            hover(app, at: finger)
            settle(0.3)

            let window = app.windows.firstMatch
            let leftCropPt: CGFloat
            if sidebarTrips.exists && sidebarTrips.isHittable {
                leftCropPt = max(20, sidebarTrips.frame.maxX - window.frame.minX + 16)
            } else {
                leftCropPt = 12
            }
            let settledBefore = window.screenshot().image

            // Hold a zero-zoom pinch (~3.2 s) and capture `canvasLive`
            // IMMEDIATELY after 0.45 s — BEFORE any slow AX queries — then
            // confirm `debug.libraryPinchActive == "1"` right after the shot so
            // we have mathematical proof the CALayer canvas was live on screen.
            send("pinch 0.0001 200 \(finger.x) \(finger.y)")
            settle(0.45)
            let canvasLive = window.screenshot().image
            let wasCanvasActive = pinchCanvasActive(app)
            let scale = pinchScale(app)
            let geomInfo = pinchGeomLog(app)
            XCTAssertTrue(wasCanvasActive, "CALayer pinch canvas was not active during canvasLive screenshot on \(tier)")
            XCTAssertEqual(scale, 1.0, accuracy: 0.01, "Canvas scale drifted from 1.000 on \(tier)")

            // Wait for release and confirm canvas withdrew cleanly.
            let endDeadline = Date().addingTimeInterval(4.5)
            while pinchCanvasActive(app), Date() < endDeadline {
                settle(0.2)
            }
            settle(0.5)
            XCTAssertFalse(pinchCanvasActive(app), "Canvas did not withdraw after release on \(tier)")
            XCTAssertEqual(pinchScale(app), 1.0, accuracy: 0.001)
            let settledAfter = window.screenshot().image

            let outURL = outDir.appendingPathComponent("cmp_\(tier).png")
            let stats = try compareGridViewport(
                settled: settledBefore,
                canvas: canvasLive,
                windowFrame: window.frame,
                cropLeftInsetPt: leftCropPt,
                cropTopInsetPt: 56,
                outputURL: outURL
            )
            let afterStats = try compareGridViewport(
                settled: settledAfter,
                canvas: canvasLive,
                windowFrame: window.frame,
                cropLeftInsetPt: leftCropPt,
                cropTopInsetPt: 56,
                outputURL: nil
            )
            let msg = String(
                format: "PIXEL-PARITY tier=%@ active=%d beforeDiff=%.2f(pct>20=%.2f%%) afterDiff=%.2f(pct>20=%.2f%%) winFrame=(%.0f,%.0f,%.0f,%.0f) geom=[%@]",
                tier, wasCanvasActive ? 1 : 0, stats.meanAbsDiff, stats.pctOver20 * 100, afterStats.meanAbsDiff, afterStats.pctOver20 * 100,
                window.frame.minX, window.frame.minY, window.frame.width, window.frame.height, geomInfo
            )
            print(msg)
            let att = XCTAttachment(string: msg)
            att.name = "pixel-parity-\(tier)"
            att.lifetime = .keepAlways
            add(att)
            if let sideBySide = NSImage(contentsOf: outURL) {
                let imgAtt = XCTAttachment(image: sideBySide)
                imgAtt.name = "cmp-\(tier).png"
                imgAtt.lifetime = .keepAlways
                add(imgAtt)
            }
            XCTAssertLessThan(stats.meanAbsDiff, 8.0, "Canvas vs settled pixel drift too high on \(tier): \(msg)")
            XCTAssertLessThan(stats.pctOver20, 0.08, "Too many differing pixels on \(tier): \(msg)")
        }
    }

    /// Verifies M4: after lifting fingers on a 2,100-photo library (crossing
    /// both compact and print tiers), clicking a photo within ~40 ms
    /// immediately interrupts the settle glide and selects the photo within
    /// < 100 ms of lifting fingers (no 1.7-2.5 s lock).
    func testGridBecomesInteractiveWithin100msAfterLiftingFingers() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-MomentsUITestGestures",
            "-MomentsUITestForceMotion",
            "-MomentsUITestStressCount", "2100",
            "-MomentsUITestStressSpacing", "3600",
            "-MomentsUITestStressNoTrip",
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 30))
        app.openMomentsLibrary(timeout: 30)
        let slider = app.sliders["library.zoom"]
        XCTAssertTrue(slider.waitForExistence(timeout: 30))
        XCTAssertTrue(photos(app).element(boundBy: 0).waitForExistence(timeout: 30))
        settle(2.0)

        let window = app.windows.firstMatch
        let anchor = try middlePhoto(app)
        let finger = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY)
        // Column 0 of the anchor's row is guaranteed to hold a real photo at
        // every column count (even if the anchor's row is the last partial row).
        let firstPhotoMinX = photos(app).allElementsBoundByIndex
            .filter { window.frame.contains($0.frame) }
            .map(\.frame.minX)
            .min() ?? (window.frame.minX + 230)
        let guaranteedPhotoPoint = CGPoint(x: firstPhotoMinX + 24, y: finger.y)
        let emptyMarginPoint = CGPoint(x: firstPhotoMinX - 12, y: finger.y)
        let selCountEl = app.descendants(matching: .any).matching(identifier: "library.selectionCount").firstMatch
        XCTAssertTrue(selCountEl.waitForExistence(timeout: 10))
        let sliderStart = sliderValue(slider)

        func sendPinchAndClick(total: Double, steps: Int, at pt: CGPoint, delayMs: Int, clickAt: CGPoint)
            -> (payload: String, inAppElapsedMs: Double, inAppFromLiftMs: Double, inAppSel: Int) {
            var payload: String? = nil
            let token = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("moments.uitest.click.done"),
                object: nil,
                queue: .main
            ) { note in
                payload = note.object as? String ?? ""
            }
            defer {
                DistributedNotificationCenter.default().removeObserver(token)
            }
            send("pinch-click \(total) \(steps) \(pt.x) \(pt.y) \(delayMs) \(clickAt.x) \(clickAt.y)")
            let deadline = Date().addingTimeInterval(6.0)
            while payload == nil, Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
            }
            let text = payload ?? ""
            func parseDouble(_ key: String) -> Double {
                for part in text.split(separator: " ") where part.hasPrefix("\(key)=") {
                    return Double(part.dropFirst(key.count + 1)) ?? .nan
                }
                return .nan
            }
            func parseInt(_ key: String) -> Int {
                for part in text.split(separator: " ") where part.hasPrefix("\(key)=") {
                    return Int(part.dropFirst(key.count + 1)) ?? -1
                }
                return -1
            }
            return (text, parseDouble("elapsed"), parseDouble("fromLift"), parseInt("sel"))
        }

        func waitSelectionCount(_ expected: String, timeout: TimeInterval = 1.5) -> String {
            let deadline = Date().addingTimeInterval(timeout)
            var current = (selCountEl.value as? String) ?? "0"
            while current != expected, Date() < deadline {
                settle(0.05)
                current = (selCountEl.value as? String) ?? "0"
            }
            return current
        }

        // 1. Pinch smaller (4 -> compact), wait exact 40 ms after finger lift,
        //    then fire a real mouse click through NSApp.sendEvent.
        hover(app, at: finger)
        let r1 = sendPinchAndClick(total: -0.60, steps: 25, at: finger, delayMs: 40, clickAt: guaranteedPhotoPoint)
        let selected1 = waitSelectionCount("1")
        let sliderAfter1 = sliderValue(slider)
        let geom1 = pinchGeomLog(app)
        print(String(format: "INTERACT-CHECK smaller->click axSel=%@ inAppSel=%d inAppElapsed=%.1fms inAppFromLift=%.1fms slider=%.0f->%.0f payload=[%@] geom=[%@]", selected1, r1.inAppSel, r1.inAppElapsedMs, r1.inAppFromLiftMs, sliderStart, sliderAfter1, r1.payload, geom1))
        XCTAssertLessThan(sliderAfter1, sliderStart, "Smaller pinch did not zoom out before click")
        XCTAssertEqual(r1.inAppSel, 1, "Click 40 ms after lifting from smaller pinch did not select a photo: \(r1.payload)")
        XCTAssertEqual(selected1, "1", "UI selection count did not reflect selection after smaller pinch: \(r1.payload) | \(geom1)")
        XCTAssertLessThan(r1.inAppElapsedMs, 100.0, "In-app interrupt + click latency exceeded 100 ms: \(r1.payload)")
        XCTAssertLessThan(r1.inAppFromLiftMs, 100.0, "Total lift-to-interactive click time exceeded 100 ms: \(r1.payload)")

        // 2. Clear selection by clicking the empty left margin inside the grid,
        //    hover back onto `finger`, then spread larger (compact -> print)
        //    and click exact 40 ms after lift!
        send("click \(emptyMarginPoint.x) \(emptyMarginPoint.y)")
        let cleared = waitSelectionCount("0", timeout: 1.5)
        XCTAssertEqual(cleared, "0", "Failed to clear selection before larger spread")
        hover(app, at: finger)
        settle(0.2)
        let r2 = sendPinchAndClick(total: 1.40, steps: 25, at: finger, delayMs: 40, clickAt: guaranteedPhotoPoint)
        let selected2 = waitSelectionCount("1")
        let sliderAfter2 = sliderValue(slider)
        let geom2 = pinchGeomLog(app)
        print(String(format: "INTERACT-CHECK larger->click axSel=%@ inAppSel=%d inAppElapsed=%.1fms inAppFromLift=%.1fms slider=%.0f->%.0f payload=[%@] geom=[%@]", selected2, r2.inAppSel, r2.inAppElapsedMs, r2.inAppFromLiftMs, sliderAfter1, sliderAfter2, r2.payload, geom2))
        XCTAssertGreaterThan(sliderAfter2, sliderAfter1, "Larger spread did not zoom back toward print before click")
        XCTAssertEqual(r2.inAppSel, 1, "Click 40 ms after lifting from larger spread did not select a photo: \(r2.payload) | \(geom2)")
        XCTAssertEqual(selected2, "1", "UI selection count did not reflect selection after larger spread: \(r2.payload) | \(geom2)")
        XCTAssertLessThan(r2.inAppElapsedMs, 100.0, "In-app interrupt + click latency exceeded 100 ms: \(r2.payload)")
        XCTAssertLessThan(r2.inAppFromLiftMs, 100.0, "Total lift-to-interactive click time exceeded 100 ms: \(r2.payload)")
    }

    /// Verifies M6: toggling the sidebar mid-pinch via `toggleSidebar(_:)`
    /// rebuilds the active canvas sheet for the full window width without
    /// clipping or locking up.
    func testCanvasAdaptsToSidebarToggleMidPinch() throws {
        let app = launch()
        let window = app.windows.firstMatch
        let sidebarTrips = app.descendants(matching: .any).matching(identifier: "sidebar.trips").firstMatch
        if !sidebarTrips.exists || !sidebarTrips.isHittable {
            send("toggle-sidebar")
            settle(0.6)
        }
        XCTAssertTrue(sidebarTrips.waitForExistence(timeout: timeout), "Sidebar should start visible")
        defer {
            if !sidebarTrips.exists || !sidebarTrips.isHittable {
                send("toggle-sidebar")
                settle(0.4)
            }
        }

        let anchor = try middlePhoto(app)
        let finger = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY)
        hover(app, at: finger)

        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("pinch_verify_shots", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        send("pinch 0.0001 220 \(finger.x) \(finger.y)")
        settle(0.35)
        send("toggle-sidebar")
        settle(0.65)
        let midShot = window.screenshot().image
        let wasActive = pinchCanvasActive(app)
        XCTAssertTrue(wasActive, "Canvas was not active during midShot after sidebar toggle")
        capture(app, "library-pinch-sidebar-mid")
        let endDeadline = Date().addingTimeInterval(4.5)
        while pinchCanvasActive(app), Date() < endDeadline {
            settle(0.2)
        }
        settle(0.5)
        let afterShot = window.screenshot().image
        XCTAssertEqual(pinchScale(app), 1.0, accuracy: 0.001)
        XCTAssertFalse(sidebarTrips.isHittable, "Sidebar did not actually collapse during mid-pinch toggle")

        // Compare full width (sidebar now collapsed!) between mid-pinch rebuilt
        // canvas and settled post-pinch grid.
        let outURL = outDir.appendingPathComponent("cmp_sidebar_toggle.png")
        let stats = try compareGridViewport(
            settled: afterShot,
            canvas: midShot,
            windowFrame: window.frame,
            cropLeftInsetPt: 16,
            cropTopInsetPt: 56,
            outputURL: outURL
        )
        if let sideBySide = NSImage(contentsOf: outURL) {
            let imgAtt = XCTAttachment(image: sideBySide)
            imgAtt.name = "cmp-sidebar-toggle.png"
            imgAtt.lifetime = .keepAlways
            add(imgAtt)
        }
        print(String(format: "SIDEBAR-MID-PARITY active=%d meanAbsDiff=%.2f pct>20=%.2f%%", wasActive ? 1 : 0, stats.meanAbsDiff, stats.pctOver20 * 100))
        XCTAssertLessThan(stats.meanAbsDiff, 8.0, "Canvas did not adapt to sidebar toggle mid-pinch")
    }

    /// Verifies P1-4 & P3-4: under Reduce Motion, pinching the Mac grid never
    /// continuously scales the canvas (`1.000` on every frame), instead stepping
    /// directly via a brief crossfade once crossing a threshold or on lift;
    /// interrupting a pinch mid-gesture (opening Settings / switching windows)
    /// removes the canvas immediately and lands the grid on a legal column step.
    func testReduceMotionPinchStepsWithoutContinuousScalingAndRecoversOnInterrupt() throws {
        let app = launch(forceMotion: false, extraArguments: ["-MomentsUITestReduceMotion"])
        let slider = app.sliders["library.zoom"]
        XCTAssertTrue(slider.waitForExistence(timeout: timeout))
        let startValue = sliderValue(slider)
        let startWidth = photoWidth(app)

        let anchor = try middlePhoto(app)
        let finger = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY)
        hover(app, at: finger)

        // 1. Sub-threshold spread: no scaling mid-gesture, no step change on release.
        send("pinch 0.10 60 \(finger.x) \(finger.y)")
        settle(0.45)
        XCTAssertEqual(pinchScale(app), 1.0, accuracy: 0.001, "Reduce Motion scaled the grid during a sub-threshold spread")
        settle(1.6)
        XCTAssertFalse(pinchCanvasActive(app), "Canvas remained active after sub-threshold Reduce Motion spread")
        XCTAssertEqual(sliderValue(slider), startValue, accuracy: 0.001)
        let subRange = pinchScaleRange(app)
        XCTAssertEqual(subRange.min, 1.0, accuracy: 0.001)
        XCTAssertEqual(subRange.max, 1.0, accuracy: 0.001)

        // 2. Spread across threshold: steps directly with a brief crossfade, zero scaling.
        let beforeSpread = pinchReport(app)
        send("pinch 0.50 60 \(finger.x) \(finger.y)")
        settle(0.45)
        XCTAssertEqual(pinchScale(app), 1.0, accuracy: 0.001, "Reduce Motion continuously scaled the grid during spread")
        settle(1.8)
        let spreadReport = pinchFrames(app, "reduce-motion-spread", after: beforeSpread)
        let spreadValue = sliderValue(slider)
        XCTAssertGreaterThan(spreadValue, startValue, "Reduce Motion spread did not move to a larger step")
        XCTAssertGreaterThan(photoWidth(app), startWidth * 1.15, "Reduce Motion spread did not enlarge photos")
        XCTAssertGreaterThan(spreadReport.crossfades, 0, "Reduce Motion step change did not crossfade")
        XCTAssertFalse(pinchCanvasActive(app), "Canvas remained active after Reduce Motion spread")
        let spreadRange = pinchScaleRange(app)
        XCTAssertEqual(spreadRange.min, 1.0, accuracy: 0.001, "Reduce Motion drew scale < 1.0 during spread: \(spreadRange)")
        XCTAssertEqual(spreadRange.max, 1.0, accuracy: 0.001, "Reduce Motion drew scale > 1.0 during spread: \(spreadRange)")

        // 3. Pinch back in across threshold: steps directly back, zero scaling.
        let beforePinch = pinchReport(app)
        pinch(total: -0.45, steps: 50, at: finger)
        _ = pinchFrames(app, "reduce-motion-pinch", after: beforePinch)
        XCTAssertLessThan(sliderValue(slider), spreadValue, "Reduce Motion pinch did not move to a smaller step")
        XCTAssertFalse(pinchCanvasActive(app))
        let pinchRange = pinchScaleRange(app)
        XCTAssertEqual(pinchRange.min, 1.0, accuracy: 0.001)
        XCTAssertEqual(pinchRange.max, 1.0, accuracy: 0.001)

        // 4. P3-4: Opening Settings mid-pinch resigns key on the main Library
        //    window, removes the canvas immediately, blocks trailing pinch
        //    events on the non-key window, and leaves the grid on a legal step.
        let sidebarSettings = app.descendants(matching: .any).matching(identifier: "sidebar.settings").firstMatch
        if !sidebarSettings.exists || !sidebarSettings.isHittable {
            send("toggle-sidebar")
            settle(0.5)
        }
        send("pinch 0.35 120 \(finger.x) \(finger.y)")
        settle(0.35)
        XCTAssertTrue(pinchCanvasActive(app), "Expected pinch canvas to be active before interruption")
        app.openSettings()
        let settingsPage = app.descendants(matching: .any).matching(identifier: "settings.page").firstMatch
        XCTAssertTrue(settingsPage.waitForExistence(timeout: timeout), "Settings window did not open during pinch interruption")
        let settingsWindow = app.windows.containing(.any, identifier: "settings.page").firstMatch
        XCTAssertTrue(settingsWindow.waitForExistence(timeout: timeout), "Settings window container not found")
        XCTAssertFalse(pinchCanvasActive(app), "Canvas stayed active after opening Settings window")
        XCTAssertEqual(pinchScale(app), 1.0, accuracy: 0.001)
        // Drain any remaining synthetic pinch events while Settings is key,
        // proving the non-key Library window rejects restarting a pinch.
        settle(1.8)
        XCTAssertFalse(pinchCanvasActive(app), "Non-key Library window restarted a pinch while Settings was open")
        let closeButton = settingsWindow.buttons[XCUIIdentifierCloseWindow]
        if closeButton.exists && closeButton.isHittable {
            closeButton.click()
        } else {
            settingsWindow.click()
            app.typeKey("w", modifierFlags: .command)
        }
        XCTAssertTrue(settingsPage.waitForNonExistence(timeout: timeout), "Settings window did not close")
        XCTAssertTrue(slider.waitForExistence(timeout: timeout), "Library zoom slider missing after closing Settings")
        XCTAssertFalse(pinchCanvasActive(app))
    }

    private func compareGridViewport(
        settled: NSImage,
        canvas: NSImage,
        windowFrame: CGRect,
        cropLeftInsetPt: CGFloat = 210,
        cropTopInsetPt: CGFloat = 95,
        outputURL: URL?
    ) throws -> (meanAbsDiff: Double, pctOver20: Double) {
        guard let cgA = settled.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let cgB = canvas.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw XCTSkip("Could not extract CGImage from window screenshot")
        }
        let scale = CGFloat(cgA.width) / max(windowFrame.width, 1)
        let cropRect = CGRect(
            x: Int((cropLeftInsetPt * scale).rounded()),
            y: Int((cropTopInsetPt * scale).rounded()),
            width: max(1, cgA.width - Int(((cropLeftInsetPt + 24) * scale).rounded())),
            height: max(1, cgA.height - Int(((cropTopInsetPt + 20) * scale).rounded()))
        )
        guard let cropA = cgA.cropping(to: cropRect),
              let cropB = cgB.cropping(to: cropRect) else {
            throw XCTSkip("Could not crop viewport region \(cropRect)")
        }
        let w = min(cropA.width, cropB.width)
        let h = min(cropA.height, cropB.height)
        let bpr = w * 4
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        var bufA = [UInt8](repeating: 0, count: h * bpr)
        var bufB = [UInt8](repeating: 0, count: h * bpr)
        func draw(_ src: CGImage, into buf: inout [UInt8]) {
            buf.withUnsafeMutableBytes { raw in
                if let ctx = CGContext(
                    data: raw.baseAddress,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: bpr,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) {
                    ctx.draw(src, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
            }
        }
        draw(cropA, into: &bufA)
        draw(cropB, into: &bufB)

        var diffBuf = [UInt8](repeating: 255, count: h * bpr)
        var totalAbs: Double = 0
        var over20 = 0
        let pixels = w * h
        for i in 0..<pixels {
            let o = i * 4
            let dr = abs(Int(bufA[o]) - Int(bufB[o]))
            let dg = abs(Int(bufA[o + 1]) - Int(bufB[o + 1]))
            let db = abs(Int(bufA[o + 2]) - Int(bufB[o + 2]))
            totalAbs += Double(dr + dg + db) / 3.0
            let mx = max(dr, max(dg, db))
            if mx > 20 { over20 += 1 }
            diffBuf[o] = UInt8(min(255, dr * 4))
            diffBuf[o + 1] = UInt8(min(255, dg * 4))
            diffBuf[o + 2] = UInt8(min(255, db * 4))
            diffBuf[o + 3] = 255
        }

        if let outputURL {
            let outW = w * 3
            var outBuf = [UInt8](repeating: 255, count: h * outW * 4)
            for row in 0..<h {
                let srcOff = row * bpr
                let dstOff = row * outW * 4
                for x in 0..<bpr {
                    outBuf[dstOff + x] = bufA[srcOff + x]
                    outBuf[dstOff + bpr + x] = bufB[srcOff + x]
                    outBuf[dstOff + bpr * 2 + x] = diffBuf[srcOff + x]
                }
            }
            outBuf.withUnsafeMutableBytes { raw in
                if let ctx = CGContext(
                    data: raw.baseAddress,
                    width: outW,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: outW * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ), let combined = ctx.makeImage() {
                    let rep = NSBitmapImageRep(cgImage: combined)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: outputURL)
                    }
                }
            }
        }

        return (totalAbs / Double(max(pixels, 1)), Double(over20) / Double(max(pixels, 1)))
    }

    // MARK: Helpers

    private func launch(forceMotion: Bool = true, extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        var args = ["-MomentsUITesting", "-MomentsUITestGestures"]
        if forceMotion {
            args.append("-MomentsUITestForceMotion")
        }
        args += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + extraArguments
        app.launchArguments = args
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout))
        app.openMomentsLibrary(timeout: timeout)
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

    private func pinchScaleRange(_ app: XCUIApplication) -> (min: Double, max: Double) {
        let debug = app.descendants(matching: .any).matching(identifier: "debug.libraryPinchScaleRange").firstMatch
        XCTAssertTrue(debug.waitForExistence(timeout: timeout), "No debug.libraryPinchScaleRange (a DEBUG build is needed)")
        let parts = (debug.value as? String ?? "").split(separator: " ")
        let lo = parts.count > 0 ? (Double(parts[0]) ?? .nan) : .nan
        let hi = parts.count > 1 ? (Double(parts[1]) ?? .nan) : .nan
        return (lo, hi)
    }

    /// The app's report on the last pinch (`debug.libraryPinchFrames`).
    private func pinchReport(_ app: XCUIApplication) -> String {
        let debug = app.descendants(matching: .any).matching(identifier: "debug.libraryPinchFrames").firstMatch
        XCTAssertTrue(debug.waitForExistence(timeout: timeout), "No debug.libraryPinchFrames (a DEBUG build is needed)")
        return debug.value as? String ?? ""
    }

    private func pinchGeomLog(_ app: XCUIApplication) -> String {
        let debug = app.descendants(matching: .any).matching(identifier: "debug.libraryPinchGeom").firstMatch
        guard debug.waitForExistence(timeout: 2) else { return "" }
        return debug.value as? String ?? ""
    }

    private func pinchCanvasActive(_ app: XCUIApplication) -> Bool {
        let debug = app.descendants(matching: .any).matching(identifier: "debug.libraryPinchActive").firstMatch
        guard debug.waitForExistence(timeout: 2) else { return false }
        return (debug.value as? String) == "1"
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
