import XCTest

extension XCUIApplication {
    /// Checks that Moments is frontmost before a test clicks or reads the screen.
    ///
    /// On the shared CI Mac, something else in the runner account can take the
    /// foreground for a few seconds in the middle of a test. Moments is brought
    /// back once and the test goes on; it fails only if Moments does not come
    /// back, so a click never lands in another app.
    @discardableResult
    func assertForeground(_ message: String = "Moments lost focus; stopping before clicking another app",
                          file: StaticString = #filePath, line: UInt = #line) -> Bool {
        if state == .runningForeground { return true }
        let before: UInt = state.rawValue
        print("FOCUS: Moments was not frontmost (state \(before)); bringing it back once")
        activate()
        let back: Bool = wait(for: .runningForeground, timeout: 10)
        XCTAssertTrue(back, "\(message) (state \(state.rawValue))", file: file, line: line)
        return back
    }

    /// Navigates to Moments (`sidebar.library`) when a test starts on the
    /// default Recent landing page. Handles a folded sidebar in small windows.
    func openMomentsLibrary(timeout: TimeInterval = 12, file: StaticString = #filePath, line: UInt = #line) {
        let library: XCUIElement = descendants(matching: .any).matching(identifier: "sidebar.library").firstMatch
        if !library.waitForExistence(timeout: 3) {
            typeKey("s", modifierFlags: [.command, .control])
        }
        XCTAssertTrue(library.waitForExistence(timeout: timeout), "sidebar.library is missing", file: file, line: line)
        library.click()
    }

    /// Opens Settings with the gear at the foot of the sidebar, and with
    /// Command-comma only where the sidebar is hidden.
    ///
    /// On the owner's Mac the runner account's session lives in the
    /// background, and a Command-comma typed right after launch waited
    /// 30 seconds and failed there, on Xcode's retry too (12-06), while
    /// clicks went through.
    func openSettings() {
        let gear: XCUIElement = descendants(matching: .any).matching(identifier: "sidebar.settings").firstMatch
        if gear.waitForExistence(timeout: 5), gear.isHittable {
            gear.click()
        } else {
            typeKey(",", modifierFlags: .command)
        }
    }

    /// The four tabs of the Settings window (`SettingsTab` in the app), with
    /// the Command-number shortcut each keeps.
    enum SettingsTabName: String {
        case general = "settings.tab.general"
        case sharing = "settings.tab.sharing"
        case aiFilms = "settings.tab.aiFilms"
        case backupAbout = "settings.tab.backupAbout"

        var key: String {
            switch self {
            case .general: "1"
            case .sharing: "2"
            case .aiFilms: "3"
            case .backupAbout: "4"
            }
        }
    }

    /// Switches the open Settings window to one of its tabs: Settings opens on
    /// General, and a tab that is not shown has none of its rows.
    /// Clicks the tab in the window's toolbar, and types its Command-number
    /// shortcut only where the tab can't be found.
    func showSettingsTab(_ tab: SettingsTabName) {
        let page: XCUIElement = descendants(matching: .any).matching(identifier: "settings.page").firstMatch
        _ = page.waitForExistence(timeout: 10)
        let item: XCUIElement = descendants(matching: .any).matching(identifier: tab.rawValue).firstMatch
        if item.waitForExistence(timeout: 3), item.isHittable {
            item.click()
        } else {
            typeKey(tab.key, modifierFlags: .command)
        }
    }
}
