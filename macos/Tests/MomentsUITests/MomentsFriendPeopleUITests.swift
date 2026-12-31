import XCTest

/// The people of a made-up chapter that I started, on the Mac
/// (`FriendPeopleDemo`): nobody is let in or put out.
final class MomentsFriendPeopleUITests: XCTestCase {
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

    private func read(_ people: String) {
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-MomentsFriendDemo", "asks", "-MomentsFriendReadDemo", "whole", "-MomentsFriendPeopleDemo", people,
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

    private func answer(_ button: String) {
        let yes: XCUIElement = app.sheets.buttons[button].firstMatch
        XCTAssertTrue(yes.waitForExistence(timeout: timeout), "It does not ask")
        yes.click()
    }

    /// m08.
    func testLettingSomebodyIn() {
        read("asks")
        expect("friends.people").click()
        XCTAssertTrue(saying("friends.people.asker", "lena@example.com").waitForExistence(timeout: timeout), "It does not say who asks")
        expect("friends.people.approve").click()
        XCTAssertTrue(saying("friends.people.person", "李梅").waitForExistence(timeout: timeout), "She is not in")
        XCTAssertFalse(element("friends.people.asker").exists)
    }

    /// m14: over the page, with what goes with him.
    func testPuttingSomebodyOut() {
        read("asks")
        expect("friends.people").click()
        expect("friends.people.remove").click()
        XCTAssertTrue(app.sheets.staticTexts["把阿哲移出篇章？"].waitForExistence(timeout: timeout), "It does not ask")
        XCTAssertTrue(app.sheets.staticTexts.containing(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "9 张照片", "9 张照片")).firstMatch.exists)
        answer("移出")
        expect("friends.people").click()
        XCTAssertTrue(saying("friends.people.person", "阿哲").waitForNonExistence(timeout: timeout), "He is still in")
        XCTAssertTrue(saying("friends.people.person", "我").waitForExistence(timeout: timeout))
    }

    /// As p28, p40 and p47 on the iPhone.
    func testWhatSomebodyLeftBehind() {
        read("halfway")
        expect("friends.people.goOn").click()
        XCTAssertTrue(element("friends.people.card").waitForNonExistence(timeout: timeout), "The rest is still there")
        app.terminate()
        read("back")
        expect("friends.people.goOn").click()
        XCTAssertTrue(element("friends.people.keep").waitForNonExistence(timeout: timeout))
        expect("friends.people.card")
    }

    /// As p22 and p39 on the iPhone, and somebody else's photo.
    func testTakingOutWhatOthersAdded() {
        read("asks")
        let theirs: XCUIElement = saying("friends.read.words", "豆腐比雨还好喝")
        for _ in 0 ..< 20 where !(theirs.exists && theirs.isHittable) { expect("friends.read").scroll(byDeltaX: 0, deltaY: -250) }
        theirs.rightClick()
        app.menuItems["把这段字从篇章里移除…"].click()
        answer("移除")
        XCTAssertTrue(theirs.waitForNonExistence(timeout: timeout), "The words are still there")
        let photo: XCUIElement = saying("friends.read.photo", "15:20")
        for _ in 0 ..< 20 where !(photo.exists && photo.isHittable) { expect("friends.read").scroll(byDeltaX: 0, deltaY: -250) }
        photo.click()
        expect("friends.photo.remove").click()
        answer("移除")
        XCTAssertTrue(photo.waitForNonExistence(timeout: timeout), "The photo is still there")
    }
}
