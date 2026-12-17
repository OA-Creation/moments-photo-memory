import XCTest

/// Focused Mac UI tests for T4-Mac cross-language translation surfaces:
/// - Grid 4:3 print cards show 2 lines of clean translation with zero buttons.
/// - Viewer info panel & replies show quiet footnote + original/translation toggle,
///   while own foreign text stays original.
/// - Missing offline language pack shows an explicit inline download button.
/// - Settings › General › Language switch defaults ON and turns off translation live.
final class MomentsTranslationUITests: XCTestCase {
    private let timeout: TimeInterval = 10

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchApp(extraArguments: [String] = [], language: String = "zh-Hans") -> XCUIApplication {
        let locale = language == "zh-Hans" ? "zh_CN" : language
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-MomentsUITestTranslation",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale,
        ] + extraArguments
        app.launch()
        app.activate()
        app.assertForeground()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments window did not open")
        app.openMomentsLibrary(timeout: timeout)
        return app
    }

    private func find(_ app: XCUIApplication, _ id: String, timeout: TimeInterval? = nil) -> XCUIElement {
        let element = app.descendants(matching: .any).matching(identifier: id).firstMatch
        _ = element.waitForExistence(timeout: timeout ?? self.timeout)
        return element
    }

    private func openSeededPartnerPhotoViewer(in app: XCUIApplication) {
        let partnerMemory = find(app, "library.memory.other.translation-sample-partner-0")
        XCTAssertTrue(partnerMemory.exists, "Seeded partner memory should appear in Moments grid")
        let photoCell = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
            .firstMatch
        XCTAssertTrue(photoCell.waitForExistence(timeout: timeout), "Moments grid photo should exist")
        photoCell.doubleClick()
        XCTAssertTrue(find(app, "viewer").exists, "Viewer should open on double-click")
    }

    func testGridCardShowsPureTranslationWithoutFootnoteToggle() {
        let app = launchApp()

        let gridPartnerText = find(app, "library.memory.other.translation-sample-partner-0.text")
        XCTAssertTrue(gridPartnerText.exists, "Grid card should display partner memory text")
        let translatedPredicate = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "鸭川", "鸭川")
        let expectation = XCTNSPredicateExpectation(predicate: translatedPredicate, object: gridPartnerText)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, "Grid card should display Chinese translation")

        // Compact grid card must NEVER show footnote or toggle buttons.
        let gridToggle = app.buttons["library.memory.other.translation-sample-partner-0.toggle"]
        XCTAssertFalse(gridToggle.exists, "Grid card must not render any translation toggle button")
        let gridFootnote = app.descendants(matching: .any)["library.memory.other.translation-sample-partner-0.footnote"]
        XCTAssertFalse(gridFootnote.exists, "Grid card must not render any translation footnote")
    }

    func testViewerFootnoteTogglesOriginalAndTranslationAndKeepsOwnTextUntouched() {
        let app = launchApp()
        openSeededPartnerPhotoViewer(in: app)

        let viewerText = find(app, "library.memory.other.translation-sample-partner-0.text")
        XCTAssertTrue(viewerText.exists, "Viewer should display partner memory")
        let toggle = find(app, "library.memory.other.translation-sample-partner-0.toggle")
        XCTAssertTrue(toggle.exists, "Viewer partner memory should show quiet Show original toggle")

        let replyToggle = find(app, "library.comment.translation-sample-comment-0.toggle")
        XCTAssertTrue(replyToggle.exists, "Viewer partner reply should show quiet Show original toggle")

        // Own English text must never receive a translation toggle.
        let ownToggle = app.buttons["library.memory.other.translation-sample-own-0.toggle"]
        XCTAssertFalse(ownToggle.exists, "Own foreign-language text must stay original with no toggle")

        // Right-click partner memory -> verify our native translation context menu appears
        // (not AppKit's default Cut/Paste text menu).
        viewerText.rightClick()
        let refineMenuItem = app.menuItems["用我的 AI 精译"]
        XCTAssertTrue(refineMenuItem.waitForExistence(timeout: 5), "Right-clicking translated memory should show '用我的 AI 精译' in context menu")
        app.typeKey(.escape, modifierFlags: [])

        // Click Show original -> displays German text, then click Show translation -> back to Chinese.
        toggle.click()
        let germanPredicate = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Kamogawa", "Kamogawa")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: germanPredicate, object: viewerText)], timeout: 5),
            .completed,
            "Clicking Show original should reveal the German source text"
        )

        toggle.click()
        let chinesePredicate = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "鸭川", "鸭川")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: chinesePredicate, object: viewerText)], timeout: 5),
            .completed,
            "Clicking Show translation should return to the Chinese translation"
        )
    }

    func testMissingLanguagePackShowsInlineDownloadPromptAndTranslatesAfterTap() {
        let app = launchApp(extraArguments: ["-MomentsUITestTranslationMissingPack"])
        openSeededPartnerPhotoViewer(in: app)

        let downloadButton = find(app, "library.memory.other.translation-sample-partner-0.download")
        XCTAssertTrue(downloadButton.exists, "Missing offline language pack should show inline download guidance")

        let viewerText = find(app, "library.memory.other.translation-sample-partner-0.text")
        let germanPredicate = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Kamogawa", "Kamogawa")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: germanPredicate, object: viewerText)], timeout: 5),
            .completed,
            "Original text stays visible until the user taps the inline download prompt"
        )

        downloadButton.click()

        let toggle = find(app, "library.memory.other.translation-sample-partner-0.toggle")
        XCTAssertTrue(toggle.exists, "After explicit download, text should translate and show the quiet toggle")
    }

    func testSettingsLanguageAutoTranslateToggleDefaultsOnAndDisablesTranslation() {
        let app = launchApp()
        openSeededPartnerPhotoViewer(in: app)

        XCTAssertTrue(
            find(app, "library.memory.other.translation-sample-partner-0.toggle").exists,
            "Auto-translate should be ON by default"
        )

        // Close viewer so the sidebar Settings gear is reachable, then open Settings › General.
        app.typeKey(.escape, modifierFlags: [])
        app.openSettings()
        app.showSettingsTab(.general)
        let toggle = find(app, "settings.language.autoTranslate")
        XCTAssertTrue(toggle.exists, "Settings › Language should show the automatic translation toggle")
        XCTAssertEqual(toggle.value as? Int, 1, "Automatic translation toggle must default to ON")

        // Verify default engine options: Apple offline is enabled & selected, My AI is disabled with guidance.
        let appleOption = find(app, "settings.language.engine.apple")
        XCTAssertTrue(appleOption.exists, "Apple offline translation option should be visible")
        XCTAssertTrue(appleOption.isEnabled, "Apple offline translation option should be enabled")

        let cloudAIOption = find(app, "settings.language.engine.cloudAI")
        XCTAssertTrue(cloudAIOption.exists, "My AI option should be visible")
        XCTAssertFalse(cloudAIOption.isEnabled, "My AI option must be disabled when cloud AI is not configured")

        let aiHint = find(app, "settings.language.engine.aiHint")
        XCTAssertTrue(aiHint.exists, "Inline guidance should explain how to configure cloud AI")

        // Turn OFF automatic translation and close Settings.
        toggle.click()
        app.typeKey("w", modifierFlags: .command)

        // Grid card immediately returns to German original, and reopening the viewer hides the footnote toggle.
        let gridText = find(app, "library.memory.other.translation-sample-partner-0.text")
        let gridGerman = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Kamogawa", "Kamogawa")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gridGerman, object: gridText)], timeout: 5),
            .completed,
            "Disabling automatic translation should restore original text in the grid immediately"
        )

        openSeededPartnerPhotoViewer(in: app)
        let viewerText = find(app, "library.memory.other.translation-sample-partner-0.text")
        let germanPredicate = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Kamogawa", "Kamogawa")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: germanPredicate, object: viewerText)], timeout: 5),
            .completed,
            "Disabling automatic translation should restore original text in the viewer"
        )
        let footnoteToggle = app.buttons["library.memory.other.translation-sample-partner-0.toggle"]
        XCTAssertFalse(footnoteToggle.exists, "Footnote toggle should disappear when auto-translate is off")
    }
}
