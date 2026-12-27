import XCTest

/// The owner's pages for sharing a chapter with friends on the iPhone, on
/// made-up chapters (`ChapterFriendsSamples`): `journeyB` is shared with Ben
/// and has an open invitation; `journeyA` is not shared.
final class ChapterFriendsOwnerUITests: PhoneUITestCase {
    private static let samples = "-MomentsUITestChapterFriends"

    func testChoosesPhotosSharesThemAndAsksBeforeTheLink() {
        openSheet(of: "journeyA")
        let share: XCUIElement = scrolledTo("owner-chapter.share")
        XCTAssertEqual(share.label, "Share 6 photos")
        expect("owner-chapter.left-out", "The page hides what stays out")
        let photo: XCUIElement = expect("owner-chapter.photo.D0002", "A photo of the chapter is missing")
        // Slowly, and only while it is out of sight: a pull at the top closes the sheet.
        for _ in 0..<4 where !photo.isHittable { app.swipeDown(velocity: .slow) }
        photo.tap()
        XCTAssertTrue(app.descendants(matching: .any)["owner-chapter.words-with-photos"].waitForNonExistence(timeout: timeout),
                      "Words stay on the page without their photo")
        let five: XCUIElement = scrolledTo("owner-chapter.share")
        XCTAssertEqual(five.label, "Share 5 photos")
        five.tap()

        expect("owner-chapter.invite", "Sharing did not lead to the people").tap()
        XCTAssertTrue(app.buttons["Make the link"].firstMatch.waitForExistence(timeout: timeout), "Inviting asks nothing first")
    }

    func testTakesOutRemovesAndStops() {
        openSheet(of: "journeyB")
        let removeBen: XCUIElement = expect("owner-chapter.remove.ben", "Ben is not in the list")
        removeBen.tap()
        answer("Remove")
        XCTAssertTrue(removeBen.waitForNonExistence(timeout: timeout), "Ben is still in the list")

        scrolledTo("owner-chapter.take-out").tap()
        expect("owner-chapter.photo.D0015", "A shared photo is missing").tap()
        scrolledTo("owner-chapter.take-out.confirm").tap()
        XCTAssertTrue(app.staticTexts["Shared photos · 4"].waitForExistence(timeout: timeout))

        scrolledTo("owner-chapter.stop").tap()
        answer("Stop sharing")
        XCTAssertTrue(app.descendants(matching: .any)["owner-chapter.close"].waitForNonExistence(timeout: timeout),
                      "The page stays open after its chapter ended")
    }

    /// With no connection nobody is removed, and the page says so.
    func testOfflineSaysTheFriendIsStillIn() {
        openSheet(of: "journeyB", more: ["-MomentsUITestChapterFriendsOffline"])
        expect("owner-chapter.remove.ben", "Ben is not in the list").tap()
        answer("Remove")
        let problem: String = expect("owner-chapter.problem", "The page does not say what went wrong").label
        XCTAssertTrue(problem.contains("Ben hasn't been removed"), "Unexpected: \(problem)")
        XCTAssertTrue(app.descendants(matching: .any)["owner-chapter.remove.ben"].exists)
    }

    /// Gone from the library but not deleted here: asked once, ended only then.
    func testAChapterGoneFromTheLibraryAsks() {
        launch(more: [Self.samples, "-MomentsUITestChapterFriendsMissing"])
        XCTAssertTrue(openTab("tab.chapters"), "Chapters tab is missing")
        XCTAssertTrue(app.alerts.buttons["Keep sharing"].waitForExistence(timeout: timeout), "Nobody asks about the chapter")
        app.alerts.buttons["Stop sharing"].tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: timeout))
    }

    private func openSheet(of chapterID: String, more: [String] = []) {
        launch(open: "chapter/\(chapterID)", more: [Self.samples] + more)
        expect("chapter.more", "The chapter has no More menu").tap()
        expect("chapter.more.friends", "The menu has nothing about friends").tap()
        expect("owner-chapter.close", "The page did not open")
    }

    /// Scrolls the page until the element can be pressed.
    @discardableResult
    private func scrolledTo(_ identifier: String) -> XCUIElement {
        let element: XCUIElement = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        for _ in 0..<6 where !(element.exists && element.isHittable) {
            app.swipeUp()
            settle(0.3)
        }
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "Missing \(identifier)")
        return element
    }

    private func answer(_ title: String) {
        let button: XCUIElement = app.buttons[title].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: timeout), "No answer \(title)")
        button.tap()
    }
}
