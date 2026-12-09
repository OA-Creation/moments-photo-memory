import XCTest

/// UI tests for the iPhone Chapters page and its glass filter sheet (package U1).
final class ChaptersUITests: PhoneUITestCase {
    func testChaptersListShowsCardsAndOpensChapter() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")

        let firstCard: XCUIElement = expect("chapters.card", "Chapters did not show any chapter card")
        let cards: XCUIElementQuery = app.descendants(matching: .any).matching(identifier: "chapters.card")
        XCTAssertEqual(cards.count, 3, "threeChapters scenario should show three chapter cards")
        XCTAssertTrue(firstCard.label.contains("Shared"), "shared chapter card should announce Shared: \(firstCard.label)")

        let countLabel: XCUIElement = expect("chapters.count", "chapter count label is missing")
        XCTAssertEqual(countLabel.label, "3 chapters")

        firstCard.tap()
        expect("chapter.photo", "tapping a chapter card did not open the chapter reading page")
    }

    func testFilterSheetFiltersChaptersAndUpdatesBadge() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.card", "Chapters did not show any chapter card")

        let filterButton: XCUIElement = expect("chapters.filter.open", "Filter toolbar button is missing")
        XCTAssertEqual(filterButton.label, "Filter")
        filterButton.tap()

        expect("chapters.filter.sheet", "Filter sheet did not appear")
        expect("chapters.filter.memory.unwritten", "Unwritten memory segment is missing").tap()

        expect("chapters.filter.date", "Date row is missing in filter sheet").tap()
        expect("chapters.filter.choice.all", "Date picker did not open")
        let firstDateOption: XCUIElement = app.buttons
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "chapters.filter.choice.date."))
            .firstMatch
        XCTAssertTrue(firstDateOption.waitForExistence(timeout: timeout), "Date picker has no month options")
        firstDateOption.tap()

        let showButton: XCUIElement = expect("chapters.filter.show", "Show photos button is missing")
        showButton.tap()

        let updatedFilterButton: XCUIElement = expect("chapters.filter.open", "Filter button disappeared after applying")
        XCTAssertEqual(updatedFilterButton.label, "Filter (2)")

        let filteredCards: XCUIElementQuery = app.descendants(matching: .any).matching(identifier: "chapters.card")
        XCTAssertEqual(filteredCards.count, 1, "Filtering by one month should show one chapter")

        // Turning on favorites with no favorited demo photos shows the empty filtered state and Clear filters.
        updatedFilterButton.tap()
        expect("chapters.filter.sheet", "Filter sheet did not reopen")
        let favoritesSwitch: XCUIElement = app.switches["chapters.filter.favorites"].firstMatch
        if favoritesSwitch.waitForExistence(timeout: 5) {
            let innerSwitch: XCUIElement = favoritesSwitch.switches.firstMatch
            if innerSwitch.exists {
                innerSwitch.tap()
            } else {
                favoritesSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5)).tap()
            }
        } else {
            expect("chapters.filter.favorites", "Favorites toggle is missing").tap()
        }
        expect("chapters.filter.apply", "Apply button is missing").tap()

        expect("chapters.emptyFiltered", "Empty filtered state did not appear")
        expect("chapters.filter.clear", "Clear filters button is missing").tap()

        expect("chapters.card", "Chapters did not return after clearing filters")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "chapters.card").count, 3)
        XCTAssertEqual(expect("chapters.filter.open", "Filter button missing after clearing").label, "Filter")
    }

    func testNotSharedAndJoiningStates() {
        launch(scenario: "notShared")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.noShared", "notShared scenario should show NoSharedChaptersView")

        app.terminate()
        launch(scenario: "joining")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.joining", "joining scenario should show JoiningBanner")
    }
}
