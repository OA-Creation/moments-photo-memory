import XCTest

/// A save that fails is never silent: the strip at the bottom of the window
/// says so, what was typed stays on screen, and Try Again saves it. And
/// Settings says which version this is.
final class MomentsSaveProblemUITests: XCTestCase {
    private let launchTimeout: TimeInterval = 30

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testAFailedRenameShowsTheStripKeepsTheNameAndTryAgainSaves() {
        // The first save made by the in-place chapter title fails.
        let app = launch(extraArguments: ["-MomentsUITestFailSaveIn", "EditableTripTitle.swift"])
        let title = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trip.title."))
            .firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: launchTimeout), "The Library has no chapter title")
        let tripID = String(title.identifier.dropFirst("trip.title.".count))
        title.doubleClick()
        let field = element(in: app, identifier: "trip.rename.\(tripID)")
        XCTAssertTrue(field.waitForExistence(timeout: launchTimeout), "Double-click did not start renaming")
        field.typeKey("a", modifierFlags: .command)
        field.typeText("Synthetic unsaved title\r")

        let strip = element(in: app, identifier: "save.problem")
        XCTAssertTrue(strip.waitForExistence(timeout: launchTimeout), "A failed save showed nothing")
        // What was typed is still there.
        let renamed = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR value CONTAINS %@)", "trip.title.\(tripID)", "Synthetic unsaved title", "Synthetic unsaved title"))
            .firstMatch
        XCTAssertTrue(renamed.waitForExistence(timeout: launchTimeout), "The new name was lost when saving failed")
        capture(app, named: "save-problem-01-strip")

        element(in: app, identifier: "save.problem.retry").click()
        XCTAssertTrue(waitForDisappearance(strip), "Try Again did not save")
        XCTAssertTrue(renamed.exists, "The name went after saving")
    }

    func testAFailedMemoryStaysInItsFieldAndTryAgainSavesIt() {
        // The first save of a memory under a photo fails.
        let app = launch(extraArguments: ["-MomentsUITestFailSaveIn", "LibraryView.swift"])
        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
            .firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: launchTimeout), "The Library has no photo")
        let photoID = String(photo.identifier.dropFirst("library.photo.".count))
        let memory = element(in: app, identifier: "library.memory.\(photoID)")
        XCTAssertTrue(memory.waitForExistence(timeout: launchTimeout))
        memory.click()
        // No Return: Return would save again (see the next test).
        memory.typeText("Synthetic unsaved memory")

        let strip = element(in: app, identifier: "save.problem")
        XCTAssertTrue(strip.waitForExistence(timeout: launchTimeout), "A failed save showed nothing")
        XCTAssertTrue((memory.value as? String ?? "").contains("Synthetic unsaved memory"), "The memory was lost when saving failed")
        capture(app, named: "save-problem-03-memory")

        element(in: app, identifier: "save.problem.retry").click()
        XCTAssertTrue(waitForDisappearance(strip), "Try Again did not save")
        XCTAssertTrue((memory.value as? String ?? "").contains("Synthetic unsaved memory"), "The memory went after saving")
    }

    func testAMemoryWhoseSaveFailedWhileTypingIsSavedOnReturn() {
        let app = launch(extraArguments: ["-MomentsUITestFailSaveIn", "LibraryView.swift"])
        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
            .firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: launchTimeout), "The Library has no photo")
        let photoID = String(photo.identifier.dropFirst("library.photo.".count))
        let memory = element(in: app, identifier: "library.memory.\(photoID)")
        XCTAssertTrue(memory.waitForExistence(timeout: launchTimeout))
        memory.click()
        // No Return yet: the save made while typing fails.
        memory.typeText("Synthetic memory saved later")
        let strip = element(in: app, identifier: "save.problem")
        XCTAssertTrue(strip.waitForExistence(timeout: launchTimeout), "A failed save while typing showed nothing")

        // Return ends typing and saves the words that were kept.
        memory.typeText("\r")
        XCTAssertTrue(waitForDisappearance(strip), "Return did not save the kept words")
        XCTAssertTrue((memory.value as? String ?? "").contains("Synthetic memory saved later"), "The memory went after saving")
    }

    func testTheStripCanBeClosed() {
        let app = launch(extraArguments: ["-MomentsUITestFailSaveIn", "EditableTripTitle.swift"])
        let title = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trip.title."))
            .firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: launchTimeout))
        let tripID = String(title.identifier.dropFirst("trip.title.".count))
        title.doubleClick()
        let field = element(in: app, identifier: "trip.rename.\(tripID)")
        XCTAssertTrue(field.waitForExistence(timeout: launchTimeout))
        field.typeKey("a", modifierFlags: .command)
        field.typeText("Synthetic closed notice\r")
        let strip = element(in: app, identifier: "save.problem")
        XCTAssertTrue(strip.waitForExistence(timeout: launchTimeout))
        element(in: app, identifier: "save.problem.close").click()
        XCTAssertTrue(waitForDisappearance(strip), "Close left the strip")
    }

    func testSettingsShowsTheVersionAndDiagnostics() {
        let app = launch(extraArguments: [])
        app.openSettings()
        let version = element(in: app, identifier: "settings.about-version")
        let page = element(in: app, identifier: "settings.page")
        XCTAssertTrue(page.waitForExistence(timeout: launchTimeout), "Settings did not open")
        // About is the last section of the Backup & About tab: show the tab
        // and scroll down to it.
        app.showSettingsTab(.backupAbout)
        // A lazy list may not have built the last section yet: scroll until
        // it exists and can be clicked.
        for _ in 0..<8 where !(version.exists && version.isHittable) {
            page.scroll(byDeltaX: 0, deltaY: -400)
        }
        XCTAssertTrue(version.waitForExistence(timeout: launchTimeout), "Settings has no version")
        let text = (version.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? version.label
        XCTAssertTrue(text.contains("Version"), "Unexpected version text: \(text)")
        XCTAssertTrue(element(in: app, identifier: "settings.about-send-diagnostics").exists, "No Send Diagnostics button")
        XCTAssertFalse(element(in: app, identifier: "settings.about-export-diagnostics").exists, "Redundant Export Diagnostics button should be removed")
        XCTAssertTrue(element(in: app, identifier: "settings.about-show-library").exists, "No Show in Finder button")
        let privacy: XCUIElement = element(in: app, identifier: "settings.about-privacy")
        XCTAssertTrue(privacy.exists, "No Privacy Policy button")
        capture(app, named: "save-problem-02-settings-about")
        for _ in 0..<4 where !privacy.isHittable { page.scroll(byDeltaX: 0, deltaY: -200) }
        privacy.click()
        let sheet: XCUIElement = element(in: app, identifier: "privacy.sheet")
        XCTAssertTrue(sheet.waitForExistence(timeout: launchTimeout), "Privacy Policy did not open")
        XCTAssertTrue(app.staticTexts["Your photos and words"].exists, "The policy has no text")
        element(in: app, identifier: "privacy.done").click()
        XCTAssertTrue(waitForDisappearance(sheet), "Done left the Privacy Policy open")
    }

    /// "Send Diagnostics…" shows the whole report before anything is sent,
    /// and a failed send keeps it and offers Retry and Save as File. The
    /// test host ends in .invalid, which never resolves, so nothing leaves
    /// the runner. Chinese, as the two people use it.
    func testSendDiagnosticsShowsTheReportFirstAndSurvivesAFailedSend() {
        let app = XCUIApplication()
        // The CI screen is shorter than the Settings window, so its last row
        // can't be clicked: the button opens the sheet by itself when shown.
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-MomentsFeedbackHostForTesting", "diagnostics.invalid",
            "-MomentsUITestOpensSendDiagnostics", "YES",
        ]
        app.launch()
        app.openSettings()
        let page = element(in: app, identifier: "settings.page")
        XCTAssertTrue(page.waitForExistence(timeout: launchTimeout), "Settings did not open")
        // Send Diagnostics is in About, on the Backup & About tab.
        app.showSettingsTab(.backupAbout)
        let send = element(in: app, identifier: "settings.about-send-diagnostics")
        for _ in 0..<8 where !send.exists {
            page.scroll(byDeltaX: 0, deltaY: -400)
        }
        XCTAssertTrue(send.waitForExistence(timeout: launchTimeout), "Settings has no Send Diagnostics button")

        let sheet = element(in: app, identifier: "diagnostics.send-sheet")
        XCTAssertTrue(sheet.waitForExistence(timeout: launchTimeout), "Send Diagnostics did not open")
        let preview = element(in: app, identifier: "diagnostics.preview")
        XCTAssertTrue(preview.waitForExistence(timeout: launchTimeout), "No report preview")
        capture(app, named: "send-diagnostics-01-preview-evidence")
        let text = (preview.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? preview.label
        XCTAssertTrue(text.contains("Moments diagnostics"), "Unexpected preview: \(text)")
        XCTAssertTrue(text.contains("sync:"), "The preview has no sync section: \(text)")
        // An unsigned build never reaches iCloud; the sheet may open before
        // that is known, so it says either.
        XCTAssertTrue(text.contains("state: unavailable") || text.contains("state: checking"), "An unsigned build cannot be shared: \(text)")
        XCTAssertTrue(element(in: app, identifier: "diagnostics.save-file").waitForExistence(timeout: 10), "No Save as File button")
        let sendButton = element(in: app, identifier: "diagnostics.send")
        XCTAssertTrue(sendButton.waitForExistence(timeout: 10), "No Send button")

        sendButton.click()
        let failed = element(in: app, identifier: "diagnostics.send-failed")
        XCTAssertTrue(failed.waitForExistence(timeout: 40), "A send to an unreachable host did not fail")
        XCTAssertTrue(preview.exists, "The report went away after a failed send")
        XCTAssertTrue(element(in: app, identifier: "diagnostics.send").exists, "No Retry after a failed send")
        capture(app, named: "send-diagnostics-02-failed-evidence")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitForDisappearance(sheet), "Cancel left the sheet open")
    }

    // MARK: Helpers

    private func launch(extraArguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-AppleLanguages", "(en)", "-AppleLocale", "en"] + extraArguments
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: launchTimeout), "Moments is not the frontmost app")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: launchTimeout), "Moments opened no window")
        app.openMomentsLibrary(timeout: launchTimeout)
        return app
    }

    private func element(in app: XCUIApplication, identifier: String) -> XCUIElement {
        app.assertForeground()
        return app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func waitForDisappearance(_ element: XCUIElement) -> Bool {
        let gone = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(for: [expectation(for: gone, evaluatedWith: element)], timeout: launchTimeout) == .completed
    }

    private func capture(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
