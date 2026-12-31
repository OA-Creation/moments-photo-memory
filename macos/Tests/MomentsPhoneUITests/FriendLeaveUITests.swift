import XCTest

/// A made-up chapter that somebody else started (`FriendEndDemo`): who is in
/// it, leaving it, and what is asked after going in again. No iCloud.
final class FriendLeaveUITests: PhoneUITestCase {
    /// - Parameter first: what can be reached first; a card over the page
    ///   hides the page behind it.
    private func read(_ end: String, first: String = "friends.read.range") {
        launch(scenario: "empty", language: "zh-Hans", more: [
            "-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", "whole", "-MomentsFriendEndDemo", end,
        ])
        XCTAssertTrue(openTab("tab.chapters"), "No Chapters tab")
        expect("friends.card", "The chapter is not on the list").tap()
        expect(first, "It was not read")
    }

    private func any(_ identifier: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: identifier).firstMatch }

    private func saying(_ identifier: String, _ words: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", identifier, words)).firstMatch
    }

    private func askToLeave() {
        expect("friends.people", "No way to the people").tap()
        expect("friends.people.leave", "No way out").tap()
        expect("friends.stay.leave", "It does not ask")
    }

    private func leaves() {
        XCTAssertTrue(any("friends.read").waitForNonExistence(timeout: timeout), "The page stays")
        XCTAssertTrue(any("friends.card").waitForNonExistence(timeout: timeout), "The chapter is still on the list")
        XCTAssertFalse(app.alerts.firstMatch.exists, "It says that the chapter can't be opened")
    }

    /// p25, p26: nothing happens before the yes, and "also delete my words" is off.
    func testLeaving() {
        read("whole")
        expect("friends.people", "No way to the people").tap()
        XCTAssertTrue(saying("friends.people.person", "开始了这个篇章").waitForExistence(timeout: timeout), "It does not say who started it")
        XCTAssertTrue(saying("friends.people.person", "加了 2 张").exists, "I am not on the list")
        XCTAssertFalse(any("friends.people.remove").exists)
        XCTAssertFalse(any("friends.people.stopOnMac").exists)
        expect("friends.people.leave", "No way out").tap()
        XCTAssertTrue(saying("friends.stay.detail", "2 张照片会一起移除").waitForExistence(timeout: timeout), "It does not say how many photos go")
        let withWords: XCUIElement = app.switches["friends.stay.withWords"]
        XCTAssertEqual(withWords.value as? String, "0")
        expect("friends.stay.cancel", "No way back").tap()
        XCTAssertTrue(any("friends.stay.cancel").waitForNonExistence(timeout: timeout))
        XCTAssertTrue(any("friends.people.leave").exists, "Cancel left the chapter")
        any("friends.people.leave").tap()
        expect("friends.stay.leave", "It does not ask again").tap()
        leaves()
    }

    /// p26 with the switch on: it no longer says that the words stay.
    func testLeavingWithoutLeavingWords() {
        read("whole")
        askToLeave()
        XCTAssertTrue(saying("friends.stay.detail", "你写的字会留下").exists)
        app.switches["friends.stay.withWords"].switches.firstMatch.tap()
        XCTAssertTrue(saying("friends.stay.detail", "你写的字会留下").waitForNonExistence(timeout: timeout), "It says that the words stay")
        any("friends.stay.leave").tap()
        leaves()
    }

    /// p41: the page says so, and "Check" asks again before it goes on.
    func testAWayOutWithoutAnAnswer() {
        read("leaveLost")
        askToLeave()
        any("friends.stay.leave").tap()
        // The card is a group without a label: its words are texts inside.
        let title: XCUIElement = app.descendants(matching: .any).matching(identifier: "friends.stay.card")
            .descendants(matching: .staticText).matching(NSPredicate(format: "label CONTAINS %@", "还不确定退出了没有")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: timeout), "It does not say that it is not known")
        expect("friends.people.close", "The list closed").tap()
        XCTAssertTrue(any("friends.people.sheet").waitForNonExistence(timeout: timeout))
        expect("friends.stay.goOn", "The page does not say it").tap()
        expect("friends.stay.leave", "It does not ask again").tap()
        leaves()
    }

    /// p46.
    func testPhotosFromBefore() {
        read("cameBack", first: "friends.stay.keep")
        XCTAssertTrue(app.staticTexts["你以前加的 2 张照片，还留着吗？"].waitForExistence(timeout: timeout), "It does not ask")
        expect("friends.stay.keep", "No way to keep them").tap()
        XCTAssertTrue(any("friends.stay.keep").waitForNonExistence(timeout: timeout))
        XCTAssertTrue(saying("friends.read.range", "16 张").waitForExistence(timeout: timeout), "Keeping took some out")
        read("cameBack", first: "friends.stay.keep")
        expect("friends.stay.remove", "No way to remove them").tap()
        XCTAssertTrue(saying("friends.read.range", "14 张").waitForExistence(timeout: timeout), "They are still there")
        XCTAssertFalse(any("friends.stay.card").exists)
    }
}
