import XCTest

/// Writing in a made-up chapter with friends and taking things out of it
/// (`FriendReadingDemo`, `FriendWritingDemo`): no iCloud, nothing is sent.
final class FriendWritingUITests: PhoneUITestCase {
    private func read(_ state: String, more: [String] = []) {
        launch(scenario: "empty", language: "zh-Hans", more: ["-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", state] + more)
        XCTAssertTrue(openTab("tab.chapters"), "No Chapters tab")
        expect("friends.card", "The chapter is not on the list").tap()
        expect("friends.read.range", "It was not read")
    }

    private func saying(_ identifier: String, _ words: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", identifier, words)).firstMatch
    }

    @discardableResult
    private func reach(_ element: XCUIElement, _ message: String) -> XCUIElement {
        for _ in 0 ..< 14 where !(element.exists && element.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(element.exists, message)
        return element
    }

    private func any(_ identifier: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: identifier).firstMatch }

    /// Opens the field about the whole chapter and types.
    private func writeAboutTheChapter(_ words: String) {
        reach(any("friends.write.chapter"), "No way to write about the chapter").tap()
        type(words)
    }

    private func type(_ words: String) {
        let field: XCUIElement = expect("friends.write.field", "No field")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: timeout), "The field is not ready to type")
        field.typeText(words)
    }

    private func send() {
        let send: XCUIElement = expect("friends.write.send", "No button to add")
        XCTAssertTrue(send.isHittable, "The keyboard covers the button")
        send.tap()
        XCTAssertTrue(any("friends.write.sheet").waitForNonExistence(timeout: timeout), "The field stayed open")
    }

    /// p18, p09: about the chapter.
    func testWritingAboutTheChapter() {
        read("whole")
        reach(any("friends.write.chapter"), "No way to write about the chapter").tap()
        XCTAssertFalse(expect("friends.write.send", "No button to add").isEnabled, "Nothing can be added")
        expect("friends.write.footnote", "It does not say who can see it")
        type("Hello all")
        send()
        reach(saying("friends.read.words", "Hello all"), "The words are not in the chapter")
        XCTAssertFalse(any("friends.unsent").exists)
    }

    /// p10, p19, p38: under a photo; one's own words are changed, then deleted.
    func testWritingUnderAPhotoThenChangingAndDeleting() {
        read("whole")
        let mine: XCUIElement = saying("friends.read.words", "豆腐比雨还好喝")
        reach(mine, "My words are missing")
        reach(any("friends.words.edit"), "My words have no pencil").tap()
        type(" yes")
        send()
        let changed: XCUIElement = saying("friends.read.words", "yes")
        XCTAssertTrue(changed.waitForExistence(timeout: timeout), "The change is not in the chapter")
        any("friends.words.edit").tap()
        expect("friends.write.delete", "No way to delete").tap()
        let question: XCUIElement = app.alerts["删除这段字？"]
        XCTAssertTrue(question.waitForExistence(timeout: timeout), "It does not ask")
        question.buttons["删除"].tap()
        XCTAssertTrue(changed.waitForNonExistence(timeout: timeout), "The words are still there")
        reach(any("friends.write.photo"), "No way to write under a photo").tap()
        type("So wet")
        send()
        XCTAssertTrue(saying("friends.read.words", "So wet").waitForExistence(timeout: timeout))
    }

    /// Closing and even quitting keeps what was typed, where it was typed.
    func testADraftSurvivesClosingAndQuitting() {
        read("whole")
        writeAboutTheChapter("Half a")
        expect("friends.write.close", "No way to close").tap()
        XCTAssertFalse(saying("friends.read.words", "Half a").exists, "It went out unasked")
        reach(any("friends.write.chapter"), "No way to write").tap()
        XCTAssertEqual(expect("friends.write.field", "No field").value as? String, "Half a")
        type(" word")
        // Kept while typing: nothing is closed or sent before the app ends.
        _ = any("friends.write.none").waitForExistence(timeout: 1.5)
        app.terminate()
        read("whole", more: ["-MomentsFriendKeepWriting"])
        reach(any("friends.write.chapter"), "No way to write").tap()
        XCTAssertEqual(expect("friends.write.field", "No field").value as? String, "Half a word")
    }

    /// p34: surely not added; the words stay and can be tried again.
    func testWordsThatWereNotAdded() {
        read("offline")
        writeAboutTheChapter("Not yet")
        send()
        XCTAssertTrue(saying("friends.unsent.status", "没有加进去，字还在这里").waitForExistence(timeout: timeout), "It does not say so")
        reach(any("friends.unsent.again"), "No other try").tap()
        XCTAssertTrue(saying("friends.unsent.status", "没有加进去").waitForExistence(timeout: timeout))
        XCTAssertTrue(saying("friends.read.words", "Not yet").exists, "The words are gone")
    }

    /// p33: no answer. A look tells, and the words are there once.
    func testWordsWithoutAnAnswer() {
        read("lost")
        writeAboutTheChapter("Anyone?")
        send()
        XCTAssertTrue(saying("friends.unsent.status", "不知道有没有加进去").waitForExistence(timeout: timeout), "It claims to know")
        for _ in 0 ..< 12 where any("friends.unsent.check").exists {
            let check: XCUIElement = any("friends.unsent.check")
            if check.isHittable, check.isEnabled { check.tap() }
            _ = any("friends.unsent.check").waitForNonExistence(timeout: 2)
        }
        XCTAssertFalse(any("friends.unsent").exists, "Still not known")
        let words = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "friends.read.words", "Anyone?"))
        XCTAssertEqual(words.count, 1, "They are there twice, or not at all")
    }

    /// p23: changed on another device meanwhile; the person chooses.
    func testWordsChangedElsewhere() {
        changeWordsChangedElsewhere()
        expect("friends.compare.useMine", "No choice").tap()
        XCTAssertTrue(saying("friends.read.words", " ok").waitForExistence(timeout: timeout))
    }

    /// The other choice: the page behind the sheet shows the chapter's newer words.
    func testKeepingTheWordsChangedElsewhere() {
        changeWordsChangedElsewhere()
        expect("friends.compare.keepTheirs", "No choice").tap()
        XCTAssertTrue(any("friends.write.sheet").waitForNonExistence(timeout: timeout), "The sheet stays")
        XCTAssertTrue(saying("friends.read.words", "豆腐和热茶").waitForExistence(timeout: timeout), "The page shows the old words")
        XCTAssertFalse(saying("friends.read.words", "豆腐比雨还好喝").exists, "The old words are still there")
    }

    private func changeWordsChangedElsewhere() {
        read("changed")
        reach(saying("friends.read.words", "豆腐比雨还好喝"), "My words are missing")
        reach(any("friends.words.edit"), "No pencil").tap()
        type(" ok")
        expect("friends.write.send", "No button").tap()
        XCTAssertTrue(app.staticTexts["这段字刚在别处改过"].waitForExistence(timeout: timeout), "It does not say so")
        expect("friends.compare.chapter", "The chapter's words are missing")
    }

    /// p44: the photo goes while the words are on their way.
    func testAPhotoThatGoesMeanwhile() {
        read("gone")
        reach(any("friends.write.photo"), "No way to write under a photo").tap()
        type("Still here")
        send()
        XCTAssertTrue(any("friends.read.removedMeanwhile").waitForExistence(timeout: timeout), "It does not say that the photo is gone")
        reach(saying("friends.read.words", "Still here"), "The words are gone")
    }

    /// 33-1: not added, and no photo to try again under.
    func testWordsWithoutTheirPhotoGoToTheStart() {
        read("goneBefore")
        reach(any("friends.write.photo"), "No way to write under a photo").tap()
        type("Still here")
        send()
        reach(any("friends.unsent.toStart"), "No way to keep them in the chapter").tap()
        XCTAssertTrue(any("friends.unsent").waitForNonExistence(timeout: timeout), "They are still called not added")
        for _ in 0 ..< 10 where !saying("friends.read.words", "Still here").exists { app.swipeDown() }
        XCTAssertTrue(saying("friends.read.words", "Still here").exists, "They aren't at the start")
        XCTAssertFalse(any("friends.unsent.again").exists)
    }

    /// 33-3: it isn't said to have failed, and not to be gone.
    func testAPhotoThatMayNotHaveBeenRemoved() {
        read("offline")
        reach(saying("friends.read.photo", "15:20"), "My photo is missing").tap()
        expect("friends.photo.remove", "No button").tap()
        app.alerts.buttons["移除"].firstMatch.tap()
        let title: XCUIElement = app.alerts["不知道有没有移除"]
        XCTAssertTrue(title.waitForExistence(timeout: timeout), "It does not say that it isn't known")
        XCTAssertTrue(title.staticTexts["照片可能还在篇章里。联网后再试一次。"].exists)
        XCTAssertTrue(title.buttons["再试一次"].exists)
        title.buttons["取消"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: timeout))
    }

    func testTheStartersICloudIsFull() {
        read("full")
        writeAboutTheChapter("One more")
        expect("friends.write.send", "No button").tap()
        XCTAssertTrue(saying("friends.write.footnote", "小满的 iCloud 空间满了").waitForExistence(timeout: timeout), "It does not say why")
        expect("friends.write.close", "No way to close").tap()
        XCTAssertTrue(saying("friends.unsent.status", "没有加进去").waitForExistence(timeout: timeout))
        XCTAssertTrue(saying("friends.read.words", "One more").exists)
    }

    /// p30, p21: only my own photo has the button; it asks first.
    func testTakingOutMyPhoto() {
        read("whole")
        reach(any("friends.read.photo"), "No photo").tap()
        expect("friends.photo.write", "No way to write")
        XCTAssertFalse(any("friends.photo.remove").exists, "Somebody else's photo can be removed")
        expect("friends.photo.close", "No way to close").tap()
        let mine: XCUIElement = saying("friends.read.photo", "15:20")
        reach(mine, "My photo is missing").tap()
        expect("friends.photo.remove", "No way to remove").tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: timeout), "It does not ask")
        app.alerts.buttons["移除"].tap()
        XCTAssertTrue(mine.waitForNonExistence(timeout: timeout), "The photo is still there")
    }

    /// The button stays above the keyboard at the largest text, too.
    func testLargestText() {
        read("whole", more: TextSize.accessibility5.arguments)
        writeAboutTheChapter("Big")
        XCTAssertTrue(expect("friends.write.send", "No button").isHittable, "The button is covered")
        let footnote: XCUIElement = expect("friends.write.footnote", "It does not say who can see it")
        expectLargeText(footnote, tallerThan: 120)
        XCTAssertTrue(expect("friends.write.field", "No field").isHittable)
    }
}
