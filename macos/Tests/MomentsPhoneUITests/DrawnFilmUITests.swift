import XCTest

/// Films drawn with the person's own AI, on the stand-in maker and player.
final class DrawnFilmUITests: PhoneUITestCase {
    func testAChapterBecomesAFilmAndOneSentenceChangesIt() {
        launch(open: "chapter/journeyA", more: ["-MomentsDrawnFilm", "YES", "-MomentsDrawnFilmStandIn", "fresh"])
        expect("chapter.drawnFilm", "No Film button on the cover").tap()
        expect("drawnFilm.start", "Nothing says what is sent before it starts").tap()
        expect("drawnFilm.part.s01", "The first part did not come while the rest is drawn")
        expect("drawnFilm.save", "The finished film cannot be saved")

        let wish: XCUIElement = expect("drawnFilm.wish", "No field for a change")
        wish.tap()
        wish.typeText("rounder cat\n")
        expect("drawnFilm.undo", "The change cannot be taken back").tap()
        expect("drawnFilm.style.pixel", "No looks to choose from").tap()
        let chosen: XCUIElement = app.buttons["drawnFilm.style.pixel"]
        let selected = expectation(for: NSPredicate(format: "isSelected == true"), evaluatedWith: chosen)
        wait(for: [selected], timeout: timeout)

        expect("drawnFilm.close", "No way out").tap()
        expect("chapter.drawnFilm", "Closing does not lead back to the chapter").tap()
        expect("drawnFilm.save", "The film is gone after closing the page")
    }

    func testWithTheFlagOffTheChapterLooksAsBefore() {
        launch(open: "chapter/journeyA", more: ["-MomentsDrawnFilm", "NO", "-MomentsDrawnFilmStandIn", "fresh"])
        expect("chapter.cover", "The chapter did not open")
        XCTAssertNil(find("chapter.drawnFilm", timeout: 1))
    }
}
