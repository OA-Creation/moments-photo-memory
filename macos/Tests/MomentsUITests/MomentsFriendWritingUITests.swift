import XCTest

/// Writing in a made-up chapter with friends and taking things out of it on
/// the Mac (`FriendReadingDemo`, `FriendWritingDemo`): nothing is sent.
final class MomentsFriendWritingUITests: XCTestCase {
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

    private func read(_ state: String, more: [String] = []) {
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", state,
        ] + more
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        expect("sidebar.trips").click()
        expect("trips.shelf")
        for _ in 0 ..< 12 where !element("friends.card").exists { expect("trips.shelf").scroll(byDeltaX: 0, deltaY: -600) }
        expect("friends.card").click()
        expect("friends.read.range")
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

    private func expectGone(_ identifier: String) {
        XCTAssertTrue(element(identifier).waitForNonExistence(timeout: timeout), "\(identifier) is still there")
    }

    private func saying(_ identifier: String, _ words: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR value CONTAINS %@)", identifier, words, words)).firstMatch
    }

    @discardableResult
    private func reach(_ found: XCUIElement, _ message: String) -> XCUIElement {
        for _ in 0 ..< 20 where !(found.exists && found.isHittable) { expect("friends.read").scroll(byDeltaX: 0, deltaY: -250) }
        XCTAssertTrue(found.exists, message)
        return found
    }

    private func type(_ words: String) {
        let field: XCUIElement = expect("friends.write.field")
        field.click()
        field.typeText(words)
    }

    /// m09: about the chapter; Command and Return add it.
    func testWritingAboutTheChapter() {
        read("whole")
        expect("friends.write.chapter").click()
        XCTAssertFalse(expect("friends.write.send").isEnabled)
        type("Hello all")
        app.typeKey(.return, modifierFlags: .command)
        expectGone("friends.write.sheet")
        XCTAssertTrue(saying("friends.read.words", "Hello all").waitForExistence(timeout: timeout))
    }

    func testChangingAndDeletingMyWords() {
        read("whole")
        reach(saying("friends.read.words", "豆腐比雨还好喝"), "My words are missing")
        reach(element("friends.words.edit"), "No pencil").click()
        type("yes ")
        expect("friends.write.send").click()
        expectGone("friends.write.sheet")
        let changed: XCUIElement = saying("friends.read.words", "yes")
        XCTAssertTrue(changed.waitForExistence(timeout: timeout))
        element("friends.words.edit").click()
        expect("friends.write.delete").click()
        let delete: XCUIElement = app.sheets.buttons["删除"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: timeout), "It does not ask")
        delete.click()
        XCTAssertTrue(changed.waitForNonExistence(timeout: timeout), "The words are still there")
    }

    /// m12: beside the photo. Space and the arrows write there, and what was
    /// begun waits under its own photo.
    func testWritingBesideAPhoto() {
        read("whole")
        expect("friends.read.photo").click()
        XCTAssertFalse(element("friends.photo.remove").exists, "Somebody else's photo can be removed")
        type("a b")
        app.typeKey(.leftArrow, modifierFlags: [])
        app.typeText("x")
        let field: XCUIElement = expect("friends.write.field")
        XCTAssertEqual(field.value as? String, "a xb", "The keys turned the page or closed the photo")
        expect("friends.photo.close").click()
        expectGone("friends.photo.close")
        expect("friends.read.photo").click()
        XCTAssertEqual(expect("friends.write.field").value as? String, "a xb", "The draft is gone")
        expect("friends.write.send").click()
        XCTAssertTrue(saying("friends.read.words", "a xb").waitForExistence(timeout: timeout))
        let isEmpty = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == ''"), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [isEmpty], timeout: timeout), .completed, "The field is not ready for the next words")
    }

    /// Two texts in one start of the app: the second sheet closes, too.
    func testWritingTwice() {
        read("whole")
        for words in ["The first", "The second"] {
            expect("friends.write.chapter").click()
            type(words)
            expect("friends.write.send").click()
            XCTAssertTrue(element("friends.write.sheet").waitForNonExistence(timeout: timeout), "The sheet stays: \(words)")
            XCTAssertTrue(saying("friends.read.words", words).waitForExistence(timeout: timeout), "Missing: \(words)")
        }
    }

    func testADraftSurvivesQuitting() {
        read("whole")
        expect("friends.write.chapter").click()
        type("Half a word")
        // Kept while typing: nothing is closed before the app ends.
        _ = element("friends.write.none").waitForExistence(timeout: 1.5)
        app.terminate()
        read("whole", more: ["-MomentsFriendKeepWriting"])
        expect("friends.write.chapter").click()
        XCTAssertEqual(expect("friends.write.field").value as? String, "Half a word")
    }

    /// Not added, and not known: neither is called sent, and there is a way on.
    func testWordsThatDidNotGetThere() {
        read("offline")
        expect("friends.write.chapter").click()
        type("Not yet")
        expect("friends.write.send").click()
        XCTAssertTrue(saying("friends.unsent.status", "没有加进去，字还在这里").waitForExistence(timeout: timeout))
        expect("friends.unsent.again")
        read("lost")
        expect("friends.write.chapter").click()
        type("Anyone?")
        expect("friends.write.send").click()
        XCTAssertTrue(saying("friends.unsent.status", "不知道有没有加进去").waitForExistence(timeout: timeout))
        for _ in 0 ..< 12 where element("friends.unsent.check").exists {
            let check: XCUIElement = element("friends.unsent.check")
            if check.isHittable, check.isEnabled { check.click() }
            _ = check.waitForNonExistence(timeout: 2)
        }
        XCTAssertFalse(element("friends.unsent").exists, "Still not known")
        XCTAssertTrue(saying("friends.read.words", "Anyone?").exists)
    }

    /// 33-1 and 33-2: a way on without the photo, and whose iCloud is full.
    func testWordsThatNeedAnotherPlaceOrMoreRoom() {
        read("full")
        expect("friends.write.chapter").click()
        type("One more")
        expect("friends.write.send").click()
        XCTAssertTrue(saying("friends.write.footnote", "小满的 iCloud 空间满了").waitForExistence(timeout: timeout))
        read("goneBefore")
        reach(saying("friends.read.photo", "10:12"), "The photo is missing").click()
        expect("friends.write.field").click()
        type("Still here")
        expect("friends.write.send").click()
        XCTAssertTrue(saying("friends.unsent.status", "没有加进去").waitForExistence(timeout: timeout))
        if element("friends.photo.close").exists { element("friends.photo.close").click() }
        reach(element("friends.unsent.toStart"), "No way to keep them in the chapter").click()
        expectGone("friends.unsent.toStart")
        XCTAssertFalse(element("friends.unsent").exists, "They are still called not added")
    }

    func testWordsChangedElsewhere() {
        read("changed")
        reach(element("friends.words.edit"), "No pencil").click()
        type("ok ")
        expect("friends.write.send").click()
        expect("friends.compare.chapter")
        expect("friends.compare.mine")
        expect("friends.compare.keepTheirs").click()
        expectGone("friends.write.sheet")
        XCTAssertTrue(saying("friends.read.words", "豆腐和热茶").waitForExistence(timeout: timeout))
    }

    /// m12: only my own photo has "Remove…", and it asks.
    func testTakingOutMyPhoto() {
        read("whole")
        let mine: XCUIElement = saying("friends.read.photo", "15:20")
        reach(mine, "My photo is missing").click()
        expect("friends.photo.remove").click()
        let remove: XCUIElement = app.sheets.buttons["移除"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: timeout), "It does not ask")
        remove.click()
        expectGone("friends.photo.close")
        XCTAssertTrue(mine.waitForNonExistence(timeout: timeout), "The photo is still there")
    }
}
