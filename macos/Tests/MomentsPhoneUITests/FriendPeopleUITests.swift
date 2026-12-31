import XCTest

/// The people of a made-up chapter that I started (`FriendPeopleDemo`): no
/// iCloud, nobody is let in or put out.
final class FriendPeopleUITests: PhoneUITestCase {
    private func read(_ people: String) {
        launch(scenario: "empty", language: "zh-Hans", more: [
            "-MomentsFriendDemo", "asks", "-MomentsFriendReadDemo", "whole", "-MomentsFriendPeopleDemo", people,
        ])
        XCTAssertTrue(openTab("tab.chapters"), "No Chapters tab")
        expect("friends.card", "The chapter is not on the list").tap()
        expect("friends.read.range", "It was not read")
    }

    private func any(_ identifier: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: identifier).firstMatch }

    private func saying(_ identifier: String, _ words: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", identifier, words)).firstMatch
    }

    private func openPeople(_ people: String) {
        read(people)
        expect("friends.people", "No way to the people").tap()
        XCTAssertTrue(saying("friends.people.person", "阿哲").waitForExistence(timeout: timeout), "The list does not come")
    }

    private func answer(_ button: String) {
        let alert: XCUIElement = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: timeout), "It does not ask")
        alert.buttons[button].tap()
    }

    /// p08: somebody asks; a yes lets them in.
    func testLettingSomebodyIn() {
        openPeople("asks")
        XCTAssertTrue(saying("friends.people.asker", "lena@example.com").exists, "It does not say who asks")
        XCTAssertTrue(any("friends.people.link").waitForExistence(timeout: timeout), "No link for others")
        any("friends.people.approve").tap()
        XCTAssertTrue(saying("friends.people.person", "李梅").waitForExistence(timeout: timeout), "She is not in")
        XCTAssertFalse(any("friends.people.asker").exists)
        expect("friends.people.close", "No way to close").tap()
        XCTAssertTrue(any("friends.people.sheet").waitForNonExistence(timeout: timeout))
        XCTAssertTrue(saying("friends.people", "3").waitForExistence(timeout: timeout), "The page still counts two")
    }

    func testSayingNoLetsNobodyIn() {
        openPeople("asks")
        any("friends.people.decline").tap()
        XCTAssertTrue(any("friends.people.asker").waitForNonExistence(timeout: timeout), "She still asks")
        XCTAssertFalse(saying("friends.people.person", "李梅").exists)
    }

    /// p42 and an answer that never comes.
    func testNothingIsSaidThatIsNotKnown() {
        openPeople("expected")
        any("friends.people.approve").tap()
        XCTAssertTrue(saying("friends.people.person", "还没进来").waitForExistence(timeout: timeout), "It does not say that she has yet to come")
        openPeople("unanswered")
        any("friends.people.approve").tap()
        XCTAssertTrue(any("friends.people.goOn").waitForExistence(timeout: timeout), "It does not say that it is not known")
        XCTAssertTrue(any("friends.people.asker").exists)
        XCTAssertFalse(saying("friends.people.person", "李梅").exists)
    }

    /// m14 on the iPhone: what goes with him is said first.
    func testPuttingSomebodyOut() {
        openPeople("asks")
        any("friends.people.remove").tap()
        let alert: XCUIElement = app.alerts["把阿哲移出篇章？"]
        XCTAssertTrue(alert.waitForExistence(timeout: timeout), "It does not ask")
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "9 张照片")).firstMatch.exists, "It does not say how many photos go")
        alert.buttons["取消"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: timeout))
        XCTAssertTrue(saying("friends.people.person", "阿哲").exists, "Cancel put him out")
        any("friends.people.remove").tap()
        answer("移出")
        XCTAssertTrue(saying("friends.people.person", "阿哲").waitForNonExistence(timeout: timeout), "He is still in")
        XCTAssertFalse(any("friends.people.card").exists)
    }

    /// p28 and p47.
    func testSomebodyWhoIsNoLongerOnTheList() {
        read("gone")
        XCTAssertTrue(any("friends.people.keep").waitForExistence(timeout: timeout), "It does not ask about his photos")
        any("friends.people.keep").tap()
        XCTAssertTrue(any("friends.people.card").waitForNonExistence(timeout: timeout))
        read("back")
        XCTAssertTrue(any("friends.people.goOn").waitForExistence(timeout: timeout))
        any("friends.people.goOn").tap()
        let still: XCUIElement = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "照片没有动")).firstMatch
        XCTAssertTrue(still.waitForExistence(timeout: timeout), "It does not say that he is there")
    }

    /// p40.
    func testARemovalThatIsNotFinished() {
        read("halfway")
        XCTAssertTrue(any("friends.people.goOn").waitForExistence(timeout: timeout), "It does not say what is left")
        any("friends.people.goOn").tap()
        XCTAssertTrue(any("friends.people.card").waitForNonExistence(timeout: timeout), "The rest is still there")
    }

    /// p22, p39: only on the page of whoever started the chapter.
    func testTakingOutSomebodyElsesWords() {
        read("asks")
        let theirs: XCUIElement = saying("friends.read.words", "豆腐比雨还好喝")
        for _ in 0 ..< 14 where !(theirs.exists && theirs.isHittable) { app.swipeUp(velocity: .slow) }
        theirs.press(forDuration: 1)
        let remove: XCUIElement = app.buttons["把这段字从篇章里移除…"]
        XCTAssertTrue(remove.waitForExistence(timeout: timeout), "No way to take them out")
        remove.tap()
        answer("移除")
        XCTAssertTrue(theirs.waitForNonExistence(timeout: timeout), "The words are still there")
    }
}
