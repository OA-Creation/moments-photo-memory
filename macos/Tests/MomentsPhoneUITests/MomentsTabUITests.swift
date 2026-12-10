import XCTest

/// UI tests for the iPhone Moments tab (stage 3 · tab 3): section headers,
/// 3-column photo grid, filter sheet, empty states, and navigation to
/// `WritingPage` and `ChapterReadPage`.
final class MomentsTabUITests: PhoneUITestCase {
    func testMomentsTabShowsGridFilterAndOpensPhotoAndChapter() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")

        expect("moments.title", "Moments hero title is missing")
        expect("moments.count", "Moments photo count label is missing")
        let firstHeader: XCUIElement = expect("moments.section.header", "Moments section header is missing")
        let firstPhoto: XCUIElement = expect("moments.photo", "Moments photo grid tile is missing")

        // Open filter sheet, toggle favorites only (empty on fresh seed), then clear.
        let filterButton: XCUIElement = expect("moments.filter.open", "Moments filter button is missing")
        filterButton.tap()
        expect("chapters.filter.sheet", "Filter sheet did not appear from Moments")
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
        expect("moments.emptyFiltered", "Empty filtered state did not appear")
        expect("moments.filter.clear", "Clear filters button is missing").tap()
        expect("moments.photo", "Photos did not return after clearing filter")

        // Tapping a photo opens WritingPage.
        firstPhoto.tap()
        expect("writing.back", "Tapping a Moments photo did not open WritingPage").tap()
        expect("moments.section.header", "Moments did not reappear after closing WritingPage")

        // Tapping a chapter section header opens ChapterReadPage.
        firstHeader.tap()
        expect("chapter.photo", "Tapping a Moments section header did not open ChapterReadPage")
    }

    func testMomentsTabEmptyLibraryShowsWarmEmptyState() {
        launch(scenario: "empty")
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        expect("moments.empty", "Empty library should show PaperEmptyState on Moments tab")
    }
}
