import XCTest

/// Adding photos to a made-up chapter with friends on the Mac
/// (`FriendAddDemo`, `FriendWritingDemo`): drawn pictures, nothing is sent.
final class MomentsFriendAddUITests: XCTestCase {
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

    private func open(_ state: String, picks: String) {
        if app.state != .notRunning { app.terminate() }
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", state, "-MomentsFriendAddDemo", picks,
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        expect("sidebar.trips").click()
        expect("trips.shelf")
        for _ in 0 ..< 12 where !element("friends.card").exists { expect("trips.shelf").scroll(byDeltaX: 0, deltaY: -600) }
        expect("friends.card").click()
        expect("friends.read.range")
        expect("friends.add").click()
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

    private func expectWords(_ identifier: String, _ words: String) {
        XCTAssertTrue(saying(identifier, words).waitForExistence(timeout: timeout), "\(identifier) does not say \(words)")
    }

    /// m10: what goes and how much it takes, then the first new photo.
    func testAddingPhotos() {
        open("whole", picks: "plain")
        expectWords("friends.add.confirm", "加 3 张照片")
        expectWords("friends.add.fact.copy", "不带地点")
        expectWords("friends.add.fact.dates", "没有日期的有 1 张")
        expectWords("friends.add.fact.size", "算在小满的 iCloud 空间里")
        expect("friends.add.send").click()
        expectGone("friends.add.sheet")
        let new: XCUIElement = saying("friends.read.photo", "11:00")
        XCTAssertTrue(new.waitForExistence(timeout: timeout), "The new photo is not in the chapter")
        XCTAssertTrue(new.isHittable, "The page does not show the new photo")
        XCTAssertFalse(element("friends.interrupted").exists)
    }

    func testCancellingWhileGettingReady() {
        open("whole", picks: "slow")
        expect("friends.add.preparing")
        expect("friends.add.cancel").click()
        expectGone("friends.add.sheet")
        XCTAssertTrue(expect("friends.add").isEnabled)
    }

    func testAFullICloudKeepsThePhotosSelected() {
        open("full", picks: "plain")
        expect("friends.add.send").click()
        expectWords("friends.add.trouble", "没有加进去")
        expectWords("friends.add.reason", "小满的 iCloud 空间满了")
        expectWords("friends.add.photos", "3 张")
        expect("friends.add.again")
        expect("friends.add.notNow").click()
        expectGone("friends.add.sheet")
        XCTAssertFalse(element("friends.interrupted").exists, "They were told already")
    }

    /// The chapter goes on saying that it isn't known, and no more can be
    /// added until it is.
    func testNotKnownIsSettledFromTheChapter() {
        open("lost", picks: "plain")
        expect("friends.add.send").click()
        expect("friends.add.check")
        XCTAssertFalse(element("friends.add.again").exists, "They could be added twice")
        expect("friends.add.notNow").click()
        expectGone("friends.add.sheet")
        expect("friends.interrupted")
        XCTAssertFalse(expect("friends.add").isEnabled)
        let check: XCUIElement = expect("friends.interrupted.check")
        for _ in 0 ..< 10 where element("friends.interrupted").exists {
            if check.exists, check.isEnabled { check.click() }
            _ = element("friends.interrupted").waitForNonExistence(timeout: 3)
        }
        expectGone("friends.interrupted")
        expectWords("friends.read.range", "19 张")
    }
}
