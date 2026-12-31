import XCTest

/// "Bring from my chapter…" with the sample chapters and a made-up iCloud
/// (`FriendBringDemo`, `FriendWritingDemo`): nothing is sent. The first chapter
/// has six photos: the words under one belong to a photo that stands there,
/// the words under another only the person can place, four photos have none.
final class FriendBringUITests: PhoneUITestCase {
    private func open(_ demo: String, in state: String = "whole", language: String = "zh-Hans") {
        let made: [String] = ["-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", state, "-MomentsFriendBringDemo", demo]
        launch(scenario: "empty", language: language, more: made)
        XCTAssertTrue(openTab("tab.chapters"), "No Chapters tab")
        expect("friends.card", "The chapter is not on the list").tap()
        expect("friends.read.range", "It was not read")
        let bring: XCUIElement = any("friends.bring")
        for _ in 0 ..< 8 where !(bring.exists && bring.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(bring.isHittable, "No way to bring something")
        bring.tap()
    }

    /// The newest chapter.
    private func pick() { expect("friends.bring.chapter", "No chapter of one's own").tap() }

    private func any(_ identifier: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: identifier).firstMatch }

    private func saying(_ identifier: String, _ words: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", identifier, words)).firstMatch
    }

    private func expectWords(_ identifier: String, _ words: String) {
        XCTAssertTrue(saying(identifier, words).waitForExistence(timeout: timeout), "\(identifier) does not say \(words)")
    }

    private func expectGone(_ identifier: String) {
        XCTAssertTrue(any(identifier).waitForNonExistence(timeout: timeout), "\(identifier) is still there")
    }

    private func reach(_ element: XCUIElement) {
        for _ in 0 ..< 8 where !(element.exists && element.isHittable) { any("friends.bring.choose").swipeUp(velocity: .slow) }
        XCTAssertTrue(element.isHittable, "Can't reach \(element)")
    }

    /// p15 and p16: what is certain is ticked, and the button counts it.
    func testBringingWordsAndPhotos() {
        open("plain")
        expectWords("friends.bring.chapter", "有 1 张看起来是同样的照片")
        XCTAssertTrue(app.navigationBars["从我的篇章里带"].exists)
        pick()
        expectWords("friends.bring.send", "4 张照片")
        expectWords("friends.bring.send", "1 段字")
        let certain: XCUIElement = saying("friends.bring.word", "a new place")
        reach(certain)
        XCTAssertEqual(certain.value as? String, "已选择")
        XCTAssertFalse(saying("friends.bring.word", "I remember the light").exists, "The partner wrote that")
        XCTAssertFalse(saying("friends.bring.word", "one more photo").exists, "The partner wrote that")
        certain.tap()
        XCTAssertTrue(saying("friends.bring.send", "段字").waitForNonExistence(timeout: timeout), "The words still count")
        certain.tap()
        expectWords("friends.bring.send", "1 段字")
        let photo: XCUIElement = any("friends.bring.photo")
        reach(photo)
        photo.tap()
        expectWords("friends.bring.send", "3 张照片")
        any("friends.bring.send").tap()
        expectGone("friends.bring.sheet")
        expectWords("friends.read.range", "19 张")
        XCTAssertFalse(any("friends.interrupted").exists)
        let words: XCUIElement = saying("friends.read.words", "a new place")
        for _ in 0 ..< 14 where !words.exists { app.swipeDown(velocity: .fast) }
        for _ in 0 ..< 14 where !words.exists { app.swipeUp() }
        XCTAssertTrue(words.exists, "The words are not in the chapter")
    }

    /// p17: words that aren't certain wait for the person, who says where they go.
    func testSayingWhichPhotoTheWordsAreAbout() {
        open("plain")
        pick()
        let words: XCUIElement = expect("friends.bring.word", "No words")
        XCTAssertTrue(words.label.contains("the way back"), "The open question comes first")
        XCTAssertFalse(words.isEnabled, "They have no place yet")
        expect("friends.bring.place", "No way to say where").tap()
        expect("friends.bring.places.sheet", "No photos to choose from")
        XCTAssertFalse(any("friends.bring.places.done").isEnabled)
        any("friends.bring.candidate").tap()
        XCTAssertEqual(any("friends.bring.candidate").value as? String, "已选择")
        any("friends.bring.places.done").tap()
        expectGone("friends.bring.places.sheet")
        expectWords("friends.bring.send", "2 段字")
        expectGone("friends.bring.group.undecided")
        // And to the beginning of the chapter instead.
        let place: XCUIElement = any("friends.bring.place")
        reach(place)
        place.tap()
        let start: XCUIElement = expect("friends.bring.place.start", "No way to the beginning")
        for _ in 0 ..< 10 where !start.isHittable { any("friends.bring.places.sheet").swipeUp() }
        start.tap()
        any("friends.bring.places.done").tap()
        expect("friends.bring.group.start", "They don't stand at the beginning")
        expectWords("friends.bring.send", "2 段字")
    }

    /// p45, and no chapter at all.
    func testNothingToBring() {
        open("nothing")
        pick()
        expect("friends.bring.nothing", "It does not say that there is nothing")
        XCTAssertFalse(any("friends.bring.send").exists)
        any("friends.bring.another").tap()
        expect("friends.bring.chapter", "Not back at the chapters")
        open("none")
        expect("friends.bring.noChapters", "An empty page")
        any("friends.bring.close").tap()
        expectGone("friends.bring.sheet")
        XCTAssertTrue(any("friends.bring").isEnabled)
    }

    /// p37: before anything of the library shows. "Not all": no words, and no
    /// photo is ticked.
    func testWhoseWordsIsAskedFirst() {
        open("asks")
        let notAll: XCUIElement = app.alerts.buttons["不全是"].firstMatch
        XCTAssertTrue(notAll.waitForExistence(timeout: timeout), "The question didn't come")
        XCTAssertFalse(any("friends.bring.chapter").exists)
        notAll.tap()
        pick()
        expect("friends.bring.photo", "No photos either")
        XCTAssertFalse(any("friends.bring.word").exists)
        XCTAssertFalse(any("friends.bring.send").isEnabled)
    }

    func testCancellingWhileGettingReady() {
        open("slow")
        pick()
        expect("friends.bring.send", "Nothing to add").tap()
        expect("friends.bring.preparing", "It does not say what it is doing")
        any("friends.bring.cancel").tap()
        expectWords("friends.bring.send", "4 张照片")
        any("friends.bring.close").tap()
        expectGone("friends.bring.sheet")
        expectWords("friends.read.range", "16 张")
    }

    /// Not all of what was ticked can go: they see it before anything is sent.
    func testAPhotoThatCannotBeLoaded() {
        open("missing")
        pick()
        expect("friends.bring.send", "Nothing to add").tap()
        expectWords("friends.bring.fact.failed", "1 张")
        expectWords("friends.bring.round", "3 张照片")
        expectWords("friends.bring.fact.size", "算在小满的 iCloud 空间里")
        expect("friends.bring.back", "No way back").tap()
        expect("friends.bring.fact.failed", "The page forgot it")
        any("friends.bring.send").tap()
        expect("friends.bring.round", "It went without asking")
        any("friends.bring.send").tap()
        expect("friends.bring.choose", "The rest is not offered")
        expectWords("friends.bring.send", "1 张照片")
        any("friends.bring.close").tap()
        expectGone("friends.bring.sheet")
        expectWords("friends.read.range", "19 张")
    }

    func testTheWordsChangedMeanwhile() {
        open("changed")
        pick()
        expect("friends.bring.send", "Nothing to add").tap()
        expect("friends.bring.fact.changed", "It does not say why nothing was added")
        XCTAssertFalse(any("friends.interrupted").exists)
        any("friends.bring.send").tap()
        expectGone("friends.bring.sheet")
        expectWords("friends.read.range", "20 张")
    }

    func testNotEverythingWasRead() {
        open("unread")
        pick()
        expect("friends.bring.fact.unread", "It does not say that something is missing")
        XCTAssertFalse(any("friends.bring.send").exists)
        any("friends.bring.retry").tap()
        expect("friends.bring.choose", "Trying again did nothing")
    }

    func testAFullICloudKeepsWhatIsTicked() {
        open("plain", in: "full")
        pick()
        expect("friends.bring.send", "Nothing to add").tap()
        expectWords("friends.bring.fact.reason", "小满的 iCloud 空间满了")
        XCTAssertTrue(app.navigationBars["没有加进去"].exists)
        expectWords("friends.bring.round", "4 张照片")
        expect("friends.bring.again", "No other try").tap()
        expectWords("friends.bring.fact.reason", "小满的 iCloud 空间满了")
        any("friends.bring.close").tap()
        expectGone("friends.bring.sheet")
        XCTAssertFalse(any("friends.interrupted").exists, "They were told already")
    }

    /// iCloud's answer is lost: never called added or not added, not sent
    /// again, and the chapter finds it there once.
    func testNotKnownIsSettledFromTheChapter() {
        open("plain", in: "lost")
        pick()
        expect("friends.bring.send", "Nothing to add").tap()
        expect("friends.bring.check", "It does not say that this isn't known")
        XCTAssertFalse(any("friends.bring.again").exists, "It could be added twice")
        any("friends.bring.close").tap()
        expectGone("friends.bring.sheet")
        let check: XCUIElement = expect("friends.interrupted.check", "The chapter does not say it")
        XCTAssertFalse(any("friends.bring").isEnabled)
        for _ in 0 ..< 10 where any("friends.interrupted").exists {
            if check.exists, check.isHittable, check.isEnabled { check.tap() }
            _ = any("friends.interrupted").waitForNonExistence(timeout: 3)
        }
        expectGone("friends.interrupted")
        expectWords("friends.read.range", "20 张")
        XCTAssertTrue(any("friends.bring").isEnabled)
    }
}
