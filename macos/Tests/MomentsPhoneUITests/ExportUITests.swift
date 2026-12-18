import XCTest

/// End-to-end iPhone UI tests covering P-iOS-Export (#23) PR A entries:
/// 1. Full-screen photo `⋯` → Postcard sheet
/// 2. Chapter read `⋯` → Story card sheet
final class ExportUITests: PhoneUITestCase {
    func testPostcardEntryFromFullScreenPhotoOpensSheetAndTogglesOptions() {
        launch(open: "photo/D0003")
        expect("writing.more", "Full-screen photo top bar should show More menu").tap()
        expect("writing.more.postcard", "More menu should include Make Postcard").tap()

        _ = expect("phone.postcard.sheet", "Postcard sheet should appear")
        _ = expect("phone.postcard.preview", "Postcard preview should render")
        _ = expect("phone.postcard.share", "Postcard share button should be visible")

        let sidePicker = expect("phone.postcard.side", "Postcard side segmented picker should exist")
        let backButton = sidePicker.buttons.element(boundBy: 1)
        if backButton.exists { backButton.tap() }

        expect("phone.postcard.close", "Postcard close button should exist").tap()
    }

    func testChapterStoryCardEntryOpensSheetAndTogglesOptions() {
        launch(open: "chapter/journeyB")
        expect("chapter.more", "Chapter read top bar should show More menu").tap()
        expect("chapter.more.storyCard", "Chapter More menu should include Make Story Card").tap()

        _ = expect("phone.storyCard.sheet", "Story card sheet should appear")
        _ = expect("phone.storyCard.preview", "Story card preview should render")
        expect("phone.storyCard.partner", "Partner writing switch should exist").tap()
        _ = expect("phone.storyCard.share", "Story card share button should be visible")

        expect("phone.storyCard.close", "Story card close button should exist").tap()
    }
}
