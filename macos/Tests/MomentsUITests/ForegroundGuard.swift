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
}
