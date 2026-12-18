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

    func testSmartCollectionsAndShareSuggestionBannerInChinese() {
        let app = launchChapters(
            dateArg: "2000-12-15",
            language: "zh-Hans",
            locale: "zh_CN",
            extraArguments: ["-MomentsUITestSmartRecap"]
        )

        // #22 Phase 1 quiet share suggestion banner appears on Shelf when couple trip qualifies.
        let shareBanner = element(app, "trips.shareSuggestion")
        XCTAssertTrue(shareBanner.waitForExistence(timeout: timeout), "Expected #22 trip share suggestion banner on Shelf")
        XCTAssertTrue(element(app, "trips.shareSuggestion.share").waitForExistence(timeout: 5), "Missing Share Chapter button")
        let dismissShare = element(app, "trips.shareSuggestion.dismiss")
        XCTAssertTrue(dismissShare.waitForExistence(timeout: 5), "Missing No Thanks button")
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, "r2b-shelf-share-suggestion-zh")

        // Dismissing remembers the choice via LocalDecision and hides the banner.
        dismissShare.click()
        XCTAssertTrue(waitUntilGone(shareBanner, timeout: 6), "Share suggestion banner should hide after dismissal")

        // Switch to Recap and verify the three automatic collections cards below the year recap.
        let modeControl = element(app, "trips.mode")
        let recapButton = segment(in: modeControl, id: "trips.mode.recap", index: 1)
        XCTAssertTrue(recapButton.waitForExistence(timeout: timeout), "Missing Recap segment")
        recapButton.click()

        let recapPage = element(app, "recap.page")
        XCTAssertTrue(recapPage.waitForExistence(timeout: timeout), "Missing Recap page")
        recapPage.scroll(byDeltaX: 0, deltaY: -420)
        Thread.sleep(forTimeInterval: 0.6)
        let smartSection = element(app, "recap.smartCollections")
        XCTAssertTrue(smartSection.waitForExistence(timeout: timeout), "Missing smart collections section below year recap")
        let twoOfUsCard = element(app, "recap.smart.bothOfUsInFrame")
        let bothFavCard = element(app, "recap.smart.bothFavorited")
        let storiesCard = element(app, "recap.smart.fullOfStories")
        XCTAssertTrue(twoOfUsCard.waitForExistence(timeout: timeout), "Missing The Two of Us card")
        XCTAssertTrue(bothFavCard.waitForExistence(timeout: timeout), "Missing Both Favorited card")
        XCTAssertTrue(storiesCard.waitForExistence(timeout: timeout), "Missing Full of Stories card")
        capture(app, "r2b-recap-smart-cards-zh")

        // Open The Two of Us smart collection native grid page.
        twoOfUsCard.click()
        let smartHeading = element(app, "smartCollections.heading")
        XCTAssertTrue(smartHeading.waitForExistence(timeout: timeout), "Missing Smart Collections heading")
        let smartPicker = element(app, "smartCollections.picker")
        XCTAssertTrue(smartPicker.waitForExistence(timeout: timeout), "Missing Smart Collections segmented picker")
        let smartPhotos = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "smartCollections.photo."))
        XCTAssertTrue(smartPhotos.firstMatch.waitForExistence(timeout: timeout), "Expected photos in The Two of Us")
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, "r2b-smart-collections-zh")

        // Switch to Both Favorited and Full of Stories via toolbar segmented control.
        let favSegment = segment(in: smartPicker, id: "smartCollections.tab.bothFavorited", index: 1)
        XCTAssertTrue(favSegment.waitForExistence(timeout: 5), "Missing Both Favorited segment")
        favSegment.click()
        XCTAssertTrue(smartPhotos.firstMatch.waitForExistence(timeout: timeout), "Expected photos in Both Favorited")

        let storiesSegment = segment(in: smartPicker, id: "smartCollections.tab.fullOfStories", index: 2)
        XCTAssertTrue(storiesSegment.waitForExistence(timeout: 5), "Missing Full of Stories segment")
        storiesSegment.click()
        XCTAssertTrue(smartPhotos.firstMatch.waitForExistence(timeout: timeout), "Expected photos in Full of Stories")

        // Clicking a photo card opens the native large viewer.
        smartPhotos.firstMatch.click()
        let viewer = element(app, "viewer")
        XCTAssertTrue(viewer.waitForExistence(timeout: timeout), "Expected clicking smart collection card to open large viewer")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntilGone(viewer, timeout: 6), "Viewer should close on Escape")

        // Return to Recap via the native back button.
        let backButton = element(app, "smartCollections.back")
        XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Missing Back to Recap button")
        backButton.click()
        XCTAssertTrue(element(app, "recap.heading").waitForExistence(timeout: timeout), "Should return to Year Recap")
    }

    func testSmartCollectionsAndShareBannerFitSmallWindowInEnglishAndGerman() {
        for (language, locale) in [("en", "en_US"), ("de", "de_DE")] {
            let app = launchChapters(
                dateArg: "2000-12-15",
                language: language,
                locale: locale,
                extraArguments: ["-MomentsUITestSmartRecap", "-MomentsUITestSmallWindow"]
            )
            let windowFrame = app.windows.firstMatch.frame
            let shareBanner = element(app, "trips.shareSuggestion")
            XCTAssertTrue(shareBanner.waitForExistence(timeout: timeout), "Missing share suggestion in \(language)")
            XCTAssertTrue(windowFrame.contains(shareBanner.frame), "Share banner spilled outside 900x600 in \(language): \(shareBanner.frame) vs \(windowFrame)")

            let modeControl = element(app, "trips.mode")
            segment(in: modeControl, id: "trips.mode.recap", index: 1).click()
            let recapPage = element(app, "recap.page")
            XCTAssertTrue(recapPage.waitForExistence(timeout: timeout), "Missing Recap page in \(language)")
            recapPage.scroll(byDeltaX: 0, deltaY: -800)
            Thread.sleep(forTimeInterval: 0.4)
            let twoOfUsCard = element(app, "recap.smart.bothOfUsInFrame")
            XCTAssertTrue(twoOfUsCard.waitForExistence(timeout: timeout), "Missing smart card in \(language)")
            twoOfUsCard.click()
            XCTAssertTrue(element(app, "smartCollections.heading").waitForExistence(timeout: timeout), "Missing smart heading in \(language)")
            let smartPicker = element(app, "smartCollections.picker")
            XCTAssertTrue(smartPicker.waitForExistence(timeout: timeout), "Missing smart picker in \(language)")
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
