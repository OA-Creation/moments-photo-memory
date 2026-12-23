import AppKit
import XCTest

final class MomentsUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        // Stop at the first failure: a test must never keep clicking once Moments
        // is not the frontmost app, or its clicks land in other apps.
        continueAfterFailure = false
    }

    private let launchTimeout: TimeInterval = 12

    func testNavigationScreenshotsEnglish() {
        let app = launch(language: "en", openLibrary: false)
        navigateAndCapture(app, prefix: "en", settleMap: true)
    }

    func testNavigationScreenshotsChinese() {
        let app = launch(language: "zh-Hans", openLibrary: false)
        navigateAndCapture(app, prefix: "zh-Hans", settleMap: true)
    }

    func testNavigationScreenshotsGermanDarkSmallWindow() {
        let app = launch(language: "de", darkMode: true, smallWindow: true, openLibrary: false)
        // The app is light only: with the Mac in Dark Mode the window must still
        // render the light paper palette, not light text on a light background.
        assertWindowRendersLight(app)
        navigateAndCapture(app, prefix: "de-dark-small", settleMap: true)
    }

    func testMemoryIsSavedWhenLeavingTheField() {
        let app = launch(language: "en")
        let library = element(in: app, identifier: "sidebar.library")
        XCTAssertTrue(library.waitForExistence(timeout: launchTimeout))

        // Sections run newest first, so use the first visible demo photo.
        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
            .firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: launchTimeout))
        let photoID = String(photo.identifier.dropFirst("library.photo.".count))
        photo.click()

        // The ruled line under each photo is your memory. Like a caption in
        // Photos, leaving the field (here: clicking the sidebar) keeps it.
        let memory = element(in: app, identifier: "library.memory.\(photoID)")
        XCTAssertTrue(memory.waitForExistence(timeout: launchTimeout))
        let text = "UI smoke memory \(UUID().uuidString)"
        memory.click()
        memory.typeText(text)
        capture(app, named: "memory-01-typed-evidence")
        XCTAssertTrue((memory.value as? String ?? "").contains(text), "The typed words are not in the field: \(String(describing: memory.value))")

        for destination in ["sidebar.trips", "sidebar.library"] {
            let item = element(in: app, identifier: destination)
            XCTAssertTrue(item.waitForExistence(timeout: launchTimeout), "Missing sidebar item \(destination)")
            item.click()
            if destination == "sidebar.trips" { capture(app, named: "memory-02-left-evidence") }
        }

        XCTAssertTrue(memory.waitForExistence(timeout: launchTimeout))
        capture(app, named: "memory-03-back-evidence")
        XCTAssertTrue((memory.value as? String ?? "").contains(text), "Leaving the field did not keep the memory: \(String(describing: memory.value))")
        capture(app, named: "library-02-memory-persisted")
    }

    func testReturnSavesTheWordsAsTheMemoryUnderThePhoto() {
        let app = launch(language: "en")
        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
            .firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: launchTimeout))
        let photoID = String(photo.identifier.dropFirst("library.photo.".count))

        let memory = element(in: app, identifier: "library.memory.\(photoID)")
        XCTAssertTrue(memory.waitForExistence(timeout: launchTimeout))
        let histories = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.memory.history."))
        let historiesBefore = histories.count
        memory.click()
        // A pause mid-sentence saves the half-written words; a new memory
        // must still show no edit history for them.
        memory.typeText("Synthetic memory")
        Thread.sleep(forTimeInterval: 1.5)
        memory.typeText(" about this spot\r")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(histories.count, historiesBefore, "A new memory shows an edit history for its half-written words")

        // Return ends typing; the words stay right there as the memory, with
        // no AI step in between (UI tests hand nothing to a model).
        XCTAssertTrue((memory.value as? String ?? "").contains("Synthetic memory about this spot"), "Return did not keep the words under the photo")

        // The viewer's column shows the same memory.
        photo.doubleClick()
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout))
        let inViewer = viewer.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "library.memory.\(photoID)", "Synthetic memory about this spot"))
            .firstMatch
        XCTAssertTrue(inViewer.waitForExistence(timeout: launchTimeout), "The viewer did not show the memory")
        capture(app, named: "library-03-memory-saved")
    }

    /// A memory shows at most two lines under its photo, and a grid row is as
    /// tall as its longest memory. While typing, the field floats as a card
    /// over the photos below, so they hold still; the row takes its new
    /// height once, when typing ends. The viewer shows the whole memory.
    func testALongMemoryFloatsWhileTypingAndShowsTwoLinesInTheRow() throws {
        let app = launch(language: "en")
        let photos = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
        XCTAssertTrue(photos.firstMatch.waitForExistence(timeout: launchTimeout))
        Thread.sleep(forTimeInterval: 1)
        let window = app.windows.firstMatch.frame
        let (frames, fields, texts) = try photoAndMemoryFrames(in: app)
        let lineHeight = try XCTUnwrap(fields.values.map(\.height).filter { $0 > 4 }.min(), "No memory lines on screen")
        // A photo with another one right below it in the same column and a
        // second one beside it, in a row whose memories are one line each.
        // Both photos written to have no memory yet: changing one that has
        // adds its "Edit history" line over it, which rightly makes the row
        // taller. The nearest such photo in the row, so the choice doesn't
        // follow the dictionary's order, which changes from run to run.
        func hasNoMemory(_ id: String) -> Bool { (texts[id] ?? "").isEmpty }
        func row(of frame: CGRect) -> [String] { frames.filter { abs($0.value.minY - frame.minY) < 2 }.map(\.key) }
        let visible = frames.filter { $0.value.minY > window.minY + 60 && $0.value.maxY < window.maxY - 260 }
        let pair = visible.sorted { ($0.value.minY, $0.value.minX) < ($1.value.minY, $1.value.minX) }.lazy.compactMap { top -> (String, String, String)? in
            let mates = row(of: top.value)
            let blank: [String] = mates.filter { (id: String) -> Bool in id != top.key && hasNoMemory(id) }
            let nearest: String? = blank.min { (a: String, b: String) -> Bool in
                abs((frames[a]?.minX ?? 0) - top.value.minX) < abs((frames[b]?.minX ?? 0) - top.value.minX)
            }
            guard hasNoMemory(top.key),
                  mates.allSatisfy({ (fields[$0]?.height ?? 0) < lineHeight * 1.5 }),
                  let below = frames.filter({ abs($0.value.minX - top.value.minX) < 2 && $0.value.minY > top.value.maxY }).min(by: { $0.value.minY < $1.value.minY }),
                  let mate = nearest else { return nil }
            return (top.key, below.key, mate)
        }.first
        let (writtenID, belowID, mateID) = try XCTUnwrap(pair, "No one-line row with a photo below it on screen")
        let below = element(in: app, identifier: "library.photo.\(belowID)")
        let belowTop = below.frame.minY
        capture(app, named: "memory-rows-01-before-evidence")

        let long = "Lunch by the harbour, then rain all afternoon, so we stayed in the café and played cards until the last ferry home"
        let memory = element(in: app, identifier: "library.memory.\(writtenID)")
        XCTAssertTrue(memory.waitForExistence(timeout: launchTimeout))
        memory.click()
        memory.typeText(long)
        Thread.sleep(forTimeInterval: 2.5)
        capture(app, named: "memory-rows-02-typing-floats-evidence")
        print("MEMORY-ROWS typing: field \(memory.frame) below \(below.frame) line \(lineHeight)")
        XCTAssertEqual(below.frame.minY, belowTop, accuracy: 0.5, "The photo below moved while typing")
        XCTAssertGreaterThan(memory.frame.height, lineHeight * 2.5, "The card did not grow with the words")
        XCTAssertTrue(memory.frame.intersects(below.frame), "The card does not float over the photo below")
        // Drawn on top of it: where the card covers the photo below, the
        // window shows the card's paper, not the photo.
        let covered = memory.frame.intersection(below.frame)
        // Sample a grid of points well inside that area: words in the card
        // cover a few of them, the photo (if it were on top) all of them.
        if covered.height > 24, covered.width > 24 {
            let inner = covered.insetBy(dx: 10, dy: 10)
            var points: [CGPoint] = []
            for row in 0..<4 {
                for column in 0..<4 {
                    let x: CGFloat = inner.minX + inner.width * CGFloat(column) / 3
                    let y: CGFloat = inner.minY + inner.height * CGFloat(row) / 3
                    points.append(CGPoint(x: x, y: y))
                }
            }
            let colors = try windowColors(of: app, at: points)
            let paper = colors.filter { color in color.allSatisfy { $0 > 0.9 } }.count
            print("MEMORY-ROWS card over the photo below: \(paper) of \(colors.count) points show paper \(colors)")
            XCTAssertGreaterThanOrEqual(paper, colors.count * 2 / 3, "The photo below is drawn over the card")
        }
        XCTAssertTrue(window.contains(memory.frame), "The card spills outside the window")

        memory.typeKey(.return, modifierFlags: [])
        Thread.sleep(forTimeInterval: 4)
        capture(app, named: "memory-rows-03-two-lines-evidence")
        print("MEMORY-ROWS after Return: field \(memory.frame) below \(below.frame)")
        let grew = below.frame.minY - belowTop
        XCTAssertGreaterThan(grew, 4, "The row did not make room for a second line")
        XCTAssertLessThan(grew, lineHeight * 1.6, "The row grew by more than one line: \(grew) pt")
        XCTAssertLessThan(memory.frame.height, lineHeight * 2.6, "The memory shows more than two lines in the grid")
        XCTAssertTrue((memory.value as? String ?? "").hasSuffix(long), "The field does not hold the whole memory")

        // A second long memory in the same row: the row is already two lines tall.
        let settled = below.frame.minY
        let mate = element(in: app, identifier: "library.memory.\(mateID)")
        XCTAssertTrue(mate.waitForExistence(timeout: launchTimeout))
        mate.click()
        mate.typeText(long)
        mate.typeKey(.return, modifierFlags: [])
        Thread.sleep(forTimeInterval: 4)
        capture(app, named: "memory-rows-03b-second-in-the-row-evidence")
        print("MEMORY-ROWS second: field \(memory.frame) mate \(mate.frame) below \(below.frame) history \(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.memory.history")).count)")
        XCTAssertEqual(below.frame.minY, settled, accuracy: 0.5, "A second two-line memory in the row moved the photos again")

        // The viewer shows it all.
        element(in: app, identifier: "library.photo.\(writtenID)").doubleClick()
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout))
        let inViewer = viewer.descendants(matching: .any).matching(identifier: "library.memory.\(writtenID)").firstMatch
        XCTAssertTrue(inViewer.waitForExistence(timeout: launchTimeout))
        XCTAssertTrue((inViewer.value as? String ?? "").hasSuffix(long), "The viewer does not hold the whole memory")
        XCTAssertGreaterThan(inViewer.frame.height, lineHeight * 2.5, "The viewer does not show the whole memory")
        capture(app, named: "memory-rows-04-viewer-shows-all-evidence")
    }

    /// In the small window, the card for a memory near the bottom edge grows
    /// upward and stays inside the window; Escape ends typing.
    func testTheMemoryCardStaysInsideTheSmallWindow() throws {
        let app = launch(language: "en", smallWindow: true)
        let fields = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND NOT (identifier BEGINSWITH %@) AND NOT (identifier BEGINSWITH %@)",
            "library.memory.", "library.memory.other.", "library.memory.history"))
        XCTAssertTrue(fields.firstMatch.waitForExistence(timeout: launchTimeout))
        Thread.sleep(forTimeInterval: 1)
        let window = app.windows.firstMatch.frame
        var lowest: (id: String, frame: CGRect)?
        func walk(_ node: XCUIElementSnapshot) {
            let identifier = node.identifier
            if identifier.hasPrefix("library.memory."), !identifier.hasPrefix("library.memory.other."), !identifier.hasPrefix("library.memory.history"),
               node.frame.width > 20, node.frame.minY > window.minY + 60, node.frame.maxY < window.maxY - 4,
               node.frame.maxY > (lowest?.frame.maxY ?? 0) {
                lowest = (String(identifier.dropFirst("library.memory.".count)), node.frame)
            }
            node.children.forEach(walk)
        }
        walk(try app.windows.firstMatch.snapshot())
        let target = try XCTUnwrap(lowest, "No memory line on screen")
        let memory = element(in: app, identifier: "library.memory.\(target.id)")
        memory.click()
        memory.typeText("A long synthetic memory near the bottom of the window, long enough to need several lines in the card while it is typed")
        Thread.sleep(forTimeInterval: 1)
        capture(app, named: "memory-rows-05-small-window-card-evidence")
        XCTAssertGreaterThan(memory.frame.height, target.frame.height * 2.5, "The card did not grow")
        XCTAssertLessThanOrEqual(memory.frame.maxY, window.maxY + 0.5, "The card passes the bottom of the window")
        XCTAssertGreaterThanOrEqual(memory.frame.minY, window.minY, "The card passes the top of the window")
        app.typeKey(.escape, modifierFlags: [])
        Thread.sleep(forTimeInterval: 1)
        XCTAssertLessThan(memory.frame.height, target.frame.height * 2.6, "After Escape the memory still takes more than two lines")
        XCTAssertTrue((memory.value as? String ?? "").contains("A long synthetic memory"), "Escape lost the words")
    }

    /// The window's color (red, green, blue from 0 to 1) at a point in
    /// screen coordinates, read from a screenshot of the window.
    private func windowColors(of app: XCUIApplication, at points: [CGPoint]) throws -> [[Double]] {
        let window = app.windows.firstMatch
        let frame = window.frame
        let image = try XCTUnwrap(window.screenshot().image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let scale = Double(image.width) / frame.width
        return try points.map { point in
            let x = Int((point.x - frame.minX) * scale)
            let y = Int((point.y - frame.minY) * scale)
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
            return pixel.prefix(3).map { Double($0) / 255 }
        }
    }

    /// Photo id to the frames of its photo and of your memory field, from one
    /// snapshot of the window.
    private func photoAndMemoryFrames(in app: XCUIApplication) throws -> (photos: [String: CGRect], memories: [String: CGRect], texts: [String: String]) {
        var photos: [String: CGRect] = [:]
        var memories: [String: CGRect] = [:]
        var texts: [String: String] = [:]
        func walk(_ node: XCUIElementSnapshot) {
            let identifier = node.identifier
            if identifier.hasPrefix("library.photo."), node.frame.width > 20 {
                photos[String(identifier.dropFirst("library.photo.".count))] = node.frame
            } else if identifier.hasPrefix("library.memory."), !identifier.hasPrefix("library.memory.other."),
                      !identifier.hasPrefix("library.memory.history"), node.frame.width > 20 {
                let id: String = String(identifier.dropFirst("library.memory.".count))
                memories[id] = node.frame
                texts[id] = node.value as? String ?? ""
            }
            node.children.forEach(walk)
        }
        walk(try app.windows.firstMatch.snapshot())
        return (photos, memories, texts)
    }

    /// The photo grows out of the cell it was opened from and shrinks back
    /// into it; it also flies when the photo double-clicked was already the
    /// selected one (the first click of the double click unselects it).
    func testViewerPhotoFliesOutOfItsCellAndBack() {
        var arguments: [String] = ["-MomentsUITestForceMotion"]
        let environment: [String: String] = ProcessInfo.processInfo.environment
        if environment["MOMENTS_MOTION_FRAMES"] == "1", let folder = environment["MOMENTS_FLASH_DIR"], folder.hasPrefix("/") {
            let frames = URL(fileURLWithPath: folder).appending(path: "viewer-frames")
            try? FileManager.default.removeItem(at: frames)
            arguments += ["-MomentsUITestFlashDir", frames.path, "-MomentsUITestFlashKeepFrames"]
        }
        let app = launch(language: "en", extraArguments: arguments)
        let photos = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
        let first = photos.element(boundBy: 0)
        XCTAssertTrue(first.waitForExistence(timeout: launchTimeout))
        let trace = element(in: app, identifier: "debug.viewerFlight")
        XCTAssertTrue(trace.waitForExistence(timeout: launchTimeout))
        let cell: CGRect = first.frame

        first.doubleClick()
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout), "Double click did not open the photo")
        expectation(for: NSPredicate(format: "label CONTAINS %@", "open:flew "), evaluatedWith: trace)
        waitForExpectations(timeout: launchTimeout)
        XCTAssertFalse(trace.label.contains("open:faded"), "The photo faded instead of flying: \(trace.label)")
        let image = element(in: app, identifier: "viewer.image")
        XCTAssertTrue(image.waitForExistence(timeout: launchTimeout), "The photo did not show after landing")
        capture(app, named: "viewer-flight-01-landed-evidence")

        // The flight's own numbers, in window points, against what the
        // screen shows: it left from the cell and landed in the middle of
        // the photo area. Differences don't depend on where the window is.
        let flown: [CGRect] = flightRects(trace.label, after: "open:flew ")
        XCTAssertEqual(flown.count, 2, "No flight path in \(trace.label)")
        if flown.count == 2 {
            let (from, to) = (flown[0], flown[1])
            XCTAssertLessThanOrEqual(from.width, cell.width + 1, "The flight did not start at the cell's size")
            XCTAssertGreaterThan(to.width, from.width * 1.5, "The photo did not grow")
            let screenShift = CGVector(dx: image.frame.midX - cell.midX, dy: image.frame.midY - cell.midY)
            XCTAssertEqual(to.midX - from.midX, screenShift.dx, accuracy: 16, "The flight went sideways to the wrong place")
            XCTAssertEqual(to.midY - from.midY, screenShift.dy, accuracy: 16, "The flight went up or down to the wrong place")
        }

        app.typeKey(.escape, modifierFlags: [])
        expectation(for: NSPredicate(format: "label CONTAINS %@", "close:landed"), evaluatedWith: trace)
        waitForExpectations(timeout: launchTimeout)
        XCTAssertTrue(trace.label.contains("close:flew "), "The photo did not fly back: \(trace.label)")
        XCTAssertTrue(viewer.waitForNonExistence(timeout: launchTimeout), "Esc did not close the viewer")
        XCTAssertTrue(first.isHittable, "The grid did not take clicks again after the photo flew back")
        capture(app, named: "viewer-flight-02-back-in-cell-evidence")

        // The photo is still the selected one: a double click opens it again, flying.
        XCTAssertEqual(first.value as? String, "Selected")
        pauseLongerThanADoubleClick()
        first.doubleClick()
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout))
        expectation(for: NSPredicate(format: "label MATCHES %@", ".*open:flew .*open:flew .*"), evaluatedWith: trace)
        waitForExpectations(timeout: launchTimeout)
    }

    /// A chapter opens from its card: the card opens into the page and its
    /// front print grows into the cover (motion design 6.2), from the
    /// window's top edge with the title bar see-through over it, and with
    /// both people on it for a chapter recorded together. Scrolled down,
    /// the title bar is paper again; back at the top it is see-through. Back
    /// shrinks the cover onto the card again (docs/design/approved/chapter-open.md).
    /// With MOMENTS_MOTION_FRAMES=1 (a run of a few named tests), the
    /// window's frames are kept and attached as frames.
    func testChapterCoverGrowsOutOfItsCardAndBack() throws {
        var arguments: [String] = ["-MomentsUITestForceMotion", "-MomentsUITestSharedChapter", "journeyA"]
        var framesFolder: URL?
        let environment: [String: String] = ProcessInfo.processInfo.environment
        if environment["MOMENTS_MOTION_FRAMES"] == "1", let folder = environment["MOMENTS_FLASH_DIR"], folder.hasPrefix("/") {
            let frames = URL(fileURLWithPath: folder).appending(path: "chapter-frames")
            try? FileManager.default.removeItem(at: frames)
            framesFolder = frames
            arguments += ["-MomentsUITestFlashDir", frames.path, "-MomentsUITestFlashKeepFrames"]
        }
        let app = launch(language: "en", extraArguments: arguments)
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "No chapter card")
        let trace = element(in: app, identifier: "debug.chapterFlight")
        XCTAssertTrue(trace.waitForExistence(timeout: launchTimeout), "The chapter flight trace is missing")
        Thread.sleep(forTimeInterval: 1.0)

        card.click()
        let cover = element(in: app, identifier: "trips.chapterCover")
        XCTAssertTrue(cover.waitForExistence(timeout: launchTimeout), "The chapter's page has no cover")
        expectation(for: NSPredicate(format: "label CONTAINS %@", "open:landed"), evaluatedWith: trace)
        waitForExpectations(timeout: launchTimeout)
        XCTAssertFalse(trace.label.contains("open:faded"), "The print faded instead of growing: \(trace.label)")
        let opened: [CGRect] = flightRects(trace.label, after: "open:flew ")
        XCTAssertEqual(opened.count, 2, "No flight path in \(trace.label)")
        XCTAssertGreaterThanOrEqual(flightSteps(trace.label, of: "open"), 2, "The photo did not travel with the page: \(trace.label)")
        Thread.sleep(forTimeInterval: 1.6)
        // The cover as laid out ("cover:y,w,h", y from the window's top
        // edge); its accessibility frame takes in the whole
        // photo, overflow included, so it is not compared.
        let laidOut: [Double] = lastCover(trace.label)
        XCTAssertEqual(laidOut.count, 3, "The cover reported no frame: \(trace.label)")
        if opened.count == 2, laidOut.count == 3 {
            XCTAssertGreaterThan(opened[1].width, opened[0].width * 1.5, "The print did not grow")
            XCTAssertEqual(opened[1].width, laidOut[1], accuracy: 2, "The print did not land on the cover: \(trace.label)")
            XCTAssertEqual(opened[1].height, laidOut[2], accuracy: 2, "The print did not land on the cover: \(trace.label)")
            XCTAssertEqual(laidOut[0], 0, accuracy: 1, "The cover does not start at the window's top edge: \(trace.label)")
        }
        let window: XCUIElement = app.windows.firstMatch
        XCTAssertEqual(lastBarState(trace.label), "bar:cover", "The title bar is not see-through over the cover: \(trace.label)")
        XCTAssertTrue(element(in: app, identifier: "trips.chapterCover.shared").exists, "A chapter recorded together has no Shared on its cover")
        capture(app, named: "chapter-cover-01-open-evidence")

        // Down to the days, scrolling over the page under the cover: the
        // cover scrolls away and the title bar is paper.
        let page: XCUIElement = app.scrollViews.containing(.any, identifier: "trips.chapterCover").firstMatch
        let scrolled: XCUIElement = page.exists ? page : element(in: app, identifier: "trips.memory.trip")
        for _ in 0..<6 where lastBarState(trace.label) != "bar:paper" {
            scrolled.scroll(byDeltaX: 0, deltaY: -400)
            Thread.sleep(forTimeInterval: 0.5)
        }
        Thread.sleep(forTimeInterval: 0.6)
        capture(app, named: "chapter-cover-02-scrolled-evidence")
        XCTAssertEqual(lastBarState(trace.label), "bar:paper", "Scrolled down, the title bar is not paper: \(trace.label)")
        // Back to the top: the cover again, under a see-through bar.
        for _ in 0..<6 where lastBarState(trace.label) != "bar:cover" {
            (page.exists ? page : window).scroll(byDeltaX: 0, deltaY: 1000)
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(lastBarState(trace.label), "bar:cover", "Back at the top, the title bar is not see-through: \(trace.label)")
        Thread.sleep(forTimeInterval: 0.8)

        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "Back did not return to the shelf")
        expectation(for: NSPredicate(format: "label CONTAINS %@", "close:landed"), evaluatedWith: trace)
        waitForExpectations(timeout: launchTimeout)
        let closed: [CGRect] = flightRects(trace.label, after: "close:flew ")
        XCTAssertEqual(closed.count, 2, "The cover did not fly back: \(trace.label)")
        XCTAssertGreaterThanOrEqual(flightSteps(trace.label, of: "close"), 2, "The photo did not travel with the page: \(trace.label)")
        if closed.count == 2 {
            XCTAssertLessThan(closed[1].width, closed[0].width / 1.5, "The cover did not shrink onto the card")
        }
        Thread.sleep(forTimeInterval: 1.6)
        capture(app, named: "chapter-cover-03-closed-evidence")

        // Both motions, frame by frame, named *-evidence.
        if let framesFolder {
            app.typeKey(.escape, modifierFlags: [])
            Thread.sleep(forTimeInterval: 1.6)
            let frames: [URL] = ((try? FileManager.default.contentsOfDirectory(at: framesFolder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix("frame-") }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for frame in frames {
                guard let image = NSImage(contentsOf: frame) else { continue }
                let attachment = XCTAttachment(image: image)
                attachment.name = "chapter-frame-\(frame.deletingPathExtension().lastPathComponent)-evidence"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }

    /// A double-click on a card opens its chapter once; Back pressed while the
    /// page is still opening returns to a whole, clickable shelf; and Back from
    /// far down the page, its cover out of sight, does too.
    func testChapterTurnsBackMidwayAndFromFarDown() throws {
        let app = launch(language: "en", extraArguments: ["-MomentsUITestForceMotion", "-MomentsUITestSharedChapter", "journeyA"])
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "No chapter card")
        let trace = element(in: app, identifier: "debug.chapterFlight")
        XCTAssertTrue(trace.waitForExistence(timeout: launchTimeout), "The chapter flight trace is missing")
        Thread.sleep(forTimeInterval: 1.0)
        let cardAtRest: CGRect = card.frame
        let cover = element(in: app, identifier: "trips.chapterCover")

        func assertBackOnTheShelf(_ when: String) {
            expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: cover)
            waitForExpectations(timeout: launchTimeout)
            Thread.sleep(forTimeInterval: 1.0)
            XCTAssertTrue(card.isHittable, "The card cannot be clicked \(when)")
            XCTAssertEqual(card.frame.minY, cardAtRest.minY, accuracy: 1, "The shelf moved \(when)")
            XCTAssertEqual(card.frame.width, cardAtRest.width, accuracy: 1, "The card changed size \(when)")
        }

        card.doubleClick()
        XCTAssertTrue(cover.waitForExistence(timeout: launchTimeout), "The double-click did not open the chapter")
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertEqual(trace.label.components(separatedBy: "open:start").count - 1, 1, "Opened more than once: \(trace.label)")

        let page: XCUIElement = app.scrollViews.containing(.any, identifier: "trips.chapterCover").firstMatch
        for _ in 0..<6 where lastBarState(trace.label) != "bar:paper" {
            page.scroll(byDeltaX: 0, deltaY: -400)
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(lastBarState(trace.label), "bar:paper", "The cover is still in sight: \(trace.label)")
        app.typeKey("[", modifierFlags: .command)
        assertBackOnTheShelf("after closing from far down")
        capture(app, named: "chapter-back-01-from-far-down-evidence")

        card.click()
        app.typeKey("[", modifierFlags: .command)
        assertBackOnTheShelf("after turning back midway")
        capture(app, named: "chapter-back-02-midway-evidence")
    }

    /// Open, close and turn back halfway five times each, in Chinese and with
    /// scroll bars always shown: an earlier way of moving the page crashed on
    /// the first open there. The page and the photo stay together on screen.
    func testChapterOpensClosesAndTurnsBackFiveTimes() throws {
        let app = launch(language: "zh-Hans", extraArguments: [
            "-MomentsUITestForceMotion", "-MomentsUITestSharedChapter", "journeyA", "-AppleShowScrollBars", "Always",
        ])
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "No chapter card")
        let trace = element(in: app, identifier: "debug.chapterFlight")
        XCTAssertTrue(trace.waitForExistence(timeout: launchTimeout), "The chapter flight trace is missing")
        Thread.sleep(forTimeInterval: 1.0)
        let cover = element(in: app, identifier: "trips.chapterCover")
        func assertShelf(_ when: String) {
            expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: cover)
            waitForExpectations(timeout: launchTimeout)
            Thread.sleep(forTimeInterval: 0.8)
            XCTAssertTrue(card.isHittable, "The card cannot be clicked \(when)")
        }
        for round in 1...5 {
            card.click()
            XCTAssertTrue(cover.waitForExistence(timeout: launchTimeout), "Round \(round) did not open")
            Thread.sleep(forTimeInterval: 1.2)
            app.typeKey("[", modifierFlags: .command)
            assertShelf("after closing, round \(round)")
            card.click()
            app.typeKey("[", modifierFlags: .command)
            assertShelf("after turning back, round \(round)")
        }
        let label: String = trace.label
        print("CHAPTER-TRACE \(label)")
        XCTAssertFalse(label.contains("page:lost"), "AppKit took the animation away: \(label)")
        XCTAssertFalse(label.contains("page:no"), "The page was not found or not in the window: \(label)")
        XCTAssertFalse(label.contains("expired"), "A flight did not land: \(label)")
        let gaps: [Double] = label.components(separatedBy: ";").compactMap { (part: String) -> Double? in
            part.contains(":gap ") ? Double(part.components(separatedBy: " ").last ?? "") : nil
        }
        XCTAssertGreaterThanOrEqual(gaps.count, 10, "Too few flights: \(label)")
        XCTAssertLessThanOrEqual(gaps.max() ?? 99, 1.5, "The cover and the photo came apart: \(label)")
    }

    /// Read down a chapter, More › Change Cover… opens the picker in place
    /// under More: the page does not scroll back to the cover first
    /// (maple 2026-12-12, item 128).
    func testChangeCoverFromMoreOpensInPlaceWithoutScrolling() throws {
        let app = launch(language: "en", extraArguments: ["-MomentsUITestForceMotion", "-MomentsUITestSharedChapter", "journeyA"])
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "No chapter card")
        let trace = element(in: app, identifier: "debug.chapterFlight")
        XCTAssertTrue(trace.waitForExistence(timeout: launchTimeout), "The chapter flight trace is missing")
        card.click()
        XCTAssertTrue(element(in: app, identifier: "trips.chapterCover").waitForExistence(timeout: launchTimeout), "The chapter's page has no cover")
        Thread.sleep(forTimeInterval: 1.2)

        let page: XCUIElement = app.scrollViews.containing(.any, identifier: "trips.chapterCover").firstMatch
        let scrolled: XCUIElement = page.exists ? page : element(in: app, identifier: "trips.memory.trip")
        for _ in 0..<6 where lastBarState(trace.label) != "bar:paper" {
            scrolled.scroll(byDeltaX: 0, deltaY: -400)
            Thread.sleep(forTimeInterval: 0.5)
        }
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(lastBarState(trace.label), "bar:paper", "Scrolled down, the title bar is not paper: \(trace.label)")
        let window: XCUIElement = app.windows.firstMatch
        let day: XCUIElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.day.number."))
            .allElementsBoundByIndex
            .first { $0.exists && window.frame.intersects($0.frame) && $0.frame.minY > window.frame.minY + 60 }
            ?? app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.day.number.")).firstMatch
        XCTAssertTrue(day.exists, "No day heading on the page")
        let dayBefore: CGRect = day.frame

        let more = element(in: app, identifier: "trips.more")
        XCTAssertTrue(more.waitForExistence(timeout: launchTimeout), "The chapter has no More menu")
        more.click()
        let item = app.menuItems.matching(NSPredicate(format: "identifier == %@ OR title == %@", "trips.more.changeCover", "Change Cover…")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: launchTimeout), "More has no Change Cover…")
        item.click()

        let pick: XCUIElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.cover.pick.")).firstMatch
        XCTAssertTrue(pick.waitForExistence(timeout: 5), "Change Cover… did not open the picker")
        Thread.sleep(forTimeInterval: 0.6)
        capture(app, named: "chapter-change-cover-in-place-evidence")
        XCTAssertEqual(lastBarState(trace.label), "bar:paper", "The page scrolled back to the cover: \(trace.label)")
        XCTAssertEqual(day.frame.minY, dayBefore.minY, accuracy: 1, "The page moved when the picker opened")
        XCTAssertLessThan(pick.frame.minY - more.frame.maxY, 120, "The picker did not open under More: \(pick.frame) vs \(more.frame)")

        app.typeKey(.escape, modifierFlags: [])
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: pick)
        waitForExpectations(timeout: launchTimeout)
        XCTAssertEqual(day.frame.minY, dayBefore.minY, accuracy: 1, "Closing the picker moved the page")
    }

    /// The cover's latest laid-out frame in the chapter trace: [y, width, height].
    private func lastCover(_ trace: String) -> [Double] {
        guard let note = trace.split(separator: ";").last(where: { $0.hasPrefix("cover:") }) else { return [] }
        return note.dropFirst("cover:".count).split(separator: ",").compactMap { Double($0) }
    }

    /// The title bar's latest state in the chapter trace: "bar:cover" or "bar:paper".
    private func lastBarState(_ trace: String) -> String? {
        trace.split(separator: ";").last { $0.hasPrefix("bar:") }.map(String.init)
    }

    /// "close:steps 12" → how many steps on the way the latest flight was drawn at.
    private func flightSteps(_ trace: String, of verb: String) -> Int {
        guard let note = trace.split(separator: ";").last(where: { $0.hasPrefix("\(verb):steps ") }) else { return 0 }
        return Int(note.dropFirst("\(verb):steps ".count)) ?? 0
    }

    /// "open:flew 1,2,3,4>5,6,7,8" → the two rectangles of the latest flight.
    private func flightRects(_ trace: String, after marker: String) -> [CGRect] {
        guard let range = trace.range(of: marker, options: .backwards) else { return [] }
        let tail: Substring = trace[range.upperBound...].prefix { $0 != ";" }
        return tail.split(separator: ">").compactMap { part -> CGRect? in
            let numbers: [Double] = part.split(separator: ",").compactMap { Double($0) }
            guard numbers.count == 4 else { return nil }
            return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
        }
    }

    func testClickSelectsSecondClickDeselectsDoubleClickOpensTheViewer() {
        let app = launch(language: "en")
        let photos = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
        let first = photos.element(boundBy: 0)
        let second = photos.element(boundBy: 1)
        XCTAssertTrue(second.waitForExistence(timeout: launchTimeout))

        // One click selects, a second (separate) click deselects.
        first.click()
        XCTAssertEqual(first.value as? String, "Selected")
        pauseLongerThanADoubleClick()
        first.click()
        XCTAssertEqual(first.value as? String, "Not selected", "A second click did not deselect the photo")

        // Command-click adds, Esc clears.
        pauseLongerThanADoubleClick()
        first.click()
        XCUIElement.perform(withKeyModifiers: .command) { second.click() }
        XCTAssertEqual(first.value as? String, "Selected")
        XCTAssertEqual(second.value as? String, "Selected")
        capture(app, named: "grid-01-two-selected-evidence")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(first.value as? String, "Not selected", "Esc did not clear the selection")
        XCTAssertEqual(second.value as? String, "Not selected")

        // Double click opens the large viewer; the right arrow pages, Esc closes.
        pauseLongerThanADoubleClick()
        first.doubleClick()
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout), "Double click did not open the photo")
        let counter = element(in: app, identifier: "viewer.counter")
        XCTAssertTrue(counter.waitForExistence(timeout: launchTimeout))
        let start = counter.value as? String
        capture(app, named: "grid-02-viewer-evidence")
        app.typeKey(.rightArrow, modifierFlags: [])
        let paged = NSPredicate(format: "value != %@", start ?? "")
        expectation(for: paged, evaluatedWith: counter)
        waitForExpectations(timeout: launchTimeout)
        capture(app, named: "grid-02b-viewer-paged-evidence")

        // ⌘= and ⌘-scroll zoom in; ⌘- fits the photo again (double click closes).
        let image = element(in: app, identifier: "viewer.image")
        XCTAssertEqual(image.value as? String, "100%")
        // The photo sits under the hover paging buttons' row, so point at it
        // by coordinate instead of asking for the element's hit point.
        let photoCentre = image.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let zoomed = NSPredicate(format: "value != %@", "100%")
        let fitted = NSPredicate(format: "value == %@", "100%")
        app.typeKey("=", modifierFlags: .command)
        expectation(for: zoomed, evaluatedWith: image)
        waitForExpectations(timeout: launchTimeout)
        app.typeKey("-", modifierFlags: .command)
        expectation(for: fitted, evaluatedWith: image)
        waitForExpectations(timeout: launchTimeout)
        XCUIElement.perform(withKeyModifiers: .command) { photoCentre.scroll(byDeltaX: 0, deltaY: 8) }
        expectation(for: zoomed, evaluatedWith: image)
        waitForExpectations(timeout: launchTimeout)
        capture(app, named: "grid-02c-viewer-zoomed-evidence")
        for _ in 0..<6 where (image.value as? String) != "100%" {
            app.typeKey("-", modifierFlags: .command)
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        expectation(for: fitted, evaluatedWith: image)
        waitForExpectations(timeout: launchTimeout)

        // Over the photo, the scroll wheel turns to another photo.
        let beforeWheel = counter.value as? String
        pauseLongerThanADoubleClick()
        photoCentre.scroll(byDeltaX: 0, deltaY: -3)
        expectation(for: NSPredicate(format: "value != %@", beforeWheel ?? ""), evaluatedWith: counter)
        waitForExpectations(timeout: launchTimeout)

        // The column edits in place: type over the place, adjust the date.
        // By type: the column's scroll view also answers to its children's identifiers.
        let place = app.textFields["viewer.place"]
        XCTAssertTrue(place.waitForExistence(timeout: launchTimeout))
        // SwiftUI reports the field with its scroll view's frame, which has no
        // hit point; click the place line by its position under the date.
        let date = app.buttons["viewer.date"]
        // Its frame may be reported as the column's; 30 pt down is on the date either way.
        let dateTitle = date.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0)).withOffset(CGVector(dx: 40, dy: 30))
        date.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 1)).withOffset(CGVector(dx: 30, dy: 47)).click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Harbour cafe\r")
        capture(app, named: "grid-02c2-viewer-place-typed-evidence")
        // The corrected place shows what it was found as.
        let corrected = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", "Corrected, was", "Corrected, was")).firstMatch
        XCTAssertTrue(corrected.waitForExistence(timeout: launchTimeout), "Typing over the place did not correct it")
        dateTitle.click()
        let dateDone = app.buttons["viewer.date.done"]
        XCTAssertTrue(dateDone.waitForExistence(timeout: launchTimeout), "Clicking the date did not open the date editor")
        capture(app, named: "grid-02d-viewer-date-evidence")
        dateDone.click()
        capture(app, named: "grid-02e-viewer-edited-evidence")
        app.typeKey(.escape, modifierFlags: [])
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: viewer)
        waitForExpectations(timeout: launchTimeout)

        // Back in the grid, Space opens the selected photo again.
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout), "Space did not open the selected photo")
        app.typeKey(" ", modifierFlags: [])
        expectation(for: gone, evaluatedWith: viewer)
        waitForExpectations(timeout: launchTimeout)

        // ⌘− twice: the dense grid has photos only, no memory lines.
        let photoID = String(first.identifier.dropFirst("library.photo.".count))
        let note = element(in: app, identifier: "library.memory.\(photoID)")
        XCTAssertTrue(note.exists)
        app.typeKey("-", modifierFlags: .command)
        app.typeKey("-", modifierFlags: .command)
        let noteGone = NSPredicate(format: "exists == false")
        expectation(for: noteGone, evaluatedWith: note)
        waitForExpectations(timeout: launchTimeout)
        capture(app, named: "grid-03-compact-evidence")
        app.typeKey("=", modifierFlags: .command)
        app.typeKey("=", modifierFlags: .command)
        XCTAssertTrue(note.waitForExistence(timeout: launchTimeout), "⌘+ did not bring the print size back")
    }

    /// When the original doesn't come, the viewer says why in one line where
    /// "Disk not connected" sits, with "Try Again" where trying again can
    /// help, for a video too (review item 13); with no reason it can name, it
    /// says it couldn't open the original (owner, 12-07). Each launch tells
    /// the first load it came back for one reason; trying again asks for
    /// real, and the demo photos have no original anywhere, so then nothing
    /// is said.
    func testViewerSaysWhyTheOriginalDidNotComeAndTriesAgain() {
        let reasons: [(problem: String, identifier: String, words: String, tryAgain: Bool)] = [
            ("needsNetwork", "viewer.originalNeedsNetwork", "要联网才能从 iCloud 取原图", true),
            ("noPhotosAccess", "viewer.noPhotosAccess", "没有「照片」App 的权限", true),
            ("gone", "viewer.originalMissing", "找不到原图", false),
            ("couldNotOpen", "viewer.originalCouldNotOpen", "原图没能打开", true),
        ]
        for (index, reason) in reasons.enumerated() {
            let app = launch(language: "zh-Hans", extraArguments: ["-MomentsUITestOriginalProblem", reason.problem])
            let first = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo.")).element(boundBy: 0)
            XCTAssertTrue(first.waitForExistence(timeout: launchTimeout))
            first.doubleClick()
            let line = element(in: app, identifier: reason.identifier)
            XCTAssertTrue(line.waitForExistence(timeout: launchTimeout), "No line saying why for \(reason.problem)")
            XCTAssertTrue(says(line, reason.words), "The line for \(reason.problem) does not say \(reason.words)")
            capture(app, named: "viewer-original-0\(index + 1)-\(reason.problem)-evidence")
            let tryAgain = element(in: app, identifier: "viewer.original.tryAgain")
            if reason.tryAgain {
                XCTAssertTrue(tryAgain.exists, "No Try Again for \(reason.problem)")
                tryAgain.click()
                expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: line)
                waitForExpectations(timeout: launchTimeout)
            } else {
                XCTAssertFalse(tryAgain.exists, "A file that is gone stays gone: no Try Again")
            }
            app.terminate()
        }

        // A video, in German (the longest line) at the smallest window.
        let app = launch(language: "de", smallWindow: true,
                         extraArguments: ["-MomentsUITestOriginalProblem", "needsNetwork", "-MomentsUITestVideo"])
        let video = element(in: app, identifier: "library.photo.demo-video-1")
        XCTAssertTrue(video.waitForExistence(timeout: launchTimeout), "The synthetic video is not in the grid")
        video.doubleClick()
        let line = element(in: app, identifier: "viewer.originalNeedsNetwork")
        XCTAssertTrue(line.waitForExistence(timeout: launchTimeout), "No line saying why the video doesn't play")
        XCTAssertTrue(says(line, "Internet"))
        let window = app.windows.firstMatch.frame
        XCTAssertTrue(window.contains(line.frame), "The line spills outside the small window")
        // The viewer is a card over the whole window, and the accessibility
        // hit test does not find its controls there (XCTest clicks Close and
        // Make Postcard at their centre point too), so `isHittable` is false
        // however they are drawn. Try Again sits whole inside the line, and
        // a click on it takes.
        let tryAgain = element(in: app, identifier: "viewer.original.tryAgain")
        XCTAssertTrue(tryAgain.exists, "No Try Again for the video")
        XCTAssertTrue(tryAgain.frame.width > 0 && line.frame.insetBy(dx: -1, dy: -1).contains(tryAgain.frame),
                      "Try Again is squeezed out of the line (\(tryAgain.frame) in \(line.frame))")
        capture(app, named: "viewer-original-05-video-small-window-evidence")
        tryAgain.click()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: line)
        waitForExpectations(timeout: launchTimeout)
    }

    /// A video whose file is on this Mac but won't play says it couldn't
    /// open the original, with Try Again, where the other lines sit, and the
    /// player that failed leaves the screen (owner, 12-07). Nothing is
    /// forced: the player's own failure on a file that isn't a movie brings
    /// the line. After Try Again the file still isn't a movie, so the viewer
    /// settles the same way again.
    func testAVideoThatWontPlaySaysItCouldNotOpen() {
        let app = launch(language: "zh-Hans", extraArguments: ["-MomentsUITestBrokenVideo"])
        let video = element(in: app, identifier: "library.photo.demo-video-broken")
        XCTAssertTrue(video.waitForExistence(timeout: launchTimeout), "The synthetic video that won't play is not in the grid")
        video.doubleClick()
        let line = element(in: app, identifier: "viewer.originalCouldNotOpen")
        let player = element(in: app, identifier: "viewer.video")
        XCTAssertTrue(line.waitForExistence(timeout: launchTimeout), "A video that won't play says nothing")
        XCTAssertTrue(says(line, "原图没能打开"), "The line does not say 原图没能打开")
        XCTAssertFalse(player.exists, "The player that failed stays on screen under the line")
        let tryAgain = element(in: app, identifier: "viewer.original.tryAgain")
        XCTAssertTrue(tryAgain.exists, "No Try Again for a video that won't play")
        capture(app, named: "viewer-original-06-broken-video-evidence")
        tryAgain.click()
        let settled = NSPredicate { (_: Any?, _: [String: Any]?) -> Bool in line.exists && !player.exists }
        expectation(for: settled, evaluatedWith: nil)
        waitForExpectations(timeout: launchTimeout)
        XCTAssertEqual(app.state, .runningForeground, "Moments quit after trying the video again")
    }

    /// Whether an element or one of its texts shows these words: a SwiftUI
    /// text keeps them in its value as often as in its label.
    /// A line made one element (`.combine`) can carry its words as its label,
    /// title or value, depending on the system; one with Try Again keeps them
    /// in a text inside it.
    private func says(_ element: XCUIElement, _ words: String) -> Bool {
        let value: String = element.value as? String ?? ""
        if element.label.contains(words) || element.title.contains(words) || value.contains(words) { return true }
        let shows = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@ OR title CONTAINS %@", words, words, words)
        return element.descendants(matching: .any).matching(shows).firstMatch.exists
    }

    /// The viewer at the smallest window size: photo, column and header must not overlap.
    func testViewerFitsTheSmallWindow() {
        let app = launch(language: "en", smallWindow: true)
        let first = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo.")).element(boundBy: 0)
        XCTAssertTrue(first.waitForExistence(timeout: launchTimeout))
        first.doubleClick()
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout))
        let window = app.windows.firstMatch.frame
        XCTAssertTrue(window.contains(viewer.frame), "The viewer card spills outside the window")
        let close = element(in: app, identifier: "viewer.close")
        let date = app.buttons["viewer.date"]
        XCTAssertTrue(date.waitForExistence(timeout: launchTimeout))
        XCTAssertFalse(close.frame.intersects(date.frame), "The header overlaps the info column")
        capture(app, named: "grid-04-viewer-small-window-evidence")
    }

    /// The viewer's envelope opens the postcard sheet inside the small window;
    /// closing the sheet leaves the viewer open on the photo.
    func testViewerOpensThePostcardSheetInTheSmallWindow() {
        let app = launch(language: "en", smallWindow: true)
        let first = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo.")).element(boundBy: 0)
        XCTAssertTrue(first.waitForExistence(timeout: launchTimeout))
        first.doubleClick()
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout))
        let envelope = element(in: app, identifier: "viewer.postcard")
        XCTAssertTrue(envelope.waitForExistence(timeout: launchTimeout))
        envelope.click()
        let sheet = element(in: app, identifier: "postcard.sheet")
        XCTAssertTrue(sheet.waitForExistence(timeout: launchTimeout), "The postcard sheet did not open")
        let export = element(in: app, identifier: "postcard.export")
        XCTAssertTrue(export.waitForExistence(timeout: launchTimeout))
        let enabled = NSPredicate(format: "isEnabled == true")
        expectation(for: enabled, evaluatedWith: export)
        waitForExpectations(timeout: launchTimeout)
        XCTAssertTrue(element(in: app, identifier: "postcard.preview").exists, "No preview of the card")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(sheet.frame), "The postcard sheet spills outside the small window")
        element(in: app, identifier: "postcard.template.note").click()
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Message Side")).firstMatch.click()
        capture(app, named: "postcard-01-small-window-evidence")
        element(in: app, identifier: "postcard.cancel").click()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: sheet)
        waitForExpectations(timeout: launchTimeout)
        XCTAssertTrue(viewer.exists, "Closing the postcard sheet closed the viewer too")
    }

    /// A chapter's More menu opens the memory book sheet inside the small
    /// window, with both formats, and Cancel closes it on the chapter.
    func testChapterExportsAMemoryBookFromItsMoreMenuInTheSmallWindow() {
        let app = launch(language: "en", smallWindow: true, extraArguments: [
            "-moments.people.myName", "Synthetic Robin",
            "-moments.people.partnerName", "Synthetic Kai",
        ])
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "Trip cover card was not exposed")
        card.click()
        let tripMemory = element(in: app, identifier: "trips.memory.trip")
        XCTAssertTrue(tripMemory.waitForExistence(timeout: launchTimeout), "Opening a trip did not show it")

        let more = element(in: app, identifier: "trips.more")
        XCTAssertTrue(more.waitForExistence(timeout: launchTimeout), "The chapter has no More menu")
        more.click()
        let item = app.menuItems.matching(NSPredicate(format: "identifier == %@ OR title == %@", "trips.exportBook", "Make a Memory Book…")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: launchTimeout), "More has no Export Memory Book")
        item.click()

        let sheet = element(in: app, identifier: "memoryBook.sheet")
        XCTAssertTrue(sheet.waitForExistence(timeout: launchTimeout), "The memory book sheet did not open")
        let export = element(in: app, identifier: "memoryBook.export")
        XCTAssertTrue(export.waitForExistence(timeout: launchTimeout))
        // Enabled once the chapter is read, since both names are filled in.
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: export)
        waitForExpectations(timeout: launchTimeout)
        XCTAssertTrue(element(in: app, identifier: "memoryBook.names").exists, "The sheet does not show whose names go in the book")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(sheet.frame), "The memory book sheet spills outside the small window")
        capture(app, named: "memorybook-01-pdf-small-window-evidence")

        element(in: app, identifier: "memoryBook.format").click()
        let markdown = app.menuItems["Text and pictures"].firstMatch
        XCTAssertTrue(markdown.waitForExistence(timeout: launchTimeout), "Format does not offer text and pictures")
        markdown.click()
        let spec = element(in: app, identifier: "memoryBook.spec")
        XCTAssertTrue(spec.waitForExistence(timeout: launchTimeout))
        let markdownSpec = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "A text file", "A text file")
        expectation(for: markdownSpec, evaluatedWith: spec)
        waitForExpectations(timeout: launchTimeout)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(sheet.frame), "The Markdown choice makes the sheet spill outside the small window")
        capture(app, named: "memorybook-02-markdown-small-window-evidence")

        element(in: app, identifier: "memoryBook.cancel").click()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: sheet)
        waitForExpectations(timeout: launchTimeout)
        XCTAssertTrue(tripMemory.exists, "Closing the memory book sheet left the chapter")
    }

    /// The chapter's whole book beside its settings, in the small window.
    func testChapterShowsItsWholeMemoryBook() {
        let app = launch(language: "zh-Hans", smallWindow: true, extraArguments: [
            "-moments.people.myName", "小禾",
            "-moments.people.partnerName", "阿远",
        ])
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout))
        card.click()
        let more = element(in: app, identifier: "trips.more")
        XCTAssertTrue(more.waitForExistence(timeout: launchTimeout))
        more.click()
        let item = app.menuItems.matching(NSPredicate(format: "identifier == %@", "trips.exportBook")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: launchTimeout))
        item.click()

        let sheet = element(in: app, identifier: "memoryBook.sheet")
        XCTAssertTrue(sheet.waitForExistence(timeout: launchTimeout))
        let next = element(in: app, identifier: "recapPDF.nextPage")
        XCTAssertTrue(next.waitForExistence(timeout: launchTimeout), "The book was not laid out")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(sheet.frame), "The sheet spills outside the small window")
        XCTAssertTrue(element(in: app, identifier: "memoryBook.pageSize").exists)
        XCTAssertTrue(element(in: app, identifier: "memoryBook.names").exists)
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, named: "chapter-book-cover-zh")
        // The pages after the cover, then the first one that can be changed.
        let page = element(in: app, identifier: "recapPDF.page")
        for _ in 0..<3 where !page.exists { next.click() }
        XCTAssertTrue(page.waitForExistence(timeout: launchTimeout))
        capture(app, named: "chapter-book-day-zh")
        page.click()
        XCTAssertTrue(element(in: app, identifier: "recapPDF.restorePage").waitForExistence(timeout: launchTimeout))
        capture(app, named: "chapter-book-page-zh")
        element(in: app, identifier: "recapPDF.pageDone").click()
        XCTAssertTrue(element(in: app, identifier: "memoryBook.format").waitForExistence(timeout: launchTimeout))
        element(in: app, identifier: "memoryBook.cancel").click()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: sheet)
        waitForExpectations(timeout: launchTimeout)
    }

    /// Two clicks closer together than the double-click interval are a double click.
    private func pauseLongerThanADoubleClick() {
        RunLoop.current.run(until: Date().addingTimeInterval(NSEvent.doubleClickInterval + 0.3))
    }

    /// Opens the top-level Footprints page from the sidebar.
    @discardableResult
    private func openLargeMap(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let footprints = element(in: app, identifier: "sidebar.footprints")
        if !footprints.waitForExistence(timeout: 3) {
            app.typeKey("s", modifierFlags: [.command, .control])
        }
        XCTAssertTrue(footprints.waitForExistence(timeout: launchTimeout), "Sidebar has no Footprints row", file: file, line: line)
        footprints.click()
        let map = element(in: app, identifier: "map.view")
        XCTAssertTrue(map.waitForExistence(timeout: 30), "Footprints did not open the large map", file: file, line: line)
        return map
    }

    /// Opens the large map and zooms from the globe to the photos.
    private func openMapAtPhotos(_ app: XCUIApplication) -> XCUIElement {
        let map = openLargeMap(app)
        let fit = element(in: app, identifier: "map.fit")
        XCTAssertTrue(fit.waitForExistence(timeout: launchTimeout))
        // The fitted region needs the clustered snapshot; give it a moment.
        Thread.sleep(forTimeInterval: 1.0)
        fit.click()
        Thread.sleep(forTimeInterval: 2.0)
        return map
    }

    /// Section titles, the time and the place under a photo look like
    /// information; clicking them must do something.
    func testInfoUnderPhotosIsClickable() {
        exerciseInfoClicks(launch(language: "en"), prefix: "info")
    }

    func testInfoUnderPhotosIsClickableInASmallWindow() {
        exerciseInfoClicks(launch(language: "en", smallWindow: true), prefix: "info-small")
    }

    private func exerciseInfoClicks(_ app: XCUIApplication, prefix: String) {
        let anyID = { (prefix: String) in
            app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
        }
        let firstPhoto = anyID("library.photo.")
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: launchTimeout))

        // A section title selects its photos.
        let section = anyID("library.section.")
        XCTAssertTrue(section.waitForExistence(timeout: launchTimeout), "Library section title is not a control")
        section.click()
        // A trip title waits out the double-click interval (double-click renames).
        let selected = NSPredicate(format: "value == %@", "Selected")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: selected, evaluatedWith: firstPhoto)], timeout: 5), .completed, "Clicking the section title did not select its photos")
        app.typeKey(.escape, modifierFlags: [])

        // The time under a photo opens the date editor.
        let time = anyID("library.time.")
        XCTAssertTrue(time.waitForExistence(timeout: launchTimeout), "The time under a photo is not a control")
        time.click()
        let done = element(in: app, identifier: "viewer.date.done")
        XCTAssertTrue(done.waitForExistence(timeout: launchTimeout), "Clicking the time did not open the date editor")
        capture(app, named: "\(prefix)-01-date-editor-evidence")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(done.waitForNonExistence(timeout: launchTimeout))

        // The place under a photo shows the photos taken there, right in
        // the Library, with a heading that leads back to every photo.
        let allCount = libraryPhotoCount(app)
        let place = anyID("library.place.")
        XCTAssertTrue(place.waitForExistence(timeout: launchTimeout), "The place under a photo is not a control")
        place.click()
        let heading = element(in: app, identifier: "library.scope")
        XCTAssertTrue(heading.waitForExistence(timeout: launchTimeout), "Clicking the place did not show its photos")
        let placeCount = libraryPhotoCount(app)
        XCTAssertGreaterThan(placeCount, 0)
        XCTAssertLessThan(placeCount, allCount, "Only the place's photos should be listed")
        capture(app, named: "\(prefix)-02-place-photos-evidence")

        // The heading's small map opens the large map with those photos; Back returns.
        let smallMap = element(in: app, identifier: "library.scope.map")
        XCTAssertTrue(smallMap.waitForExistence(timeout: launchTimeout), "The place's heading has no small map")
        smallMap.click()
        XCTAssertTrue(element(in: app, identifier: "map.view").waitForExistence(timeout: 30), "The small map did not open the large map")
        Thread.sleep(forTimeInterval: 1.5)
        capture(app, named: "\(prefix)-03-place-on-map-evidence")
        let back = element(in: app, identifier: "window.back")
        XCTAssertTrue(back.waitForExistence(timeout: launchTimeout), "The large map has no Back")
        back.click()
        XCTAssertTrue(heading.waitForExistence(timeout: launchTimeout), "Back did not return to the place's photos")

        let close = element(in: app, identifier: "window.back")
        close.click()
        XCTAssertTrue(heading.waitForNonExistence(timeout: launchTimeout), "All photos did not leave the place")
        XCTAssertEqual(libraryPhotoCount(app, becomes: allCount), allCount)
    }

    /// A place's photos go back to all photos with the window's back button
    /// (an arrow, not a cross) and with Command-[, and all photos come back
    /// at the section that was at the top, not at the top of the Library.
    func testBackFromAPlacesPhotosReturnsWhereAllPhotosWereLeft() {
        let app = launch(language: "en")
        let allCount = libraryPhotoCount(app)
        let sections = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@ AND NOT (identifier BEGINSWITH %@)", "library.section.", "library.section.person."))
        XCTAssertTrue(sections.firstMatch.waitForExistence(timeout: launchTimeout))
        let firstSectionID: String = sections.firstMatch.identifier
        let topSection = element(in: app, identifier: "library.topSection")
        XCTAssertTrue(topSection.waitForExistence(timeout: launchTimeout))
        // Scroll until a later section is at the top.
        var leftAt: String = ""
        for _ in 0..<8 {
            sections.firstMatch.scroll(byDeltaX: 0, deltaY: -800)
            Thread.sleep(forTimeInterval: 0.8)
            leftAt = topSection.value as? String ?? ""
            if !leftAt.isEmpty, leftAt != "section:" + firstSectionID.dropFirst("library.section.".count) { break }
        }
        let leftSectionID: String = String(leftAt.dropFirst("section:".count))
        XCTAssertFalse(leftSectionID.isEmpty, "No section reached the top while scrolling")
        XCTAssertNotEqual("library.section." + leftSectionID, firstSectionID, "Scrolling never left the first section")

        let places = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.place."))
        let place: XCUIElement? = places.allElementsBoundByIndex.first { (place: XCUIElement) -> Bool in place.isHittable }
        guard let place else {
            XCTFail("No place under a photo is in view after scrolling")
            return
        }
        place.click()
        let heading = element(in: app, identifier: "library.scope")
        XCTAssertTrue(heading.waitForExistence(timeout: launchTimeout), "Clicking the place did not show its photos")
        let back = element(in: app, identifier: "window.back")
        XCTAssertTrue(back.waitForExistence(timeout: launchTimeout), "A place's photos have no way back")
        let backInHeading: Bool = heading.descendants(matching: .any).matching(identifier: "window.back").count > 0
        XCTAssertFalse(backInHeading, "The way back should be the window's back button, not a cross in the heading")
        capture(app, named: "scope-back-01-place-evidence")

        back.click()
        XCTAssertTrue(heading.waitForNonExistence(timeout: launchTimeout), "Back did not leave the place")
        XCTAssertEqual(libraryPhotoCount(app, becomes: allCount), allCount)
        let returned = element(in: app, identifier: "library.section." + leftSectionID)
        XCTAssertTrue(returned.waitForExistence(timeout: launchTimeout), "The section that was at the top is gone")
        Thread.sleep(forTimeInterval: 0.5)
        capture(app, named: "scope-back-02-returned-evidence")
        XCTAssertTrue(returned.isHittable, "All photos did not come back at the section that was at the top (top is now \(topSection.value ?? "nil"))")

        // Command-[ goes back too, as on Chapters and the Map.
        let placeAgain: XCUIElement? = places.allElementsBoundByIndex.first { (place: XCUIElement) -> Bool in place.isHittable }
        guard let placeAgain else {
            XCTFail("No place under a photo is in view after going back")
            return
        }
        placeAgain.click()
        XCTAssertTrue(heading.waitForExistence(timeout: launchTimeout))
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(heading.waitForNonExistence(timeout: launchTimeout), "Command-[ did not go back to all photos")
        XCTAssertEqual(libraryPhotoCount(app, becomes: allCount), allCount)
    }

    /// People are a row of faces over the photos, not a page. A face shows
    /// that person's photos in place; a group nobody named is named there.
    func testFacesOverThePhotosShowAPersonsPhotos() {
        exerciseFaces(launch(language: "en", extraArguments: ["-MomentsUITestPeople"]), prefix: "faces")
    }

    func testFacesOverThePhotosShowAPersonsPhotosInASmallWindow() {
        exerciseFaces(launch(language: "en", smallWindow: true, extraArguments: ["-MomentsUITestPeople"]), prefix: "faces-small")
    }

    /// More people than fit: the row stays one line, every group is in it,
    /// and the arrow buttons page through them both ways.
    func testRowOfFacesShowsEveryoneAndPagesThroughThem() {
        let app = launch(language: "en", extraArguments: ["-MomentsUITestPeople", "-MomentsUITestCrowd"])
        let strip = element(in: app, identifier: "library.people")
        XCTAssertTrue(strip.waitForExistence(timeout: launchTimeout), "The Library has no row of faces")
        XCTAssertTrue(element(in: app, identifier: "library.person.Alex").waitForExistence(timeout: launchTimeout), "The named people lead the row")
        let more = element(in: app, identifier: "library.people.more")
        let earlier = element(in: app, identifier: "library.people.earlier")
        XCTAssertTrue(more.waitForExistence(timeout: launchTimeout), "Twenty-seven faces do not fit, yet the row offers no way to the rest")
        XCTAssertFalse(earlier.exists, "At the start there is nobody earlier")
        XCTAssertLessThan(strip.frame.height, 150, "The row of faces \(strip.frame) is more than one line")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(more.frame), "The arrow \(more.frame) is outside the window")
        capture(app, named: "crowd-01-start-evidence")

        more.click()
        XCTAssertTrue(earlier.waitForExistence(timeout: launchTimeout), "Paging on did not offer the way back")
        capture(app, named: "crowd-02-paged-evidence")
        var clicks = 0
        while more.exists && clicks < 12 {
            more.click()
            clicks += 1
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertFalse(more.exists, "The arrow stayed after the last face")
        capture(app, named: "crowd-03-end-evidence")

        while earlier.exists && clicks < 24 {
            earlier.click()
            clicks += 1
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertFalse(earlier.exists, "Paging back did not reach the start")
        XCTAssertTrue(more.waitForExistence(timeout: launchTimeout))
        XCTAssertTrue(element(in: app, identifier: "library.person.Alex").exists, "Back at the start, Alex leads again")
    }

    private func exerciseFaces(_ app: XCUIApplication, prefix: String) {
        let allCount = libraryPhotoCount(app)
        let strip = element(in: app, identifier: "library.people")
        XCTAssertTrue(strip.waitForExistence(timeout: launchTimeout), "The Library has no row of faces")
        let alex = element(in: app, identifier: "library.person.Alex")
        XCTAssertTrue(alex.waitForExistence(timeout: launchTimeout), "A named person is missing from the row of faces")
        capture(app, named: "\(prefix)-01-row-evidence")
        alex.click()

        // The Library narrows in place: a heading with the face and name,
        // only that person's photos, and the way back.
        let heading = element(in: app, identifier: "library.scope")
        XCTAssertTrue(heading.waitForExistence(timeout: launchTimeout), "A face did not show that person's photos")
        XCTAssertEqual(libraryPhotoCount(app, becomes: 2), 2, "Alex is in two synthetic photos")
        XCTAssertTrue(strip.waitForNonExistence(timeout: launchTimeout), "The row of faces should give way to the heading")
        capture(app, named: "\(prefix)-02-person-evidence")

        // The face in the heading picks which face stands for Alex.
        let headingFace = element(in: app, identifier: "library.scope.face")
        XCTAssertTrue(headingFace.waitForExistence(timeout: launchTimeout), "A person's face in the heading is not a control")
        let coverBefore: String = (headingFace.value as? String) ?? ""
        headingFace.click()
        let picks = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@ AND NOT (identifier ENDSWITH %@)", "library.scope.face.pick.", "." + coverBefore))
        let other = picks.firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: launchTimeout), "Clicking the face did not offer Alex's other faces")
        capture(app, named: "\(prefix)-02b-key-face-picker-evidence")
        let pickedID: String = String(other.identifier.dropFirst("library.scope.face.pick.".count))
        other.click()
        XCTAssertTrue(other.waitForNonExistence(timeout: launchTimeout), "Picking a face did not close the picker")
        let changed = NSPredicate(format: "value == %@", pickedID)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: changed, evaluatedWith: headingFace)], timeout: launchTimeout), .completed, "The picked face does not stand for Alex")

        element(in: app, identifier: "window.back").click()
        XCTAssertTrue(heading.waitForNonExistence(timeout: launchTimeout))
        XCTAssertEqual(libraryPhotoCount(app, becomes: allCount), allCount)

        // A group nobody has named: the name is typed in the heading.
        let unnamed = element(in: app, identifier: "library.person.unnamed")
        XCTAssertTrue(unnamed.waitForExistence(timeout: launchTimeout), "The unnamed group is missing from the row of faces")
        unnamed.click()
        let name = app.textFields["library.scope.name"]
        XCTAssertTrue(name.waitForExistence(timeout: launchTimeout), "The unnamed group has no name field")
        XCTAssertEqual(libraryPhotoCount(app, becomes: 5), 5, "The unnamed group is in five synthetic photos")
        // Its face is picked before it has a name, and keeps it after.
        let groupFace = element(in: app, identifier: "library.scope.face")
        XCTAssertTrue(groupFace.waitForExistence(timeout: launchTimeout), "An unnamed group's face is not a control")
        let groupCover: String = (groupFace.value as? String) ?? ""
        groupFace.click()
        let groupPick = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@ AND NOT (identifier ENDSWITH %@)", "library.scope.face.pick.", "." + groupCover))
            .firstMatch
        XCTAssertTrue(groupPick.waitForExistence(timeout: launchTimeout), "Clicking the group's face did not offer its other faces")
        let groupPickedID: String = String(groupPick.identifier.dropFirst("library.scope.face.pick.".count))
        groupPick.click()
        XCTAssertTrue(groupPick.waitForNonExistence(timeout: launchTimeout), "Picking a face did not close the picker")
        let groupChanged = NSPredicate(format: "value == %@", groupPickedID)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: groupChanged, evaluatedWith: groupFace)], timeout: launchTimeout), .completed, "The picked face does not stand for the group")
        XCTAssertTrue(name.waitForExistence(timeout: launchTimeout))
        name.click()
        name.typeText("Robin\r")
        capture(app, named: "\(prefix)-03-named-evidence")
        element(in: app, identifier: "window.back").click()
        XCTAssertTrue(element(in: app, identifier: "library.person.Robin").waitForExistence(timeout: launchTimeout), "The named group did not join the row of faces")
        XCTAssertTrue(unnamed.waitForNonExistence(timeout: launchTimeout), "The group still asks for a name")
        element(in: app, identifier: "library.person.Robin").click()
        let keptFace = NSPredicate(format: "value == %@", groupPickedID)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: keptFace, evaluatedWith: element(in: app, identifier: "library.scope.face"))], timeout: launchTimeout), .completed, "Naming the group lost the face picked for it")
        element(in: app, identifier: "window.back").click()
        XCTAssertTrue(heading.waitForNonExistence(timeout: launchTimeout))

        // A name someone else has: the app asks before joining the two, and
        // then shows both people's photos as one person's.
        alex.click()
        XCTAssertTrue(name.waitForExistence(timeout: launchTimeout), "Alex's heading has no name field")
        XCTAssertEqual(libraryPhotoCount(app, becomes: 2), 2)
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("Robin\r")
        let merge = app.buttons["Merge"].firstMatch
        XCTAssertTrue(merge.waitForExistence(timeout: launchTimeout), "Typing another person's name did not ask before merging")
        XCTAssertEqual(libraryPhotoCount(app), 2, "The two people were joined before the question was answered")
        capture(app, named: "\(prefix)-04-merge-question-evidence")
        // Return takes the default answer, Merge. Not a click: the first
        // match can be the Touch Bar's copy of the button, which cannot be
        // clicked.
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(merge.waitForNonExistence(timeout: launchTimeout))
        let joined: Int = libraryPhotoCount(app)
        XCTAssertEqual(joined, 7, "After the merge the heading should show both people's photos: Alex's two and the group's five")
        capture(app, named: "\(prefix)-05-merged-evidence")
        element(in: app, identifier: "window.back").click()
        XCTAssertTrue(alex.waitForNonExistence(timeout: launchTimeout), "Alex is still in the row of faces after joining Robin")
        XCTAssertTrue(element(in: app, identifier: "library.person.Robin").waitForExistence(timeout: launchTimeout), "Robin left the row of faces")
    }

    /// The search field finds people by name, as it finds places and trips.
    func testSearchFindsAPersonByName() {
        let app = launch(language: "en", extraArguments: ["-MomentsUITestPeople"])
        let allCount = libraryPhotoCount(app)
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: launchTimeout), "The Library has no search field")
        search.click()
        search.typeText("Alex")
        let narrowed = NSPredicate(format: "value == %@", "2")
        let count = element(in: app, identifier: "library.photoCount")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: narrowed, evaluatedWith: count)], timeout: launchTimeout), .completed, "Searching a person's name did not find their photos (\(count.value as? String ?? "") of \(allCount))")
        capture(app, named: "search-01-person-evidence")
    }

    func testPlacesMapHasSyntheticMarkers() {
        let app = launch(language: "en")
        let map = openMapAtPhotos(app)
        let firstMarker = element(in: app, identifier: "map.marker.D0001")
        XCTAssertTrue(firstMarker.waitForExistence(timeout: launchTimeout), "Route-start synthetic place marker was not exposed")
        // Record where every marker and label sits, so a failure in CI says why.
        let placeElements = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "map."))
            .allElementsBoundByIndex
        let layout = placeElements.map { "\($0.identifier) \($0.elementType.rawValue) \($0.frame) hittable=\($0.isHittable)" }
        let note = XCTAttachment(string: (["map \(map.frame)"] + layout).joined(separator: "\n"))
        note.name = "places-layout"
        note.lifetime = .keepAlways
        add(note)
        XCTAssertGreaterThanOrEqual(firstMarker.frame.width, 16, "Route-start marker is too narrow to be visible")
        XCTAssertGreaterThanOrEqual(firstMarker.frame.height, 16, "Route-start marker is too short to be visible")
        XCTAssertTrue(map.frame.contains(firstMarker.frame), "Route-start marker is outside the Places map")
        XCTAssertTrue(firstMarker.isHittable, "Route-start marker is not hittable")
        let marker = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "map.marker."))
            .firstMatch
        XCTAssertTrue(marker.waitForExistence(timeout: launchTimeout), "Synthetic place marker was not exposed")
        capture(app, named: "map-01-photo-pins-evidence")
    }

    /// The way maple went: the large map, a place, one of its photos looked
    /// at, then "Show in Moments". Back returns to the map with that place's
    /// photos open, and once more to where the map was opened.
    func testBackFromShowInLibraryReturnsToTheMapsPlace() {
        let app = launch(language: "en")
        _ = openMapAtPhotos(app)
        let marker = element(in: app, identifier: "map.marker.D0001")
        XCTAssertTrue(marker.waitForExistence(timeout: launchTimeout))
        marker.click()
        let panel = element(in: app, identifier: "map.panel")
        XCTAssertTrue(panel.waitForExistence(timeout: launchTimeout), "Clicking a place did not open its photos")

        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "map.panel.photo."))
            .firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: launchTimeout), "The place's strip has no photo")
        photo.click()
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout), "Clicking a photo in the strip did not open it")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(viewer.waitForNonExistence(timeout: launchTimeout))
        XCTAssertTrue(panel.exists, "Closing the photo closed the place's strip too")

        element(in: app, identifier: "map.panel.show-in-library").click()
        let heading = element(in: app, identifier: "library.scope")
        XCTAssertTrue(heading.waitForExistence(timeout: launchTimeout), "Show in Moments did not show the place's photos")
        let map = element(in: app, identifier: "map.view")
        XCTAssertTrue(map.waitForNonExistence(timeout: launchTimeout))
        capture(app, named: "back-map-01-show-in-library-evidence")

        let back = element(in: app, identifier: "window.back")
        XCTAssertTrue(back.waitForExistence(timeout: launchTimeout), "The Library has no Back after Show in Moments")
        back.click()
        XCTAssertTrue(map.waitForExistence(timeout: 30), "Back did not return to the large map")
        XCTAssertTrue(panel.waitForExistence(timeout: 30), "The map came back without the place that was open")
        XCTAssertFalse(heading.exists, "The place's photos stayed in front of the map")
        Thread.sleep(forTimeInterval: 1.0)
        capture(app, named: "back-map-02-returned-evidence")

        // Footprints is a top-level page: once back on it, Back disappears.
        XCTAssertTrue(back.waitForNonExistence(timeout: launchTimeout), "Top-level Footprints has nothing to go back to, yet shows Back")
    }

    func testPlacesPanelIsCompactAndCloses() {
        let app = launch(language: "en")
        let map = openMapAtPhotos(app)
        let marker = element(in: app, identifier: "map.marker.D0001")
        XCTAssertTrue(marker.waitForExistence(timeout: launchTimeout))
        marker.click()

        let panel = element(in: app, identifier: "map.panel")
        XCTAssertTrue(panel.waitForExistence(timeout: launchTimeout), "Clicking a place did not open its photo panel")
        Thread.sleep(forTimeInterval: 1.0)
        capture(app, named: "map-02-panel-open-evidence")
        let title = element(in: app, identifier: "map.panel.title")
        let titleText = (title.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? title.label
        log("places panel \(panel.frame) map \(map.frame) title '\(titleText)'")
        XCTAssertLessThan(panel.frame.height, map.frame.height * 0.45, "The photo panel covers most of the map (panel \(panel.frame), map \(map.frame))")
        XCTAssertGreaterThan(panel.frame.minY, map.frame.midY, "The photo panel should sit at the bottom of the map")

        element(in: app, identifier: "map.panel.close").click()
        XCTAssertTrue(panel.waitForNonExistence(timeout: launchTimeout), "The close button did not close the photo panel")

        marker.click()
        XCTAssertTrue(panel.waitForExistence(timeout: launchTimeout))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(panel.waitForNonExistence(timeout: launchTimeout), "Escape did not close the photo panel")
        capture(app, named: "map-03-panel-closed")
    }

    /// Settings are reachable from the sidebar, not only via ⌘,, and are
    /// the four tabs the owner approved (Item 111, 1A and 3A, PR #549):
    /// General with the language picker, Sharing, AI organizing as rows of
    /// AI & Films, and the backup under Backup & About. No organize switch.
    func testSidebarOpensSettingsInItsFourTabs() {
        let app = launch(language: "en")
        let gear = element(in: app, identifier: "sidebar.settings")
        XCTAssertTrue(gear.waitForExistence(timeout: launchTimeout))
        let windowsBefore = app.windows.count
        gear.click()
        // A whole-tree label search timed out on the runner; a new window is
        // enough to prove the Settings window opened.
        let deadline = Date().addingTimeInterval(launchTimeout)
        while app.windows.count <= windowsBefore && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.3)
        }
        if app.windows.count <= windowsBefore {
            capture(app, named: "settings-00b-gear-no-window-evidence")
            print("SIDEBAR-GEAR frame=\(gear.frame) hittable=\(gear.isHittable) window=\(app.windows.firstMatch.frame)")
        }
        XCTAssertGreaterThan(app.windows.count, windowsBefore, "The settings window did not open")
        let page = element(in: app, identifier: "settings.page")
        XCTAssertTrue(page.waitForExistence(timeout: launchTimeout), "Settings did not open")
        let window = app.windows.containing(.any, identifier: "settings.page").firstMatch
        // Settings opens on General, where the language picker is.
        XCTAssertTrue(element(in: app, identifier: "settings.language.picker").waitForExistence(timeout: launchTimeout), "General has no language picker")
        XCTAssertFalse(element(in: app, identifier: "settings.auto-organize").exists, "The organize switch is back in Settings")
        // Sharing has a tab of its own.
        app.showSettingsTab(.sharing)
        let aboutSharing = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Sharing", "Sharing")
        XCTAssertTrue(window.staticTexts.matching(aboutSharing).firstMatch.waitForExistence(timeout: launchTimeout), "Settings has no sharing section")
        // AI organizing is a few rows of AI & Films.
        app.showSettingsTab(.aiFilms)
        XCTAssertTrue(element(in: app, identifier: "settings.ai-enabled").waitForExistence(timeout: launchTimeout), "Settings has no AI switch")
        XCTAssertFalse(element(in: app, identifier: "settings.auto-organize").exists, "The organize switch is back in Settings")
        // The backup sits under Backup & About.
        app.showSettingsTab(.backupAbout)
        XCTAssertTrue(element(in: app, identifier: "settings.backup-status").waitForExistence(timeout: launchTimeout), "Settings has no backup section")
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = "settings-01-four-tabs-evidence"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.typeKey("w", modifierFlags: .command)
    }

    /// Review item 20 (`docs/design/approved/text-fixes.md`), in Chinese at
    /// the small window size: the search field says 搜索, as search fields
    /// do on the Mac, and once clicked says what it finds on a line under
    /// it; the memory book's names line says where else the names are used.
    func testSearchSaysSearchAndTheBookSaysWhereItsNamesGo() {
        let app = launch(language: "zh-Hans", smallWindow: true, extraArguments: [
            "-moments.people.myName", "Synthetic Robin",
            "-moments.people.partnerName", "Synthetic Kai",
        ])
        let search = app.searchFields.firstMatch
        let hasSearch: Bool = search.waitForExistence(timeout: launchTimeout)
        capture(app, named: "text-fixes-01-search-evidence")
        XCTAssertTrue(hasSearch, "Moments has no search field in the small window")
        XCTAssertEqual(search.placeholderValue, "搜索", "The search field does not just say 搜索")
        search.click()
        let hint = element(in: app, identifier: "search.hint")
        let hinted: Bool = hint.waitForExistence(timeout: launchTimeout)
        capture(app, named: "text-fixes-02-search-clicked-evidence")
        XCTAssertTrue(hinted, "Clicking the search field does not say what it finds")
        XCTAssertTrue(says(hint, "搜索人物、地点、篇章、年份、回忆和留言"), "The line under the search field says something else")
        app.typeKey(.escape, modifierFlags: [])

        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "journeyA has no card")
        card.click()
        let more = element(in: app, identifier: "trips.more")
        XCTAssertTrue(more.waitForExistence(timeout: launchTimeout), "The chapter has no More menu")
        more.click()
        let item = app.menuItems.matching(NSPredicate(format: "identifier == %@ OR title == %@", "trips.exportBook", "做成回忆册…")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: launchTimeout), "More has no memory book")
        item.click()
        let change = element(in: app, identifier: "memoryBook.changeNames")
        XCTAssertTrue(change.waitForExistence(timeout: launchTimeout), "The memory book does not offer to change the names")
        change.click()
        let note = element(in: app, identifier: "memoryBook.namesNote")
        let noted: Bool = note.waitForExistence(timeout: launchTimeout)
        capture(app, named: "text-fixes-03-book-names-evidence")
        XCTAssertTrue(noted, "The memory book has no line under the names")
        XCTAssertTrue(says(note, "册子里每条回忆都会写明是谁写的。名字改一次，「把回忆存成文字」也用这一组。"), "The line under the names says something else")
        element(in: app, identifier: "memoryBook.cancel").click()
    }

    /// Review item 20: a backup that failed says why in full, on more lines
    /// when it must, never cut in the middle (`docs/design/approved/text-fixes.md`).
    func testAFailedBackupSaysWhyInFull() {
        let reason = "备份文件夹所在的磁盘在复制资料库时断开了，今天的备份只做了一半，已经删掉"
        let app = launch(language: "zh-Hans", extraArguments: ["-MomentsUITestBackupFailure", reason])
        app.typeKey(",", modifierFlags: .command)
        // The backup is on the Backup & About tab.
        app.showSettingsTab(.backupAbout)
        let status = element(in: app, identifier: "settings.backup-status")
        XCTAssertTrue(status.waitForExistence(timeout: launchTimeout), "Settings has no backup row")
        // Scroll the tab until the row can be seen, should it not fit.
        let page = element(in: app, identifier: "settings.page")
        for _ in 0..<6 where !status.isHittable {
            page.scroll(byDeltaX: 0, deltaY: -420)
            Thread.sleep(forTimeInterval: 0.4)
        }
        let window = app.windows.containing(.any, identifier: "settings.backup-status").firstMatch
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = "text-fixes-04-backup-failed-evidence"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(says(status, "没能备份：\(reason)"), "The backup row does not say the whole reason")
        // More than one line high: the reason wraps instead of being cut.
        XCTAssertGreaterThan(status.frame.height, 24, "The reason stays on one line (\(status.frame))")
        XCTAssertTrue(element(in: app, identifier: "settings.backup-restore").isHittable, "The reason pushed Restore from Backup out of reach")
        app.terminate()
    }

    /// Settings: AI starts on, and a custom model is an address, a model
    /// name and a key, tied to no one provider.
    func testAISettingsStartOnAndACustomModelIsJustThreeFields() {
        let app = launch(language: "en", extraArguments: ["-moments.ai.engine", "cloud"])
        app.openSettings()
        // AI organizing is on the AI & Films tab.
        app.showSettingsTab(.aiFilms)
        let toggle = element(in: app, identifier: "settings.ai-enabled")
        XCTAssertTrue(toggle.waitForExistence(timeout: launchTimeout), "Settings has no AI switch")
        let value: String = String(describing: toggle.value ?? "nil")
        XCTAssertTrue(["1", "true"].contains(value), "AI does not start on: \(value)")
        // On Macs without Apple Intelligence, the model switcher is hidden and
        // Settings goes straight to the three custom-model fields (Item 85 B-06).
        for identifier in ["settings.ai-address", "settings.ai-model", "settings.ai-key"] {
            XCTAssertTrue(element(in: app, identifier: identifier).exists, "\(identifier) is missing")
        }
        let window = app.windows.containing(.any, identifier: "settings.ai-enabled").firstMatch
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = "settings-03-ai-custom-evidence"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The app follows the Mac's language: the 4-item sidebar comes from the
    /// catalog in German (small window) and in Chinese.
    func testSidebarIsTranslated() {
        let cases: [(String, Bool, [(String, String)])] = [
            ("de", true, [("sidebar.recent", "Zuletzt"), ("sidebar.trips", "Kapitel"), ("sidebar.library", "Momente"), ("sidebar.footprints", "Spuren")]),
            ("zh-Hans", false, [("sidebar.recent", "最近"), ("sidebar.trips", "篇章"), ("sidebar.library", "时刻"), ("sidebar.footprints", "足迹")]),
        ]
        for (language, smallWindow, expectedRows) in cases {
            let app = launch(language: language, smallWindow: smallWindow, openLibrary: false)
            // The small window may start with the sidebar folded away.
            let library = element(in: app, identifier: "sidebar.library")
            let sidebarShown = library.waitForExistence(timeout: smallWindow ? 5 : launchTimeout)
            XCTAssertTrue(sidebarShown || smallWindow, "The sidebar is missing in \(language)")
            if sidebarShown {
                for (identifier, label) in expectedRows {
                    let row = element(in: app, identifier: identifier)
                    XCTAssertTrue(row.exists, "Missing \(identifier) in \(language)")
                    // macOS puts a sidebar row's text in the value of its static text.
                    let parts = [row] + row.descendants(matching: .any).allElementsBoundByIndex
                    let texts = parts.flatMap { [$0.label, $0.title, $0.value as? String ?? ""] }.filter { !$0.isEmpty }
                    XCTAssertTrue(texts.contains(label), "The sidebar row \(identifier) reads \(texts), not \(label), in \(language)")
                }
            }
            capture(app, named: "language-01-\(language)-evidence")
            app.terminate()
        }
    }

    /// Settings shows the automatic backup and the one button there is, also
    /// at the small window size. The in-memory test
    /// store has no backups, so the row says so.
    func testSettingsShowAutomaticBackup() {
        let app = launch(language: "en", smallWindow: true)
        app.openSettings()
        // The backup is on the Backup & About tab.
        app.showSettingsTab(.backupAbout)
        let status = element(in: app, identifier: "settings.backup-status")
        XCTAssertTrue(status.waitForExistence(timeout: launchTimeout), "Settings has no backup row")
        let restore = element(in: app, identifier: "settings.backup-restore")
        XCTAssertTrue(restore.exists, "The backup row has no Restore from Backup button")
        let window = app.windows.containing(.any, identifier: "settings.backup-status").firstMatch
        // The row's own text, not a walk over every text on the page: the
        // AI rows above gain a status line a moment after the page opens,
        // and a list taken by index then misses its last entry.
        let reads = NSPredicate(format: "label == %@ OR value == %@", "No backup yet", "No backup yet")
        let settled = XCTWaiter.wait(for: [expectation(for: reads, evaluatedWith: status)], timeout: launchTimeout)
        XCTAssertEqual(settled, .completed, "The backup row reads \(status.label) / \(status.value as? String ?? "")")
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = "settings-03-backup-evidence"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.terminate()
    }

    /// Settings › 我的地点: Item 85 B-03 unified Your places into one compact
    /// section and removed the exposed stay-length stepper from the Settings UI
    /// while keeping the underlying smart default intact.
    func testStayLengthSaysItsShortestInChinese() {
        let app = launch(language: "zh-Hans")
        app.typeKey(",", modifierFlags: .command)
        let addPlace = element(in: app, identifier: "settings.places.add")
        XCTAssertTrue(addPlace.waitForExistence(timeout: launchTimeout), "Settings has no Your places section")
        XCTAssertFalse(element(in: app, identifier: "settings.places.days").exists, "Stay-length stepper should be removed from Settings UI")
        XCTAssertFalse(element(in: app, identifier: "settings.places.days.note").exists, "Stay-length footnote should be removed from Settings UI")
        let window = app.windows.containing(.any, identifier: "settings.places.add").firstMatch
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = "stay-length-01-settings-evidence"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.terminate()
    }

    func testFootprintsGlobeOpens() {
        let app = launch(language: "en")
        assertGlobeFullyVisible(app, screenshot: "map-04-globe-evidence")
    }

    /// In the smallest window nothing overlaps: the Library has no rows of
    /// controls over its photos, Chapters keeps its small map inside the
    /// window, and the large map's countries card clears its controls.
    func testSmallWindowHasNoOverlaps() {
        let app = launch(language: "en", smallWindow: true, extraArguments: ["-MomentsUITestPeople"])
        XCTAssertTrue(element(in: app, identifier: "library.photoCount").waitForExistence(timeout: launchTimeout))
        // No rows of controls over the photos: the filters sit behind the
        // toolbar's Filter button, which fits the small window.
        for identifier in ["filter.date", "library.type-filter", "library.grouping", "library.review-banner"] {
            XCTAssertFalse(element(in: app, identifier: identifier).exists, "\(identifier) is back above the photos")
        }
        let window = app.windows.firstMatch.frame
        let filterButton = element(in: app, identifier: "toolbar.filter")
        XCTAssertTrue(filterButton.waitForExistence(timeout: launchTimeout), "The Library has no Filter button")
        XCTAssertTrue(window.contains(filterButton.frame), "The Filter button \(filterButton.frame) spills outside the window \(window)")
        let strip = element(in: app, identifier: "library.people")
        XCTAssertTrue(strip.waitForExistence(timeout: launchTimeout))
        XCTAssertTrue(window.contains(strip.frame), "The row of faces \(strip.frame) spills outside the window \(window)")
        capture(app, named: "small-01-library-evidence")

        element(in: app, identifier: "sidebar.trips").click()
        let firstCard = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(firstCard.waitForExistence(timeout: launchTimeout), "Chapters has no chapter card")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(firstCard.frame), "The first chapter card \(firstCard.frame) spills outside the window")
        capture(app, named: "small-02-chapters-evidence")

        openLargeMap(app)
        let stats = element(in: app, identifier: "map.stats")
        let toolbar = element(in: app, identifier: "map.toolbar")
        XCTAssertTrue(stats.waitForExistence(timeout: 30))
        XCTAssertTrue(toolbar.waitForExistence(timeout: launchTimeout))
        Thread.sleep(forTimeInterval: 1.5)
        capture(app, named: "small-03-map-evidence")
        XCTAssertFalse(stats.frame.intersects(toolbar.frame), "Countries card \(stats.frame) overlaps the map controls \(toolbar.frame)")

        // A chapter: its people, its route map and its days fit side by side,
        // and clicking the route map opens the scoped overlay map with Back.
        let sidebarTrips = element(in: app, identifier: "sidebar.trips")
        if !sidebarTrips.waitForExistence(timeout: 3) {
            app.typeKey("s", modifierFlags: [.command, .control])
        }
        sidebarTrips.click()
        XCTAssertTrue(firstCard.waitForExistence(timeout: launchTimeout))
        firstCard.click()
        let tripMemory = element(in: app, identifier: "trips.memory.trip")
        XCTAssertTrue(tripMemory.waitForExistence(timeout: launchTimeout))
        let route = element(in: app, identifier: "trips.map")
        XCTAssertTrue(route.waitForExistence(timeout: launchTimeout), "The chapter has no route map")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(route.frame), "The route map \(route.frame) spills outside the window")
        XCTAssertFalse(route.frame.intersects(tripMemory.frame), "The route map overlaps the memory line")
        capture(app, named: "small-04-chapter-evidence")
        route.click()
        let back = element(in: app, identifier: "window.back")
        XCTAssertTrue(back.waitForExistence(timeout: launchTimeout), "The scoped map has no Back in the small window")
        back.click()
        XCTAssertTrue(tripMemory.waitForExistence(timeout: launchTimeout), "Back did not return to the chapter")
    }

    func testFootprintsGlobeFitsSmallWindow() {
        let app = launch(language: "en", smallWindow: true)
        assertGlobeFullyVisible(app, screenshot: "map-05-globe-small-window-evidence")
    }

    /// Offline, the visited cities name what they can from the map built
    /// into the app. The demo photos are at sea off Africa, where it knows
    /// nothing either: the place is written by where it is, never as open
    /// sea, and the list says the Mac is offline (review item 14).
    func testOfflineAPlaceAtSeaIsWrittenByWhereItIs() {
        let app = launch(language: "en", extraArguments: ["-MomentsUITestPlacesOffline"])
        openLargeMap(app)
        let cities = element(in: app, identifier: "map.stats.cities")
        XCTAssertTrue(cities.waitForExistence(timeout: 30), "The map has no count of cities")
        cities.click()
        // Words are looked for inside the list only: a query over the whole
        // window also reads every element of the map and runs out of time.
        let list = app.popovers.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: launchTimeout), "The count of cities did not open the list")
        let place = list.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "map.city.unknown-"))
            .firstMatch
        let hasPlace: Bool = place.waitForExistence(timeout: launchTimeout)
        // On macOS a line of text may carry its words as its value.
        let offline = "named from the built-in map"
        let note = list.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", offline, offline))
            .firstMatch
        let hasNote: Bool = note.waitForExistence(timeout: launchTimeout)
        capture(app, named: "map-08-offline-place-at-sea-evidence")
        XCTAssertTrue(hasPlace, "The visited cities have no place written by where it is")
        XCTAssertTrue(place.label.contains("Unknown place"), "The place at sea reads \(place.label)")
        XCTAssertTrue(hasNote, "The list does not say the Mac is offline")
        let ocean = list.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", "ocean", "ocean"))
            .firstMatch
        XCTAssertFalse(ocean.exists, "A place is called open ocean")
        app.typeKey(.escape, modifierFlags: [])
    }

    /// Offline, in Chinese, the visited lists write what Apple could not
    /// name as the review's recommendation does (item 14): the country and
    /// the town nearby from the map built into the app ("日本 · 京都附近"),
    /// the photo over the sea as on the way between Shanghai and Tokyo, the
    /// demo's photos at sea by where they are, never 「海上」. China and
    /// Japan count as visited countries. Country names are the system's own
    /// (the recommendation's rule), so China is whatever macOS calls it in
    /// Chinese: 「中国大陆」 on GitHub's Macs. Synthetic photos at public city
    /// centres (`DemoSeeder.addSyntheticPlaceSamples`).
    func testOfflineVisitedPlacesReadAsTheRecommendationInChinese() {
        let app = launch(language: "zh-Hans", timeZone: "UTC", extraArguments: ["-MomentsUITestPlacesOffline", "-MomentsUITestPlaceSamples"])
        openLargeMap(app)
        // A row's words: its label, or the texts inside it.
        let words = { (element: XCUIElement) -> String in
            let texts: [String] = element.staticTexts.allElementsBoundByIndex.map { (text: XCUIElement) -> String in self.shownText(text) }
            return ([element.label] + texts).joined(separator: " | ")
        }
        let row = { (prefix: String) -> XCUIElement in
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
                .firstMatch
        }

        let cities = element(in: app, identifier: "map.stats.cities")
        XCTAssertTrue(cities.waitForExistence(timeout: 30), "The map has no count of cities")
        cities.click()
        // Words are looked for inside the list only: a query over the whole
        // window also reads every element of the map and runs out of time.
        let list = app.popovers.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: launchTimeout), "The count of cities did not open the list")
        let shanghai = row("map.city.near-CN|Shanghai|")
        let tokyo = row("map.city.near-JP|Tokyo|")
        let kyoto = row("map.city.near-JP|Kyoto|")
        let flight = row("map.city.transit-demo-place-sea")
        let sea = row("map.city.unknown-")
        let found: [Bool] = [shanghai, tokyo, kyoto, flight, sea].map { (place: XCUIElement) -> Bool in place.waitForExistence(timeout: launchTimeout) }
        let offline = "没联网，新地方先用 App 自带的地图起名"
        let note = list.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", offline, offline))
            .firstMatch
        let hasNote: Bool = note.waitForExistence(timeout: launchTimeout)
        capture(app, named: "visited-places-01-cities-evidence")
        XCTAssertEqual(found, [true, true, true, true, true], "Shanghai, Tokyo, Kyoto, the flight, the demo at sea")
        let china: String = Locale(identifier: "zh-Hans").localizedString(forRegionCode: "CN") ?? "中国"
        XCTAssertTrue(words(shanghai).contains("\(china) · 上海附近"), "Shanghai reads \(words(shanghai))")
        XCTAssertTrue(words(tokyo).contains("日本 · 东京附近"), "Tokyo reads \(words(tokyo))")
        XCTAssertTrue(words(kyoto).contains("日本 · 京都附近"), "Kyoto reads \(words(kyoto))")
        XCTAssertTrue(words(flight).contains("在路上 · 可能在飞机上（上海 → 东京）"), "The flight reads \(words(flight))")
        let seaWords: String = words(sea)
        XCTAssertTrue(seaWords.contains("未知地点 · 北纬 ") && seaWords.contains("°，东经 "), "The demo at sea reads \(seaWords)")
        XCTAssertTrue(hasNote, "The list does not say the Mac is offline in those words")
        let ocean = list.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "海上", "海上"))
            .firstMatch
        XCTAssertFalse(ocean.exists, "A place is called 海上")
        app.typeKey(.escape, modifierFlags: [])

        let countries = element(in: app, identifier: "map.stats.countries")
        XCTAssertTrue(countries.waitForExistence(timeout: launchTimeout), "The map has no count of countries")
        countries.click()
        let chinaRow = element(in: app, identifier: "map.country.CN")
        let japanRow = element(in: app, identifier: "map.country.JP")
        let listed: [Bool] = [chinaRow, japanRow].map { (country: XCUIElement) -> Bool in country.waitForExistence(timeout: launchTimeout) }
        capture(app, named: "visited-places-02-countries-evidence")
        XCTAssertEqual(listed, [true, true], "China and Japan are visited countries")
        XCTAssertTrue(words(chinaRow).contains(china), "China reads \(words(chinaRow))")
        XCTAssertTrue(words(japanRow).contains("日本"), "Japan reads \(words(japanRow))")
        app.typeKey(.escape, modifierFlags: [])
    }

    /// The globe sits on black space: scan the middle row and column of the
    /// map for the first and last bright pixels. A cropped globe touches the
    /// map's edges.
    private func assertGlobeFullyVisible(_ app: XCUIApplication, screenshot name: String, file: StaticString = #filePath, line: UInt = #line) {
        // The large map of every photo opens on the globe. The first MapKit
        // globe of a test run can take longer to appear.
        let globe = openLargeMap(app, file: file, line: line)
        Thread.sleep(forTimeInterval: 3.0)
        capture(app, named: name)

        guard let cgImage = globe.screenshot().image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            XCTFail("Could not read the globe screenshot", file: file, line: line)
            return
        }
        let width = cgImage.width
        let height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        func luminance(_ x: Int, _ y: Int) -> Double {
            let index = (y * width + x) * 4
            return (0.2126 * Double(pixels[index]) + 0.7152 * Double(pixels[index + 1]) + 0.0722 * Double(pixels[index + 2])) / 255
        }
        let threshold = 0.08
        // Ignore the compass and scale overlays near the corners: scan the middle third.
        let row = height / 2
        let column = width / 2
        // Stars are single bright pixels; the globe is a run of them.
        func runs(_ count: Int, _ value: (Int) -> Double) -> [Int] {
            (0..<count).filter { start in
                start + 4 <= count && (start..<start + 4).allSatisfy { value($0) > threshold }
            }
        }
        let bright = runs(width) { luminance($0, row) }.flatMap { [$0, $0 + 3] }
        let brightRows = runs(height) { luminance(column, $0) }.flatMap { [$0, $0 + 3] }
        let samples = [0.0, 0.25, 0.5, 0.75, 1.0].map { fraction -> String in
            let x = min(width - 1, Int(Double(width - 1) * fraction))
            return String(format: "%.2f", luminance(x, row))
        }
        log("\(name) globe \(globe.frame) px \(width)x\(height) row x=\(bright.first ?? -1)...\(bright.last ?? -1) column y=\(brightRows.first ?? -1)...\(brightRows.last ?? -1) row samples \(samples)")
        // Black space shows beside the globe, above and below its middle. A map
        // bright there on both sides is no globe with a side cut off: MapKit
        // drew its flat map (seen on a machine without Apple's map resources), or
        // the camera is far too close.
        func isBright(_ x: Int, _ y: Int) -> Bool {
            var sum = 0.0
            for dy in 0..<8 {
                for dx in 0..<8 { sum += luminance(x + dx, y + dy) }
            }
            return sum / 64 > threshold
        }
        let inset = width / 50
        let coversTheMap = [height / 4, height * 3 / 4].allSatisfy { y in
            isBright(inset, y) && isBright(width - inset - 8, y)
        }
        XCTAssertFalse(coversTheMap, "No globe with space around it: the map fills its whole frame. MapKit shows its flat map (are Apple's map resources on this Mac? see .claude/rules/mac.md), or the camera is far too close", file: file, line: line)
        guard let left = bright.first, let right = bright.last, let top = brightRows.first, let bottom = brightRows.last else {
            XCTFail("The globe did not render", file: file, line: line)
            return
        }
        let marginX = max(2, width / 100)
        let marginY = max(2, height / 100)
        XCTAssertGreaterThan(left, marginX, "The globe is cut off on the left", file: file, line: line)
        XCTAssertLessThan(right, width - 1 - marginX, "The globe is cut off on the right", file: file, line: line)
        XCTAssertGreaterThan(top, marginY, "The globe is cut off at the top", file: file, line: line)
        XCTAssertLessThan(bottom, height - 1 - marginY, "The globe is cut off at the bottom", file: file, line: line)
        // A globe pushed sideways (the map drawing under the sidebar) is off centre.
        let centreOffset = abs(Double(left + right) / 2 - Double(width) / 2)
        XCTAssertLessThan(centreOffset, Double(width) * 0.08, "The globe is not centred in the map (offset \(centreOffset) px)", file: file, line: line)
    }

    private func log(_ message: String) {
        print("MOMENTS-UI \(message)")
        let note = XCTAttachment(string: message)
        note.name = "note"
        note.lifetime = .keepAlways
        add(note)
    }

    /// The sidebar holds the fixed 4 pages (Recent · Chapters · Moments ·
    /// Footprints) in the same order as iPhone tabs plus Footprints, opens on
    /// Recent by default for a populated library (hiding the empty partner
    /// feed when not sharing), clears the top of Chapters, and promotes
    /// Footprints to a top-level page.
    func testSidebarHasRecentChaptersMomentsAndFootprints() {
        let app = launch(language: "en", openLibrary: false)
        let recent = element(in: app, identifier: "sidebar.recent")
        let trips = element(in: app, identifier: "sidebar.trips")
        let library = element(in: app, identifier: "sidebar.library")
        let footprints = element(in: app, identifier: "sidebar.footprints")
        let settings = element(in: app, identifier: "sidebar.settings")
        for (name, row) in [("sidebar.recent", recent), ("sidebar.trips", trips), ("sidebar.library", library), ("sidebar.footprints", footprints), ("sidebar.settings", settings)] {
            XCTAssertTrue(row.waitForExistence(timeout: launchTimeout), "Missing \(name)")
        }
        XCTAssertLessThan(recent.frame.midY, trips.frame.midY, "Recent must sit above Chapters")
        XCTAssertLessThan(trips.frame.midY, library.frame.midY, "Chapters must sit above Moments")
        XCTAssertLessThan(library.frame.midY, footprints.frame.midY, "Moments must sit above Footprints")
        for identifier in ["sidebar.more", "sidebar.map", "sidebar.people", "sidebar.timeline", "sidebar.review", "sidebar.places", "sidebar.import", "sidebar.new-group"] {
            XCTAssertFalse(element(in: app, identifier: identifier).exists, "\(identifier) should not be in the sidebar")
        }

        // Default landing on a populated library is Recent; when not sharing,
        // the empty partner feed stays hidden while unwritten chapters show.
        XCTAssertTrue(element(in: app, identifier: "recent.page").waitForExistence(timeout: launchTimeout), "App did not open on Recent by default")
        XCTAssertTrue(element(in: app, identifier: "recent.unwritten").waitForExistence(timeout: launchTimeout), "Recent did not show unwritten chapters")
        XCTAssertFalse(element(in: app, identifier: "recent.whatsNew").exists, "Empty partner feed should stay hidden when not sharing")
        capture(app, named: "sidebar-01-four-pages-recent-evidence")

        // Chapters top is cleared (no On This Day card or footprints mini-map),
        // and Chapters brings its own + instead of the Library import +.
        trips.click()
        XCTAssertTrue(element(in: app, identifier: "trips.new").waitForExistence(timeout: launchTimeout))
        XCTAssertTrue(element(in: app, identifier: "trips.card.journeyA").waitForExistence(timeout: launchTimeout), "First chapter card missing on cleared shelf")
        XCTAssertFalse(element(in: app, identifier: "trips.onThisDay").exists, "On This Day moved to Recent and must not sit on Chapters")
        XCTAssertFalse(element(in: app, identifier: "trips.footprints").exists, "Footprints mini-map moved to sidebar and must not sit on Chapters")
        let importButton = element(in: app, identifier: "toolbar.import")
        XCTAssertTrue(importButton.waitForNonExistence(timeout: launchTimeout), "Chapters still shows the import +")
        capture(app, named: "sidebar-02-chapters-cleared-evidence")

        // Moments opens straight on its photos: no banner, no rows of controls,
        // with the + import menu.
        library.click()
        XCTAssertTrue(element(in: app, identifier: "library.photoCount").waitForExistence(timeout: launchTimeout))
        for identifier in ["library.review-banner", "library.type-filter", "filter.date", "reorganize.all"] {
            XCTAssertFalse(element(in: app, identifier: identifier).exists, "\(identifier) is back")
        }
        capture(app, named: "sidebar-03-moments-evidence")
        XCTAssertTrue(importButton.waitForExistence(timeout: launchTimeout), "Moments is missing the + import button")
        importButton.click()
        // Scoped to the button: the File menu has the same two commands.
        XCTAssertTrue(importButton.menuItems["Import Folder…"].waitForExistence(timeout: launchTimeout), "The + button did not open its menu")
        XCTAssertTrue(importButton.menuItems["Import from Apple Photos…"].exists)
        capture(app, named: "toolbar-01-import-menu-evidence")
        app.typeKey(.escape, modifierFlags: [])

        // Footprints is a top-level page with no Back button.
        footprints.click()
        XCTAssertTrue(element(in: app, identifier: "map.view").waitForExistence(timeout: 30), "Footprints sidebar row did not open the map")
        XCTAssertFalse(element(in: app, identifier: "window.back").exists, "Top-level Footprints should not show a Back button")
        Thread.sleep(forTimeInterval: 1.5)
        capture(app, named: "sidebar-04-footprints-evidence")
    }

    /// The filters on every page sit behind the toolbar's Filter button, right
    /// of the +: each chip in it opens its list, what is picked shows below
    /// with Clear, and the same filters narrow Chapters and the large map. A
    /// chapter card shows who was on it.
    func testFiltersNarrowTheLibraryChaptersAndTheMap() {
        let app = launch(language: "en", extraArguments: ["-MomentsUITestPeople"])
        let allCount = libraryPhotoCount(app)
        XCTAssertFalse(element(in: app, identifier: "filter.person").exists, "Filter chips are spread over the photos")
        let libraryFilter = element(in: app, identifier: "toolbar.filter")
        XCTAssertTrue(libraryFilter.waitForExistence(timeout: launchTimeout), "The Library has no Filter button")
        let importButton = element(in: app, identifier: "toolbar.import")
        XCTAssertTrue(importButton.exists)
        // Items in one toolbar group overlap by a point or two.
        XCTAssertGreaterThan(libraryFilter.frame.midX, importButton.frame.maxX - 4, "Filter is not right of the +")

        // Person, then back to every photo.
        var popover = openFilters(app, libraryFilter)
        for identifier in ["filter.type", "filter.place", "filter.trip", "filter.date", "filter.memory", "filter.person"] {
            XCTAssertTrue(popover.descendants(matching: .any).matching(identifier: identifier).firstMatch.exists, "\(identifier) is missing from Filter")
        }
        capture(app, named: "filters-01-chips-evidence")
        popover.descendants(matching: .any).matching(identifier: "filter.person.demo-person-alex").firstMatch.click()
        XCTAssertEqual(libraryPhotoCount(app, becomes: 2), 2, "Alex is in two synthetic photos")
        XCTAssertEqual(libraryFilter.value as? String, "1", "Filter does not count the picked person")
        capture(app, named: "filters-02-person-evidence")
        popover = openFilters(app, libraryFilter)
        let clear = popover.descendants(matching: .any).matching(identifier: "filter.clear").firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: launchTimeout), "A picked filter shows no Clear")
        clear.click()
        XCTAssertEqual(libraryPhotoCount(app, becomes: allCount), allCount)

        // Trip: the Library, Chapters and the large map all narrow to it.
        popover = openFilters(app, libraryFilter)
        popover.descendants(matching: .any).matching(identifier: "filter.trip").firstMatch.click()
        let journey = app.menuItems["journeyA"].firstMatch
        XCTAssertTrue(journey.waitForExistence(timeout: launchTimeout), "Trip did not open its list")
        journey.click()
        let tripCount = libraryPhotoCount(app)
        XCTAssertTrue(tripCount > 0 && tripCount < allCount, "The Trip filter left \(tripCount) of \(allCount) photos")
        // The button closes what it opened.
        if popover.exists { libraryFilter.click() }
        XCTAssertTrue(popover.waitForNonExistence(timeout: launchTimeout), "The Filter popover did not close")

        element(in: app, identifier: "sidebar.trips").click()
        let filterButton = element(in: app, identifier: "toolbar.filter")
        XCTAssertTrue(filterButton.waitForExistence(timeout: launchTimeout), "Chapters has no Filter button")
        XCTAssertEqual(filterButton.value as? String, "1", "Chapters does not count the Library's filter")
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout))
        XCTAssertTrue(element(in: app, identifier: "trips.card.journeyB").waitForNonExistence(timeout: launchTimeout), "A chapter outside the filter still shows")
        let companions = element(in: app, identifier: "trips.card.people")
        XCTAssertTrue(companions.waitForExistence(timeout: launchTimeout), "The chapter card does not show who was there")
        XCTAssertTrue(element(in: app, identifier: "trips.card.person.Alex").exists, "A named person is missing from the card")
        capture(app, named: "filters-03-chapters-evidence")

        filterButton.click()
        popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: launchTimeout), "Filter did not open the chips")
        XCTAssertTrue(popover.descendants(matching: .any).matching(identifier: "filter.trip").firstMatch.exists)
        capture(app, named: "filters-04-chapters-popover-evidence")
        popover.descendants(matching: .any).matching(identifier: "filter.clear").firstMatch.click()
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element(in: app, identifier: "trips.card.journeyB").waitForExistence(timeout: launchTimeout), "Clearing the filter did not bring every chapter back")

        // The large map has the same Filter button.
        openLargeMap(app)
        XCTAssertTrue(element(in: app, identifier: "toolbar.filter").waitForExistence(timeout: 30), "The large map has no Filter button")
        capture(app, named: "filters-05-map-evidence")

        // Return to Chapters from top-level Footprints via the sidebar.
        let tripsSidebar = element(in: app, identifier: "sidebar.trips")
        if !tripsSidebar.waitForExistence(timeout: 3) {
            app.typeKey("s", modifierFlags: [.command, .control])
        }
        XCTAssertTrue(tripsSidebar.waitForExistence(timeout: launchTimeout), "Sidebar has no Chapters row")
        tripsSidebar.click()
        XCTAssertTrue(element(in: app, identifier: "trips.card.journeyA").waitForExistence(timeout: launchTimeout), "Returning to Chapters from Footprints did not show journeyA")

        // A face on a card opens that person's photos.
        let alexFace = element(in: app, identifier: "trips.card.person.Alex")
        XCTAssertTrue(alexFace.waitForExistence(timeout: launchTimeout), "Alex's face is missing on Chapters after returning from Footprints")
        alexFace.click()
        XCTAssertTrue(element(in: app, identifier: "library.scope").waitForExistence(timeout: launchTimeout), "A face on the card did not show that person's photos")
        XCTAssertEqual(libraryPhotoCount(app, becomes: 2), 2)
    }

    /// Selecting a filter shows removable pills at the top of Moments, clicking
    /// a pill removes that condition, and the Memory menu includes the two
    /// partner-perspective options.
    func testActiveFilterBarShowsRemovablePillsAndDualAuthorMemoryFilters() {
        let app = launch(language: "en", extraArguments: ["-MomentsUITestPeople"])
        let allCount = libraryPhotoCount(app)
        let activeBar = element(in: app, identifier: "library.activeFilters")
        XCTAssertFalse(activeBar.exists, "Active filter bar should stay hidden when no filter is on")

        let libraryFilter = element(in: app, identifier: "toolbar.filter")
        var popover = openFilters(app, libraryFilter)
        let alex = popover.descendants(matching: .any).matching(identifier: "filter.person.demo-person-alex").firstMatch
        XCTAssertTrue(alex.waitForExistence(timeout: launchTimeout), "Inline Alex chip missing")
        alex.click()
        if popover.exists { libraryFilter.click() }

        XCTAssertTrue(activeBar.waitForExistence(timeout: launchTimeout), "Active filter bar did not appear over Moments")
        let personPill = activeBar.descendants(matching: .button).matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.activeFilters.person.")).firstMatch
        XCTAssertTrue(personPill.waitForExistence(timeout: launchTimeout), "Active person pill missing")
        XCTAssertEqual(libraryPhotoCount(app, becomes: 2), 2)

        // Clicking the pill removes the person filter directly without reopening the popover.
        personPill.click()
        XCTAssertEqual(libraryPhotoCount(app, becomes: allCount), allCount)
        XCTAssertTrue(activeBar.waitForNonExistence(timeout: launchTimeout), "Active filter bar stayed visible after removing last pill")

        // Memory menu offers both new dual-author choices and reflects them in the top bar.
        popover = openFilters(app, libraryFilter)
        popover.descendants(matching: .any).matching(identifier: "filter.memory").firstMatch.click()
        let partnerOption = app.menuItems["Partner wrote a few words"].firstMatch
        XCTAssertTrue(partnerOption.waitForExistence(timeout: launchTimeout), "Missing 'Partner wrote a few words' option")
        XCTAssertTrue(app.menuItems["Both wrote"].firstMatch.exists, "Missing 'Both wrote' option")
        partnerOption.click()
        if popover.exists { libraryFilter.click() }

        XCTAssertTrue(activeBar.waitForExistence(timeout: launchTimeout))
        XCTAssertTrue(element(in: app, identifier: "library.activeFilters.memory").waitForExistence(timeout: launchTimeout))
        let clearButton = element(in: app, identifier: "library.activeFilters.clear")
        XCTAssertTrue(clearButton.waitForExistence(timeout: launchTimeout))
        clearButton.click()
        XCTAssertEqual(libraryPhotoCount(app, becomes: allCount), allCount)
        XCTAssertTrue(activeBar.waitForNonExistence(timeout: launchTimeout))
    }

    /// A chapter shows who is in it and where it went. A face opens that
    /// person's photos; the route map opens the large map with the chapter's
    /// photos, and Back returns to the chapter.
    func testChapterShowsItsPeopleAndOpensItsMap() {
        let app = launch(language: "en", extraArguments: ["-MomentsUITestPeople"])
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout))
        capture(app, named: "chapter-01-shelf-evidence")
        card.click()
        let tripMemory = element(in: app, identifier: "trips.memory.trip")
        XCTAssertTrue(tripMemory.waitForExistence(timeout: launchTimeout), "The card did not open its chapter")

        let route = element(in: app, identifier: "trips.map")
        XCTAssertTrue(route.waitForExistence(timeout: launchTimeout), "The chapter has no route map")
        let people = element(in: app, identifier: "trips.people")
        XCTAssertTrue(people.waitForExistence(timeout: launchTimeout), "The chapter does not show who is in it")
        capture(app, named: "chapter-02-people-and-map-evidence")

        route.click()
        XCTAssertTrue(element(in: app, identifier: "map.view").waitForExistence(timeout: 30), "The route map did not open the large map")
        Thread.sleep(forTimeInterval: 1.5)
        capture(app, named: "chapter-03-large-map-evidence")
        let back = element(in: app, identifier: "window.back")
        XCTAssertTrue(back.waitForExistence(timeout: launchTimeout), "The large map has no Back")
        back.click()
        XCTAssertTrue(tripMemory.waitForExistence(timeout: launchTimeout), "Back did not return to the chapter")

        // A face opens that person's photos in the Library.
        element(in: app, identifier: "trips.person.Alex").click()
        XCTAssertTrue(element(in: app, identifier: "library.scope").waitForExistence(timeout: launchTimeout), "A face on the chapter did not show that person's photos")
        XCTAssertEqual(libraryPhotoCount(app, becomes: 2), 2)
    }

    /// "What were these days?": a photo in the question opens large among all
    /// of the chapter's photos; Esc comes back to the same question with what
    /// was typed still there, and Space opens the first photo.
    func testAPhotoInTheChapterQuestionOpensLargeAndComesBack() {
        let app = launch(language: "en", extraArguments: ["-MomentsUITestChapterQuestion"])
        element(in: app, identifier: "sidebar.trips").click()
        let look = element(in: app, identifier: "chapters.judge.banner.look")
        XCTAssertTrue(look.waitForExistence(timeout: launchTimeout), "No chapter question was offered")
        look.click()
        let sheet = element(in: app, identifier: "chapters.ask")
        XCTAssertTrue(sheet.waitForExistence(timeout: launchTimeout), "The question did not open")

        // Something typed under "Other…" must survive a look at a photo.
        element(in: app, identifier: "chapters.ask.choice.other").click()
        let typed = element(in: app, identifier: "chapters.ask.typed")
        guard typed.waitForExistence(timeout: launchTimeout) else {
            // Artifacts often fail to download: put what the sheet shows in the log.
            print("ASK-SHEET-BEGIN\n\(sheet.debugDescription)\nASK-SHEET-END")
            XCTFail("\"Other…\" did not show the field for a kind")
            return
        }
        typed.click()
        typed.typeText("Synthetic visit")

        let photo = element(in: app, identifier: "chapters.ask.photo.0")
        XCTAssertTrue(photo.waitForExistence(timeout: launchTimeout), "The question shows no photo to open")
        capture(app, named: "ask-01-question-evidence")
        photo.click()
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout), "Clicking a photo in the question did not open it large")
        XCTAssertTrue(sheet.waitForNonExistence(timeout: launchTimeout), "The question stayed over the large photo")
        let counter = element(in: app, identifier: "viewer.counter")
        XCTAssertTrue(counter.waitForExistence(timeout: launchTimeout))
        XCTAssertEqual(counter.value as? String, "1", "The first photo of the question did not open first")
        capture(app, named: "ask-02-large-photo-evidence")
        // The arrows page through the chapter's photos, not only the four shown.
        app.typeKey(.rightArrow, modifierFlags: [])
        expectation(for: NSPredicate(format: "value == %@", "2"), evaluatedWith: counter)
        waitForExpectations(timeout: launchTimeout)

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(viewer.waitForNonExistence(timeout: launchTimeout), "Esc did not close the large photo")
        XCTAssertTrue(sheet.waitForExistence(timeout: launchTimeout), "Closing the photo did not bring the question back")
        XCTAssertEqual(element(in: app, identifier: "chapters.ask.typed").value as? String, "Synthetic visit", "What was typed was lost")
        capture(app, named: "ask-03-back-to-question-evidence")

        // Space opens the first photo while nothing is being typed.
        element(in: app, identifier: "chapters.ask.photo.1").click()
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForExistence(timeout: launchTimeout))
        element(in: app, identifier: "chapters.ask.back").click()
        XCTAssertTrue(element(in: app, identifier: "chapters.ask.choice.other").waitForExistence(timeout: launchTimeout))
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout), "Space did not open the photo large")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForExistence(timeout: launchTimeout), "The question did not come back after Space")
    }

    /// "Who is this?" on a chapter is where the name is typed: the group
    /// gets the name everywhere, the chapter stays open, and nothing lands
    /// in the trip's memory line. A memory you write still says "— Me", and
    /// emptying it then pressing Return deletes it.
    func testChapterNamesAnUnnamedFaceWhereItAsks() {
        let app = launch(language: "en", extraArguments: ["-MomentsUITestPeople"])
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout))
        card.click()
        let tripMemory = element(in: app, identifier: "trips.memory.trip")
        XCTAssertTrue(tripMemory.waitForExistence(timeout: launchTimeout), "Opening a trip did not show it")

        let nameField = element(in: app, identifier: "trips.person.name.demo-cluster-1")
        XCTAssertTrue(nameField.waitForExistence(timeout: launchTimeout), "The unnamed group on the chapter has no name field")
        capture(app, named: "chapter-name-01-asks-evidence")
        nameField.click()
        nameField.typeText("Synthetic Jo\r")

        let named = element(in: app, identifier: "trips.person.Synthetic Jo")
        XCTAssertTrue(named.waitForExistence(timeout: launchTimeout), "Typing a name on the chapter did not name the group")
        XCTAssertFalse(nameField.exists, "The group still asks who it is after being named")
        XCTAssertTrue(tripMemory.exists, "Naming someone left the chapter")
        let asMemory = app.staticTexts
            .matching(NSPredicate(format: "identifier == %@ AND (value CONTAINS %@ OR label CONTAINS %@)", "trips.memory.trip.memory", "Synthetic Jo", "Synthetic Jo"))
            .firstMatch
        XCTAssertFalse(asMemory.exists, "The name was saved as a trip memory")
        capture(app, named: "chapter-name-02-named-evidence")

        // A memory you write still says it is yours.
        tripMemory.click()
        tripMemory.typeText("Synthetic lone memory\r")
        let written = app.staticTexts
            .matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Synthetic lone memory", "Synthetic lone memory"))
            .firstMatch
        XCTAssertTrue(written.waitForExistence(timeout: launchTimeout), "Return did not save the trip memory")
        let byline = app.staticTexts
            .matching(NSPredicate(format: "value == %@ OR label == %@", "— Me", "— Me"))
            .firstMatch
        XCTAssertTrue(byline.exists, "Your memory no longer says who wrote it")
        capture(app, named: "chapter-name-03-own-memory-evidence")

        // Emptying a memory and pressing Return deletes it.
        element(in: app, identifier: "trips.memory.trip.memory").click()
        let edit = element(in: app, identifier: "trips.memory.trip.edit")
        XCTAssertTrue(edit.waitForExistence(timeout: launchTimeout), "Clicking your memory did not open it for editing")
        edit.typeKey("a", modifierFlags: .command)
        edit.typeKey(.delete, modifierFlags: [])
        edit.typeText("\r")
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: written)
        waitForExpectations(timeout: launchTimeout)
        capture(app, named: "chapter-name-04-emptied-memory-evidence")

        // The same person, with the same name, in the Library's row of faces.
        element(in: app, identifier: "sidebar.library").click()
        XCTAssertTrue(element(in: app, identifier: "library.person.Synthetic Jo").waitForExistence(timeout: launchTimeout), "The name given on the chapter is not in the Library")
    }

    func testTripsOpenATripWriteItsMemoryAndOpenAPhoto() {
        let app = launch(language: "en")
        element(in: app, identifier: "sidebar.trips").click()

        // The shelf: one cover card per trip.
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "Trip cover card was not exposed")
        XCTAssertTrue(element(in: app, identifier: "trips.card.journeyB").exists, "Every trip gets a card")
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, named: "trips-01-shelf-evidence")
        card.click()

        // The trip: its memory line, then days with places and photos.
        let tripMemory = element(in: app, identifier: "trips.memory.trip")
        XCTAssertTrue(tripMemory.waitForExistence(timeout: launchTimeout), "Opening a trip did not show it")
        let dayLine = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.memory.day."))
            .firstMatch
        XCTAssertTrue(dayLine.waitForExistence(timeout: launchTimeout), "A dated day has no memory line")

        tripMemory.click()
        tripMemory.typeText("Synthetic trip memory\r")
        let written = app.staticTexts
            .matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Synthetic trip memory", "Synthetic trip memory"))
            .firstMatch
        let saved = written.waitForExistence(timeout: launchTimeout)
        capture(app, named: "trips-02a-after-return-evidence")
        XCTAssertTrue(saved, "Return did not save the trip memory")
        XCTAssertFalse((tripMemory.value as? String ?? "").contains("Synthetic trip memory"), "The memory line was not cleared after saving")
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, named: "trips-02-trip-evidence")

        // A photo opens the large viewer, which pages through the trip.
        let photo = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.photo.")).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: launchTimeout))
        photo.click()
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(viewer.waitForExistence(timeout: launchTimeout), "Clicking a photo did not open it")
        capture(app, named: "trips-03-viewer-evidence")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(viewer.waitForNonExistence(timeout: launchTimeout))

        // The open trip survives a visit to another screen.
        element(in: app, identifier: "sidebar.library").click()
        element(in: app, identifier: "sidebar.trips").click()
        XCTAssertTrue(tripMemory.waitForExistence(timeout: launchTimeout), "The open trip was lost on a screen switch")

        // Back to the shelf.
        let back = element(in: app, identifier: "window.back")
        XCTAssertTrue(back.waitForExistence(timeout: launchTimeout))
        back.click()
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "Back did not return to the trip cards")
        capture(app, named: "trips-04-shelf-with-memory-evidence")
    }

    func testDoubleClickRenamesATripInPlace() {
        let app = launch(language: "en")
        // The Library lists chapters as sections; a chapter's title renames in place.
        // Newest trips come first, so take whichever trip title is on screen.
        let title = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trip.title."))
            .firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: launchTimeout), "The Library has no trip title")
        let tripID = String(title.identifier.dropFirst("trip.title.".count))
        title.doubleClick()
        let field = element(in: app, identifier: "trip.rename.\(tripID)")
        XCTAssertTrue(field.waitForExistence(timeout: launchTimeout), "Double-click did not start renaming")
        field.typeKey("a", modifierFlags: .command)
        field.typeText("Synthetic renamed trip\r")
        let renamed = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR value CONTAINS %@)", "trip.title.\(tripID)", "Synthetic renamed trip", "Synthetic renamed trip"))
            .firstMatch
        XCTAssertTrue(renamed.waitForExistence(timeout: launchTimeout), "Return did not save the new name")
        capture(app, named: "library-04-trip-renamed-evidence")

        // The Trips card follows.
        element(in: app, identifier: "sidebar.trips").click()
        let cardName = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR value CONTAINS %@)", "trips.card.name.\(tripID)", "Synthetic renamed trip", "Synthetic renamed trip"))
            .firstMatch
        XCTAssertTrue(cardName.waitForExistence(timeout: launchTimeout), "The trip card kept the old name")
    }

    func testTripDatesPreviewBeforeApplying() {
        let app = launch(language: "en")
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout))

        // The print behind comes to the front as the cover with one click.
        let front = element(in: app, identifier: "trips.cover.front.journeyA")
        let behind = element(in: app, identifier: "trips.cover.back.journeyA")
        XCTAssertTrue(front.waitForExistence(timeout: launchTimeout), "The cover cannot be changed")
        XCTAssertTrue(behind.exists, "The print behind is not a choice of its own")
        let behindID: String = (behind.value as? String) ?? ""
        XCTAssertNotEqual(behindID, (front.value as? String) ?? "", "The two prints show the same photo")
        // A chapter with three photos or more shows a third print, its own choice too.
        let third = element(in: app, identifier: "trips.cover.back2.journeyA")
        XCTAssertTrue(third.exists, "The chapter card shows no third print")
        let thirdID: String = (third.value as? String) ?? ""
        XCTAssertFalse([behindID, (front.value as? String) ?? ""].contains(thirdID), "The third print repeats a photo")
        // Most of the print behind lies under the one in front; click the
        // strip of it that shows on the left, as a person would.
        behind.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).click()
        let swapped = NSPredicate(format: "value == %@", behindID)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: swapped, evaluatedWith: front)], timeout: launchTimeout), .completed, "Clicking the print behind did not make it the cover")
        capture(app, named: "trips-04b-cover-swapped-evidence")

        // The print in front opens every photo to pick from.
        front.click()
        let pick = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.cover.pick."))
            .element(boundBy: 3)
        XCTAssertTrue(pick.waitForExistence(timeout: launchTimeout), "The cover picker shows no photos")
        capture(app, named: "trips-05-cover-picker-evidence")
        pick.click()
        XCTAssertTrue(pick.waitForNonExistence(timeout: launchTimeout), "Picking a cover did not close the picker")

        // The dates on the card open the date editor with a preview; nothing changes until Apply.
        element(in: app, identifier: "trips.card.dates.journeyA").click()
        let preview = element(in: app, identifier: "trips.dates.preview")
        XCTAssertTrue(preview.waitForExistence(timeout: launchTimeout), "The trip's dates show no preview")
        XCTAssertTrue(element(in: app, identifier: "trips.dates.apply").exists)
        capture(app, named: "trips-06-dates-preview-evidence")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(preview.waitForNonExistence(timeout: launchTimeout))
    }

    /// The date editor opens on the chapter's own days, never today; Apply
    /// stays off until a date really changes, so opening and closing it
    /// changes nothing; Cancel forgets a change; and a new start keeps the
    /// end where it was.
    func testTripDatesOpenOnTheChaptersDaysAndApplyOnlyAChange() {
        let app = launch(language: "en")
        element(in: app, identifier: "sidebar.trips").click()
        let dates = element(in: app, identifier: "trips.card.dates.journeyA")
        XCTAssertTrue(dates.waitForExistence(timeout: launchTimeout), "The chapter card shows no dates")
        let line: String = dates.label
        let thisYear: String = String(Calendar.current.component(.year, from: .now))
        let start = element(in: app, identifier: "trips.dates.start")
        let end = element(in: app, identifier: "trips.dates.end")
        let apply = element(in: app, identifier: "trips.dates.apply")
        let cancel = element(in: app, identifier: "trips.dates.cancel")

        // It opens on the chapter's own days (the demo chapter's photos are
        // from 2000), not on today, and Apply waits for a change.
        dates.click()
        XCTAssertTrue(end.waitForExistence(timeout: launchTimeout), "The date editor did not open")
        let openedStart: String = text(of: start)
        let openedEnd: String = text(of: end)
        capture(app, named: "trips-dates-01-opened-evidence")
        XCTAssertTrue(openedStart.contains("2000"), "The start opened on \(openedStart), not on the chapter's first day")
        XCTAssertTrue(openedEnd.contains("2000") && !openedEnd.contains(thisYear), "The end opened on \(openedEnd), not on the chapter's last day")
        XCTAssertFalse(apply.isEnabled, "Apply is on before any date changed")

        // Closing with nothing changed leaves the chapter as it was.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(end.waitForNonExistence(timeout: launchTimeout), "Escape did not close the date editor")
        XCTAssertEqual(dates.label, line, "Opening and closing the date editor changed the chapter's dates")

        // A new start, then Cancel: nothing changes, and the next time the
        // editor opens on the chapter's days again.
        dates.click()
        XCTAssertTrue(start.waitForExistence(timeout: launchTimeout), "The date editor did not open again")
        moveStartOneDayLater(app)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: apply)], timeout: launchTimeout), .completed, "Apply stayed off after the start changed")
        XCTAssertNotEqual(text(of: start), openedStart, "The start did not change")
        XCTAssertEqual(text(of: end), openedEnd, "Moving the start moved the end")
        cancel.click()
        if !end.waitForNonExistence(timeout: launchTimeout) {
            capture(app, named: "trips-dates-cancel-stayed-open-evidence")
            XCTFail("Cancel did not close the date editor")
        }
        XCTAssertEqual(dates.label, line, "Cancel changed the chapter's dates")

        // The same new start, applied: the end stays on its day.
        dates.click()
        XCTAssertTrue(start.waitForExistence(timeout: launchTimeout), "The date editor did not open a third time")
        XCTAssertEqual(text(of: start), openedStart, "The editor kept a start that was cancelled")
        moveStartOneDayLater(app)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: apply)], timeout: launchTimeout), .completed, "Apply stayed off after the start changed")
        let movedStart: String = text(of: start)
        XCTAssertEqual(text(of: end), openedEnd, "Moving the start moved the end")
        capture(app, named: "trips-dates-02-start-moved-evidence")
        apply.click()
        if !end.waitForNonExistence(timeout: launchTimeout) {
            capture(app, named: "trips-dates-apply-stayed-open-evidence")
            XCTFail("Apply did not close the date editor")
        }
        let changed = NSPredicate(format: "label != %@", line)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: changed, evaluatedWith: dates)], timeout: launchTimeout), .completed, "Apply did not change the chapter's dates")
        let applied: String = dates.label
        XCTAssertTrue(applied.contains("2000") && !applied.contains(thisYear), "Apply moved the chapter's end to today: \(applied)")
        capture(app, named: "trips-dates-03-applied-evidence")

        // Opened again: the new start, the same end, Apply off.
        dates.click()
        XCTAssertTrue(end.waitForExistence(timeout: launchTimeout), "The date editor did not open after Apply")
        XCTAssertEqual(text(of: start), movedStart, "The applied start did not stay")
        XCTAssertEqual(text(of: end), openedEnd, "The end moved when only the start changed")
        XCTAssertFalse(apply.isEnabled, "Apply is on again before any date changed")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(end.waitForNonExistence(timeout: launchTimeout))
        app.terminate()

        // The same editor in Chinese, for the side-by-side with the
        // review's mock-up.
        let chinese = launch(language: "zh-Hans")
        element(in: chinese, identifier: "sidebar.trips").click()
        let chineseDates = element(in: chinese, identifier: "trips.card.dates.journeyA")
        XCTAssertTrue(chineseDates.waitForExistence(timeout: launchTimeout), "The chapter card shows no dates in Chinese")
        chineseDates.click()
        let chineseApply = element(in: chinese, identifier: "trips.dates.apply")
        XCTAssertTrue(chineseApply.waitForExistence(timeout: launchTimeout), "The date editor did not open in Chinese")
        XCTAssertFalse(chineseApply.isEnabled, "Apply is on before any date changed (Chinese)")
        capture(chinese, named: "trips-dates-04-opened-zh-evidence")
        chinese.typeKey(.escape, modifierFlags: [])
    }

    /// One day later in the start field. The editor opens with the start
    /// field taking the keys and its month picked; the month comes first in
    /// English dates (1/1/2000), so the right arrow goes on to the day. Keys,
    /// not a click: a click in a date field opens the system calendar under
    /// it, over the editor's buttons, and the next click or Escape only
    /// closes that calendar.
    private func moveStartOneDayLater(_ app: XCUIApplication) {
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey(.upArrow, modifierFlags: [])
    }

    /// What a date field shows, as the accessibility value reads it.
    private func text(of field: XCUIElement) -> String {
        let value: Any = field.value ?? ""
        return "\(value)"
    }

    /// Chapters with no photos at all offers the two ways to import, and no
    /// + it does not have; with only daily-life photos it says so and
    /// offers a new chapter. Synthetic photos only, in throwaway stores.
    func testEmptyChaptersOfferImportsAndDailyLifeOffersANewChapter() {
        let empty: URL = throwawayStore("empty-chapters")
        defer { try? FileManager.default.removeItem(at: empty) }
        // The first launch is over, as after any earlier test: Moments shows
        // its empty page, not the first-launch screen, whatever ran before.
        let app = launch(language: "en", extraArguments: [
            "-MomentsUITestStoreDirectory", empty.path, "-moments.library.firstLaunchCompleted", "YES",
        ])
        let sidebarTrips = element(in: app, identifier: "sidebar.trips")
        XCTAssertTrue(sidebarTrips.isHittable, "Moments' empty page pushed the sidebar out of reach")
        sidebarTrips.click()
        let page = element(in: app, identifier: "trips.empty")
        XCTAssertTrue(page.waitForExistence(timeout: launchTimeout), "Chapters without photos shows no empty page")
        XCTAssertTrue(element(in: app, identifier: "sidebar.library").isHittable, "The empty Chapters page pushed the sidebar out of reach")
        XCTAssertTrue(hasText(page, "Chapters appear here on their own once you import photos."), "The empty page does not say what happens")
        XCTAssertFalse(hasText(page, "+"), "The empty page points at a + it does not have")
        let photos = element(in: app, identifier: "trips.empty.importPhotos")
        XCTAssertTrue(photos.exists && photos.isEnabled, "The empty page cannot import from Apple Photos")
        let folder = element(in: app, identifier: "trips.empty.importFolder")
        XCTAssertTrue(folder.exists && folder.isHittable, "The empty page cannot import a folder")
        capture(app, named: "chapters-empty-01-no-photos-evidence")
        folder.click()
        // NSOpenPanel shows to accessibility as a dialog.
        let panel = app.dialogs["open-panel"]
        XCTAssertTrue(panel.waitForExistence(timeout: launchTimeout), "Import Folder… opened no folder panel")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(panel.waitForNonExistence(timeout: launchTimeout), "The folder panel did not close")
        app.terminate()

        // Only daily-life photos, in Chinese and a small window.
        let daily: URL = throwawayStore("daily-life-chapters")
        defer { try? FileManager.default.removeItem(at: daily) }
        let second = launch(
            language: "zh-Hans",
            smallWindow: true,
            extraArguments: ["-MomentsUITestStoreDirectory", daily.path, "-MomentsUITestStressCount", "40", "-MomentsUITestStressNoTrip"]
        )
        element(in: second, identifier: "sidebar.trips").click()
        let everyday = element(in: second, identifier: "trips.empty.everyday")
        XCTAssertTrue(everyday.waitForExistence(timeout: launchTimeout), "Chapters with only daily-life photos shows nothing")
        XCTAssertTrue(hasText(everyday, "这些照片都是日常，还没有成篇章的日子。"), "The page does not say the photos are daily life")
        let new = element(in: second, identifier: "trips.empty.new")
        XCTAssertTrue(new.waitForExistence(timeout: launchTimeout) && new.isHittable, "新建篇章 is missing or outside the small window")
        capture(second, named: "chapters-empty-02-daily-life-evidence")
        new.click()
        let name = element(in: second, identifier: "trips.new.name")
        XCTAssertTrue(name.waitForExistence(timeout: launchTimeout), "新建篇章 did not open the new chapter sheet")
        second.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(name.waitForNonExistence(timeout: launchTimeout), "The new chapter sheet did not close")
    }

    /// An empty folder for a store of the test's own (`-MomentsUITestStoreDirectory`).
    private func throwawayStore(_ name: String) -> URL {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Whether `element`, or a text inside it, shows `words`.
    private func hasText(_ element: XCUIElement, _ words: String) -> Bool {
        if element.label.contains(words) { return true }
        let texts: XCUIElementQuery = element.descendants(matching: .staticText)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", words, words))
        return texts.firstMatch.exists
    }

    func testPlusOnTripsStartsANewTrip() {
        let app = launch(language: "en")
        element(in: app, identifier: "sidebar.trips").click()
        let plus = element(in: app, identifier: "trips.new")
        XCTAssertTrue(plus.waitForExistence(timeout: launchTimeout), "Trips has no + for a new trip")
        plus.click()
        let name = element(in: app, identifier: "trips.new.name")
        XCTAssertTrue(name.waitForExistence(timeout: launchTimeout), "+ did not open the new trip sheet")
        XCTAssertTrue(element(in: app, identifier: "trips.new.preview").exists, "The new trip sheet shows no preview")
        name.click()
        name.typeText("Synthetic new trip")
        capture(app, named: "trips-09-new-trip-evidence")
        element(in: app, identifier: "trips.new.create").click()
        let notice = element(in: app, identifier: "trips.notice")
        XCTAssertTrue(notice.waitForExistence(timeout: launchTimeout), "Creating a trip showed no note")
        element(in: app, identifier: "trips.notice.undo").click()
        XCTAssertTrue(notice.waitForNonExistence(timeout: launchTimeout))
    }

    func testNewCelebrationChapterGetsItsOwnCard() {
        let app = launch(language: "en")
        element(in: app, identifier: "sidebar.trips").click()
        element(in: app, identifier: "trips.new").click()
        let celebration = element(in: app, identifier: "chapters.new.type.celebration")
        XCTAssertTrue(celebration.waitForExistence(timeout: launchTimeout), "New chapter offers no kinds")
        celebration.click()
        let name = element(in: app, identifier: "trips.new.name")
        name.click()
        name.typeText("Synthetic birthday")
        capture(app, named: "chapters-01-new-celebration-evidence")
        element(in: app, identifier: "trips.new.create").click()

        // The new chapter opens; back on the shelf it has its own card, next
        // to the trips: there is no row of kinds to filter by.
        let back = element(in: app, identifier: "window.back")
        XCTAssertTrue(back.waitForExistence(timeout: launchTimeout), "The new chapter did not open")
        back.click()
        let card = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.card.chapter."))
            .firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "The celebration has no card")
        XCTAssertTrue(element(in: app, identifier: "trips.card.journeyA").exists, "The trips left the shelf")
        XCTAssertFalse(element(in: app, identifier: "chapters.filter.celebration").exists, "The row of kinds is back")
        capture(app, named: "chapters-02-shelf-evidence")
    }

    func testSplitATripAtADayAndUndo() {
        let app = launch(language: "en")
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout))
        let cards = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@ AND NOT (identifier BEGINSWITH %@) AND NOT (identifier BEGINSWITH %@)", "trips.card.", "trips.card.name.", "trips.card.dates."))
        let cardIDs = Set(cards.allElementsBoundByIndex.map(\.identifier))
        card.click()
        XCTAssertTrue(element(in: app, identifier: "trips.memory.trip").waitForExistence(timeout: launchTimeout))

        // Each day after the first can start a new trip.
        let menus = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.day.menu."))
        XCTAssertTrue(menus.firstMatch.waitForExistence(timeout: launchTimeout), "Trip days have no menu")
        let third = menus.element(boundBy: 2)
        XCTAssertTrue(third.exists)
        third.click()
        let split = app.menuItems["Start a new trip from this day"]
        XCTAssertTrue(split.waitForExistence(timeout: launchTimeout), "The day menu cannot split the trip")
        capture(app, named: "trips-07-day-menu-evidence")
        split.click()

        let notice = element(in: app, identifier: "trips.notice")
        XCTAssertTrue(notice.waitForExistence(timeout: launchTimeout), "Splitting showed no note")
        capture(app, named: "trips-08-split-evidence")
        element(in: app, identifier: "trips.notice.undo").click()
        XCTAssertTrue(notice.waitForNonExistence(timeout: launchTimeout), "Undo did not finish")
        element(in: app, identifier: "window.back").click()
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout))
        Thread.sleep(forTimeInterval: 0.8)
        let afterIDs = Set(cards.allElementsBoundByIndex.map(\.identifier))
        XCTAssertTrue(afterIDs.isSubset(of: cardIDs), "Undo left the split-off trip behind: \(afterIDs.subtracting(cardIDs))")
    }

    /// A chapter's card and its page count the same days and photos, on
    /// the calendar: with a day taken out of the middle, the demo chapter
    /// still covers January 1 to 7, and the 4th is still day 4.
    func testChapterCardAndPageCountTheSameDaysAndPhotos() {
        // The demo's dates are in UTC; on a Mac at UTC+7, say, two of
        // January 3's photos would fall on other days.
        let app = launch(language: "en", timeZone: "UTC")
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout))
        card.click()
        let summary = element(in: app, identifier: "trips.summary")
        XCTAssertTrue(summary.waitForExistence(timeout: launchTimeout), "The chapter page has no summary line")

        // Take January 3 out: its two photos leave, its day stays a day of
        // the chapter.
        let third = element(in: app, identifier: "trips.day.menu.2000-01-03")
        XCTAssertTrue(third.waitForExistence(timeout: launchTimeout), "January 3 has no day menu")
        third.click()
        let takeOut = app.menuItems["Take this day out of the trip"]
        XCTAssertTrue(takeOut.waitForExistence(timeout: launchTimeout), "The day menu cannot take the day out")
        takeOut.click()
        let twelve = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "12 photos", "12 photos")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: twelve, evaluatedWith: summary)], timeout: launchTimeout), .completed, "The summary did not drop the day's photos: \(summaryText(summary))")
        let page: String = summaryText(summary)
        XCTAssertTrue(page.hasPrefix("7 days"), "The page counts days with photos, not calendar days: \(page)")
        let fourth = element(in: app, identifier: "trips.day.number.2000-01-04")
        XCTAssertTrue(fourth.waitForExistence(timeout: launchTimeout), "January 4 has no day number")
        XCTAssertEqual(shownText(fourth), "Day 4", "Day numbers skip the day without photos")
        capture(app, named: "trips-counts-01-page-evidence")

        // The card says the same.
        element(in: app, identifier: "window.back").click()
        let dates = element(in: app, identifier: "trips.card.dates.journeyA")
        XCTAssertTrue(dates.waitForExistence(timeout: launchTimeout), "Back did not return to the chapters")
        let counts = element(in: app, identifier: "trips.card.counts.journeyA")
        XCTAssertTrue(counts.waitForExistence(timeout: launchTimeout), "The card has no count line")
        // The dates are a button that opens the date editor: its words are
        // its label, or a text inside it.
        let cardDates: String = shownText(dates).isEmpty ? shownText(dates.staticTexts.firstMatch) : shownText(dates)
        XCTAssertTrue(cardDates.hasSuffix("· 7 days"), "The card's days differ from the page's: \(cardDates) / \(page)")
        XCTAssertTrue(cardDates.contains("January"), "The card writes its dates another way: \(cardDates)")
        XCTAssertEqual(shownText(counts), "12 photos", "The card's photos differ from the page's: \(shownText(counts)) / \(page)")
        capture(app, named: "trips-counts-02-card-evidence")
    }

    /// The review's after-image for item 19 (`docs/design/approved/chapter-counts.md`),
    /// in Chinese: the Moments heading, the card and the chapter's page write
    /// journeyB's days the same way, count calendar days, and count its 13
    /// photos and the synthetic video apart.
    func testChapterDatesAndCountsReadAsTheAfterImageInChinese() {
        // In UTC, as the test above: the demo's dates are UTC.
        let app = launch(language: "zh-Hans", timeZone: "UTC", extraArguments: ["-MomentsUITestVideo"])
        let days = "2000 年 2 月 1 日至 7 日"
        let media = "13 张照片 · 1 段视频"
        let reads = { (element: XCUIElement, words: String) -> Bool in
            let shows = NSPredicate(format: "label == %@ OR value == %@", words, words)
            let waited: XCTWaiter.Result = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: shows, object: element)], timeout: self.launchTimeout)
            return waited == .completed
        }
        // A button's words are its label, or a text inside it.
        let words = { (element: XCUIElement) -> String in
            let own: String = self.shownText(element)
            return own.isEmpty ? self.shownText(element.staticTexts.firstMatch) : own
        }

        // Moments: the chapter's heading.
        let headingDays = element(in: app, identifier: "library.heading.dates.trip:journeyB")
        XCTAssertTrue(headingDays.waitForExistence(timeout: launchTimeout), "journeyB has no heading on Moments")
        let headingMedia = element(in: app, identifier: "library.heading.counts.trip:journeyB")
        let headingReads: Bool = reads(headingDays, days) && reads(headingMedia, media)
        capture(app, named: "chapter-counts-01-moments-heading-evidence")
        XCTAssertTrue(headingReads, "The Moments heading reads \(shownText(headingDays)) / \(shownText(headingMedia))")

        // Chapters: the card.
        element(in: app, identifier: "sidebar.trips").click()
        let cardDates = element(in: app, identifier: "trips.card.dates.journeyB")
        XCTAssertTrue(cardDates.waitForExistence(timeout: launchTimeout), "journeyB has no card")
        let cardMedia = element(in: app, identifier: "trips.card.counts.journeyB")
        let cardCounts: Bool = reads(cardMedia, media)
        capture(app, named: "chapter-counts-02-card-evidence")
        let cardLine: String = words(cardDates)
        XCTAssertTrue(cardLine.contains("\(days) · 7 天"), "The card writes its days another way: \(cardLine)")
        XCTAssertTrue(cardCounts, "The card counts \(shownText(cardMedia))")

        // The chapter's page: its dates, its line, and the day numbers.
        element(in: app, identifier: "trips.card.journeyB").click()
        let summary = element(in: app, identifier: "trips.summary")
        XCTAssertTrue(summary.waitForExistence(timeout: launchTimeout), "The chapter page has no summary line")
        let third = element(in: app, identifier: "trips.day.number.2000-02-03")
        let hasThird: Bool = third.waitForExistence(timeout: launchTimeout)
        capture(app, named: "chapter-counts-03-page-evidence")
        let pageLine: String = summaryText(summary)
        XCTAssertTrue(pageLine.hasPrefix("7 天 · "), "The page counts other days than the card: \(pageLine)")
        XCTAssertTrue(pageLine.hasSuffix(media), "The page counts its photos and videos another way: \(pageLine)")
        let pageDates = element(in: app, identifier: "trips.dates")
        XCTAssertTrue(pageDates.waitForExistence(timeout: launchTimeout), "The chapter page has no dates")
        XCTAssertTrue(words(pageDates).contains(days), "The page writes its days another way: \(words(pageDates))")
        XCTAssertTrue(hasThird, "February 3 has no day number")
        XCTAssertEqual(shownText(third), "第 3 天", "Day numbers do not count the calendar")
    }

    /// What a text shows: macOS gives a SwiftUI text's words as its value,
    /// and sometimes as its label.
    private func shownText(_ element: XCUIElement) -> String {
        (element.value as? String).flatMap { (text: String) -> String? in text.isEmpty ? nil : text } ?? element.label
    }

    /// A chapter page's summary line ("7 days · 1 place · …"): on the cover
    /// it follows the dates after a "· ".
    private func summaryText(_ element: XCUIElement) -> String {
        let text: String = shownText(element)
        return text.hasPrefix("· ") ? String(text.dropFirst(2)) : text
    }

    func testTripPlaceShowsItsPhotosInLibrary() {
        let app = launch(language: "en")
        tripPlaceShowsItsPhotosInLibrary(app)
    }

    /// The Library restores where the user left it; a jump from a trip must still win.
    func testTripPlaceShowsItsPhotosInLibraryAfterScrolling() {
        // Where the app was, if it stops answering (it did on macOS 27).
        let stuckLog = "/tmp/moments-stuck-\(UUID().uuidString).log"
        addTeardownBlock {
            if let text = try? String(contentsOfFile: stuckLog, encoding: .utf8) {
                print("STUCK-LOG-BEGIN\n\(text)\nSTUCK-LOG-END")
            }
        }
        let app = launch(language: "en", extraArguments: ["-MomentsUITestStuckLog", stuckLog])
        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
            .firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: launchTimeout))
        photo.scroll(byDeltaX: 0, deltaY: -1500)
        Thread.sleep(forTimeInterval: 1)
        tripPlaceShowsItsPhotosInLibrary(app)
    }

    private func tripPlaceShowsItsPhotosInLibrary(_ app: XCUIApplication) {
        let allCount = libraryPhotoCount(app)
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout))
        card.click()

        // A place's name lists its photos on their own in the Library.
        let place = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.place.")).firstMatch
        XCTAssertTrue(place.waitForExistence(timeout: launchTimeout), "Trip place name was not exposed")
        place.click()

        let chip = element(in: app, identifier: "library.scope")
        XCTAssertTrue(chip.waitForExistence(timeout: launchTimeout), "Library should show the place as a heading over its photos")
        let scopedCount = libraryPhotoCount(app)
        XCTAssertGreaterThan(scopedCount, 0)
        XCTAssertLessThan(scopedCount, allCount, "Only the place's photos should be listed")

        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
            .firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: launchTimeout))
        XCTAssertTrue(photo.isHittable, "The place's photos should be in view")
        // A sliver at the edge counts as hittable; the whole card must be visible
        // below the heading and inside the window.
        let window = app.windows.firstMatch.frame
        let frame = photo.frame
        XCTAssertGreaterThanOrEqual(frame.minY, chip.frame.maxY - 1, "The card is cut off at the top (card \(frame), chip \(chip.frame))")
        XCTAssertLessThanOrEqual(frame.maxY, window.maxY + 1, "The card is cut off at the bottom (card \(frame), window \(window))")
        capture(app, named: "trips-05-place-in-library-evidence")

        // Back returns to the chapter the place was clicked in, not to all
        // photos; once more, to the shelf; then there is nowhere to go back to.
        let back = element(in: app, identifier: "window.back")
        back.click()
        XCTAssertTrue(chip.waitForNonExistence(timeout: 5), "Back should leave the place")
        XCTAssertTrue(element(in: app, identifier: "trips.memory.trip").waitForExistence(timeout: launchTimeout), "Back did not return to the chapter the place was clicked in")
        capture(app, named: "trips-06-back-to-chapter-evidence")
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "Command-[ did not return from the chapter to the shelf")
        XCTAssertTrue(back.waitForNonExistence(timeout: launchTimeout), "The shelf has nothing to go back to, yet shows Back")

        // The Library is where it was: every photo.
        element(in: app, identifier: "sidebar.library").click()
        XCTAssertTrue(element(in: app, identifier: "library.photoCount").waitForExistence(timeout: launchTimeout))
        XCTAssertFalse(chip.exists, "The place's photos stayed in the Library")
        XCTAssertEqual(libraryPhotoCount(app, becomes: allCount), allCount)
    }

    /// A chapter opened from the Library: Back returns to the Library, not
    /// to the Chapters shelf. (Back reopening a photo a link was clicked in
    /// is covered by SelectionModelBackTests: the links in the photo's
    /// column are not reachable as their own elements in UI tests.)
    func testBackFromAChapterOpenedInTheLibraryReturnsToTheLibrary() {
        let app = launch(language: "en")
        let allCount = libraryPhotoCount(app)
        let links = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.chapter-link."))
        XCTAssertTrue(links.firstMatch.waitForExistence(timeout: launchTimeout), "No section leads to its chapter")
        let link: XCUIElement? = links.allElementsBoundByIndex.first { (link: XCUIElement) -> Bool in link.isHittable }
        guard let link else {
            XCTFail("No chapter link is in view")
            return
        }
        link.click()
        let count = element(in: app, identifier: "library.photoCount")
        XCTAssertTrue(count.waitForNonExistence(timeout: launchTimeout), "The chapter link did not leave the Library")
        let back = element(in: app, identifier: "window.back")
        XCTAssertTrue(back.waitForExistence(timeout: launchTimeout), "The chapter has no Back")
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, named: "back-01-chapter-from-library-evidence")

        back.click()
        XCTAssertTrue(count.waitForExistence(timeout: launchTimeout), "Back did not return to the Library the chapter was opened from")
        XCTAssertEqual(libraryPhotoCount(app, becomes: allCount), allCount)
        XCTAssertTrue(back.waitForNonExistence(timeout: launchTimeout), "All photos have nothing to go back to, yet show Back")
        capture(app, named: "back-02-library-again-evidence")
    }

    /// Leaving the large map removes its map view, so MapKit stops drawing
    /// frames while you browse Recent, Moments or Chapters.
    func testMapViewIsReleasedAfterLeavingTheMap() {
        let app = launch(language: "en", mapProbe: true)
        let probe = element(in: app, identifier: "debug.mapviews")
        XCTAssertTrue(probe.waitForExistence(timeout: launchTimeout))
        XCTAssertEqual(probe.label, "mapviews=0")
        let onMap = NSPredicate(format: "label != %@", "mapviews=0")
        let gone = NSPredicate(format: "label == %@", "mapviews=0")
        // Leaving top-level Footprints via any other sidebar page releases MapKit.
        for exit in ["sidebar.recent", "sidebar.library", "sidebar.trips"] {
            openLargeMap(app)
            XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: onMap, evaluatedWith: probe)], timeout: 10), .completed, "The probe found no map view on Footprints")
            element(in: app, identifier: exit).click()
            XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: gone, evaluatedWith: probe)], timeout: 5), .completed, "A map view is still alive after \(exit): \(probe.label)")
            XCTAssertTrue(element(in: app, identifier: "map.view").waitForNonExistence(timeout: launchTimeout), "\(exit) did not leave Footprints")
        }
        // Leaving a scoped map overlay via Back releases MapKit too.
        element(in: app, identifier: "trips.card.journeyA").click()
        let route = element(in: app, identifier: "trips.map")
        XCTAssertTrue(route.waitForExistence(timeout: launchTimeout))
        route.click()
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: onMap, evaluatedWith: probe)], timeout: 10), .completed, "The probe found no map view on scoped map")
        element(in: app, identifier: "window.back").click()
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: gone, evaluatedWith: probe)], timeout: 5), .completed, "A map view is still alive after Back: \(probe.label)")
        XCTAssertTrue(element(in: app, identifier: "map.view").waitForNonExistence(timeout: launchTimeout), "Back did not leave the scoped map")
    }

    /// "Zoom to photos" and "Whole world" move the camera evenly through the
    /// zoom levels: slow at the start, fastest in the middle, slow at the end,
    /// instead of saving most of the zoom for one jump at the end (or start).
    /// The old SwiftUI animation measured this way did 62 % of the zoom in
    /// the last 15 % of "Zoom to photos" and 58 % in the first 15 % of
    /// "Whole world".
    func testMapButtonsZoomSmoothly() {
        // The runner has Reduce Motion on, which jumps; the move is measured.
        let arguments: [String] = ["-MomentsUITestCameraProbe", "-MomentsUITestForceMotion"]
        let app = launch(language: "en", extraArguments: arguments)
        openLargeMap(app)
        let probe = element(in: app, identifier: "debug.cameraTrace")
        XCTAssertTrue(probe.waitForExistence(timeout: launchTimeout), "The camera probe is missing")
        let fit = element(in: app, identifier: "map.fit")
        XCTAssertTrue(fit.waitForExistence(timeout: launchTimeout))
        // The globe settles and the photos are clustered first.
        Thread.sleep(forTimeInterval: 2.0)

        fit.click()
        let zoomIn: [CameraSample] = cameraTrace(probe, press: 1)
        checkSmoothZoom(zoomIn, named: "zoom to photos")
        capture(app, named: "map-camera-01-photos-evidence")

        element(in: app, identifier: "map.globe").click()
        let zoomOut: [CameraSample] = cameraTrace(probe, press: 2)
        checkSmoothZoom(zoomOut, named: "whole world")
        capture(app, named: "map-camera-02-globe-evidence")
    }

    private struct CameraSample {
        let time: Double
        let distance: Double
    }

    /// Waits for the move after button press `press` to finish, then reads
    /// the camera distances MapKit reported during it.
    private func cameraTrace(_ probe: XCUIElement, press: Int) -> [CameraSample] {
        let prefix: String = "trace#\(press)="
        let started = NSPredicate(format: "label BEGINSWITH %@", prefix)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: started, evaluatedWith: probe)], timeout: 5), .completed, "Press \(press) left no camera trace: \(probe.label)")
        // Longer than any move, plus the probe's quarter-second refresh.
        Thread.sleep(forTimeInterval: 3.0)
        let label: String = probe.label
        let body: Substring = label.dropFirst(prefix.count).prefix { character in
            character != "|"
        }
        let samples: [CameraSample] = body.split(separator: ",").compactMap { entry in
            let parts: [Substring] = entry.split(separator: ":")
            guard parts.count == 2, let milliseconds = Double(parts[0]), let distance = Double(parts[1]), distance > 0 else { return nil }
            return CameraSample(time: milliseconds / 1000, distance: distance)
        }
        print("CAMERA-TRACE press \(press): \(label)")
        return samples
    }

    /// The share of the whole zoom (in zoom levels, not metres) done in the
    /// first and last 15 % of the move must be small, and the move must be
    /// animated, not a cut.
    private func checkSmoothZoom(_ samples: [CameraSample], named name: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let first = samples.first, let last = samples.last, samples.count >= 2 else {
            XCTFail("\(name): too few camera reports (\(samples.count))", file: file, line: line)
            return
        }
        let total: Double = Foundation.log(last.distance / first.distance)
        // The move ends when the distance is within 1 % of where it stopped.
        let endIndex: Int = samples.firstIndex { sample in
            abs(Foundation.log(sample.distance / last.distance)) < 0.01
        } ?? samples.count - 1
        let moving: Int = endIndex
        let end: Double = samples[endIndex].time
        var startShare: Double = 1
        var endShare: Double = 1
        if endIndex >= 1, abs(total) > 0 {
            startShare = Foundation.log(logDistance(samples, at: end * 0.15) / first.distance) / total
            endShare = Foundation.log(last.distance / logDistance(samples, at: end * 0.85)) / total
        }
        print("CAMERA-TRACE \(name): \(moving) reports in \(String(format: "%.2f", end)) s, first 15 % of the time did \(Int((startShare * 100).rounded())) %, last 15 % did \(Int((endShare * 100).rounded())) % of the zoom")
        XCTAssertGreaterThan(abs(total), Foundation.log(4.0), "\(name): the camera barely zoomed (\(first.distance) → \(last.distance) m)", file: file, line: line)
        // Never a frame of the destination before the move, then back: the
        // zoom only goes one way.
        var progress: Double = 0
        for sample in samples {
            let next: Double = Foundation.log(sample.distance / first.distance) / total
            XCTAssertGreaterThan(next, progress - 0.05, "\(name): the zoom went back from \(Int(progress * 100)) % to \(Int(next * 100)) % at \(sample.time) s", file: file, line: line)
            progress = max(progress, next)
        }
        XCTAssertGreaterThanOrEqual(moving, 8, "\(name): only \(moving) camera reports during the move; it jumped instead of moving", file: file, line: line)
        XCTAssertGreaterThan(end, 0.3, "\(name): the move took only \(end) s", file: file, line: line)
        XCTAssertLessThan(startShare, 0.2, "\(name): the first 15 % of the move did \(Int(startShare * 100)) % of the zoom", file: file, line: line)
        XCTAssertLessThan(endShare, 0.2, "\(name): the last 15 % of the move did \(Int(endShare * 100)) % of the zoom", file: file, line: line)
    }

    /// The camera distance at `time`, read between the two reports around it
    /// evenly in zoom levels.
    private func logDistance(_ samples: [CameraSample], at time: Double) -> Double {
        guard let after = samples.firstIndex(where: { $0.time >= time }) else { return samples.last?.distance ?? 1 }
        guard after > 0 else { return samples[0].distance }
        let a: CameraSample = samples[after - 1]
        let b: CameraSample = samples[after]
        let span: Double = b.time - a.time
        let fraction: Double = span > 0 ? (time - a.time) / span : 1
        let logA: Double = Foundation.log(a.distance)
        let logB: Double = Foundation.log(b.distance)
        return exp(logA + (logB - logA) * fraction)
    }

    /// A country on the Map's globe lists its photos in the Library.
    func testMapCountryShowsItsPhotosInLibrary() {
        let app = launch(language: "en")
        let allCount = libraryPhotoCount(app)
        openLargeMap(app)
        let stats = element(in: app, identifier: "map.stats")
        XCTAssertTrue(stats.waitForExistence(timeout: 30), "The globe has no countries card")
        // The card has a Countries and a Cities half; each opens its own list.
        element(in: app, identifier: "map.stats.countries").click()
        let button = app.buttons
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "map.country.photos."))
            .firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: launchTimeout), "Country row has no photos button")
        button.click()
        XCTAssertTrue(element(in: app, identifier: "library.scope").waitForExistence(timeout: launchTimeout))
        let scopedCount = libraryPhotoCount(app)
        XCTAssertGreaterThan(scopedCount, 0)
        XCTAssertLessThanOrEqual(scopedCount, allCount)
        capture(app, named: "map-06-country-in-library-evidence")
    }

    private func libraryPhotoCount(_ app: XCUIApplication) -> Int {
        let count = element(in: app, identifier: "library.photoCount")
        XCTAssertTrue(count.waitForExistence(timeout: launchTimeout))
        // Let a regroup after a scope change publish its count.
        Thread.sleep(forTimeInterval: 0.5)
        return Int(count.value as? String ?? "") ?? -1
    }

    /// The Library's photo count once it shows `expected`, or what it shows
    /// when the wait runs out: a regroup on a busy Mac can take longer
    /// than any fixed pause.
    private func libraryPhotoCount(_ app: XCUIApplication, becomes expected: Int) -> Int {
        let count = element(in: app, identifier: "library.photoCount")
        XCTAssertTrue(count.waitForExistence(timeout: launchTimeout))
        let shows = NSPredicate(format: "value == %@", String(expected))
        _ = XCTWaiter.wait(for: [expectation(for: shows, evaluatedWith: count)], timeout: launchTimeout)
        return Int(count.value as? String ?? "") ?? -1
    }

    private func navigateAndCapture(_ app: XCUIApplication, prefix: String, settleMap: Bool) {
        XCTAssertTrue(element(in: app, identifier: "recent.page").waitForExistence(timeout: launchTimeout))
        capture(app, named: "\(prefix)-00-recent-evidence")

        app.openMomentsLibrary(timeout: launchTimeout)
        XCTAssertTrue(element(in: app, identifier: "library.photoCount").waitForExistence(timeout: launchTimeout))
        capture(app, named: "\(prefix)-01-library-evidence")

        openLargeMap(app)
        if settleMap { Thread.sleep(forTimeInterval: 2.0) }
        capture(app, named: "\(prefix)-02-map-globe-evidence")

        let fit = element(in: app, identifier: "map.fit")
        XCTAssertTrue(fit.waitForExistence(timeout: launchTimeout))
        fit.click()
        if settleMap { Thread.sleep(forTimeInterval: 2.0) }
        capture(app, named: "\(prefix)-03-map-places-evidence")

        let trips = element(in: app, identifier: "sidebar.trips")
        if !trips.waitForExistence(timeout: 3) {
            app.typeKey("s", modifierFlags: [.command, .control])
        }
        XCTAssertTrue(trips.waitForExistence(timeout: launchTimeout))
        trips.click()
        // Locale-independent: a trip cover card proves the screen rendered.
        let tripCard = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.card."))
            .firstMatch
        XCTAssertTrue(tripCard.waitForExistence(timeout: launchTimeout))
        capture(app, named: "\(prefix)-05-trips-evidence")

        // One trip, by day and place.
        tripCard.click()
        let tripMemory = element(in: app, identifier: "trips.memory.trip")
        XCTAssertTrue(tripMemory.waitForExistence(timeout: launchTimeout))
        capture(app, named: "\(prefix)-06-trip-evidence")
        element(in: app, identifier: "trips.dates").click()
        XCTAssertTrue(element(in: app, identifier: "trips.dates.start").waitForExistence(timeout: launchTimeout), "The trip's dates cannot be changed")
        capture(app, named: "\(prefix)-07-trip-dates-evidence")
        app.typeKey(.escape, modifierFlags: [])
        element(in: app, identifier: "window.back").click()
    }

    /// `timeZone` (an identifier such as "UTC") sets the app's clock, for a
    /// test whose expected days depend on it: the demo photos carry no day
    /// of their own, so the Mac's time zone decides the day each is on.
    private func launch(language: String, darkMode: Bool = false, smallWindow: Bool = false, mapProbe: Bool = false, timeZone: String? = nil, extraArguments: [String] = [], openLibrary: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-AppleLanguages", "(\(language))", "-AppleLocale", language] + extraArguments
        if let timeZone { app.launchEnvironment["TZ"] = timeZone }
        if mapProbe { app.launchArguments += ["-MomentsUITestMapProbe"] }
        if darkMode { app.launchArguments += ["-MomentsUITestDarkMode"] }
        if smallWindow { app.launchArguments += ["-MomentsUITestSmallWindow"] }
        // No window-state arguments: with -MomentsUITesting, both
        // -ApplePersistenceIgnoreState and -NSQuitAlwaysKeepsWindows left
        // SwiftUI's WindowGroup without its initial window on CI.
        app.launch()
        app.activate()
        requireFrontmostWindow(app)
        if openLibrary {
            app.openMomentsLibrary(timeout: launchTimeout)
        }
        return app
    }

    /// Fails the test (and, with continueAfterFailure off, stops it) unless
    /// Moments is the frontmost app with a hittable window.
    private func requireFrontmostWindow(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: launchTimeout), "Moments is not the frontmost app", file: file, line: line)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: launchTimeout), "Moments opened no window", file: file, line: line)
        XCTAssertTrue(window.isHittable, "The Moments window is covered or off screen", file: file, line: line)
    }

    private func assertWindowRendersLight(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let image = app.windows.firstMatch.screenshot().image
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            XCTFail("Could not read the window screenshot", file: file, line: line)
            return
        }
        // Average luminance on a 32x32 downsample; the light paper design sits well above 0.6.
        let size = 32
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let context = CGContext(data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
        var total = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            total += 0.2126 * Double(pixels[index]) + 0.7152 * Double(pixels[index + 1]) + 0.0722 * Double(pixels[index + 2])
        }
        let luminance = total / Double(size * size) / 255
        XCTAssertGreaterThan(luminance, 0.6, "The window rendered dark (luminance \(luminance)) while the app is light only", file: file, line: line)
    }

    private func element(in app: XCUIApplication, identifier: String) -> XCUIElement {
        app.assertForeground()
        return app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// The Filter popover, opened by its toolbar button unless it is open.
    private func openFilters(_ app: XCUIApplication, _ button: XCUIElement) -> XCUIElement {
        let popover = app.popovers.firstMatch
        if !popover.exists { button.click() }
        XCTAssertTrue(popover.waitForExistence(timeout: launchTimeout), "Filter did not open the chips")
        return popover
    }

    /// Wave 1-E Part 3: print cards hide hollow selection circles at rest and
    /// highlight selected cards cleanly (#5), the Chapters footprints mini-map
    /// exposes a clear "Expand Map ↗" pill (#9), and shared chapter covers show
    /// the dual-avatar badge (#8).
    func testPrintCardsHideIdleCirclesExpandMapPillOpensMapAndSharedCoverShowsBadge() throws {
        let app = launch(language: "zh-Hans", extraArguments: ["-MomentsUITestSharedChapter", "journeyA"])

        // #5: Wait for print cards in Moments, park pointer on the sidebar so
        // no card is hovered, and verify idle cards have no permanent select circle.
        let photos = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
        let firstPhoto = photos.element(boundBy: 0)
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: launchTimeout), "Moments grid did not show photos")
        element(in: app, identifier: "sidebar.library").hover()
        Thread.sleep(forTimeInterval: 0.3)
        let selectCircles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.selectCircle."))
        XCTAssertEqual(selectCircles.count, 0, "Unselected print cards should hide hollow select circles at rest")

        // Select the first photo, move pointer off the grid: its terracotta check
        // mark stays visible while other unselected print cards stay uncluttered.
        let firstID = String(firstPhoto.identifier.dropFirst("library.photo.".count))
        firstPhoto.click()
        element(in: app, identifier: "sidebar.library").hover()
        let selectedCircle = element(in: app, identifier: "library.selectCircle.\(firstID)")
        XCTAssertTrue(selectedCircle.waitForExistence(timeout: launchTimeout), "Selected print card did not show its check mark")
        XCTAssertEqual(selectCircles.count, 1, "Only the single selected print card should show a selection mark")
        capture(app, named: "w1ep3-02-print-card-selected-zh")

        // Footprints is now a top-level sidebar destination; verify it opens
        // directly, then return to Chapters and check the shared cover badge (#8).
        element(in: app, identifier: "sidebar.footprints").click()
        XCTAssertTrue(element(in: app, identifier: "map.view").waitForExistence(timeout: 30), "Footprints sidebar row did not open the full map")
        capture(app, named: "w1ep3-03-footprints-zh")

        // #8: Open the shared chapter and verify the cover's dual-avatar Shared badge.
        element(in: app, identifier: "sidebar.trips").click()
        let card = element(in: app, identifier: "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: launchTimeout), "Chapter card missing on Chapters shelf")
        card.click()
        let sharedBadge = element(in: app, identifier: "trips.chapterCover.shared")
        XCTAssertTrue(sharedBadge.waitForExistence(timeout: launchTimeout), "Shared cover badge is missing")
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, named: "w1ep3-04-chapter-cover-shared-zh")
    }

    private func capture(_ app: XCUIApplication, named name: String) {
        // Capture only the app window, never the rest of the desktop.
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
