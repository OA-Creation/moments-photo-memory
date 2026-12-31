import XCTest

/// "What I wrote" (`FriendMyWordsDemo`): what is kept on the device, finding
/// out, going on, letting go and saving. No iCloud.
final class FriendMyWordsUITests: PhoneUITestCase {
    private func start(_ words: String, list: String = "list", chapter: String = "whole", more: [String] = []) {
        launch(scenario: "empty", language: "zh-Hans", more: [
            "-MomentsFriendDemo", list, "-MomentsFriendReadDemo", chapter, "-MomentsFriendWordsDemo", words,
        ] + more)
        XCTAssertTrue(openTab("tab.chapters"), "No Chapters tab")
    }

    private func openFromThePeople() {
        expect("friends.card", "The chapter is not on the list").tap()
        expect("friends.read.range", "It was not read")
        expect("friends.people", "No way to the people").tap()
        expect("friends.mine.open", "No way to what I wrote").tap()
        expect("friends.mine.footnote", "It did not open")
    }

    private func any(_ identifier: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: identifier).firstMatch }

    private func status(_ words: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "friends.mine.status", words)).firstMatch
    }

    /// p24: "Check" finds them in the chapter, "Continue" opens the field
    /// there, and only its button adds anything.
    func testCheckingAndGoingOn() {
        start("some")
        openFromThePeople()
        XCTAssertTrue(status("不知道有没有加进「京都的秋天」").exists, "It does not say that it is not known")
        XCTAssertTrue(status("还没加进篇章，只在这里").exists, "It does not say where the draft is")
        XCTAssertTrue(status("京都的秋天 · 12月29日").exists, "It does not say where they were added")
        any("friends.mine.check").tap()
        XCTAssertTrue(status("不知道有没有加进").waitForNonExistence(timeout: timeout), "The answer does not show")
        any("friends.mine.continue").tap()
        let field: XCUIElement = expect("friends.write.field", "The field did not open")
        XCTAssertEqual(field.value as? String, "下次带上我。")
        expect("friends.write.send", "No button to add them").tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: timeout), "It stays open")
        expect("friends.people", "The chapter is gone").tap()
        expect("friends.mine.open", "No way to what I wrote").tap()
        expect("friends.mine.footnote", "It did not open again")
        XCTAssertFalse(any("friends.mine.continue").exists, "They still count as not added")
        XCTAssertTrue(app.staticTexts["下次带上我。"].exists)
    }

    /// Asked first, naming them, and only these go.
    func testLettingGo() {
        start("some")
        openFromThePeople()
        app.staticTexts["下次带上我。"].press(forDuration: 1.2)
        expect("friends.mine.discard", "No way to let them go").tap()
        XCTAssertTrue(app.alerts["删除这段字？"].waitForExistence(timeout: timeout), "It does not ask")
        let names = NSPredicate(format: "label CONTAINS %@", "下次带上我。")
        XCTAssertTrue(app.alerts.staticTexts.containing(names).firstMatch.exists, "It does not say which")
        app.alerts.buttons["取消"].tap()
        XCTAssertTrue(app.staticTexts["下次带上我。"].waitForExistence(timeout: timeout), "Cancel let them go")
        app.staticTexts["下次带上我。"].press(forDuration: 1.2)
        expect("friends.mine.discard", "No way to let them go").tap()
        app.alerts.buttons["删除"].tap()
        XCTAssertTrue(app.staticTexts["下次带上我。"].waitForNonExistence(timeout: timeout), "They are still there")
        XCTAssertTrue(app.staticTexts["竹子比我想的高好多。"].exists)
        app.staticTexts["竹子比我想的高好多。"].press(forDuration: 1.2)
        expect("friends.mine.copy", "They can't be copied")
        XCTAssertFalse(any("friends.mine.discard").exists, "What was added can be let go here")
    }

    /// Saving asks where, and the page stays.
    func testSavingAsText() {
        start("some")
        openFromThePeople()
        expect("friends.mine.save", "No way to save").tap()
        // The system's page, in the language of the simulator. Its other
        // buttons differ between versions of iOS.
        let save: XCUIElement = app.buttons.matching(NSPredicate(format: "label IN %@", ["保存", "存储", "Save", "Sichern"])).firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: timeout), "It does not ask where")
        let name: XCUIElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "value BEGINSWITH %@ OR label BEGINSWITH %@", "我写过的字.", "我写过的字.")).firstMatch
        let plainName: XCUIElement = app.textFields.matching(NSPredicate(format: "value BEGINSWITH %@", "我写过的字")).firstMatch
        XCTAssertTrue(plainName.waitForExistence(timeout: timeout) || name.exists, "The file has no name")
        let cancel: XCUIElement = app.buttons.matching(NSPredicate(format: "label IN %@", ["取消", "Cancel", "Abbrechen"])).firstMatch
        if cancel.exists { cancel.tap() } else {
            // Pulled down by its top, as any page of the system.
            let window: XCUIElement = app.windows.firstMatch
            let top: CGFloat = (save.frame.midY - window.frame.minY) / window.frame.height
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: top))
                .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
        }
        XCTAssertTrue(save.waitForNonExistence(timeout: timeout), "The system's page stays")
        expect("friends.mine.footnote", "The page went, too")
        XCTAssertFalse(any("friends.mine.notice").exists, "Cancelling is no trouble")
        XCTAssertTrue(app.staticTexts["下次带上我。"].exists && app.staticTexts["竹子比我想的高好多。"].exists, "Something went")
        XCTAssertTrue(any("friends.mine.save").isEnabled, "It can't be tried again")
    }

    /// p29: the way there when the chapter is gone, and no way back into it.
    func testAfterTheChapterClosed() {
        start("some", chapter: "closed")
        expect("friends.card", "The chapter is not on the list").tap()
        XCTAssertTrue(app.alerts.buttons["看我写过的字"].waitForExistence(timeout: timeout), "No way to what I wrote")
        app.alerts.buttons["看我写过的字"].tap()
        expect("friends.mine.footnote", "It did not open")
        XCTAssertTrue(app.staticTexts["竹子比我想的高好多。"].exists)
    }

    /// Without any chapter the list itself leads there.
    func testWithoutAChapter() {
        start("damaged", list: "empty")
        expect("friends.mine.open", "No way to what I wrote").tap()
        expect("friends.mine.damaged", "It does not say that a file can't be read")
        XCTAssertFalse(any("friends.mine.check").exists || any("friends.mine.continue").exists, "It offers a chapter that is not there")
        XCTAssertTrue(status("没有加进去，字还在这里").exists)
        XCTAssertFalse(status("京都的秋天").exists, "It names a chapter that can't be opened")
    }

    func testNothingWasWritten() {
        start("none", list: "empty")
        expect("friends.join", "The list did not come")
        XCTAssertFalse(any("friends.mine.open").exists)
        start("none")
        openFromThePeople()
        expect("friends.mine.empty", "It does not say that it is empty")
        XCTAssertFalse(any("friends.mine.save").isEnabled)
    }

    func testVeryManyAtTheLargestText() {
        start("many", more: TextSize.accessibility5.arguments)
        openFromThePeople()
        XCTAssertTrue(any("friends.mine.check").exists)
        for _ in 0 ..< 3 { app.swipeUp(velocity: .fast) }
        expect("friends.mine.save", "The button is gone")
        XCTAssertTrue(any("friends.mine.save").isHittable)
    }

    /// Somebody else signs in while a chapter is open; the page itself is in
    /// `FriendChaptersHostTests`.
    func testNothingStaysForSomebodyElse() {
        start("some", chapter: "account")
        expect("friends.card", "The chapter is not on the list").tap()
        XCTAssertTrue(any("friends.read").waitForNonExistence(timeout: timeout))
        XCTAssertFalse(any("friends.mine.open").waitForExistence(timeout: 2), "It is still offered")
    }
}
