import XCTest

/// Command-N opens a second window; it once ended the app instead. The
/// main-window menu commands then follow whichever main window is in front.
final class MomentsNewWindowUITests: XCTestCase {
    private let timeout: TimeInterval = 20
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDown() {
        app.terminate()
        super.tearDown()
    }

    func testCommandNOpensASecondWindowAndTheMenusFollowTheFrontOne() {
        app.launchArguments = ["-MomentsUITesting", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        app.activate()
        app.assertForeground()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments opened no window")
        // The start page as it opens, nothing clicked first.
        XCTAssertTrue(element("sidebar.library").waitForExistence(timeout: timeout), "The start page did not load")
        XCTAssertEqual(app.windows.count, 1)

        app.typeKey("n", modifierFlags: .command)
        XCTAssertFalse(app.wait(for: .notRunning, timeout: 5), "Command-N ended Moments")
        waitForWindows(2, "Command-N opened no second window")
        assertPageCommands(enabled: true, "with the new window in front")

        app.typeKey("`", modifierFlags: .command)
        assertPageCommands(enabled: true, "with the first window in front again")

        // Settings over both of them.
        app.openSettings()
        XCTAssertTrue(element("settings.page").waitForExistence(timeout: timeout), "Settings did not open")
        assertPageCommands(enabled: false, "behind Settings")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(element("settings.page").waitForNonExistence(timeout: timeout), "Command-W did not close Settings")
        assertPageCommands(enabled: true, "after Settings closed")

        app.typeKey("w", modifierFlags: .command)
        waitForWindows(1, "Command-W did not close one of the two windows")
        assertPageCommands(enabled: true, "in the window that stays")

        app.typeKey("m", modifierFlags: .command)
        assertPageCommands(enabled: false, "with the only window minimised")
        XCTAssertEqual(app.state, .runningForeground, "Moments ended or left the foreground")
    }

    private func waitForWindows(_ count: Int, _ message: String) {
        let windows: XCUIElementQuery = app.windows
        let reached = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in windows.count == count }, object: nil
        )
        XCTAssertEqual(XCTWaiter().wait(for: [reached], timeout: timeout), .completed, "\(message) (\(windows.count) windows)")
    }

    /// Opens the View menu and reads "Chapters" (Command-2). The menu is read
    /// again for a moment: a window comes to the front with an animation.
    private func assertPageCommands(enabled: Bool, _ moment: String) {
        let viewMenu: XCUIElement = app.menuBars.menuBarItems["View"]
        XCTAssertTrue(viewMenu.waitForExistence(timeout: timeout), "No View menu \(moment)")
        var isEnabled: Bool = !enabled
        for _ in 0..<4 where isEnabled != enabled {
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            viewMenu.click()
            let chapters: XCUIElement = viewMenu.menuItems["Chapters"]
            XCTAssertTrue(chapters.waitForExistence(timeout: timeout), "No View > Chapters \(moment)")
            isEnabled = chapters.isEnabled
            app.typeKey(.escape, modifierFlags: [])
        }
        XCTAssertEqual(isEnabled, enabled, "View > Chapters is \(isEnabled ? "on" : "off") \(moment)")
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}
