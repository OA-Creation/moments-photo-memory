import XCTest

/// UI tests for the iPhone chapter reading page (package U2, mock-ups A4, A4b, N3).
/// Each test keeps to one launch on the synthetic three-chapter library.
final class ChapterReadUITests: PhoneUITestCase {
    func testChapterReadCoverDaysScrollAndOpensPhoto() {
        launch(open: "chapter/journeyB")

        expect("chapter.cover", "the chapter cover did not appear")
        expect("chapter.cover.title", "the cover title did not appear")
        expect("chapter.cover.subtitle", "the cover date and count subtitle did not appear")
        expect("chapter.cover.shared", "the shared badge did not appear on the cover")
        expect("chapter.day", "no day section appeared under the cover")
        expect("chapter.photo", "no photo appeared in the chapter")

        let scrollView: XCUIElement = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: timeout), "the chapter scroll view did not appear")
        for _ in 0..<5 {
            scrollView.swipeUp()
            settle(0.3)
            if find("chapter.bar.title", timeout: 1) != nil && find("chapter.comment", timeout: 1) != nil {
                break
            }
        }

        expect("chapter.bar.title", "scrolling past the cover did not collapse the title into the top bar")
        expect("chapter.writeDay", "scrolling past the cover did not show the bottom write-about-day bar")
        expect("chapter.memory", "inline photo memories did not appear while reading")
        expect("chapter.comment", "indented replies under a memory did not appear")

        let replyButton: XCUIElement = expect("chapter.comment.reply", "the Reply button under a comment thread did not appear")
        replyButton.tap()
        expect("writing.memory.opened", "tapping Reply did not open the photo page at that memory")
    }

    func testChapterReadFilterSheetFiltersPhotos() {
        launch(open: "chapter/journeyB")

        let filterButton: XCUIElement = expect("chapter.filter", "the Filter button did not appear on the cover")
        filterButton.tap()

        expect("chapter.filterSheet", "tapping Filter did not open the filter sheet")
        let writtenOption: XCUIElement = app.buttons["Written"].firstMatch
        XCTAssertTrue(writtenOption.waitForExistence(timeout: timeout), "the Written memory filter option did not appear")
        writtenOption.tap()

        expect("chapter.filter.apply", "the apply button in the filter sheet did not appear").tap()

        let updatedFilter: XCUIElement = expect("chapter.filter", "the Filter button disappeared after applying")
        XCTAssertTrue(
            updatedFilter.label.contains("1"),
            "the Filter button label did not show the active filter count: \(updatedFilter.label)"
        )
        expect("chapter.memory", "filtering to Written memories did not surface the written photo")

        let photos: [XCUIElement] = app.descendants(matching: .any).matching(identifier: "chapter.photo").allElementsBoundByIndex
        let tappablePhoto: XCUIElement = photos.first(where: { $0.exists && $0.isHittable }) ?? expect("chapter.photo", "no written photo appeared")
        tappablePhoto.tap()
        expect("writing.memory", "tapping a photo did not open the photo page")
    }
}
