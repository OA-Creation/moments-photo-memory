import XCTest

/// End-to-end iPhone UI tests covering all four P-iOS-Export (#23) entries:
/// 1. Full-screen photo `⋯` → Postcard sheet
/// 2. Chapter read `⋯` → Story card sheet
/// 3. Chapter read `⋯` → Chapter Memory Book PDF sheet
/// 4. Chapters › Recap year public entry (`-MomentsPhoneYearRecapPDF`) → Year Recap PDF sheet
final class ExportUITests: PhoneUITestCase {
    func testPostcardEntryFromFullScreenPhotoOpensSheetAndTogglesOptions() {
        launch(open: "photo/D0003")
        let more = expect("writing.more", "Full-screen photo top bar should show More menu")
        more.tap()
        let postcardItem = expect("writing.more.postcard", "More menu should include Make Postcard")
        postcardItem.tap()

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

    func testChapterMemoryBookPDFEntryOpensSheetAndShowsPreview() {
        launch(open: "chapter/journeyB")
        expect("chapter.more", "Chapter read top bar should show More menu").tap()
        expect("chapter.more.memoryBook", "Chapter More menu should include Make Memory Book PDF").tap()

        _ = expect("phone.chapterBook.sheet", "Chapter Memory Book PDF sheet should appear")
        _ = expect("phone.chapterBook.preview", "Chapter Memory Book spread preview should render")
        lookThroughBook()
        _ = expect("phone.chapterBook.preview", "Going back should show the whole book again")
        let partnerSwitch = reach("phone.chapterBook.partner", aboveBar: true)
        let before = partnerSwitch.value as? String
        partnerSwitch.tap()
        let after = partnerSwitch.value as? String
        XCTAssertNotEqual(before, after, "Tapping chapter book partner switch should toggle its state")
        XCTAssertTrue(reach("phone.chapterBook.pageSize", aboveBar: true).exists)
        _ = expect("phone.chapterBook.share", "Chapter book share button should be visible")

        expect("phone.chapterBook.close", "Chapter book close button should exist").tap()
    }

    /// With the largest text the bar at the bottom is at its tallest, and the
    /// words of a choice need several lines.
    func testChapterBookChoicesWithLargestText() {
        checkChapterBookChoices(language: "en", labels: [
            "Photos", "Include partner’s memories & replies", "Chapter and day memories", "Place descriptions and replies", "Page size",
        ])
    }

    func testPageSizeCanBeChosenWithLargestText() {
        launch(open: "chapter/journeyB", more: largestText)
        expect("chapter.more", "Chapter read top bar should show More menu").tap()
        expect("chapter.more.memoryBook", "Chapter More menu should include Make Memory Book PDF").tap()
        _ = expect("phone.album.stage", "The book should be there")
        let menu = reach("phone.chapterBook.pageSize", aboveBar: true)
        XCTAssertEqual(menu.value as? String, "A5 Book (ideal for printing)")
        menu.tap()
        let letter = app.buttons["US Letter"].firstMatch
        XCTAssertTrue(letter.waitForExistence(timeout: timeout), "The menu should list the page sizes")
        letter.tap()
        waitUntil("The size chosen should show") { menu.value as? String == "US Letter" }
    }

    /// German has the longest words.
    func testChapterBookChoicesWithLargestTextInGerman() {
        checkChapterBookChoices(language: "de", labels: [
            "Fotos", "Erinnerungen & Antworten des Partners", "Erinnerungen zu Kapiteln und Tagen", "Ortsbeschreibungen und Antworten", "Seitengröße",
        ])
    }

    func testYearBookChoicesWithLargestText() {
        checkYearBookChoices(language: "en", labels: ["Include", "Include partner’s memories & replies", "Include year footprints summary", "Page size"])
    }

    func testYearBookChoicesWithLargestTextInGerman() {
        checkYearBookChoices(language: "de", labels: ["Inhalt", "Erinnerungen & Antworten des Partners", "Jahres-Spuren-Übersicht beifügen", "Seitengröße"])
    }

    private let largestText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    private func checkChapterBookChoices(language: String, labels: [String]) {
        launch(open: "chapter/journeyB", language: language, more: largestText)
        expect("chapter.more", "Chapter read top bar should show More menu").tap()
        expect("chapter.more.memoryBook", "Chapter More menu should include Make Memory Book PDF").tap()
        _ = expect("phone.album.stage", "The book should be there")
        checkChoices(labels, ["photos", "partner", "collection", "details", "pageSize"].map { "phone.chapterBook." + $0 })
    }

    private func checkYearBookChoices(language: String, labels: [String]) {
        launch(language: language, more: ["-MomentsPhoneYearRecapPDF"] + largestText)
        _ = expect("phone.album.stage", "The book should be there")
        checkChoices(labels, ["scope", "partner", "footprints", "pageSize"].map { "phone.yearPDF." + $0 })
    }

    /// The last choice clears the bar, and each label and choice ends before
    /// the next begins, inside the screen.
    private func checkChoices(_ labels: [String], _ identifiers: [String]) {
        XCTAssertGreaterThan(barNote.frame.height, 100, "The app did not take the larger text size")
        _ = reach(identifiers[identifiers.count - 1], aboveBar: true)
        var end = -CGFloat.infinity
        for (label, identifier) in zip(labels, identifiers) {
            let name = app.staticTexts[label].firstMatch
            XCTAssertTrue(name.exists, "\(label) should name its choice")
            for (what, frame) in [(label, name.frame), (identifier, expect(identifier, "\(identifier) should exist").frame)] {
                XCTAssertGreaterThanOrEqual(frame.minY, end - 1, "\(what) should not run over the one above it")
                XCTAssertTrue(frame.minX >= 0 && frame.maxX <= app.frame.maxX, "\(what) should stay inside the screen: \(frame)")
                end = frame.maxY
            }
        }
    }

    /// 3 January of this chapter has a second photo that is not in the book
    /// and has no words. The left page is the one with the first one's words.
    func testSwappingAPhotoChangesTheOpenPage() {
        launch(open: "chapter/journeyA")
        expect("chapter.more", "Chapter read top bar should show More menu").tap()
        expect("chapter.more.memoryBook", "Chapter More menu should include Make Memory Book PDF").tap()
        expect("phone.album.spread.2", "The strip should show 3 January").tap()
        let pages = app.buttons.matching(identifier: "phone.album.page")
        waitUntil("The book should turn to 3 January") { pages.allElementsBoundByIndex.contains { $0.isHittable } }
        pages.allElementsBoundByIndex.first { $0.isHittable }?.tap()
        let page = expect("phone.album.editedPage", "Tapping a page should open it")
        let words = "Synthetic memory: the first morning."
        XCTAssertTrue(page.label.contains(words), "The page should have the words of its photo")

        let photo = app.buttons.matching(identifier: "phone.album.swap").firstMatch
        for _ in 0..<4 where !(photo.exists && photo.isHittable) { app.swipeUp() }
        XCTAssertTrue(photo.exists, "The page should offer its photo for swapping")
        photo.tap()
        let candidate = expect("phone.album.candidate", "The day's other photo should be offered")
        let hint = app.staticTexts["phone.album.swapWords"]
        XCTAssertEqual(hint.label, "The old photo’s words leave this page too. They stay in Moments.")
        candidate.tap()
        waitUntil("The open page should show the other photo") { page.exists && !page.label.contains(words) }
        // The other photo has no words, so swapping it back says nothing.
        for _ in 0..<4 where !(photo.exists && photo.isHittable) { app.swipeUp() }
        photo.tap()
        _ = expect("phone.album.candidate", "The photo it stands for should be offered")
        XCTAssertFalse(hint.exists, "No words leave the page")
        app.navigationBars.buttons.firstMatch.tap()
        waitUntil("Back should return to the page") { page.exists }
        let restore = reach("phone.album.restore")
        waitUntil("A changed page can be put back") { restore.isEnabled }
        restore.tap()
        waitUntil("The page should have its own photo again") { page.exists && page.label.contains(words) }
    }

    /// Turns the pages, opens one, changes it and puts it back.
    private func lookThroughBook() {
        let name = expect("phone.album.spreadName", "The book should name the pages in view")
        let stage = expect("phone.album.stage", "The pages should be there to swipe")
        let cover = name.label
        stage.swipeLeft()
        waitUntil("A swipe should turn the page") { name.label != cover }
        var page: XCUIElement?
        for _ in 0..<4 {
            let middle = stage.frame
            page = app.buttons.matching(identifier: "phone.album.page").allElementsBoundByIndex
                .first { $0.isHittable && middle.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            if page != nil { break }
            let shown = name.label
            stage.swipeLeft()
            waitUntil("A swipe should turn the page") { name.label != shown }
        }
        guard let page else { return XCTFail("The book has no page that can be changed") }
        page.tap()
        _ = expect("phone.album.editedPage", "Tapping a page should open it")
        XCTAssertFalse(expect("phone.album.restore", "The page should offer its automatic layout").isEnabled)
        let layout = app.buttons["phone.album.layout.1"]
        if layout.exists {
            layout.tap()
            waitUntil("The open page should be drawn in the layout picked") { layout.isSelected }
        } else {
            reach("phone.album.wordless").tap()
        }
        let restore = reach("phone.album.restore")
        waitUntil("A changed page can be put back") { restore.isEnabled }
        restore.tap()
        waitUntil("The page should be automatic again") { !restore.isEnabled }
        app.navigationBars.buttons.firstMatch.tap()
    }

    /// The words at the top of the bar at the bottom of a sheet, above its button.
    private var barNote: XCUIElement {
        let words = launchedLanguage == "de" ? "Auf diesem iPhone erstellt" : "Generated on this iPhone"
        return app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", words)).firstMatch
    }

    /// Scrolls to the end of the page, until the element holds still. One
    /// partly under the bar already counts as hittable, and a tap on it would
    /// press the bar's button.
    private func reach(_ identifier: String, aboveBar: Bool = false) -> XCUIElement {
        let element = expect(identifier, "\(identifier) should exist")
        // Two drags in a row that move nothing mean the end of the page; one
        // can be lost while the sheet grows.
        var tops: [CGFloat] = []
        for _ in 0..<12 {
            settle(0.4)
            tops.append(element.frame.minY)
            if tops.count > 2, Set(tops.suffix(3)).count == 1 { break }
            if aboveBar {
                // Beside the choices, and not on the bar, which does not scroll;
                // far enough up for the sheet to grow first. A sheet that does
                // not fill the screen stands a few points in from its edge.
                let screen = app.coordinate(withNormalizedOffset: .zero)
                let from = screen.withOffset(CGVector(dx: 12, dy: barNote.frame.minY - 30))
                from.press(forDuration: 0.05, thenDragTo: screen.withOffset(CGVector(dx: 12, dy: 60)))
            } else {
                app.swipeUp()
            }
        }
        XCTAssertTrue(element.isHittable, "\(identifier) should be in view")
        if aboveBar {
            XCTAssertLessThanOrEqual(element.frame.maxY, barNote.frame.minY, "\(identifier) should scroll clear of the bar; its top after each drag: \(tops)")
        }
        return element
    }

    private func waitUntil(_ message: String, _ condition: @escaping () -> Bool) {
        let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: timeout), .completed, message)
    }

    func testYearRecapPDFEntryOpensSheetAndUpdatesPlan() {
        launch(more: ["-MomentsPhoneYearRecapPDF"])
        _ = expect("phone.yearPDF.sheet", "Year recap PDF sheet should appear via public entry")
        _ = expect("phone.yearPDF.preview", "Year recap spread preview should render")
        lookThroughBook()
        _ = expect("phone.yearPDF.preview", "Going back should show the whole book again")
        let partnerSwitch = reach("phone.yearPDF.partner", aboveBar: true)
        let before = partnerSwitch.value as? String
        partnerSwitch.tap()
        let after = partnerSwitch.value as? String
        XCTAssertNotEqual(before, after, "Tapping year recap partner switch should toggle its state")
        _ = expect("phone.yearPDF.share", "Year recap share button should be visible")

        expect("phone.yearPDF.close", "Year recap close button should exist").tap()
    }

    /// Captures light-mode zh-Hans screenshots of all four sheets when `P23_CAPTURE_DIR` is set in the environment.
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
        expect("phone.storyCard.close", "Close").tap()

        expect("chapter.more", "More").tap()
        expect("chapter.more.memoryBook", "Make Memory Book PDF").tap()
        _ = expect("phone.chapterBook.preview", "Chapter book preview")
        try snap("03-chapter-book-pdf")
        expect("phone.chapterBook.close", "Close").tap()

        launch(language: "zh-Hans", more: ["-MomentsPhoneYearRecapPDF"])
        _ = expect("phone.yearPDF.preview", "Year recap preview")
        try snap("04-year-recap-pdf")
    }
}
