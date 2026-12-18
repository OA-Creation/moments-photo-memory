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
        let partnerSwitch = expect("phone.storyCard.partner", "Partner writing switch should exist")
        let before = partnerSwitch.value as? String
        partnerSwitch.tap()
        let after = partnerSwitch.value as? String
        XCTAssertNotEqual(before, after, "Tapping partner writing switch should toggle its state")
        _ = expect("phone.storyCard.share", "Story card share button should be visible")

        expect("phone.storyCard.close", "Story card close button should exist").tap()
    }

    /// Captures light-mode zh-Hans screenshots when `P23_CAPTURE_DIR` is set in the environment.
    func testCaptureLightZhHansScreenshotsWhenRequested() throws {
        guard let dir = ProcessInfo.processInfo.environment["P23_CAPTURE_DIR"], !dir.isEmpty else { return }
        let base = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        XCUIDevice.shared.appearance = .light

        func snap(_ name: String) throws {
            Thread.sleep(forTimeInterval: 0.7)
            try XCUIScreen.main.screenshot().pngRepresentation.write(to: base.appending(path: "\(name)-light.png"))
        }

        launch(open: "photo/D0003", language: "zh-Hans")
        expect("writing.more", "More").tap()
        expect("writing.more.postcard", "Make Postcard").tap()
        _ = expect("phone.postcard.preview", "Postcard preview")
        try snap("01-postcard")
        expect("phone.postcard.close", "Close").tap()

        launch(open: "chapter/journeyB", language: "zh-Hans")
        expect("chapter.more", "More").tap()
        expect("chapter.more.storyCard", "Make Story Card").tap()
        _ = expect("phone.storyCard.preview", "Story card preview")
        try snap("02-story-card")
    }
}
