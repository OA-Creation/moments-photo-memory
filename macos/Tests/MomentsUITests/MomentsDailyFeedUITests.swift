import XCTest

/// Mac UI tests for S6-Mac light daily feed inside the Recent page:
/// - Daily feed shows translated German partner post + Show original toggle.
/// - Circle filter pills switch between Just us, Berlin Crew, and All.
/// - Like toggle and inline reply persist in place.
/// - Small groups sheet lists Just us and joined circles with members.
/// - Prints are 340×255, and 280×210 in a 900×600 window, with every button in reach.
/// - The title bar shows no second "Recent", while the window keeps its name.
/// - One-tap "+ Keep in Chapter" promotes own daily moment into its chapter.
final class MomentsDailyFeedUITests: XCTestCase {
    private let timeout: TimeInterval = 12

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchDailyFeedApp(language: String = "zh-Hans", extraArguments: [String] = []) -> XCUIApplication {
        let locale = language == "zh-Hans" ? "zh_CN" : language
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-MomentsDailyCircles", "YES",
            "-MomentsUITestTranslation",
            "-MomentsUITestMacDailyFeed",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale,
        ] + extraArguments
        app.launch()
        app.activate()
        app.assertForeground()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments window did not open")
        XCTAssertTrue(find(app, "recent.page").exists, "App should open on Recent page")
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

    func testDailyFeedFilterTranslateLikeReplyAndQuickPromote() {
        let app = launchDailyFeedApp()

        // 1. Partner German daily post translates into Chinese and toggles back to German original.
        let partnerText = find(app, "recent.daily.moment.demo-daily-partner-1.remark.text")
        XCTAssertTrue(partnerText.exists, "Seeded partner daily moment should appear")
        let translatedPredicate = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "肉桂卷", "肉桂卷")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: translatedPredicate, object: partnerText)], timeout: timeout),
            .completed,
            "Partner German daily post should auto-translate to Chinese"
        )
        capture(app, named: "s6-mac-01-daily-feed-translated")

        let toggle = find(app, "recent.daily.moment.demo-daily-partner-1.remark.toggle")
        XCTAssertTrue(toggle.exists, "Translated daily moment should show Show original toggle")
        toggle.click()
        let originalPredicate = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Zimtschnecken", "Zimtschnecken")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: originalPredicate, object: partnerText)], timeout: timeout),
            .completed,
            "Clicking toggle should reveal original German text"
        )
        toggle.click()

        // 2. Circle filter switches to Berlin Crew and hides couple moments, then back to All.
        let berlinPill = find(app, "recent.daily.filter.circle.demo-daily-circle-berlin")
        XCTAssertTrue(berlinPill.exists, "Friend circle filter pill should appear")
        berlinPill.click()
        XCTAssertTrue(find(app, "recent.daily.card.demo-daily-friend-1").exists, "Berlin Crew moment should show")
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.daily.card.demo-daily-partner-1").firstMatch.waitForNonExistence(timeout: 4),
            "Couple moment should hide when filtering by Berlin Crew"
        )
        find(app, "recent.daily.filter.all").click()
        XCTAssertTrue(find(app, "recent.daily.card.demo-daily-partner-1").exists, "All filter should restore couple moment")

        // 3. Like toggle flips state.
        let likeButton = find(app, "recent.daily.like.demo-daily-partner-1")
        XCTAssertTrue(likeButton.exists)
        likeButton.click()
        let likedPredicate = NSPredicate(format: "value == %@", "liked")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: likedPredicate, object: likeButton)], timeout: 5),
            .completed,
            "Clicking Like should mark the moment as liked"
        )

        // 4. Inline reply submits and appears in the replies box.
        let replyField = find(app, "recent.daily.replyField.demo-daily-partner-1")
        XCTAssertTrue(replyField.exists)
        replyField.click()
        replyField.typeText("On my way home!\r")
        let replyLabel = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "On my way home!", "On my way home!")).firstMatch
        XCTAssertTrue(replyLabel.waitForExistence(timeout: timeout), "Submitted daily reply should appear on the card")

        // 5. "+ Keep in Chapter" on own daily moment opens the promote sheet and flips to sage "Kept in" badge.
        let promoteButton = app.scrollRecent(to: "recent.daily.promote.demo-daily-own-1")
        XCTAssertTrue(promoteButton.exists, "Own daily moment should show + Keep in Chapter button")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.daily.promote.demo-daily-partner-1").firstMatch.exists,
            "Partner daily moment must not show + Keep in Chapter in S4-1a"
        )
        promoteButton.click()
        XCTAssertTrue(find(app, "daily.promote.sheet").exists, "Clicking + Keep in Chapter should open the warm-paper promote sheet")
        find(app, "daily.promote.confirm").click()
        XCTAssertTrue(find(app, "recent.daily.promoted.demo-daily-own-1").exists, "Own moment should switch to sage Kept in badge after promotion")
    }

    func testLargePrintsAndOneTitle() {
        let app = launchDailyFeedApp(extraArguments: ["-MomentsUITestMacDailyFeedShapes", "-MomentsUITestWindowWidth", "1240"])
        let window = app.windows.firstMatch
        XCTAssertEqual(window.title, "最近", "The window must keep its name for the Window menu and VoiceOver")
        let titles = app.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@", "最近", "最近"))
        let largeTitle = find(app, "recent.title")
        let titleBarTitles = titles.allElementsBoundByIndex.filter {
            $0.frame.midY < largeTitle.frame.minY && $0.frame.minX >= find(app, "recent.page").frame.minX
        }
        XCTAssertTrue(titleBarTitles.isEmpty, "The title bar must not repeat the page's title")
        let avatar = app.descendants(matching: .any).matching(identifier: "toolbar.partnerActivity").firstMatch
        XCTAssertTrue(avatar.waitForExistence(timeout: timeout), "The seeded partner activity should show the partner button")
        XCTAssertGreaterThan(avatar.frame.midX, window.frame.maxX - 120, "The partner button must stay at the right end of the title bar")

        let portrait = find(app, "recent.daily.print.demo-daily-own-portrait")
        XCTAssertEqual(portrait.frame.width, 356, accuracy: 1, "A print is 340 points wide plus its white edge")
        capture(app, named: "mac-recent-large-prints")

        // The title bar gets its title back on the next page.
        find(app, "sidebar.trips").click()
        XCTAssertTrue(find(app, "trips.new").exists)
        // Chapters adds its count as a subtitle, which macOS reads out after the title.
        let chaptersTitle = NSPredicate(format: "title MATCHES %@", "篇章( – [0-9]+ 个篇章)?")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: chaptersTitle, object: window)], timeout: 5),
            .completed,
            "Chapters must have its own window title, not \(window.title)"
        )
        capture(app, named: "mac-recent-next-page-title")

        // Back on Recent, the button is at the right end again.
        find(app, "sidebar.recent").click()
        XCTAssertTrue(find(app, "recent.page").exists)
        XCTAssertTrue(avatar.waitForExistence(timeout: timeout), "The partner button is missing after coming back")
        XCTAssertGreaterThan(avatar.frame.midX, window.frame.maxX - 120, "The partner button must stay at the right end after coming back")
        capture(app, named: "mac-recent-back-again")
    }

    func testSmallWindowKeepsEveryButton() {
        for language in ["zh-Hans", "en", "de"] {
            let app = launchDailyFeedApp(language: language, extraArguments: ["-MomentsUITestMacDailyFeedShapes", "-MomentsUITestSmallWindow"])
            let card = find(app, "recent.daily.card.demo-daily-own-portrait")
            let print = find(app, "recent.daily.print.demo-daily-own-portrait")
            XCTAssertEqual(print.frame.width, 296, accuracy: 1, "\(language): a print is 280 points wide in a small window")
            for id in ["recent.daily.like", "recent.daily.replyField", "recent.daily.promote"] {
                let part = find(app, "\(id).demo-daily-own-portrait")
                XCTAssertTrue(part.exists, "\(language): \(id) is missing")
                XCTAssertTrue(card.frame.contains(part.frame), "\(language): \(id) leaves the card: \(part.frame) in \(card.frame)")
            }
            XCTAssertGreaterThan(find(app, "recent.daily.replyField.demo-daily-own-portrait").frame.width, 50, "\(language): no room to write a reply")
            capture(app, named: "mac-recent-900x600-\(language)")
            XCTAssertTrue(app.scrollRecent(to: "recent.daily.replyField.demo-daily-partner-replies").isHittable, "\(language): a card with many replies must scroll into reach")
            capture(app, named: "mac-recent-900x600-\(language)-many-replies")
            app.terminate()
        }
    }

    /// Words typed but not sent are back in the field after a visit to another page.
    func testAReplyThatWasNotSentIsStillThereAfterLeavingThePage() {
        let app = launchDailyFeedApp()
        let id = "recent.daily.replyField.demo-daily-partner-1"
        let field = find(app, id)
        XCTAssertTrue(field.exists)
        field.click()
        field.typeText("Synthetic half a rep")
        find(app, "sidebar.library").click()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: id).firstMatch.waitForNonExistence(timeout: 5),
            "Recent should close when Moments opens"
        )
        find(app, "sidebar.recent").click()
        let again = find(app, id)
        XCTAssertTrue(again.exists)
        XCTAssertEqual(again.value as? String, "Synthetic half a rep", "The unsent reply was lost on leaving the page")

        // Sent, it leaves nothing behind.
        again.click()
        again.typeKey(.return, modifierFlags: [])
        find(app, "sidebar.library").click()
        find(app, "sidebar.recent").click()
        let sent = find(app, id)
        XCTAssertTrue(sent.exists)
        XCTAssertFalse((sent.value as? String ?? "").contains("Synthetic"), "The sent reply is still in the field")
    }

    func testDailyGroupsSheetShowsCirclesAndMembers() {
        let app = launchDailyFeedApp()

        let manageButton = find(app, "recent.daily.manageGroups")
        XCTAssertTrue(manageButton.exists, "Manage small groups button should appear in daily header")
        manageButton.click()

        XCTAssertTrue(find(app, "daily.groups.sheet").exists, "Small groups PaperSheet should open")
        XCTAssertTrue(find(app, "daily.groups.justUs").exists, "Just us row should appear")
        XCTAssertTrue(find(app, "daily.groups.item.demo-daily-circle-berlin").exists, "Seeded Berlin Crew circle should appear")
        XCTAssertTrue(find(app, "daily.groups.leave.demo-daily-circle-berlin").exists, "Joined circle should offer Leave group action")
        capture(app, named: "s6-mac-02-small-groups-sheet")

        find(app, "daily.groups.done").click()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "daily.groups.sheet").firstMatch.waitForNonExistence(timeout: 5),
            "Done should close the small groups sheet"
        )
    }
}

extension XCUIApplication {
    /// Scrolls the Recent page down until the element is on screen. The daily
    /// feed builds its cards lazily, so one further down does not exist yet.
    func scrollRecent(to identifier: String) -> XCUIElement {
        let element = descendants(matching: .any).matching(identifier: identifier).firstMatch
        _ = element.waitForExistence(timeout: 4)
        for _ in 0..<8 where !(element.exists && element.isHittable) {
            windows.firstMatch.scroll(byDeltaX: 0, deltaY: -200)
            _ = element.waitForExistence(timeout: 1)
        }
        return element
    }
}
