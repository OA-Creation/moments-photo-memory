import XCTest

/// The Sharing page when iCloud storage is full says so, and that the
/// changes wait on this Mac; and leaving with changes not sent yet asks
/// first, and with no connection leaves nothing behind
/// (`docs/design/approved/leave-share.md`). Nothing talks to iCloud: the
/// app is started as if CloudKit had refused saves for lack of space, or
/// as the partner's Mac with 3 changes waiting and no connection.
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

    /// Review item 9: Leave names the changes not sent yet and offers to
    /// sync first. Offline, neither way leaves; each says a connection is
    /// needed, and the changes still wait.
    func testLeavingWithChangesNotSentAsksFirstAndStaysOffline() {
        let app = launch(as: "-MomentsUITestLeaveOffline")
        let page = app.descendants(matching: .any).matching(identifier: "settings.page").firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: launchTimeout), "Settings did not open")

        let syncFirst = askToLeave(in: app)
        XCTAssertTrue(words("先同步再退出，对方才收得到你最后写的这些。没联网时要先联网才能退出。", in: app).exists,
                      "The question does not say why to sync first")
        // A question's buttons are found by their words: an alert's buttons
        // need not carry SwiftUI's identifiers.
        XCTAssertTrue(app.buttons["仍然退出（这 3 条不发了）"].firstMatch.exists, "No way to leave anyway that names the 3 changes")
        XCTAssertTrue(app.buttons["取消"].firstMatch.exists, "No Cancel")
        capture(app, named: "leave-share-unsent-evidence")

        syncFirst.click()
        let problem = app.descendants(matching: .any).matching(identifier: "sharing.exit-problem").firstMatch
        XCTAssertTrue(problem.waitForExistence(timeout: launchTimeout), "Nothing says why she is still in the share")
        XCTAssertTrue(words("要联网才能退出共享", in: app).exists, "Offline, it does not say a connection is needed")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "sharing.leave").firstMatch.exists, "She left the share offline")
        capture(app, named: "leave-share-offline-evidence")

        // "Leave anyway" does not leave offline either, and the changes still wait.
        _ = askToLeave(in: app)
        app.buttons["仍然退出（这 3 条不发了）"].firstMatch.click()
        XCTAssertTrue(problem.waitForExistence(timeout: launchTimeout), "Leaving anyway offline says nothing")
        XCTAssertTrue(words("要联网才能退出共享", in: app).exists, "Leaving anyway offline does not say a connection is needed")
        _ = askToLeave(in: app)
        app.buttons["取消"].firstMatch.click()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "sharing.leave").firstMatch.waitForExistence(timeout: launchTimeout),
                      "Cancel left the share")
        app.terminate()
    }

    // MARK: Helpers

    /// Presses Leave and waits for its question about the 3 changes not
    /// sent yet; answers its "Sync first, then leave" button.
    private func askToLeave(in app: XCUIApplication) -> XCUIElement {
        let leave = app.descendants(matching: .any).matching(identifier: "sharing.leave").firstMatch
        XCTAssertTrue(leave.waitForExistence(timeout: launchTimeout), "The partner's page has no Leave")
        XCTAssertTrue(leave.isEnabled, "Leave can't be pressed")
        leave.click()
        XCTAssertTrue(words("还有 3 条改动没发出去", in: app).waitForExistence(timeout: launchTimeout),
                      "Leave does not say 3 changes have not been sent")
        let syncFirst = app.buttons["先同步再退出"].firstMatch
        XCTAssertTrue(syncFirst.exists, "No \"Sync first, then leave\"")
        return syncFirst
    }

    private func words(_ text: String, in app: XCUIApplication) -> XCUIElement {
        let match = NSPredicate(format: "label == %@ OR value == %@", text, text)
        return app.descendants(matching: .any).matching(match).firstMatch
    }

    private func launch(as state: String = "-MomentsUITestStorageFull") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            state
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

    /// The Settings window, with any question open over it.
    private func capture(_ app: XCUIApplication, named name: String) {
        let window = app.windows.containing(.any, identifier: "settings.page").firstMatch
        let attachment = XCTAttachment(screenshot: window.exists ? window.screenshot() : app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
