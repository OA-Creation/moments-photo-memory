import XCTest

/// "What I wrote" on the Mac (`FriendMyWordsDemo`): finding out, going on,
/// letting go and saving. No iCloud.
final class MomentsFriendMyWordsUITests: XCTestCase {
    private let timeout: TimeInterval = 20
    private var app = XCUIApplication()

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    override func tearDown() {
        if app.state != .notRunning { app.terminate() }
        super.tearDown()
    }

    private func start(_ words: String, list: String = "list", chapter: String = "whole") {
        if app.state != .notRunning { app.terminate() }
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-MomentsFriendDemo", list, "-MomentsFriendReadDemo", chapter, "-MomentsFriendWordsDemo", words,
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        expect("sidebar.trips").click()
        expect("trips.shelf")
        let end: String = list == "list" ? "friends.card" : "friends.mine.open"
        for _ in 0 ..< 12 where !element(end).exists { expect("trips.shelf").scroll(byDeltaX: 0, deltaY: -600) }
        expect(end).click()
    }

    private func openFromThePeople() {
        expect("friends.read.range")
        expect("friends.people").click()
        expect("friends.mine.open").click()
        expect("friends.mine.footnote")
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @discardableResult
    private func expect(_ identifier: String) -> XCUIElement {
        let found: XCUIElement = element(identifier)
        XCTAssertTrue(found.waitForExistence(timeout: timeout), "Missing \(identifier)")
        return found
    }

    private func saying(_ words: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", words, words)).firstMatch
    }

    /// m13: "Check" finds them in the chapter, "Continue" opens the field
    /// there, and only its button adds anything.
    func testCheckingAndGoingOn() {
        start("some")
        openFromThePeople()
        XCTAssertTrue(saying("不知道有没有加进「京都的秋天」").exists, "It does not say that it is not known")
        XCTAssertTrue(saying("还没加进篇章，只在这里").exists, "It does not say where the draft is")
        XCTAssertTrue(saying("京都的秋天 · 12月29日").exists, "It does not say where they were added")
        expect("friends.mine.check").click()
        XCTAssertTrue(element("friends.mine.check").waitForNonExistence(timeout: timeout), "The answer does not show")
        expect("friends.mine.continue").click()
        XCTAssertEqual(expect("friends.write.field").value as? String, "下次带上我。")
        expect("friends.write.send").click()
        XCTAssertTrue(element("friends.write.field").waitForNonExistence(timeout: timeout), "It stays open")
        openFromThePeople()
        XCTAssertFalse(element("friends.mine.continue").exists, "They still count as not added")
        XCTAssertTrue(saying("下次带上我。").exists)
        expect("friends.mine.close").click()
        XCTAssertTrue(element("friends.mine.sheet").waitForNonExistence(timeout: timeout))
        expect("friends.read.range")
    }

    /// Asked first, naming them, and only these go.
    func testLettingGo() {
        start("some")
        openFromThePeople()
        saying("下次带上我。").rightClick()
        expect("friends.mine.discard").click()
        let cancel: XCUIElement = app.buttons["取消"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: timeout), "It does not ask")
        XCTAssertTrue(saying("「下次带上我。」会从这台设备上删掉").exists, "It does not say which")
        cancel.click()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: timeout))
        XCTAssertTrue(saying("下次带上我。").exists, "Cancel let them go")
        saying("下次带上我。").rightClick()
        expect("friends.mine.discard").click()
        XCTAssertTrue(app.buttons["删除"].firstMatch.waitForExistence(timeout: timeout))
        app.buttons["删除"].firstMatch.click()
        XCTAssertTrue(saying("下次带上我。").waitForNonExistence(timeout: timeout), "They are still there")
        saying("竹子比我想的高好多。").rightClick()
        expect("friends.mine.copy")
        XCTAssertFalse(element("friends.mine.discard").exists, "What was added can be let go here")
        app.typeKey(.escape, modifierFlags: [])
    }

    /// Saving asks where, and the page stays.
    func testSavingAsText() {
        start("some")
        openFromThePeople()
        expect("friends.mine.save").click()
        let name: XCUIElement = app.textFields["saveAsNameTextField"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: timeout), "It does not ask where")
        XCTAssertTrue((name.value as? String)?.hasPrefix("我写过的字") == true)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(name.waitForNonExistence(timeout: timeout))
        expect("friends.mine.footnote")
        XCTAssertFalse(element("friends.mine.notice").exists, "Cancelling is no trouble")
    }

    /// As p29 on the iPhone.
    func testAfterTheChapterClosed() {
        start("some", chapter: "closed")
        let show: XCUIElement = app.buttons["看我写过的字"].firstMatch
        XCTAssertTrue(show.waitForExistence(timeout: timeout), "No way to what I wrote")
        show.click()
        expect("friends.mine.footnote")
        XCTAssertTrue(saying("竹子比我想的高好多。").exists)
    }

    /// Without any chapter the shelf itself leads there.
    func testWithoutAChapter() {
        start("damaged", list: "empty")
        expect("friends.mine.damaged")
        XCTAssertFalse(element("friends.mine.check").exists || element("friends.mine.continue").exists, "It offers a chapter that is not there")
        XCTAssertTrue(saying("没有加进去，字还在这里").exists)
        XCTAssertFalse(saying("京都的秋天").exists, "It names a chapter that can't be opened")
    }
}
