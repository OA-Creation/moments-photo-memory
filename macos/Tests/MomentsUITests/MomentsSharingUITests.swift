import XCTest

/// The Sharing page when iCloud storage is full says so, and that the
/// changes wait on this Mac. Nothing talks to iCloud: the app is
/// started as if CloudKit had refused saves for lack of space.
final class MomentsSharingUITests: XCTestCase {
    private let launchTimeout: TimeInterval = 30

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testAFullICloudSaysChangesWaitOnThisMac() {
        let app = launch()
        let line = syncLine(in: app, containing: "iCloud 空间已满")
        let text: String = line.label + " " + (line.value as? String ?? "")
        XCTAssertTrue(text.contains("自动补传"), "The line does not say the changes upload later: \(text)")
        capture(app, named: "sharing-storage-full-evidence")
        app.terminate()
    }

    // MARK: Helpers

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-MomentsUITestStorageFull"
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: launchTimeout), "Moments is not the frontmost app")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: launchTimeout), "Moments opened no window")
        app.openSettings()
        return app
    }

    /// The sync line on the Sharing section of Settings.
    private func syncLine(in app: XCUIApplication, containing text: String) -> XCUIElement {
        let page = app.descendants(matching: .any).matching(identifier: "settings.page").firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: launchTimeout), "Settings did not open")
        let match = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        let line = app.staticTexts.matching(match).firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: launchTimeout), "Settings shows no \"\(text)\" line")
        return line
    }

    private func capture(_ app: XCUIApplication, named name: String) {
        let window = app.windows.containing(.any, identifier: "settings.page").firstMatch
        let attachment = XCTAttachment(screenshot: window.exists ? window.screenshot() : app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
