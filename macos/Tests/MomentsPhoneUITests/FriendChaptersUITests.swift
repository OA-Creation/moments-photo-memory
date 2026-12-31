import XCTest

/// Chapters with friends on the Chapters page and joining by a link, on
/// made-up chapters (`FriendChaptersDemo`): no iCloud, no real request.
final class FriendChaptersUITests: PhoneUITestCase {
    private func open(_ state: String?, link: String? = nil, language: String = "en") {
        var more: [String] = []
        if let state { more += ["-MomentsFriendDemo", state] }
        if let link { more += ["-MomentsFriendDemoLink", "https://www.icloud.com/share/" + link] }
        launch(scenario: "empty", language: language, more: more)
        if link == nil { XCTAssertTrue(openTab("tab.chapters"), "No Chapters tab") }
    }

    private func says(_ words: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
    }

    /// 28-p3, 28-p4: a link that is one, and leads nowhere or to a newer app.
    func testLinksThatDontOpen() {
        for (link, title) in [("demo-gone", "这个链接打不开了"), ("demo-newer", "先更新 Moments，再加入")] {
            open("empty", link: link, language: "zh-Hans")
            expect("friends.join.notice", "It does not say why")
            XCTAssertTrue(says(title).waitForExistence(timeout: timeout), "Missing: \(title)")
            XCTAssertNil(find("friends.join.before", timeout: 1))
        }
    }

    private func type(_ text: String) {
        let field: XCUIElement = expect("friends.join.field", "No field for the link")
        field.tap()
        field.typeText(text)
    }

    func testWithoutTheSwitchNothingShows() {
        open(nil)
        expect("chapters.empty", "The Chapters page did not open")
        XCTAssertNil(find("friends.section", timeout: 2), "Chapters with friends show with the switch off")
        XCTAssertNil(find("friends.join", timeout: 1))
    }

    /// p02, p06, p03: a wrong link is said at once; a right one is asked and
    /// leaves the note with its day; the note goes when it is hidden.
    func testAskingWithALink() {
        open("empty", language: "zh-Hans")
        expect("friends.startOnMac", "The empty list does not say where to start")
        expect("friends.join", "No way in by a link").tap()
        let ask: XCUIElement = expect("friends.join.ask", "No button to ask")
        XCTAssertFalse(ask.isEnabled, "An empty field can be asked with")
        expect("friends.join.whoSees", "It does not say who sees the name")
        type("https://example.com/abc")
        ask.tap()
        expect("friends.join.notice", "A wrong link is not called wrong")
        XCTAssertTrue(app.staticTexts["这不是篇章链接"].exists || app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "这不是篇章链接")).firstMatch.exists)
        XCTAssertFalse(ask.isEnabled)
        expect("friends.join.close", "No way to close").tap()
        expect("friends.join", "The page did not close").tap()
        XCTAssertNil(find("friends.join.notice", timeout: 1), "The last notice came back")
        type("https://www.icloud.com/share/demo-ask")
        ask.tap()
        expect("friends.asked", "The request is not on the list")
        XCTAssertTrue(app.staticTexts["12月29日申请了加入一个篇章"].waitForExistence(timeout: timeout))
        XCTAssertNil(find("friends.join.sheet", timeout: 1), "The page stayed open")
        XCTAssertFalse(says("现在还没有看到同意").exists, "Nobody has looked yet")
        expect("friends.asked.check", "No way to look").tap()
        XCTAssertTrue(says("现在还没有看到同意").waitForExistence(timeout: timeout), "The tap gets no answer")
        expect("friends.asked.hide", "No way to hide it").tap()
        XCTAssertTrue(app.staticTexts["12月29日申请了加入一个篇章"].waitForNonExistence(timeout: timeout))
    }

    /// 28-p1: a link from outside opens the page; nobody goes in without a yes.
    func testALinkFromOutsideAsksBeforeGoingIn() {
        open("empty", link: "demo-yes")
        expect("friends.join.before", "It does not say what going in means")
        XCTAssertTrue(app.staticTexts["Join this chapter?"].exists, "It does not ask")
        XCTAssertNil(find("friends.card", timeout: 1), "In without a yes")
        expect("friends.join.goIn", "No button to go in").tap()
        expect("friends.card", "The chapter is not on the list")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "16 photos · 3 people")).firstMatch.exists)
    }

    // MARK: Reading

    private func read(_ state: String, language: String = "zh-Hans") {
        launch(scenario: "empty", language: language, more: ["-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", state])
        XCTAssertTrue(openTab("tab.chapters"), "No Chapters tab")
        expect("friends.card", "The chapter is not on the list").tap()
    }

    /// Scrolls until it is on the screen.
    @discardableResult
    private func reach(_ element: XCUIElement, _ message: String) -> XCUIElement {
        for _ in 0 ..< 14 where !(element.exists && element.isHittable) { app.swipeUp() }
        XCTAssertTrue(element.exists, message)
        return element
    }

    /// p09, p10, p20, p48: days and times, who added it, the words, a
    /// removed photo in its place, and the photos without a date at the end.
    func testReadingAChapter() {
        read("whole")
        expect("friends.read.range", "The cover does not say when it was")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "5 天 · 16 张")).firstMatch.waitForExistence(timeout: timeout))
        XCTAssertTrue(app.staticTexts["小满开始的"].exists)
        XCTAssertNil(find("friends.read.note", timeout: 1), "A whole chapter needs no note")
        let words = app.descendants(matching: .any).matching(identifier: "friends.read.words")
        reach(words.matching(NSPredicate(format: "label CONTAINS %@", "豆腐比雨还好喝")).firstMatch, "The words under a photo are missing")
        reach(app.descendants(matching: .any).matching(identifier: "friends.read.removed").firstMatch, "The removed photo has no place")
        reach(words.matching(NSPredicate(format: "label CONTAINS %@", "竹子比我想的高好多")).firstMatch, "The removed photo's words are gone")
        let undated = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "friends.read.day", "没有日期"))
        reach(undated.firstMatch, "The photos without a date have no part of their own")
        expect("friends.read.back", "No way back").tap()
        expect("friends.join", "The list did not come back")
    }

    /// p30: one photo and its words; closes back onto the page.
    func testOpeningAPhoto() {
        read("whole")
        reach(app.descendants(matching: .any).matching(identifier: "friends.read.photo").firstMatch, "No photo").tap()
        expect("friends.photo.name", "It does not say who added it")
        app.swipeLeft()
        XCTAssertTrue(find("friends.photo.name") != nil, "The next photo did not come")
        expect("friends.photo.close", "No way to close").tap()
        XCTAssertTrue(app.descendants(matching: .any)["friends.photo.close"].waitForNonExistence(timeout: timeout))
        expect("friends.read.back", "The page is gone")
    }

    /// A drag on an enlarged photo moves it; at its own size it closes.
    func testPullingDownClosesOnlyAtItsOwnSize() {
        read("whole")
        reach(app.descendants(matching: .any).matching(identifier: "friends.read.photo").firstMatch, "No photo").tap()
        expect("friends.photo.close", "It did not open")
        let photo: XCUIElement = expect("friends.photo.image", "No large photo")
        photo.doubleTap()
        let from = photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let to = from.withOffset(CGVector(dx: 0, dy: 350))
        for _ in 0 ..< 2 { from.press(forDuration: 0.05, thenDragTo: to) }
        XCTAssertFalse(app.descendants(matching: .any)["friends.photo.close"].waitForNonExistence(timeout: 2), "It closed while enlarged")
        photo.doubleTap()
        _ = app.staticTexts.firstMatch.waitForExistence(timeout: 1)
        from.press(forDuration: 0.05, thenDragTo: to)
        XCTAssertTrue(app.descendants(matching: .any)["friends.photo.close"].waitForNonExistence(timeout: timeout), "It did not close")
    }

    /// Nothing of a chapter stays for somebody else, and no page without a
    /// way out.
    func testAnotherAccountClosesThePage() {
        read("account")
        expect("friends.read.back", "It did not open")
        XCTAssertTrue(app.descendants(matching: .any)["friends.read.back"].waitForNonExistence(timeout: timeout), "The page stayed")
        expectRootTitle(for: "tab.chapters", "The list did not come back")
        XCTAssertNil(find("friends.card", timeout: 1))
    }

    /// p11: what couldn't be read isn't called removed, and there is another try.
    func testNotEverythingWasRead() {
        read("missing")
        expect("friends.read.note", "It does not say that something may be missing")
        expect("friends.read.retry", "No other try")
        reach(app.descendants(matching: .any).matching(identifier: "friends.read.notLoaded").firstMatch, "The photo that was not read has no place")
    }

    /// p36, 28-p6: as it was seen before, and when. Never seen: no time is made up.
    func testOffline() {
        read("offline")
        expect("friends.read.range", "The first read failed")
        expect("friends.read.back", "No way back").tap()
        expect("friends.card", "No list").tap()
        expect("friends.read.note", "It does not say that this is an earlier state")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "没联网。这是今天")).firstMatch.exists)
        expect("friends.read.range", "What was seen before is gone")
        read("offlineSince")
        expect("friends.read.range", "The first read failed")
        expect("friends.read.back", "No way back").tap()
        expect("friends.card", "No list").tap()
        XCTAssertTrue(app.staticTexts["没联网。这是 12月27日 看到的样子"].waitForExistence(timeout: timeout), "It does not say which day")
        XCTAssertNil(find("friends.read.retry", timeout: 1))
        read("never")
        XCTAssertTrue(app.staticTexts["没有网络"].waitForExistence(timeout: timeout))
        XCTAssertNil(find("friends.read.range", timeout: 1), "It says how much there is without having read it")
    }

    /// p29: the page goes, the list says why once.
    func testAChapterThatClosed() {
        read("closed")
        expectClosedAlertOnTheList()
    }

    /// The same while a photo is large: the photo and the page go first.
    func testAChapterThatClosesUnderALargePhoto() {
        read("closedLater")
        reach(app.descendants(matching: .any).matching(identifier: "friends.read.photo").firstMatch, "No photo").tap()
        expect("friends.photo.image", "It did not open")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: timeout) || app.state == .runningBackgroundSuspended)
        app.activate()
        expectClosedAlertOnTheList()
    }

    private func expectClosedAlertOnTheList() {
        let alert: XCUIElement = app.alerts["「京都的秋天」打不开了"]
        XCTAssertTrue(alert.waitForExistence(timeout: timeout), "It does not say why the page went away")
        XCTAssertFalse(app.descendants(matching: .any)["friends.read.back"].exists, "It says so while the page is still there")
        XCTAssertFalse(alert.waitForNonExistence(timeout: 3), "Nobody can read it that fast")
        app.alerts.buttons["好"].tap()
        expect("friends.join", "The list did not come back")
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 2), "It says so twice")
    }

    /// 28-p8: no name is made up; and a newer app is said where it matters.
    func testNoNameAndANewerApp() {
        read("nameless")
        expect("friends.read.range", "It was not read")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "开始的")).firstMatch.exists)
        reach(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "friends.read.words", "一位朋友")).firstMatch, "Words without a writer")
        read("newer")
        expect("friends.read.note", "It does not say that a newer app is needed")
        XCTAssertNil(find("friends.read.retry", timeout: 1), "Trying again does not help")
    }
}
