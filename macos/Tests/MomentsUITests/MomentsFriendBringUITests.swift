import XCTest

/// "Bring from my chapter…" on the Mac, with the sample chapters and a made-up
/// iCloud (`FriendBringDemo`, `FriendWritingDemo`): nothing is sent. What the
/// first chapter holds is described in `FriendBringUITests`.
final class MomentsFriendBringUITests: XCTestCase {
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

    private func open(_ demo: String, in state: String = "whole") {
        if app.state != .notRunning { app.terminate() }
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", state, "-MomentsFriendBringDemo", demo,
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        expect("sidebar.trips").click()
        expect("trips.shelf")
        for _ in 0 ..< 12 where !element("friends.card").exists { expect("trips.shelf").scroll(byDeltaX: 0, deltaY: -600) }
        expect("friends.card").click()
        expect("friends.read.range")
        expect("friends.bring").click()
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

    /// m11: what is certain is ticked, and only what is ticked goes.
    func testBringingWordsAndPhotos() {
        open("plain")
        expectWords("friends.bring.chapter", "有 1 张看起来是同样的照片")
        expect("friends.bring.chapter").click()
        expectWords("friends.bring.counts", "4 张照片 · 1 段字")
        XCTAssertFalse(saying("friends.bring.word", "I remember the light").exists, "The partner wrote that")
        expect("friends.bring.photo").click()
        expectWords("friends.bring.counts", "3 张照片 · 1 段字")
        expect("friends.bring.send").click()
        expectGone("friends.bring.sheet")
        expectWords("friends.read.range", "19 张")
        XCTAssertFalse(element("friends.interrupted").exists)
    }

    /// Words that aren't certain wait for the person, who says where they go.
    func testSayingWhichPhotoTheWordsAreAbout() {
        open("plain")
        expect("friends.bring.chapter").click()
        let words: XCUIElement = expect("friends.bring.word")
        XCTAssertTrue(words.label.contains("the way back"), "The open question comes first")
        XCTAssertFalse(words.isEnabled, "They have no place yet")
        expect("friends.bring.place").click()
        expect("friends.bring.places.sheet")
        XCTAssertFalse(expect("friends.bring.places.done").isEnabled)
        expect("friends.bring.candidate").click()
        expect("friends.bring.places.done").click()
        expectGone("friends.bring.places.sheet")
        expectWords("friends.bring.counts", "4 张照片 · 2 段字")
        expectGone("friends.bring.group.undecided")
    }

    func testNothingToBring() {
        open("nothing")
        expect("friends.bring.chapter").click()
        expect("friends.bring.nothing")
        expect("friends.bring.another").click()
        expect("friends.bring.chapter")
        expect("friends.bring.cancel").click()
        expectGone("friends.bring.sheet")
        open("none")
        expect("friends.bring.noChapters")
    }

    func testWhoseWordsIsAskedFirst() {
        open("asks")
        let notAll: XCUIElement = app.buttons["不全是"].firstMatch
        XCTAssertTrue(notAll.waitForExistence(timeout: timeout), "The question didn't come")
        XCTAssertFalse(element("friends.bring.chapter").exists)
        notAll.click()
        expect("friends.bring.chapter").click()
        expect("friends.bring.photo")
        XCTAssertFalse(element("friends.bring.word").exists)
        XCTAssertFalse(expect("friends.bring.send").isEnabled)
    }

    func testCancellingWhileGettingReady() {
        open("slow")
        expect("friends.bring.chapter").click()
        expect("friends.bring.send").click()
        expect("friends.bring.preparing")
        expect("friends.bring.cancel").click()
        expectWords("friends.bring.counts", "4 张照片 · 1 段字")
        expect("friends.bring.cancel").click()
        expectGone("friends.bring.sheet")
        expectWords("friends.read.range", "16 张")
    }

    /// Not all of what was ticked can go: they see it before anything is sent.
    func testAPhotoThatCannotBeLoaded() {
        open("missing")
        expect("friends.bring.chapter").click()
        expect("friends.bring.send").click()
        expectWords("friends.bring.round", "3 张照片")
        expect("friends.bring.fact.failed")
        expect("friends.bring.back").click()
        expect("friends.bring.choose")
        expect("friends.bring.cancel").click()
        expectGone("friends.bring.sheet")
        expectWords("friends.read.range", "16 张")
    }

    /// The chapter goes on saying that it isn't known, and no more can be
    /// brought until it is.
    func testNotKnownIsSettledFromTheChapter() {
        open("plain", in: "lost")
        expect("friends.bring.chapter").click()
        expect("friends.bring.send").click()
        expect("friends.bring.check")
        XCTAssertFalse(element("friends.bring.again").exists, "It could be added twice")
        expect("friends.bring.notNow").click()
        expectGone("friends.bring.sheet")
        let check: XCUIElement = expect("friends.interrupted.check")
        XCTAssertFalse(expect("friends.bring").isEnabled)
        for _ in 0 ..< 10 where element("friends.interrupted").exists {
            if check.exists, check.isEnabled { check.click() }
            _ = element("friends.interrupted").waitForNonExistence(timeout: 3)
        }
        expectGone("friends.interrupted")
        expectWords("friends.read.range", "20 张")
    }
}
