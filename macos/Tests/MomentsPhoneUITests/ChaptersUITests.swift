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
        // The memory row is the system segmented control (maple 2026-12-12).
        let unwritten: XCUIElement = app.segmentedControls.buttons["Not written yet"].firstMatch
        XCTAssertTrue(unwritten.waitForExistence(timeout: timeout), "Unwritten memory segment is missing")
        unwritten.tap()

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

    /// The filter sheet's Date and Place rows push their page inside the
    /// sheet with the system's title, and a swipe from the sheet's left edge
    /// goes back without closing it (maple 2026-12-12).
    func testFilterSubpagesPushInsideTheSheetAndSwipeBack() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.filter.open", "Filter toolbar button is missing").tap()
        expect("chapters.filter.sheet", "Filter sheet did not appear")
        XCTAssertTrue(app.navigationBars["Filter"].waitForExistence(timeout: timeout), "the sheet has no system title")

        expect("chapters.filter.place", "Place row is missing in filter sheet").tap()
        expect("chapters.filter.choice.all", "the Place page did not push in")
        XCTAssertTrue(app.navigationBars["Place"].waitForExistence(timeout: timeout), "the Place page has no system title")
        XCTAssertNil(find("chapters.filter.show", timeout: 0.5), "the Show button stayed on the Place page")

        let sheetFrame: CGRect = expect("chapters.filter.choice.all", "Place choices vanished").frame
        let window: XCUIElement = app.windows.firstMatch
        let windowFrame: CGRect = window.frame
        let y: CGFloat = (sheetFrame.minY + 30 - windowFrame.minY) / max(windowFrame.height, 1)
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 14.0 / max(windowFrame.width, 1), dy: y))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: y))
        start.press(forDuration: 0.02, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0)

        expect("chapters.filter.show", "a swipe from the left edge did not go back to the main filter page")
        XCTAssertTrue(app.navigationBars["Filter"].exists, "going back left the Filter page title")

        expect("chapters.filter.date", "Date row is missing in filter sheet").tap()
        XCTAssertTrue(app.navigationBars["Date"].waitForExistence(timeout: timeout), "the Date page did not push in")
        app.navigationBars["Date"].buttons.firstMatch.tap()
        expect("chapters.filter.show", "the system back button did not go back to the main filter page")
        expect("chapters.filter.close", "the close button is missing").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["chapters.filter.sheet"].waitForNonExistence(timeout: timeout),
            "the close button did not close the filter sheet"
        )
    }

    /// Search is the system search field (maple 2026-12-12); typing filters
    /// the chapter cards.
    func testSystemSearchFieldFiltersChapters() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.card", "Chapters did not show any chapter card")
        XCTAssertNil(find("chapters.search", timeout: 0.5), "the drawn search capsule is still on the page")

        let field: XCUIElement = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: timeout), "Chapters has no system search field")
        field.tap()
        field.typeText("journeyA")
        settle(0.5)
        XCTAssertEqual(
            app.descendants(matching: .any).matching(identifier: "chapters.card").count, 1,
            "searching a chapter's name should leave one card"
        )
    }

    /// A long press on a chapter card lifts the chapter above its menu
    /// (maple 2026-12-12) and the menu keeps Rename.
    func testLongPressOnChapterCardShowsPreviewAndMenu() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        let card: XCUIElement = expect("chapters.card", "Chapters did not show any chapter card")
        card.press(forDuration: 1.2)

        let rename: XCUIElement = app.buttons["Rename"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: timeout), "a long press on a card did not open its menu")
        expect("chapters.card.preview", "the chapter was not lifted above its menu")
        rename.tap()
        let renameAlert: XCUIElement = app.alerts.firstMatch
        XCTAssertTrue(renameAlert.waitForExistence(timeout: timeout), "Rename from the card menu did not open the native rename alert")
        XCTAssertTrue(renameAlert.textFields.firstMatch.waitForExistence(timeout: timeout), "Native rename alert did not contain a text field")
    }

    func testChapterRenameUsesNativeAlertAndSavesNewName() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        let card: XCUIElement = expect("chapters.card", "Chapters did not show any chapter card")
        card.press(forDuration: 1.2)

        let rename: XCUIElement = app.buttons["Rename"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: timeout), "a long press on a card did not open its menu")
        rename.tap()

        let alert: XCUIElement = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: timeout), "Rename should present a native system alert")
        let field: XCUIElement = alert.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: timeout), "Rename alert should contain a TextField")

        // Clear existing name and enter a fresh title.
        field.tap()
        if let existing = field.value as? String, !existing.isEmpty {
            let deleteAll = String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count)
            field.typeText(deleteAll)
        }
        field.typeText("Golden Coast")

        let saveButton: XCUIElement = alert.buttons["Save"].firstMatch
        XCTAssertTrue(saveButton.waitForExistence(timeout: timeout), "Rename alert should have a Save button")
        saveButton.tap()

        XCTAssertTrue(alert.waitForNonExistence(timeout: timeout), "Rename alert should dismiss after Save")
        XCTAssertTrue(
            app.staticTexts["Golden Coast"].firstMatch.waitForExistence(timeout: timeout),
            "renamed chapter title should appear on the chapter card"
        )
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
