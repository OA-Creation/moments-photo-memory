import AppKit
import XCTest

/// The Sharing page when iCloud storage is full says so, and that the
/// changes wait on this Mac; a sync problem is told in the app's own words
/// (`docs/design/approved/sync-trouble.md`); and leaving with changes not
/// sent yet asks first, and with no connection leaves nothing behind
/// (`docs/design/approved/leave-share.md`). Nothing talks to iCloud: the
/// app is started as if CloudKit had refused saves for lack of space, as if
/// syncing had run into a problem, or as the partner's Mac with 3 changes
/// waiting and no connection.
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

    /// Review item 11: a sync problem says what happened and what comes
    /// next, never CloudKit's own words. One that goes away by itself (no
    /// connection) has a clock and nothing to press; one the person has to
    /// see to (this Mac signed out of iCloud) has "Send Diagnostics…" beside
    /// it. Neither offers Sync now.
    func testSyncProblemsSayWhatHappenedAndWhatComesNext() {
        let offline = launch(as: ["-MomentsUITestSyncTrouble", "offline"])
        XCTAssertTrue(troubleLine(in: offline).exists, "The Sharing page shows no sync problem")
        assertLine("sharing.sync-trouble", says: "没联网。改动先存在这台 Mac 上，联网后自动同步。", in: offline,
                   "No connection, the page does not say the changes wait on this Mac and sync later")
        XCTAssertFalse(sendDiagnostics(in: offline).exists, "No connection passes by itself, yet the line offers Send Diagnostics")
        XCTAssertFalse(offline.buttons["立即同步"].exists, "The line that waits for a connection offers Sync now")
        capture(offline, named: "sync-trouble-offline-evidence")
        offline.terminate()

        let signedOut = launch(as: ["-MomentsUITestSyncTrouble", "signedOut"])
        XCTAssertTrue(troubleLine(in: signedOut).exists, "The Sharing page shows no sync problem")
        assertLine("sharing.sync-trouble", says: "这台 Mac 退出了 iCloud，同步停了。登录后回到这里会自动接上。", in: signedOut,
                   "Signed out, the page does not say syncing stopped and picks up after signing in")
        XCTAssertTrue(sendDiagnostics(in: signedOut).waitForExistence(timeout: launchTimeout),
                      "Signed out of iCloud, the line has no Send Diagnostics beside it")
        XCTAssertFalse(signedOut.buttons["立即同步"].exists, "The signed-out line offers Sync now")
        capture(signedOut, named: "sync-trouble-signed-out-evidence")
        signedOut.terminate()
    }

    /// Something taken out of the share has waited over a minute with no
    /// connection: the page says the other person still has it. Not when
    /// iCloud is only busy, and not when nothing waits to be removed.
    func testARemovalWaitingOfflineSaysTheOtherPersonStillHasIt() {
        let waiting = launch(as: ["-MomentsUITestSyncTrouble", "offline", "-MomentsUITestRemovalWaiting", "600"])
        XCTAssertTrue(troubleLine(in: waiting).exists, "The Sharing page shows no sync problem")
        assertLine("sharing.sync-trouble", says: "没联网。改动先存在这台 Mac 上，联网后自动同步。", in: waiting,
                   "The line about no connection is gone")
        assertLine("sharing.removal-waiting", says: "还没从对方那边移除，连上网后会自动移除。", in: waiting,
                   "The page does not say the other person still has what was taken out")
        capture(waiting, named: "removal-waiting-evidence")
        waiting.terminate()

        let others: [[String]] = [
            ["-MomentsUITestSyncTrouble", "busy", "-MomentsUITestRemovalWaiting", "600"],
            ["-MomentsUITestSyncTrouble", "offline"],
        ]
        for state in others {
            let app = launch(as: state)
            XCTAssertTrue(troubleLine(in: app).exists, "\(state): the Sharing page shows no sync problem")
            let line = app.descendants(matching: .any).matching(identifier: "sharing.removal-waiting").firstMatch
            XCTAssertFalse(line.exists, "\(state): the page says something still has to be removed")
            app.terminate()
        }
    }

    /// Review item 11, the lines the mock-up did not draw: a busy iCloud
    /// waits with a clock, as no connection does; what could not be saved
    /// here, and anything else, have Send Diagnostics beside them, as being
    /// signed out does. A full iCloud's own line goes before any of them.
    func testTheOtherSyncProblemsAndAFullICloudFirst() {
        let lines: [(state: String, words: String, diagnostics: Bool)] = [
            ("busy", "iCloud 现在太忙，稍后自动重试。", false),
            ("notSavedHere", "有些改动没能存进这台 Mac。发送诊断，好查清原因。", true),
            ("other", "同步时出了问题，有的改动可能没同步上。发送诊断，好查清原因。", true),
        ]
        for line in lines {
            let app = launch(as: ["-MomentsUITestSyncTrouble", line.state])
            XCTAssertTrue(troubleLine(in: app).exists, "\(line.state): the Sharing page shows no sync problem")
            assertLine("sharing.sync-trouble", says: line.words, in: app, "\(line.state): the page does not say \(line.words)")
            if line.diagnostics {
                XCTAssertTrue(sendDiagnostics(in: app).waitForExistence(timeout: launchTimeout), "\(line.state): no Send Diagnostics beside the line")
            } else {
                XCTAssertFalse(sendDiagnostics(in: app).exists, "\(line.state): a line that only waits offers Send Diagnostics")
            }
            XCTAssertFalse(app.buttons["立即同步"].exists, "\(line.state): the line offers Sync now")
            app.terminate()
        }

        let full = launch(as: ["-MomentsUITestStorageFull", "-MomentsUITestSyncTrouble", "other"])
        _ = syncLine(in: full, containing: "iCloud 空间已满")
        let trouble = full.descendants(matching: .any).matching(identifier: "sharing.sync-trouble").firstMatch
        XCTAssertFalse(trouble.exists, "A sync problem shows instead of the full iCloud's line")
        XCTAssertFalse(sendDiagnostics(in: full).exists, "A full iCloud is no error, yet its line offers Send Diagnostics")
        full.terminate()
    }

    /// Review item 10: signed out shows the updated explanation (updates by
    /// itself when coming back) with "Check Again" and keeps "Open System
    /// Settings"; when checking the account fails offline, it says why with
    /// "Check Again" instead of spinning forever.
    func testAccountStatesShowReasonAndCheckAgainWithoutSpinning() {
        let signedOut = launch(as: ["-MomentsUITestAccountProblem", "signedOut"])
        let signedOutPage = signedOut.descendants(matching: .any).matching(identifier: "settings.page").firstMatch
        XCTAssertTrue(signedOutPage.waitForExistence(timeout: launchTimeout), "Settings did not open")
        assertLine("settings.sharing-account", says: "先登录 iCloud", in: signedOut,
                   "Signed out does not show Sign in to iCloud first")
        assertLine("settings.sharing-account-detail",
                   says: "共享的回忆存在你自己的 iCloud 里，只有你们两个人能看到。请在「系统设置 › Apple 账户」里登录，回到这里会自动刷新。",
                   in: signedOut, "Signed out does not show the updated explanation")
        assertLine("settings.sharing-check-again", says: "再查一次", in: signedOut,
                   "Signed out does not offer Check Again")
        XCTAssertTrue(signedOut.buttons["打开系统设置"].exists, "Signed out should keep Open System Settings")
        capture(signedOut, named: "account-signed-out-evidence")
        signedOut.terminate()

        let offline = launch(as: ["-MomentsUITestAccountProblem", "offline"])
        let offlinePage = offline.descendants(matching: .any).matching(identifier: "settings.page").firstMatch
        XCTAssertTrue(offlinePage.waitForExistence(timeout: launchTimeout), "Settings did not open")
        assertLine("settings.sharing-account", says: "没能确认 iCloud 账号", in: offline,
                   "Offline account check does not show couldn't check title")
        assertLine("settings.sharing-account-detail", says: "没联网。联网后会自动再查。", in: offline,
                   "Offline account check does not say no internet connection")
        assertLine("settings.sharing-check-again", says: "再查一次", in: offline,
                   "Offline account check does not offer Check Again")
        XCTAssertFalse(offlinePage.progressIndicators.firstMatch.exists,
                       "Offline account check should not spin")
        capture(offline, named: "account-offline-evidence")
        offline.terminate()
    }

    /// The library of another Apple Account says that syncing rests, and
    /// offers to go on with this account only when that is possible.
    func testAnotherAccountsLibrarySaysThatSyncingRests() {
        let rests = "这个资料库一直存在另一个 Apple 账号的 iCloud 里，所以同步先停了，什么都没有传到现在的账号。换回原来的账号，会自动接着同步。"
        let move = "想以后都用现在这个账号，可以把资料库接过来：文字、回忆和照片小图会存进它的 iCloud。接过来以后，这台 Mac 就不能再换回原来的账号同步了。"
        for (problem, mayMove) in [("anothersLibrary", false), ("anothersLibraryMayMove", true)] {
            let app = launch(as: ["-MomentsUITestAccountProblem", problem])
            let page = app.descendants(matching: .any).matching(identifier: "settings.page").firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: launchTimeout), "Settings did not open")
            assertLine("settings.sharing-account", says: "Apple 账号已更换", in: app, "The title is missing")
            assertLine("settings.sharing-account-detail", says: mayMove ? rests + "\n\n" + move : rests, in: app, "The explanation is not the approved one")
            XCTAssertEqual(app.buttons["用现在的账号"].exists, mayMove)
            capture(app, named: "account-\(problem)-evidence")
            app.terminate()
        }
    }

    /// Review item 9: Leave names the changes not sent yet and offers to
    /// sync first. Offline, neither way leaves; each says a connection is
    /// needed, and the changes still wait.
    func testLeavingWithChangesNotSentAsksFirstAndStaysOffline() {
        let app = launch(as: ["-MomentsUITestLeaveOffline"])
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
        assertLine("sharing.exit-problem", says: "要联网才能退出共享", in: app, "Offline, it does not say a connection is needed")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "sharing.leave").firstMatch.exists, "She left the share offline")
        XCTAssertTrue(syncLine(in: app, containing: "3 处改动等待发出").exists, "The 3 changes no longer wait after \"Sync first\" offline")

        // "Leave anyway" does not leave offline either, and the changes still wait.
        _ = askToLeave(in: app)
        questionButton("仍然退出（这 3 条不发了）", in: app).click()
        XCTAssertTrue(problem.waitForExistence(timeout: launchTimeout), "Leaving anyway offline says nothing")
        assertLine("sharing.exit-problem", says: "要联网才能退出共享", in: app, "Leaving anyway offline does not say a connection is needed")
        XCTAssertTrue(syncLine(in: app, containing: "3 处改动等待发出").exists, "The 3 changes no longer wait after leaving anyway offline")
        _ = askToLeave(in: app)
        questionButton("取消", in: app).click()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "sharing.leave").firstMatch.waitForExistence(timeout: launchTimeout),
                      "Cancel left the share")
        app.terminate()
    }

    /// Batch 4 D2 (#10, #34, #36, #37): Sharing shows editable display names and
    /// Select All / Clear in the chapter picker; Backup & About shows Back Up Now,
    /// Show in Finder, and the collapsible Moving to a new Mac guide.
    func testSharingNamesChapterPickerAndBackupPolish() {
        let app = launch(as: ["-MomentsUITestStorageFull"])
        let page = app.descendants(matching: .any).matching(identifier: "settings.page").firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: launchTimeout), "Settings did not open")

        // #34: Display name fields live on the Sharing tab.
        let myNameField = app.descendants(matching: .any).matching(identifier: "sharing.author.my-name").firstMatch
        let partnerNameField = app.descendants(matching: .any).matching(identifier: "sharing.author.partner-name").firstMatch
        XCTAssertTrue(myNameField.waitForExistence(timeout: launchTimeout), "My name field is missing on Sharing tab")
        XCTAssertTrue(partnerNameField.exists, "Partner name field is missing on Sharing tab")
        capture(app, named: "d2-sharing-names-evidence")

        // #10: Chapter picker exposes Select All / Clear.
        let addChapters = app.descendants(matching: .any).matching(identifier: "sharing.chapters.add").firstMatch
        let manageChapters = app.descendants(matching: .any).matching(identifier: "sharing.chapters.manage").firstMatch
        let pickerTrigger = addChapters.exists ? addChapters : manageChapters
        XCTAssertTrue(pickerTrigger.waitForExistence(timeout: launchTimeout), "No button to open the sharing chapter picker")
        pickerTrigger.click()

        let selectAll = app.descendants(matching: .any).matching(identifier: "sharing.chapters.select-all").firstMatch
        let clear = app.descendants(matching: .any).matching(identifier: "sharing.chapters.clear").firstMatch
        XCTAssertTrue(selectAll.waitForExistence(timeout: launchTimeout), "Chapter picker has no Select All button")
        XCTAssertTrue(clear.exists, "Chapter picker has no Clear button")
        if selectAll.isEnabled {
            selectAll.click()
        }
        XCTAssertTrue(clear.isEnabled, "Clear stayed disabled after selecting all chapters")
        clear.click()
        capture(app, named: "d2-chapter-picker-evidence")
        questionButton("取消", in: app).click()

        // #36 & #37: Backup & About exposes Back Up Now, Show in Finder, and the Moving to a new Mac guide.
        app.showSettingsTab(.backupAbout)
        let backUpNow = app.descendants(matching: .any).matching(identifier: "settings.backup-now").firstMatch
        let showInFinder = app.descendants(matching: .any).matching(identifier: "settings.backup-show-in-finder").firstMatch
        let guide = app.descendants(matching: .any).matching(identifier: "settings.backup-new-mac-guide").firstMatch
        XCTAssertTrue(backUpNow.waitForExistence(timeout: launchTimeout), "Backup section has no Back Up Now button")
        XCTAssertTrue(showInFinder.exists, "Backup section has no Show in Finder button")
        XCTAssertTrue(guide.exists, "Backup section has no Moving to a new Mac guide")

        guide.click()
        let iCloudStep = app.descendants(matching: .any).matching(identifier: "settings.backup-new-mac-icloud").firstMatch
        let offlineStep = app.descendants(matching: .any).matching(identifier: "settings.backup-new-mac-offline").firstMatch
        XCTAssertTrue(iCloudStep.waitForExistence(timeout: launchTimeout), "Expanded guide does not show the iCloud step")
        XCTAssertTrue(offlineStep.exists, "Expanded guide does not show the offline backup step")
        capture(app, named: "d2-backup-guide-evidence")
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

    /// Checks that the line with this identifier says `text`, waiting up to
    /// `launchTimeout`: a new try clears a line before it says why again.
    /// The line is found by its identifier, not by reading every label and
    /// value of the whole app, which can time out.
    private func assertLine(_ identifier: String, says text: String, in app: XCUIApplication, _ message: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        let said = lineWords(identifier, saying: text, in: app)
        XCTAssertTrue(said.contains(text), "\(message): \(said)", file: file, line: line)
    }

    /// What the line with this identifier reads (its words can sit on the
    /// line or on its text), once it says `text` or after `launchTimeout`.
    private func lineWords(_ identifier: String, saying text: String, in app: XCUIApplication) -> String {
        let line = app.descendants(matching: .any).matching(identifier: identifier)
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

    /// `state`: the launch arguments that put the Sharing page in the state
    /// under test.
    private func launch(as state: [String] = ["-MomentsUITestStorageFull"]) -> XCUIApplication {
        let app = XCUIApplication()
        let language: [String] = ["-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchArguments = language + state
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: launchTimeout), "Moments is not the frontmost app")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: launchTimeout), "Moments opened no window")
        app.openSettings()
        // Sharing has a tab of its own in Settings.
        app.showSettingsTab(.sharing)
        return app
    }

    /// The line of the Sharing section's Sync row that says what went wrong.
    private func troubleLine(in app: XCUIApplication) -> XCUIElement {
        let page = app.descendants(matching: .any).matching(identifier: "settings.page").firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: launchTimeout), "Settings did not open")
        let line = app.descendants(matching: .any).matching(identifier: "sharing.sync-trouble").firstMatch
        _ = line.waitForExistence(timeout: launchTimeout)
        return line
    }

    /// "Send Diagnostics…" beside the Sync row.
    private func sendDiagnostics(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "sharing.send-diagnostics").firstMatch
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
