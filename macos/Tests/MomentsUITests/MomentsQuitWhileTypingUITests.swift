import XCTest

/// Command-Q while words are still in a field: they are there at the next
/// launch. Three fields that save at different moments: a chapter's line and
/// a chapter's name (on leaving the field) and a photo's memory (after a
/// pause). A throwaway on-disk library with synthetic photos.
final class MomentsQuitWhileTypingUITests: XCTestCase {
    private let timeout: TimeInterval = 20
    private var folder: URL?
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-ui-quit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.folder = folder
    }

    override func tearDown() {
        app.terminate()
        if let folder { try? FileManager.default.removeItem(at: folder) }
        super.tearDown()
    }

    func testQuittingKeepsTheWordsStillBeingTyped() throws {
        // A chapter's line.
        try launch(["-MomentsUITestStressCount", "12"])
        openChapter()
        let line = element("trips.memory.trip")
        XCTAssertTrue(line.waitForExistence(timeout: timeout), "The chapter has no line to write on")
        line.click()
        line.typeText("Synthetic chapter line")
        quit()

        try launch()
        openChapter()
        XCTAssertTrue(text("Synthetic chapter line").waitForExistence(timeout: timeout), "The chapter's line was lost on quitting")

        // The chapter's name, in the Library.
        element("sidebar.library").click()
        let title = first("trip.title.")
        XCTAssertTrue(title.waitForExistence(timeout: timeout), "The Library shows no chapter name")
        title.doubleClick()
        let field = first("trip.rename.")
        XCTAssertTrue(field.waitForExistence(timeout: timeout), "Double-click did not start renaming")
        field.typeKey("a", modifierFlags: .command)
        field.typeText("Synthetic new name")
        quit()

        try launch()
        element("sidebar.library").click()
        XCTAssertTrue(text("Synthetic new name").waitForExistence(timeout: timeout), "The chapter's name was lost on quitting")

        // A photo's memory.
        let memory = first("library.memory.")
        XCTAssertTrue(memory.waitForExistence(timeout: timeout), "No memory line under a photo")
        let memoryID = memory.identifier
        element(memoryID).click()
        // The field opens over the grid, under the same identifier.
        element(memoryID).typeText("Synthetic last words")
        quit()

        try launch()
        element("sidebar.library").click()
        let kept = element(memoryID)
        XCTAssertTrue(kept.waitForExistence(timeout: timeout))
        XCTAssertEqual(kept.value as? String, "Synthetic last words", "The memory's last words were lost on quitting")
    }

    private func launch(_ arguments: [String] = []) throws {
        let folder: URL = try XCTUnwrap(folder)
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(en)", "-AppleLocale", "en",
            "-MomentsUITestStoreDirectory", folder.path,
        ] + arguments
        app.launch()
        app.activate()
        app.assertForeground()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments opened no window")
    }

    private func quit() {
        app.assertForeground()
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: timeout), "Command-Q did not quit Moments")
    }

    private func openChapter() {
        element("sidebar.trips").click()
        let card = element("trips.card.stress-demo-trip")
        XCTAssertTrue(card.waitForExistence(timeout: timeout), "The synthetic chapter has no card")
        card.click()
    }

    private func element(_ identifier: String) -> XCUIElement {
        let found = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        _ = found.waitForExistence(timeout: timeout)
        return found
    }

    private func first(_ prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
    }

    private func text(_ words: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", words, words)).firstMatch
    }
}
