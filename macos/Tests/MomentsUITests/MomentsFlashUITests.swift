import XCTest

/// Clicks must not make the window flash. The app records its own windows
/// after every click (FlashProbe, -MomentsUITestFlashDir); a flash is a frame
/// where more than 20% of cells depart from a coherent before→settled
/// transition or reverse back against before→settled progress.
/// Besides the sidebar, it steps the Library zoom across the compact tier,
/// opens and closes a photo and a chapter, moves the large map between the
/// globe and the photos, and opens a photo from a place on the map.
/// The CI workflow prints the report and the frames of any flash.
final class MomentsFlashUITests: XCTestCase {
    private let launchTimeout: TimeInterval = 12

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testClicksDoNotFlashTheWindow() throws {
        guard let folder = ProcessInfo.processInfo.environment["MOMENTS_FLASH_DIR"], folder.hasPrefix("/") else {
            throw XCTSkip("MOMENTS_FLASH_DIR was not supplied")
        }
        let reportURL = URL(fileURLWithPath: folder).appending(path: "report.txt")
        try? FileManager.default.removeItem(at: reportURL)
        let app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-MomentsUITestFlashDir", folder, "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh-Hans"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: launchTimeout))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: launchTimeout))
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "sidebar.library").firstMatch.waitForExistence(timeout: launchTimeout))
        Thread.sleep(forTimeInterval: 3)

        // Each step reads the sessions it started from the report, so a
        // double click (two sessions) or a key press cannot shift the
        // sessions against the steps that follow.
        func sessions() -> [String] {
            let report = (try? String(contentsOf: reportURL, encoding: .utf8)) ?? ""
            return Array(report.components(separatedBy: "\n#").dropFirst())
        }
        var judged: [(name: String, sessions: [String])] = []
        func step(_ name: String, settle: TimeInterval = 2, _ action: () -> Void) {
            guard app.assertForeground() else { return }
            let before = sessions().count
            action()
            Thread.sleep(forTimeInterval: settle)
            judged.append((name, Array(sessions().dropFirst(before))))
        }
        func find(_ identifier: String) -> XCUIElement {
            let element = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: launchTimeout), "\(identifier) is missing")
            return element
        }
        func first(_ prefix: String) -> XCUIElement {
            let element = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: launchTimeout), "No \(prefix)* element")
            return element
        }
        func sidebar(_ name: String) {
            let item = find("sidebar.\(name)")
            step(name) { item.click() }
        }
        func blank(_ name: String) {
            step(name) { app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.08)).click() }
        }

        for name in ["trips", "library", "recent", "library", "library"] {
            sidebar(name)
        }
        blank("blank")
        blank("blank-again")

        // Library zoom across the compact tier (4 → 6 photos per row and
        // back): the cells change size and must keep their pictures.
        let zoomOut = find("library.zoom-out")
        let zoomIn = find("library.zoom-in")
        step("zoom 4→5") { zoomOut.click() }
        step("zoom 5→6 (compact)") { zoomOut.click() }
        step("zoom 6→5 (out of compact)") { zoomIn.click() }
        step("zoom 5→4") { zoomIn.click() }

        // The large photo opens and closes.
        let photo = first("library.photo.")
        step("viewer open", settle: 2.5) { photo.doubleClick() }
        XCTAssertTrue(find("viewer").exists)
        step("viewer close", settle: 2.5) { app.typeKey(XCUIKeyboardKey.escape, modifierFlags: []) }

        // A chapter opens and closes.
        sidebar("trips")
        let card = first("trips.card.")
        step("chapter open", settle: 2.5) { card.click() }
        step("chapter close", settle: 2.5) { app.typeKey("[", modifierFlags: .command) }

        // The top-level Footprints map: to the photos, back to the globe and
        // to the photos again (the pins change size between the two), then a
        // place and one of its photos.
        let footprints = find("sidebar.footprints")
        step("map open", settle: 3) { footprints.click() }
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "map.view").firstMatch.waitForExistence(timeout: 30))
        Thread.sleep(forTimeInterval: 1)
        let fit = find("map.fit")
        let globe = find("map.globe")
        step("map to photos", settle: 3) { fit.click() }
        step("map to globe", settle: 3) { globe.click() }
        step("map to photos again", settle: 3) { fit.click() }
        let marker = first("map.marker.")
        step("map place", settle: 2.5) { marker.click() }
        let stripPhoto = first("map.panel.photo.")
        step("map photo open", settle: 2.5) { stripPhoto.click() }
        XCTAssertTrue(find("viewer").exists)
        step("map photo close", settle: 2.5) { app.typeKey(XCUIKeyboardKey.escape, modifierFlags: []) }

        let report = try String(contentsOf: reportURL, encoding: .utf8)
        let note = XCTAttachment(string: report)
        note.name = "flash-report"
        note.lifetime = .keepAlways
        add(note)
        XCTAssertTrue(report.hasPrefix("capture available: true"), "The app could not capture its window:\n\(report)")
        // Sessions are "#<n> ..." blocks; a flashing window line ends in FLASH.
        for (name, found) in judged {
            XCTAssertFalse(found.isEmpty, "No capture session after \(name):\n\(report)")
            for session in found {
                XCTAssertTrue(session.contains(" frames, worst transient"), "No frames captured after \(name):\n#\(session)")
                XCTAssertFalse(session.contains("FLASH"), "The window flashed after \(name):\n#\(session)")
            }
        }
    }
}
