import XCTest

/// Mac UI tests for S4-2c warm-paper "+ Keep in Chapter" sheet on Mac daily feed cards:
/// - Opens warm-paper PaperSheet with 44x44 preview, Suggested by date + Recent chapters, zero warning bars.
/// - Expanding "New Chapter…" reveals inline Chapter name field and updates primary CTA dynamically.
/// - Confirming promotion updates the card in place to sage-green "Kept in" badge and opens the chapter on click.
final class MomentsDailyPromoteUITests: XCTestCase {
    private let timeout: TimeInterval = 12

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchApp(language: String = "zh-Hans") -> XCUIApplication {
        let locale = language == "zh-Hans" ? "zh_CN" : language
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-MomentsDailyCircles", "YES",
            "-MomentsUITestTranslation",
            "-MomentsUITestMacDailyFeed",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale,
        ]
        app.launch()
        app.activate()
        app.assertForeground()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments window did not open")
        XCTAssertTrue(find(app, "recent.daily").exists, "Daily feed should appear on Recent page")
        return app
    }

    private func find(_ app: XCUIApplication, _ id: String, timeout: TimeInterval? = nil) -> XCUIElement {
        let element = app.descendants(matching: .any).matching(identifier: id).firstMatch
        _ = element.waitForExistence(timeout: timeout ?? self.timeout)
        return element
    }

    private func capture(_ app: XCUIApplication, named name: String) {
        let shot = app.windows.firstMatch.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testPromoteOwnDailyMomentViaSheetAndNavigateToChapter() {
        let app = launchApp()

        // 1. Click "+ Keep in Chapter" on own daily moment to open the warm-paper sheet.
        let promoteButton = app.scrollRecent(to: "recent.daily.promote.demo-daily-own-1")
        XCTAssertTrue(promoteButton.exists, "Own daily moment should show + Keep in Chapter button")
        promoteButton.click()

        XCTAssertTrue(find(app, "daily.promote.sheet").exists, "Warm-paper promote sheet should open")
        XCTAssertTrue(find(app, "daily.promote.summary").exists, "Top 44x44 daily summary strip should show")
        XCTAssertTrue(find(app, "daily.promote.suggestedSection").exists, "Suggested by date section should show for journeyB")
        XCTAssertTrue(find(app, "daily.promote.recentSection").exists, "Recent chapters section should show")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "daily.promote.error").firstMatch.exists,
            "No warning or error banner should appear on open"
        )
        capture(app, named: "s4-2c-01-mac-promote-sheet")

        // 2. Expand inline "New Chapter…", type a custom name, verify dynamic CTA updates, then switch back to suggested chapter.
        let newChapterRow = find(app, "daily.promote.newChapter")
        XCTAssertTrue(newChapterRow.exists)
        newChapterRow.click()
        let nameField = find(app, "daily.promote.newChapterField")
        XCTAssertTrue(nameField.exists, "Inline chapter name field should expand")
        nameField.click()
        nameField.typeText("冬日小城")
        let confirmButton = find(app, "daily.promote.confirm")
        let dynamicPredicate = NSPredicate(format: "title CONTAINS %@ OR label CONTAINS %@", "冬日小城", "冬日小城")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: dynamicPredicate, object: confirmButton)], timeout: 5),
            .completed,
            "Primary CTA should update dynamically with the new chapter name"
        )

        // Switch back to the date-suggested chapter (journeyB) and confirm promotion.
        let suggestedChapter = find(app, "daily.promote.chapter.journeyB")
        XCTAssertTrue(suggestedChapter.exists, "Date-suggested journeyB chapter row should exist")
        suggestedChapter.click()
        let restoredPredicate = NSPredicate(format: "title CONTAINS %@ OR label CONTAINS %@", "Herbst in Kyoto", "Herbst in Kyoto")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: restoredPredicate, object: confirmButton)], timeout: 5),
            .completed,
            "Switching back to journeyB should restore the primary CTA to Herbst in Kyoto"
        )
        confirmButton.click()

        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "daily.promote.sheet").firstMatch.waitForNonExistence(timeout: 6),
            "Promote sheet should dismiss after confirmation"
        )

        // 3. Card updates in place to sage "Kept in" badge for Herbst in Kyoto and clicking it navigates to the chapter.
        let keptBadge = find(app, "recent.daily.promoted.demo-daily-own-1")
        XCTAssertTrue(keptBadge.exists, "Card should flip to sage Kept in badge after promotion")
        let keptPredicate = NSPredicate(format: "title CONTAINS %@ OR label CONTAINS %@", "Herbst in Kyoto", "Herbst in Kyoto")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: keptPredicate, object: keptBadge)], timeout: 5),
            .completed,
            "Promoted badge should name the selected existing chapter (Herbst in Kyoto), not the abandoned new chapter draft"
        )
        capture(app, named: "s4-2c-02-mac-promoted-badge")

        keptBadge.click()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.page").firstMatch.waitForNonExistence(timeout: 6),
            "Clicking Kept in badge should leave Recent and open the chosen chapter"
        )
    }
}
