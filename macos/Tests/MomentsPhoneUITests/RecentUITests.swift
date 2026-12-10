import XCTest

/// UI tests for the iPhone Recent tab in stage 1 (mock-up A2): "What's new",
/// "Not written yet", opening a photo from either section, and empty/unshared
/// states on synthetic data.
final class RecentUITests: PhoneUITestCase {
    func testRecentShowsWhatsNewAndUnwrittenAndOpensPhoto() {
        launch()
        expect("recent.title", "the Recent heading did not appear")
        expect("recent.whatsNew.card", "the What's new card did not appear")
        expect("recent.unwritten.heading", "the Not written yet heading did not appear")

        let firstUpdate: XCUIElement = expect("recent.update", "no update row appeared in What's new")
        firstUpdate.tap()
        expect("writing.memory.opened", "tapping an update row did not open its memory on the photo page")

        let backButton: XCUIElement = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backButton.waitForExistence(timeout: timeout), "back button missing on the photo page")
        backButton.tap()

        let unwrittenCard: XCUIElement = expect("recent.unwritten.card", "no unwritten chapter card appeared")
        unwrittenCard.tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.whatsNew.card").firstMatch
                .waitForNonExistence(timeout: timeout),
            "tapping an unwritten card did not navigate away from Recent to the writing page"
        )
        XCTAssertTrue(
            app.navigationBars.buttons.element(boundBy: 0).waitForExistence(timeout: timeout),
            "back button missing after opening an unwritten photo"
        )
    }

    func testRecentEmptyAndNotSharedStates() {
        launch(scenario: "empty")
        expect("recent.empty", "empty library did not show the Recent empty state")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.whatsNew.card").firstMatch.exists,
            "empty library should not show What's new"
        )

        app.terminate()
        launch(scenario: "notShared")
        expect("chapters.noShared", "unshared phone did not show the no-shared-chapters view on Recent")
    }
}
