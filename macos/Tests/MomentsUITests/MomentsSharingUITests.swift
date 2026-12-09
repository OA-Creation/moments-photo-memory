import AppKit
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
        XCTAssertTrue(questionText("先同步再退出，对方才收得到你最后写的这些。没联网时要先联网才能退出。", in: app).exists,
                      "The question does not say why to sync first")
        // A question's buttons are found by their words: an alert's buttons
        // need not carry SwiftUI's identifiers.
        XCTAssertTrue(questionButton("仍然退出（这 3 条不发了）", in: app).exists, "No way to leave anyway that names the 3 changes")
        XCTAssertTrue(questionButton("取消", in: app).exists, "No Cancel")
        capture(app, named: "leave-share-unsent-evidence")

        syncFirst.click()
        let problem = app.descendants(matching: .any).matching(identifier: "sharing.exit-problem").firstMatch
        XCTAssertTrue(problem.waitForExistence(timeout: launchTimeout), "Nothing says why she is still in the share")
        capture(app, named: "leave-share-offline-evidence")
        let offline = exitProblemWords(saying: "要联网才能退出共享", in: app)
        XCTAssertTrue(offline.contains("要联网才能退出共享"), "Offline, it does not say a connection is needed: \(offline)")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "sharing.leave").firstMatch.exists, "She left the share offline")
        XCTAssertTrue(syncLine(in: app, containing: "3 处改动等待发出").exists, "The 3 changes no longer wait after \"Sync first\" offline")

        // "Leave anyway" does not leave offline either, and the changes still wait.
        _ = askToLeave(in: app)
        questionButton("仍然退出（这 3 条不发了）", in: app).click()
        XCTAssertTrue(problem.waitForExistence(timeout: launchTimeout), "Leaving anyway offline says nothing")
        let anyway = exitProblemWords(saying: "要联网才能退出共享", in: app)
        XCTAssertTrue(anyway.contains("要联网才能退出共享"), "Leaving anyway offline does not say a connection is needed: \(anyway)")
        XCTAssertTrue(syncLine(in: app, containing: "3 处改动等待发出").exists, "The 3 changes no longer wait after leaving anyway offline")
        _ = askToLeave(in: app)
        questionButton("取消", in: app).click()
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
        XCTAssertTrue(questionText("还有 3 条改动没发出去", in: app).waitForExistence(timeout: launchTimeout),
                      "Leave does not say 3 changes have not been sent")
        let syncFirst = questionButton("先同步再退出", in: app)
        XCTAssertTrue(syncFirst.exists, "No \"Sync first, then leave\"")
        return syncFirst
    }

    /// The question on screen: a dialog, sheet or alert.
    private func questions(in app: XCUIApplication) -> XCUIElementQuery {
        let types: [UInt] = [XCUIElement.ElementType.dialog.rawValue, XCUIElement.ElementType.sheet.rawValue, XCUIElement.ElementType.alert.rawValue]
        return app.descendants(matching: .any).matching(NSPredicate(format: "elementType IN %@", types))
    }

    /// A button of the question on screen, by its words, in the question
    /// itself: the Touch Bar shows copies of an alert's buttons, and those
    /// can't be clicked.
    private func questionButton(_ label: String, in app: XCUIApplication) -> XCUIElement {
        questions(in: app).buttons[label].firstMatch
    }

    /// Words of the question on screen, its title or its message, also
    /// inside a longer text. Looked for in the question only: reading every
    /// label and value of the whole app can time out.
    private func questionText(_ text: String, in app: XCUIApplication) -> XCUIElement {
        let match = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        return questions(in: app).descendants(matching: .any).matching(match).firstMatch
    }

    /// What the line saying why she is still in the share reads, found by
    /// its identifier (its words can sit on the line or on its text), once
    /// it says `text` or after `launchTimeout`: a new try clears the line
    /// before it says why again.
    private func exitProblemWords(saying text: String, in app: XCUIApplication) -> String {
        let line = app.descendants(matching: .any).matching(identifier: "sharing.exit-problem")
        let deadline = Date().addingTimeInterval(launchTimeout)
        var said = ""
        repeat {
            var words: [String] = []
            for part in line.allElementsBoundByIndex {
                words.append(contentsOf: [part.label, part.title, (part.value as? String) ?? ""])
                for inner in part.staticTexts.allElementsBoundByIndex {
                    words.append(contentsOf: [inner.label, (inner.value as? String) ?? ""])
                }
            }
            said = words.joined(separator: " ")
            if said.contains(text) { break }
            Thread.sleep(forTimeInterval: 0.5)
        } while Date() < deadline
        return said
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

    /// The Settings window with any question open over it, cut from the
    /// screen: a question can stand outside the window's own frame.
    private func capture(_ app: XCUIApplication, named name: String) {
        let window = app.windows.containing(.any, identifier: "settings.page").firstMatch
        var area: CGRect = window.exists ? window.frame : app.windows.firstMatch.frame
        let questions: [XCUIElementQuery] = [app.sheets, app.dialogs]
        for query in questions {
            for element in query.allElementsBoundByIndex where element.exists {
                let frame: CGRect = element.frame
                if frame.width > 4 && frame.height > 4 { area = area.union(frame) }
            }
        }
        let screen: XCUIScreenshot = XCUIScreen.main.screenshot()
        let attachment: XCTAttachment
        if let data = crop(screen, to: area.insetBy(dx: -6, dy: -6)) {
            attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        } else {
            attachment = XCTAttachment(screenshot: screen)
        }
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Part of a screenshot, in screen points.
    private func crop(_ screenshot: XCUIScreenshot, to area: CGRect) -> Data? {
        let image: NSImage = screenshot.image
        guard image.size.width > 0, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale: CGFloat = CGFloat(cgImage.width) / image.size.width
        let wanted = CGRect(x: area.minX * scale, y: area.minY * scale, width: area.width * scale, height: area.height * scale)
        let bounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        let pixels: CGRect = wanted.integral.intersection(bounds)
        guard !pixels.isNull, pixels.width > 10, pixels.height > 10, let part = cgImage.cropping(to: pixels) else { return nil }
        return NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:])
    }
}
