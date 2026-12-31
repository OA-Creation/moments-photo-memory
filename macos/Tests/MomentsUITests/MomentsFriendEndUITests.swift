import XCTest

/// Leaving a made-up chapter, coming back, and stopping the one that I
/// started, on the Mac (`FriendEndDemo`): nothing is deleted in iCloud.
final class MomentsFriendEndUITests: XCTestCase {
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

    private func read(_ end: String, list: String) {
        if app.state != .notRunning { app.terminate() }
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-MomentsFriendDemo", list, "-MomentsFriendReadDemo", "whole", "-MomentsFriendEndDemo", end,
        ]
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

    private func saying(_ identifier: String, _ words: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR value CONTAINS %@)", identifier, words, words)).firstMatch
    }

    private func closes() {
        XCTAssertTrue(element("friends.read").waitForNonExistence(timeout: timeout), "The page stays")
        XCTAssertTrue(element("friends.card").waitForNonExistence(timeout: timeout), "The chapter is still on the list")
        XCTAssertFalse(app.sheets.firstMatch.exists, "It says that the chapter can't be opened")
    }

    private func askToStop() {
        expect("friends.people").click()
        expect("friends.people.stop").click()
        XCTAssertTrue(app.sheets.staticTexts["停止共享「京都的秋天」？"].waitForExistence(timeout: timeout), "It does not ask")
    }

    /// m15: nothing happens before the yes.
    func testStopping() {
        read("whole", list: "asks")
        askToStop()
        let detail = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "16 张照片和所有人写的字", "16 张照片和所有人写的字")
        XCTAssertTrue(app.sheets.staticTexts.containing(detail).firstMatch.exists, "It does not say what goes")
        app.sheets.buttons["取消"].firstMatch.click()
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: timeout))
        expect("friends.read.range")
        askToStop()
        app.sheets.buttons["停止共享"].firstMatch.click()
        closes()
    }

    /// m17.
    func testAStopWithoutAnAnswer() {
        read("stopLost", list: "asks")
        askToStop()
        app.sheets.buttons["停止共享"].firstMatch.click()
        // The card is a group without a label: its words are texts inside.
        let words = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "不确定共享停止了没有", "不确定共享停止了没有")
        let title: XCUIElement = expect("friends.stop.card").descendants(matching: .staticText).matching(words).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: timeout), "It does not say that it is not known")
        expect("friends.stop.check").click()
        closes()
    }

    /// As p25, p26 and p41 on the iPhone.
    func testLeaving() {
        read("leaveLost", list: "list")
        expect("friends.people").click()
        XCTAssertTrue(saying("friends.people.person", "开始了这个篇章").waitForExistence(timeout: timeout), "It does not say who started it")
        XCTAssertFalse(element("friends.people.stop").exists)
        expect("friends.people.leave").click()
        XCTAssertTrue(saying("friends.stay.detail", "2 张照片会一起移除").waitForExistence(timeout: timeout), "It does not say how many photos go")
        expect("friends.stay.leave").click()
        expect("friends.stay.card")
        expect("friends.stay.goOn").click()
        expect("friends.stay.leave").click()
        closes()
    }

    /// As p46 on the iPhone.
    func testPhotosFromBefore() {
        read("cameBack", list: "list")
        expect("friends.stay.remove").click()
        XCTAssertTrue(saying("friends.read.range", "14 张").waitForExistence(timeout: timeout), "They are still there")
        XCTAssertFalse(element("friends.stay.question").exists)
    }
}
