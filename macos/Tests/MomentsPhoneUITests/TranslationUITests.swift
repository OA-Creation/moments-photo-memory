import XCTest

/// Focused iPhone UI tests for T4-iOS cross-language translation surfaces
/// using synthetic German partner samples and a deterministic stub engine
/// (`-MomentsPhoneUITestTranslation`):
/// - Writing page: partner memory & reply show translated text + quiet footnote,
///   tapping "Show original" toggles in place, own foreign memory stays untouched.
/// - Missing language pack: inline download prompt appears only on the first
///   missing-pack item on the page and tapping it retries the whole page.
/// - Chapter Read: partner-named chapter title translates with quiet "Original: …"
///   subtitle, plus partner chapter/photo memories translate with footnotes.
/// - Recent tab: partner activity rows display 1–2 lines of pure translation
///   with zero footnotes or toggle buttons.
/// - Settings › Language: auto-translate defaults ON, Apple offline is enabled,
///   and "My AI" is disabled with inline guidance when cloud AI is unconfigured.
final class TranslationUITests: PhoneUITestCase {
    private func launchTranslation(
        open link: String? = nil,
        language: String = "zh-Hans",
        extra: [String] = []
    ) {
        launch(
            scenario: "threeChapters",
            open: link,
            language: language,
            more: ["-MomentsPhoneUITestTranslation"] + extra
        )
    }

    private func captureShot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        if let dir = ProcessInfo.processInfo.environment["MOMENTS_T4_IOS_SHOTS_DIR"], !dir.isEmpty {
            let folderURL = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            let fileURL = folderURL.appendingPathComponent("\(name).png")
            try? screenshot.pngRepresentation.write(to: fileURL, options: .atomic)
        }
    }

    private func waitForText(_ element: XCUIElement, containing needle: String, message: String, timeout wait: TimeInterval = 10) {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", needle, needle)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: wait),
            .completed,
            "\(message); got label='\(element.label)' value='\(String(describing: element.value))'"
        )
    }

    private func scrollToElement(_ identifier: String, maxSwipes: Int = 6) -> XCUIElement {
        let element = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable {
                return element
            }
            app.swipeUp()
        }
        XCTAssertTrue(element.waitForExistence(timeout: 5), "could not find \(identifier) after scrolling")
        return element
    }

    func testWritingPagePartnerMemoryShowsTranslationFootnoteAndTogglesOriginal() {
        launchTranslation(open: "memory/translation-sample-partner-0")

        let partnerText = expect("writing.memory.opened.text", "partner memory text should appear on WritingPage")
        waitForText(partnerText, containing: "鸭川", message: "partner memory should show Chinese translation")

        let footnote = expect("writing.memory.opened.footnote", "partner memory should display quiet Apple translation footnote")
        XCTAssertTrue(footnote.label.contains("Apple"), "footnote should attribute Apple translation, got: \(footnote.label)")

        let toggle = expect("writing.memory.opened.toggle", "partner memory should show Show original toggle")
        let replyText = expect("comments.row.translation-sample-comment-0.text", "partner reply should appear under memory")
        waitForText(replyText, containing: "乌冬", message: "partner reply should show Chinese translation")
        _ = expect("comments.row.translation-sample-comment-0.toggle", "partner reply should show quiet toggle")

        // Own English memory must stay original with zero translation toggle.
        let ownMemory = expect("writing.memory.own", "own memory should stay visible")
        waitForText(ownMemory, containing: "Best hot cocoa", message: "own foreign memory must remain untouched")
        XCTAssertNil(find("writing.memory.own.toggle", timeout: 1), "own memory must not show a translation toggle")

        captureShot("01-writing-translated")

        // Tap "Show original" -> switches in place to German source text.
        toggle.tap()
        waitForText(partnerText, containing: "Kamogawa", message: "tapping Show original should reveal German source")

        captureShot("02-writing-toggled-original")

        // Tap "Show translation" -> switches back in place to Chinese translation.
        toggle.tap()
        waitForText(partnerText, containing: "鸭川", message: "tapping Show translation should restore Chinese translation")
    }

    func testWritingPageMissingLanguagePackPromptsOnlyFirstItemAndRetriesWholePage() {
        launchTranslation(
            open: "memory/translation-sample-partner-0",
            extra: ["-MomentsPhoneUITestTranslationMissingPack"]
        )

        let partnerText = expect("writing.memory.opened.text", "partner memory should show original while pack is missing")
        waitForText(partnerText, containing: "Kamogawa", message: "missing pack must keep original German text until tapped")

        let firstDownload = expect("writing.memory.opened.download", "first missing-pack item should show inline download button")
        XCTAssertNil(
            find("comments.row.translation-sample-comment-0.download", timeout: 2),
            "second missing-pack item on the same page must suppress duplicate download button"
        )

        captureShot("07-writing-missing-language-pack")

        firstDownload.tap()

        // Explicit download retries the whole page: both partner memory and partner reply translate.
        waitForText(partnerText, containing: "鸭川", message: "partner memory should translate after download")
        let replyText = expect("comments.row.translation-sample-comment-0.text", "partner reply should stay visible")
        waitForText(replyText, containing: "乌冬", message: "partner reply should also translate when whole page retries")
    }

    func testChapterReadShowsTranslatedTitleOriginalCaptionAndPartnerMemories() {
        launchTranslation(open: "chapter/journeyB")

        _ = expect("chapter.cover.title", "chapter cover title should appear")
        let coverTitleText = expect("chapter.cover.title.text", "chapter cover title text should appear")
        waitForText(coverTitleText, containing: "京都秋日", message: "partner-named chapter title should translate")

        let originalTitle = expect("chapter.cover.originalTitle", "partner-named chapter should show small Original caption")
        waitForText(originalTitle, containing: "Herbst in Kyoto", message: "Original caption should preserve German title")

        let tripMemory = expect("chapter.tripMemory.text", "partner whole-trip memory should appear")
        waitForText(tripMemory, containing: "整整五天", message: "partner whole-trip memory should translate")
        _ = expect("chapter.tripMemory.toggle", "partner whole-trip memory should have quiet toggle")

        captureShot("03-chapter-read-translated")

        let photoMemory = scrollToElement("chapter.memory.text")
        waitForText(photoMemory, containing: "鸭川", message: "featured photo partner memory in ChapterRead should translate")
        captureShot("04-chapter-read-photo-memory")
    }

    func testRecentFeedShowsPureTranslationWithoutFootnoteOrButtons() {
        launchTranslation()

        let card = expect("recent.whatsNew.card", "What's new card should appear on Recent tab")
        _ = expect("recent.update", "seeded partner update row should appear")
        let previewText = expect("recent.update.preview.text", "Recent partner update preview text should appear")
        let translatedPredicate = NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@ OR label CONTAINS %@ OR value CONTAINS %@",
            "鸭川",
            "鸭川",
            "乌冬",
            "乌冬"
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: translatedPredicate, object: previewText)], timeout: timeout),
            .completed,
            "Recent partner update should show translated preview; got label='\(previewText.label)' value='\(String(describing: previewText.value))'"
        )

        // Compact Recent rows must never show translation footnotes or toggle buttons.
        XCTAssertNil(find("recent.update.preview.footnote", timeout: 1), "Recent card must not show translation footnote")
        XCTAssertNil(find("recent.update.preview.toggle", timeout: 1), "Recent card must not show Show original button")
        let footnoteInCard = card.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Apple")).firstMatch
        XCTAssertFalse(footnoteInCard.exists, "Recent card must not show translation footnote")
        let toggleInCard = card.buttons.matching(NSPredicate(format: "label CONTAINS %@", "显示原文")).firstMatch
        XCTAssertFalse(toggleInCard.exists, "Recent card must not show Show original button")

        // "Not written yet" horizontal card for the partner-named chapter shows translated title without footnote.
        let translatedUnwrittenCard = app.buttons.matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "recent.unwritten.card", "京都秋日")
        ).firstMatch
        XCTAssertTrue(
            translatedUnwrittenCard.waitForExistence(timeout: timeout),
            "Recent 'Not written yet' card should show translated partner chapter title '京都秋日'"
        )

        captureShot("05-recent-pure-translation")
    }

    func testSettingsLanguageDisablesMyAIWhenCloudAIUnconfigured() {
        launchTranslation()

        expect("settings.open", "settings button should appear").tap()
        _ = expect("settings", "settings sheet should open")

        let autoTranslate = scrollToElement("settings.language.autoTranslate")
        let rawSwitchValue = autoTranslate.value as? String ?? ""
        XCTAssertEqual(rawSwitchValue, "1", "automatic translation toggle should default to ON, got: \(rawSwitchValue)")

        let appleOption = scrollToElement("settings.language.engine.apple")
        XCTAssertTrue(appleOption.isEnabled, "Apple offline translation option should be enabled")

        let cloudAIOption = scrollToElement("settings.language.engine.cloudAI")
        XCTAssertFalse(cloudAIOption.isEnabled, "My AI option must be disabled when cloud AI is unconfigured")

        _ = scrollToElement("settings.language.engine.aiHint")
        _ = expect("settings.language.engine.setupAI", "Set up AI button should appear when cloud AI is unconfigured")

        captureShot("06-settings-language-ai-unconfigured")
    }
}
