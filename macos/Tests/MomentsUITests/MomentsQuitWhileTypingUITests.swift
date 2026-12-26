import XCTest

/// Command-Q while words are still in a field: they are there at the next
/// launch. Fields that save at different moments: a chapter's line and a
/// chapter's name (on leaving the field), a photo's memory, a reply in Daily,
/// a comment and an unsealed letter (after a pause). A throwaway on-disk library with
/// synthetic photos.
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

    func testQuittingKeepsAnUnsentDailyReply() throws {
        let id = "recent.daily.replyField.demo-daily-partner-1"
        try launch(["-MomentsUITestStressCount", "12", "-MomentsUITestMacDailyFeed"])
        element("sidebar.recent").click()
        let field = element(id)
        XCTAssertTrue(field.exists, "The seeded daily moment has no reply field")
        field.click()
        field.typeText("Synthetic half a rep")
        quit()

        try launch()
        element("sidebar.recent").click()
        let kept = element(id)
        XCTAssertTrue(kept.exists, "The daily moment is gone after the relaunch")
        XCTAssertEqual(kept.value as? String, "Synthetic half a rep", "The reply's last words were lost on quitting")
    }

    func testQuittingKeepsAnUnsentCommentUntilItIsSent() throws {
        try launch(["-MomentsUITestStressCount", "12"])
        element("sidebar.library").click()
        let memory = first("library.memory.")
        XCTAssertTrue(memory.waitForExistence(timeout: timeout), "No memory line under a photo")
        let photoID = String(memory.identifier.dropFirst("library.memory.".count))
        element("library.memory.\(photoID)").click()
        element("library.memory.\(photoID)").typeText("Synthetic memory")
        element("library.memory.\(photoID)").typeKey(.return, modifierFlags: [])
        openComment(onPhoto: photoID).typeText("Synthetic half a com")
        quit()

        try launch()
        let kept = openComment(onPhoto: photoID)
        XCTAssertEqual(kept.value as? String, "Synthetic half a com", "The comment's last words were lost on quitting")
        kept.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(first("library.comment.reply.").waitForExistence(timeout: timeout), "Return did not send the comment")
        // A second one right after it: the field takes words again.
        let again = first("library.comment.new.")
        XCTAssertTrue(again.waitForExistence(timeout: timeout), "The field did not close after sending")
        again.click()
        let second = first("library.comment.field.")
        XCTAssertTrue(second.waitForExistence(timeout: timeout), "Write back opened no field after sending")
        second.click()
        second.typeText("Synthetic second comment")
        XCTAssertEqual(second.value as? String, "Synthetic second comment", "The field takes no second comment")
        second.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(second.waitForNonExistence(timeout: timeout), "The field did not close after the second comment")
        XCTAssertTrue(text("Synthetic second comment").waitForExistence(timeout: timeout), "The second comment was not sent")
        quit()

        try launch()
        XCTAssertEqual(openComment(onPhoto: photoID).value as? String ?? "", "", "A sent comment waits in the field again")
        XCTAssertTrue(first("library.comment.reply.").exists, "The sent comment is gone")
    }

    func testQuittingKeepsAnUnsealedLetter() throws {
        try launch(["-MomentsUITestStressCount", "12", "-MomentsCoupleRituals", "YES"])
        openNewLetter()
        let letter = element("capsule.seal.text")
        letter.click()
        letter.typeText("Synthetic unsealed words")
        app.assertForeground()
        app.typeKey("q", modifierFlags: .command)
        // macOS may refuse to quit while a sheet is open. Then nothing is lost:
        // the letter stays open, and by now the pause has kept it.
        if !app.wait(for: .notRunning, timeout: 5) {
            XCTAssertEqual(letter.value as? String, "Synthetic unsealed words", "Command-Q took the letter's words")
            app.terminate()
        }

        try launch(["-MomentsCoupleRituals", "YES"])
        openNewLetter()
        XCTAssertEqual(element("capsule.seal.text").value as? String, "Synthetic unsealed words", "The letter's last words were lost on quitting")
    }

    /// Opens the photo and its empty or waiting comment field.
    private func openComment(onPhoto id: String) -> XCUIElement {
        element("sidebar.library").click()
        element("library.photo.\(id)").doubleClick()
        let writeBack = first("library.comment.new.")
        XCTAssertTrue(writeBack.waitForExistence(timeout: timeout), "No Write back under the photo's memory")
        // The info column scrolls when the button lies below its end.
        let viewer = element("viewer"), date = app.buttons["viewer.date"]
        if writeBack.frame.maxY > viewer.frame.maxY - 12, date.exists {
            date.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).scroll(byDeltaX: 0, deltaY: -300)
        }
        writeBack.click()
        let field = first("library.comment.field.")
        XCTAssertTrue(field.waitForExistence(timeout: timeout), "Write back opened no field")
        field.click()
        return field
    }

    private func openNewLetter() {
        element("sidebar.recent").click()
        element("recent.more").click()
        element("recent.more.capsules").click()
        element("recent.capsules.emptyCompose").click()
        XCTAssertTrue(element("capsule.seal.text").exists, "No new letter opened")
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
