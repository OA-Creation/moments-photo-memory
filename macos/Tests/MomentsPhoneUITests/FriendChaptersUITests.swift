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
        expect("friends.asked.hide", "No way to hide it").tap()
        XCTAssertTrue(app.staticTexts["12月29日申请了加入一个篇章"].waitForNonExistence(timeout: timeout))
    }

    /// p04: a link from outside opens the page; nobody goes in without a yes.
    func testALinkFromOutsideAsksBeforeGoingIn() {
        open("empty", link: "demo-yes")
        expect("friends.join.before", "It does not say what going in means")
        XCTAssertNil(find("friends.card", timeout: 1), "In without a yes")
        expect("friends.join.goIn", "No button to go in").tap()
        expect("friends.card", "The chapter is not on the list")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "16 photos · 3 people")).firstMatch.exists)
    }
}
