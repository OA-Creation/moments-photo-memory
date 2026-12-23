import XCTest

/// Verifies Line CA1b on Mac Recent:
/// - With `-MomentsCoupleRituals NO`, all couple-ritual entry points stay hidden.
/// - With `-MomentsCoupleRituals YES` (and by default), the days-together one-line capsule sits
///   directly under the Recent large title, Important Days keeps reminders off
///   by default, due time capsules appear in the single Today slot and open cleanly,
///   sealed capsules hide their body, and the author can retract & re-seal within 24 h.
///   The capsule list lives behind ⋯ → Time Capsules, never on the page itself.
final class MomentsCoupleRitualsRecentUITests: XCTestCase {
    private let timeout: TimeInterval = 15

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testCoupleRitualsHiddenWhenFlagOff() {
        let app = launchRecent(language: "zh-Hans", locale: "zh_CN", extraArguments: ["-MomentsCoupleRituals", "NO"])
        XCTAssertTrue(element(app, "recent.title").waitForExistence(timeout: timeout))
        XCTAssertFalse(element(app, "recent.daysTogether").waitForExistence(timeout: 2), "Days capsule must stay hidden when CoupleRitualsFlag is off")
        XCTAssertFalse(element(app, "recent.capsule.compose").exists, "Seal button must stay hidden when CoupleRitualsFlag is off")
        XCTAssertFalse(element(app, "recent.todayCapsule").exists, "Due capsule card must stay hidden when CoupleRitualsFlag is off")
        XCTAssertFalse(element(app, "recent.more").exists, "The ⋯ menu leading to Time Capsules must stay hidden when CoupleRitualsFlag is off")
        app.terminate()
    }

    func testDaysCapsuleImportantDatesAndTimeCapsuleFlowsInChinese() {
        let app = launchRecent(
            language: "zh-Hans",
            locale: "zh_CN",
            extraArguments: ["-MomentsCoupleRituals", "YES", "-MomentsUITestCoupleRitualsSeed"]
        )

        let title = element(app, "recent.title")
        let daysCapsule = element(app, "recent.daysTogether")
        XCTAssertTrue(title.waitForExistence(timeout: timeout))
        XCTAssertTrue(daysCapsule.waitForExistence(timeout: timeout), "Expected days-together capsule when flag is on")
        XCTAssertGreaterThan(daysCapsule.frame.minY, title.frame.minY, "Days capsule must sit below the Recent large title (maple 12-16)")

        let todayCapsule = element(app, "recent.todayCapsule")
        XCTAssertTrue(todayCapsule.waitForExistence(timeout: timeout), "Expected seeded due capsule in Today slot")

        assertNoCapsuleAreaOnPage(app)
        Thread.sleep(forTimeInterval: 0.6)
        capture(app, "ca1b-mac-recent-zh")

        // Verify sealed capsule hides its secret body while showing 24h retract button.
        openCapsuleList(app)
        let retractButton = element(app, "recent.capsule.retract.seed-sealed")
        XCTAssertTrue(retractButton.waitForExistence(timeout: timeout), "Expected 24h Retract & edit button for author's sealed capsule")
        XCTAssertFalse(app.staticTexts["Secret body that must stay hidden until unlock day."].exists, "Sealed capsule body must never leak")

        Thread.sleep(forTimeInterval: 0.5)
        capture(app, "ca1b-mac-capsule-list-zh")
        closeCapsuleList(app)

        // 1. Open due time capsule and verify warm-paper letter reader + per-person opened persistence.
        let openDue = element(app, "recent.todayCapsule.open")
        XCTAssertTrue(openDue.waitForExistence(timeout: timeout))
        openDue.click()

        let readSheet = element(app, "capsule.read.sheet")
        XCTAssertTrue(readSheet.waitForExistence(timeout: timeout), "Expected read letter sheet")
        XCTAssertTrue(element(app, "capsule.read.body").waitForExistence(timeout: timeout))
        Thread.sleep(forTimeInterval: 0.5)
        capture(app, "ca1b-mac-capsule-open-zh")

        element(app, "capsule.read.done").click()
        XCTAssertTrue(waitUntilGone(readSheet, timeout: 6))
        XCTAssertTrue(waitUntilGone(todayCapsule, timeout: 6), "Opened capsule must leave the due Today slot")
        openCapsuleList(app)
        let reread = element(app, "recent.capsule.read.seed-due")
        XCTAssertTrue(reread.waitForExistence(timeout: timeout), "Opened capsule stays readable")
        reread.click()
        XCTAssertTrue(readSheet.waitForExistence(timeout: timeout), "Reread letter opens on top of the list")
        element(app, "capsule.read.done").click()
        XCTAssertTrue(waitUntilGone(readSheet, timeout: 6))
        XCTAssertTrue(reread.waitForExistence(timeout: timeout), "Closing a letter returns to the list")
        closeCapsuleList(app)

        // 2. Open Important Days sheet, verify reminder toggle defaults OFF, and add a new date.
        daysCapsule.click()
        let milestonesSheet = element(app, "milestones.sheet")
        XCTAssertTrue(milestonesSheet.waitForExistence(timeout: timeout))
        XCTAssertTrue(element(app, "milestones.hero").waitForExistence(timeout: timeout))

        let reminderToggle = element(app, "milestones.reminder.toggle")
        XCTAssertTrue(reminderToggle.waitForExistence(timeout: timeout))
        XCTAssertEqual(reminderToggle.value as? Int ?? 0, 0, "Milestone reminders must be OFF by default")

        element(app, "milestones.add.toggle").click()
        let titleField = element(app, "milestones.add.title")
        XCTAssertTrue(titleField.waitForExistence(timeout: timeout))
        titleField.click()
        titleField.typeText("第一次看雪")
        element(app, "milestones.add.save").click()
        XCTAssertTrue(app.staticTexts["第一次看雪"].waitForExistence(timeout: timeout))

        Thread.sleep(forTimeInterval: 0.5)
        capture(app, "ca1b-mac-important-days-zh")

        element(app, "milestones.done").click()
        XCTAssertTrue(waitUntilGone(milestonesSheet, timeout: 6))

        // 3. Retract & edit sealed capsule within 24 h.
        openCapsuleList(app)
        retractButton.click()
        let sealSheet = element(app, "capsule.seal.sheet")
        XCTAssertTrue(sealSheet.waitForExistence(timeout: timeout))
        XCTAssertTrue(element(app, "capsule.seal.delete").waitForExistence(timeout: timeout), "Retract sheet offers Delete")
        let sealTitle = element(app, "capsule.seal.title")
        XCTAssertTrue(sealTitle.waitForExistence(timeout: timeout))
        sealTitle.click()
        sealTitle.typeKey("a", modifierFlags: .command)
        sealTitle.typeText("明年冬天的信")
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, "ca1b-mac-capsule-seal-zh")
        element(app, "capsule.seal.confirm").click()
        XCTAssertTrue(waitUntilGone(sealSheet, timeout: 6))
        XCTAssertTrue(app.staticTexts["明年冬天的信"].waitForExistence(timeout: timeout))
        closeCapsuleList(app)
        assertNoCapsuleAreaOnPage(app)

        app.terminate()
    }

    /// The capsule list behind ⋯ from empty: seal a letter, keep its body hidden, retract and delete it.
    func testTimeCapsuleListFromEmptySealsAndDeletes() {
        let app = launchRecent(language: "zh-Hans", locale: "zh_CN", extraArguments: ["-MomentsCoupleRituals", "YES"])
        openCapsuleList(app)
        let empty = element(app, "recent.capsules.emptyCompose")
        XCTAssertTrue(empty.waitForExistence(timeout: timeout), "Empty list is missing its compose row")
        empty.click()

        let sealSheet = element(app, "capsule.seal.sheet")
        XCTAssertTrue(sealSheet.waitForExistence(timeout: timeout))
        let body = "一年以后再看的悄悄话"
        let textField = element(app, "capsule.seal.text")
        textField.click()
        textField.typeText(body)
        element(app, "capsule.seal.confirm").click()
        XCTAssertTrue(waitUntilGone(sealSheet, timeout: 6))

        let retract = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "recent.capsule.retract.")).firstMatch
        XCTAssertTrue(retract.waitForExistence(timeout: timeout), "The new letter must be listed as sealed with a retract button")
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", body, body)).firstMatch.exists,
            "Sealed letter body must never show in the list"
        )

        retract.click()
        XCTAssertTrue(sealSheet.waitForExistence(timeout: timeout), "Retract sheet opens on top of the list")
        element(app, "capsule.seal.delete").click()
        XCTAssertTrue(waitUntilGone(sealSheet, timeout: 6))
        XCTAssertTrue(empty.waitForExistence(timeout: timeout), "Deleting the only letter must bring back the empty row")

        closeCapsuleList(app)
        assertNoCapsuleAreaOnPage(app)
        app.terminate()
    }

    /// "About a chapter": none at first, chosen from the drop-down, kept when the letter is
    /// retracted, taken back; an opened letter leads to its chapter. In the smallest window.
    func testALetterCanBeAboutAChapterAndOpensItWhenRead() {
        let app = launchRecent(
            language: "zh-Hans", locale: "zh_CN",
            extraArguments: ["-MomentsCoupleRituals", "YES", "-MomentsUITestCoupleRitualsSeed", "-MomentsUITestSmallWindow"]
        )
        func press(_ id: String) {
            let part = element(app, id)
            XCTAssertTrue(part.waitForExistence(timeout: timeout), "Missing \(id)")
            part.click()
        }
        func chosen() -> String {
            let row = element(app, "capsule.seal.chapter")
            XCTAssertTrue(row.waitForExistence(timeout: timeout), "The chapter row is missing")
            return row.value as? String ?? ""
        }
        openCapsuleList(app)
        press("recent.capsule.retract.seed-sealed")
        XCTAssertEqual(chosen(), "不选")
        press("capsule.seal.chapter")
        let menu = element(app, "capsule.chapter.menu")
        XCTAssertTrue(menu.waitForExistence(timeout: timeout))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntilGone(menu, timeout: 6), "Esc must close the drop-down")
        XCTAssertFalse(waitUntilGone(element(app, "capsule.seal.text"), timeout: 1), "Esc must not close the letter with the drop-down")
        press("capsule.seal.chapter")
        press("capsule.chapter.option.journeyB")
        XCTAssertTrue(waitUntilGone(element(app, "capsule.chapter.menu"), timeout: 6))
        XCTAssertFalse(["", "不选"].contains(chosen()), "The chosen chapter is not shown")
        let window = app.windows.firstMatch.frame
        XCTAssertTrue(window.contains(element(app, "capsule.seal.confirm").frame), "Seal must fit inside the 900x600 window")
        capture(app, "letter-chapter-mac-M3-900x600")
        press("capsule.seal.confirm")

        press("recent.capsule.retract.seed-sealed")
        XCTAssertNotEqual(chosen(), "不选", "Retracting lost the chapter")
        press("capsule.seal.chapter")
        press("capsule.chapter.none")
        XCTAssertTrue(waitUntilGone(element(app, "capsule.chapter.menu"), timeout: 6))
        XCTAssertEqual(chosen(), "不选")
        press("capsule.seal.confirm")

        press("recent.capsule.open.seed-due")
        press("capsule.read.openChapter")
        XCTAssertTrue(waitUntilGone(element(app, "capsules.list.sheet"), timeout: 6), "The list must close with the letter")
        XCTAssertTrue(waitUntilGone(element(app, "recent.page"), timeout: 6), "The letter did not open its chapter")
        app.terminate()
    }

    /// "Other Chapters…" puts the keyboard in its search field: typing right away
    /// searches and leaves the letter's title alone, and Esc closes only the drop-down.
    func testOtherChaptersSearchTakesTheKeyboardFromTheLetter() {
        let app = launchRecent(
            language: "zh-Hans", locale: "zh_CN",
            extraArguments: ["-MomentsCoupleRituals", "YES", "-MomentsUITestCoupleRitualsSeed", "-MomentsUITestChapters", "8"]
        )
        openCapsuleList(app)
        for id in ["recent.capsule.retract.seed-sealed", "capsule.seal.title", "capsule.seal.chapter", "capsule.chapter.others"] {
            let part = element(app, id)
            XCTAssertTrue(part.waitForExistence(timeout: timeout), "Missing \(id)")
            part.click()
        }
        let search = element(app, "capsule.chapter.search")
        XCTAssertTrue(search.waitForExistence(timeout: timeout), "The search field is missing")
        Thread.sleep(forTimeInterval: 0.5)
        app.typeText("journeyB")
        XCTAssertEqual(search.value as? String, "journeyB", "Typing must go into the search field")
        XCTAssertEqual(element(app, "capsule.seal.title").value as? String, "Next Year Note", "Typing must not change the letter's title")
        XCTAssertTrue(element(app, "capsule.chapter.option.journeyB").waitForExistence(timeout: timeout))
        capture(app, "letter-chapter-mac-search")

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntilGone(element(app, "capsule.chapter.menu"), timeout: 6), "Esc must close the drop-down")
        XCTAssertFalse(waitUntilGone(element(app, "capsule.seal.text"), timeout: 1), "Esc must not close the letter with the drop-down")
        let title = element(app, "capsule.seal.title")
        title.click()
        app.typeText("2")
        XCTAssertTrue((title.value as? String ?? "").contains("2"), "The letter must take the keyboard again")
        app.terminate()
    }

    func testRecentDaysCapsuleFitsSmallWindowInEnglish() {
        let app = launchRecent(
            language: "en",
            locale: "en_US",
            extraArguments: ["-MomentsCoupleRituals", "YES", "-MomentsUITestCoupleRitualsSeed", "-MomentsUITestSmallWindow"]
        )
        let windowFrame = app.windows.firstMatch.frame
        let daysCapsule = element(app, "recent.daysTogether")
        XCTAssertTrue(daysCapsule.waitForExistence(timeout: timeout))
        XCTAssertTrue(windowFrame.contains(daysCapsule.frame), "Days capsule must fit inside 900x600 window: \(daysCapsule.frame) vs \(windowFrame)")
        Thread.sleep(forTimeInterval: 0.6)
        capture(app, "ca1b-mac-recent-en-900x600")

        openCapsuleList(app)
        for id in ["capsules.list.sheet", "capsules.list.close", "recent.capsules.compose"] {
            let part = element(app, id)
            XCTAssertTrue(part.waitForExistence(timeout: timeout), "Missing \(id)")
            XCTAssertTrue(windowFrame.contains(part.frame), "\(id) must fit inside 900x600 window: \(part.frame) vs \(windowFrame)")
        }
        Thread.sleep(forTimeInterval: 0.6)
        capture(app, "ca1b-mac-capsule-list-en-900x600")
        app.terminate()
    }

    private func launchRecent(language: String, locale: String, extraArguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale
        ] + extraArguments
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout))
        app.assertForeground()
        XCTAssertTrue(element(app, "recent.page").waitForExistence(timeout: timeout))
        return app
    }

    private func openCapsuleList(_ app: XCUIApplication) {
        let more = element(app, "recent.more")
        XCTAssertTrue(more.waitForExistence(timeout: timeout), "⋯ menu missing on Recent")
        more.click()
        let item = element(app, "recent.more.capsules")
        XCTAssertTrue(item.waitForExistence(timeout: timeout), "Time Capsules menu item missing")
        item.click()
        XCTAssertTrue(element(app, "capsules.list.sheet").waitForExistence(timeout: timeout), "Time Capsules list did not open")
    }

    private func closeCapsuleList(_ app: XCUIApplication) {
        element(app, "capsules.list.close").click()
        XCTAssertTrue(waitUntilGone(element(app, "capsules.list.sheet"), timeout: 6), "Time Capsules list did not close")
    }

    private func assertNoCapsuleAreaOnPage(_ app: XCUIApplication) {
        XCTAssertFalse(element(app, "recent.capsules").exists, "Recent itself must not list time capsules")
        XCTAssertFalse(element(app, "recent.capsule.compose").exists, "Recent itself must not show the seal button")
        let retract = NSPredicate(format: "identifier BEGINSWITH %@", "recent.capsule.retract.")
        XCTAssertFalse(app.descendants(matching: .any).matching(retract).firstMatch.exists, "Recent itself must not show capsule rows")
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        let exp = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [exp], timeout: timeout) == .completed
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = app.windows.firstMatch.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
