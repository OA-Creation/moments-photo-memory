import XCTest

/// When the library can't be opened, the window says why and offers a way
/// on, and Settings still has Backup while Sharing says the library isn't
/// open (`docs/design/approved/library-open.md`). The app is told which
/// reason to show (`-MomentsUITestOpenProblem`) and opens no library at
/// all; a throwaway folder stands in for the library's folder.
final class MomentsLibraryUnopenedUITests: XCTestCase {
    private let launchTimeout: TimeInterval = 30
    private var app = XCUIApplication()
    private var folder: URL?

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        let folder: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-unopened-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.folder = folder
    }

    override func tearDown() {
        app.terminate()
        if let folder { try? FileManager.default.removeItem(at: folder) }
        super.tearDown()
    }

    func testALibraryANewerVersionMadeSaysSoAndOffersABackup() throws {
        try launch(["-MomentsUITestOpenProblem", "newer"])
        XCTAssertTrue(element("store-unavailable").waitForExistence(timeout: launchTimeout), "Nothing says the library can't be opened")
        XCTAssertTrue(text("These memories were made with a newer version of Moments").exists, "The window doesn't say a newer version made it")
        XCTAssertTrue(text("Install the newer version again to open them. Your photos and memories are all there, unchanged.").exists,
                      "The window doesn't say what to do")
        XCTAssertFalse(text("Moments could not open its local store. Your existing data was left untouched.").exists,
                       "The window still says only that the library couldn't be opened")
        let restore: XCUIElement = element("store-unavailable.restore")
        XCTAssertTrue(restore.exists && restore.isEnabled, "No way to restore a backup")
        let finder: XCUIElement = element("store-unavailable.show-in-finder")
        XCTAssertTrue(finder.exists && finder.isEnabled, "No way to find the library in Finder")
        keepShot("library-unopened-newer-evidence")

        restore.click()
        XCTAssertTrue(element("backup.restore-sheet").waitForExistence(timeout: launchTimeout), "Restore from Backup… opened nothing")
        keepShot("library-unopened-restore-evidence")
        closeRestoreSheet()
    }

    func testSettingsWithoutALibraryKeepBackupAndSayWhySharingIsOff() throws {
        try launch(["-MomentsUITestOpenProblem", "other"])
        XCTAssertTrue(element("store-unavailable").waitForExistence(timeout: launchTimeout), "Nothing says the library can't be opened")
        XCTAssertTrue(element("store-unavailable.restore").isEnabled, "No way to restore a backup")
        XCTAssertFalse(text("These memories were made with a newer version of Moments").exists, "Another problem reads as a newer version's library")

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(element("settings.page").waitForExistence(timeout: launchTimeout), "Settings did not open")
        // Sharing and the backup each have a tab of their own.
        app.showSettingsTab(.sharing)
        XCTAssertTrue(element("settings.sharing-no-library").waitForExistence(timeout: launchTimeout), "Sharing doesn't say the library isn't open")
        XCTAssertTrue(text("The library isn't open").exists, "Sharing doesn't say the library isn't open")
        XCTAssertFalse(text("Sharing isn't available in this copy").exists, "Sharing gives an unsigned copy as the reason")
        app.showSettingsTab(.backupAbout)
        let restore: XCUIElement = element("settings.backup-restore")
        XCTAssertTrue(restore.waitForExistence(timeout: launchTimeout), "Settings has no Backup section")
        XCTAssertTrue(restore.isEnabled, "Restore from Backup… can't be pressed")
        let settings: XCUIElement = app.windows.containing(.any, identifier: "settings.page").firstMatch
        keepShot("library-unopened-settings-evidence", of: settings)
    }

    /// A library that could not be read was set aside and a new, empty one
    /// started: the notice that says so leads to a backup too.
    func testTheNoticeAfterALibraryWasSetAsideOffersABackup() throws {
        try launch(["-MomentsUITestLibrarySetAside"])
        let restore: XCUIElement = noticeButton("Restore from Backup…")
        XCTAssertTrue(restore.waitForExistence(timeout: launchTimeout), "The notice has no Restore from Backup…")
        keepShot("library-set-aside-notice-evidence")
        restore.click()
        XCTAssertTrue(element("backup.restore-sheet").waitForExistence(timeout: launchTimeout), "Restore from Backup… opened nothing")
        keepShot("library-set-aside-restore-evidence")
        closeRestoreSheet()
        XCTAssertFalse(restore.waitForExistence(timeout: 2), "The notice came back")
    }

    private func launch(_ arguments: [String]) throws {
        let folder: URL = try XCTUnwrap(folder)
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(en)", "-AppleLocale", "en",
            "-MomentsUITestStoreDirectory", folder.path
        ] + arguments
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: launchTimeout), "Moments is not the frontmost app")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: launchTimeout), "Moments opened no window")
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.assertForeground()
        return app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// A button of the alert or sheet on show. Not the first such button
    /// in the whole app: that can be the Touch Bar's copy, which cannot be
    /// clicked.
    private func noticeButton(_ label: String) -> XCUIElement {
        app.assertForeground()
        let types: [UInt] = [XCUIElement.ElementType.dialog.rawValue, XCUIElement.ElementType.sheet.rawValue]
        return app.descendants(matching: .any).matching(NSPredicate(format: "elementType IN %@", types)).buttons[label].firstMatch
    }

    /// Done, the restore sheet's own button.
    private func closeRestoreSheet() {
        let sheet: XCUIElement = element("backup.restore-sheet")
        let done: XCUIElement = sheet.descendants(matching: .any).matching(identifier: "backup.done").firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: launchTimeout), "The restore sheet has no Done")
        done.click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: launchTimeout), "Done did not close the restore sheet")
    }

    private func text(_ words: String) -> XCUIElement {
        let predicate = NSPredicate(format: "label == %@ OR value == %@", words, words)
        return app.descendants(matching: .any).matching(predicate).firstMatch
    }

    /// Kept with the results (and printed in the log on a GitHub Mac), for
    /// comparing with the approved after-image.
    private func keepShot(_ name: String, of window: XCUIElement? = nil) {
        let shown: XCUIElement = window ?? app.windows.firstMatch
        let attachment = XCTAttachment(screenshot: shown.exists ? shown.screenshot() : app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
