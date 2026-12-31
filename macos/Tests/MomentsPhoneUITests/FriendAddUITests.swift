import XCTest

/// Adding photos to a made-up chapter with friends (`FriendAddDemo`,
/// `FriendWritingDemo`): drawn pictures, no iCloud, nothing is sent.
final class FriendAddUITests: PhoneUITestCase {
    /// - Parameter picks: nil for the system's own picker.
    private func open(_ state: String, picks: String?) {
        let made: [String] = picks.map { ["-MomentsFriendAddDemo", $0] } ?? []
        launch(scenario: "empty", language: "zh-Hans", more: ["-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", state] + made)
        XCTAssertTrue(openTab("tab.chapters"), "No Chapters tab")
        expect("friends.card", "The chapter is not on the list").tap()
        expect("friends.read.range", "It was not read")
        let add: XCUIElement = any("friends.add")
        for _ in 0 ..< 8 where !(add.exists && add.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(add.isHittable, "No way to add photos")
        add.tap()
    }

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

    /// p13: what goes and how much it takes, then the first new photo.
    func testAddingPhotos() {
        open("whole", picks: "plain")
        XCTAssertTrue(expect("friends.add.send", "Nothing to add").isEnabled)
        XCTAssertTrue(app.navigationBars["加 3 张照片"].exists, "The title does not count them")
        expectWords("friends.add.fact.who", "以后加入的人也一样")
        expectWords("friends.add.fact.copy", "不带地点")
        expectWords("friends.add.fact.dates", "11月29日")
        expectWords("friends.add.fact.dates", "没有日期的有 1 张")
        expectWords("friends.add.fact.size", "算在小满的 iCloud 空间里")
        any("friends.add.send").tap()
        expectGone("friends.add.sheet")
        let new: XCUIElement = saying("friends.read.photo", "11:00")
        XCTAssertTrue(new.waitForExistence(timeout: timeout), "The new photo is not in the chapter")
        XCTAssertTrue(new.isHittable, "The page does not show the new photo")
        XCTAssertFalse(any("friends.interrupted").exists)
    }

    /// p14: nothing was added, and more can be picked.
    func testCancellingWhileGettingReady() {
        open("whole", picks: "slow")
        expectWords("friends.add.preparing", "还没有加进篇章")
        expectWords("friends.add.preparing", "第 3 张")
        any("friends.add.cancel").tap()
        expectGone("friends.add.sheet")
        XCTAssertTrue(any("friends.add").isEnabled)
        expectWords("friends.read.range", "16 张")
    }

    /// p35: the photos stay selected, and only a press sends them again.
    func testAFullICloudKeepsThePhotosSelected() {
        open("full", picks: "plain")
        expect("friends.add.send", "Nothing to add").tap()
        expectWords("friends.add.reason", "小满的 iCloud 空间满了")
        XCTAssertTrue(app.navigationBars["没有加进去"].exists)
        expectWords("friends.add.photos", "3 张")
        expect("friends.add.again", "No other try").tap()
        expectWords("friends.add.reason", "小满的 iCloud 空间满了")
        any("friends.add.close").tap()
        expectGone("friends.add.sheet")
        XCTAssertFalse(any("friends.interrupted").exists, "They were told already")
    }

    func testOfflineNothingIsCalledAdded() {
        open("offline", picks: "plain")
        expect("friends.add.send", "Nothing to add").tap()
        XCTAssertTrue(app.navigationBars["没有加进去"].waitForExistence(timeout: timeout))
        expect("friends.add.again", "No other try")
    }

    /// iCloud's answer is lost: the chapter goes on saying so, no more can be
    /// added until it is known, and looking finds them there once.
    func testNotKnownIsSettledFromTheChapter() {
        open("lost", picks: "plain")
        expect("friends.add.send", "Nothing to add").tap()
        expect("friends.add.check", "It does not say that this isn't known")
        XCTAssertFalse(any("friends.add.again").exists, "They could be added twice")
        any("friends.add.close").tap()
        expectGone("friends.add.sheet")
        let check: XCUIElement = expect("friends.interrupted.check", "The chapter does not say it")
        XCTAssertFalse(any("friends.add").isEnabled)
        for _ in 0 ..< 10 where any("friends.interrupted").exists {
            if check.exists, check.isHittable, check.isEnabled { check.tap() }
            _ = any("friends.interrupted").waitForNonExistence(timeout: 3)
        }
        expectGone("friends.interrupted")
        expectWords("friends.read.range", "19 张")
        XCTAssertTrue(any("friends.add").isEnabled)
    }

    func testPhotosThatCannotBeLoaded() {
        open("whole", picks: "missing")
        expect("friends.add.send", "Nothing to add")
        XCTAssertTrue(app.navigationBars["加 2 张照片"].exists)
        expectWords("friends.add.fact.failed", "1 张")
        open("whole", picks: "none")
        expect("friends.add.again", "No other try")
        XCTAssertFalse(any("friends.add.send").exists)
    }

    /// More than one step holds: the rest waits for another yes.
    func testTheRestWaitsForAnotherYes() {
        open("whole", picks: "many")
        expectWords("friends.add.left", "2")
        any("friends.add.send").tap()
        XCTAssertTrue(app.navigationBars["加 2 张照片"].waitForExistence(timeout: timeout), "The rest is not offered")
        any("friends.add.close").tap()
        expectGone("friends.add.sheet")
        expectWords("friends.read.range", "76 张")
    }

    /// p12: Apple's picker, with the simulator's own sample photos.
    func testTheSystemPickerHandsOverPhotos() throws {
        open("whole", picks: nil)
        let photo: XCUIElement = app.images.matching(NSPredicate(format: "identifier == %@", "PXGGridLayout-Info")).firstMatch
        guard photo.waitForExistence(timeout: timeout) else { throw XCTSkip("This simulator shows no photos in the picker") }
        photo.tap()
        let add: XCUIElement = app.navigationBars.buttons.matching(
            NSPredicate(format: "label IN %@", ["添加", "完成", "Add", "Done"])
        ).firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: timeout), "The picker has no button to add")
        add.tap()
        XCTAssertTrue(expect("friends.add.send", "The picked photo did not arrive").isEnabled)
        XCTAssertTrue(app.navigationBars["加 1 张照片"].exists)
    }
}
