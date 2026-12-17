import XCTest

/// Verifies Mac Chapters `书架 | 回顾` switch, permanent Year Recap reading page,
/// Dec–Jan collapsible shelf hint, and responsive hero stats in small windows (Batch 5 PR R2a).
final class MomentsChaptersRecapUITests: XCTestCase {
    private let timeout: TimeInterval = 15

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testChaptersShelfRecapSwitchAndDecJanHintInChinese() {
        let app = launchChapters(dateArg: "2000-12-15", language: "zh-Hans", locale: "zh_CN")

        let modeControl = element(app, "trips.mode")
        XCTAssertTrue(modeControl.waitForExistence(timeout: timeout), "Missing Shelf | Recap segmented control")

        let hint = element(app, "trips.recapHint")
        XCTAssertTrue(hint.waitForExistence(timeout: timeout), "Expected Dec–Jan shelf hint in December")
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, "mac-chapters-shelf-hint-zh")

        // Open Recap from the hint bar and verify the Year Recap reading page.
        let openHint = element(app, "trips.recapHint.open")
        XCTAssertTrue(openHint.waitForExistence(timeout: timeout), "Missing Open Recap button on hint bar")
        openHint.click()

        let heading = element(app, "recap.heading")
        XCTAssertTrue(heading.waitForExistence(timeout: timeout), "Missing Year Recap heading")
        XCTAssertTrue(shownText(heading).contains("2000"), "Expected year 2000 in recap heading: \(shownText(heading))")
        XCTAssertTrue(element(app, "recap.hero").waitForExistence(timeout: timeout), "Missing recap hero card")
        XCTAssertTrue(element(app, "recap.months").waitForExistence(timeout: timeout), "Missing monthly print cards")
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, "mac-chapters-recap-zh")

        // Switch back to Shelf via the segmented control, then collapse the hint.
        let shelfButton = segment(in: modeControl, id: "trips.mode.shelf", index: 0)
        XCTAssertTrue(shelfButton.waitForExistence(timeout: timeout), "Missing Shelf segment")
        shelfButton.click()

        let dismiss = element(app, "trips.recapHint.dismiss")
        XCTAssertTrue(dismiss.waitForExistence(timeout: timeout), "Hint should reappear on Shelf before dismissal")
        dismiss.click()
        XCTAssertTrue(waitUntilGone(hint, timeout: 6), "Hint should collapse after dismissal")
    }

    func testChaptersShelfHidesHintOutsideDecJanWhileRecapStaysPermanent() {
        let app = launchChapters(dateArg: "2000-06-15", language: "zh-Hans", locale: "zh_CN")

        let modeControl = element(app, "trips.mode")
        XCTAssertTrue(modeControl.waitForExistence(timeout: timeout), "Missing Shelf | Recap segmented control")

        let hint = element(app, "trips.recapHint")
        XCTAssertFalse(hint.waitForExistence(timeout: 2), "Shelf hint must not appear in June")

        let recapButton = segment(in: modeControl, id: "trips.mode.recap", index: 1)
        XCTAssertTrue(recapButton.waitForExistence(timeout: timeout), "Missing Recap segment")
        recapButton.click()

        let heading = element(app, "recap.heading")
        XCTAssertTrue(heading.waitForExistence(timeout: timeout), "Recap must remain permanently accessible outside Dec–Jan")
        XCTAssertTrue(shownText(heading).contains("2000"), "Expected year 2000 in recap heading: \(shownText(heading))")
    }

    func testChaptersRecapFitsSmallWindowInEnglishAndGerman() {
        for (language, locale, shotName) in [
            ("en", "en_US", "mac-chapters-recap-en-900x600"),
            ("de", "de_DE", "mac-chapters-recap-de-900x600")
        ] {
            let app = launchChapters(
                dateArg: "2000-12-15",
                language: language,
                locale: locale,
                extraArguments: ["-MomentsUITestSmallWindow"]
            )
            let windowFrame = app.windows.firstMatch.frame
            let hint = element(app, "trips.recapHint")
            XCTAssertTrue(hint.waitForExistence(timeout: timeout), "Missing shelf hint in \(language)")
            let openHint = element(app, "trips.recapHint.open")
            XCTAssertTrue(openHint.waitForExistence(timeout: timeout), "Missing Open Recap button in \(language)")
            XCTAssertLessThanOrEqual(openHint.frame.height, 30, "Open Recap button wrapped in \(language): \(openHint.frame)")

            let modeControl = element(app, "trips.mode")
            let recapButton = segment(in: modeControl, id: "trips.mode.recap", index: 1)
            XCTAssertTrue(recapButton.waitForExistence(timeout: timeout), "Missing Recap segment in \(language)")
            recapButton.click()

            let heading = element(app, "recap.heading")
            XCTAssertTrue(heading.waitForExistence(timeout: timeout), "Missing recap heading in \(language)")
            let hero = element(app, "recap.hero")
            let stats = element(app, "recap.stats")
            XCTAssertTrue(hero.waitForExistence(timeout: timeout), "Missing recap hero in \(language)")
            XCTAssertTrue(stats.waitForExistence(timeout: timeout), "Missing recap stats in \(language)")
            XCTAssertTrue(windowFrame.contains(stats.frame), "Recap stats spilled outside 900x600 window in \(language): \(stats.frame) vs \(windowFrame)")
            Thread.sleep(forTimeInterval: 0.8)
            capture(app, shotName)
            app.terminate()
        }
    }

    private func launchChapters(
        dateArg: String,
        language: String,
        locale: String,
        extraArguments: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-MomentsUITestRecapHintDate", dateArg,
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale
        ] + extraArguments
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout))
        app.assertForeground()

        let trips = element(app, "sidebar.trips")
        XCTAssertTrue(trips.waitForExistence(timeout: timeout), "Missing sidebar.trips")
        trips.click()
        XCTAssertTrue(element(app, "trips.card.journeyA").waitForExistence(timeout: 25), "Missing journeyA card on Chapters shelf")
        return app
    }

    private func segment(in modeControl: XCUIElement, id: String, index: Int) -> XCUIElement {
        let byIdentifier = modeControl.radioButtons.matching(identifier: id).firstMatch
        if byIdentifier.exists { return byIdentifier }
        return modeControl.radioButtons.element(boundBy: index)
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func shownText(_ element: XCUIElement) -> String {
        (element.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? element.label
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
