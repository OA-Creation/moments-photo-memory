import XCTest

/// Chapters with friends on the Mac's Chapters page and joining by a link,
/// on made-up chapters (`FriendChaptersDemo`): no iCloud, no real request.
final class MomentsFriendChaptersUITests: XCTestCase {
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

    private func open(_ state: String?, link: String? = nil) {
        app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if let state { app.launchArguments += ["-MomentsFriendDemo", state] }
        if let link { app.launchArguments += ["-MomentsFriendDemoLink", "https://www.icloud.com/share/" + link] }
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        if link == nil { expect("sidebar.trips").click() }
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

    func testWithoutTheSwitchNothingShows() {
        open(nil)
        expect("trips.new")
        XCTAssertFalse(element("friends.join").waitForExistence(timeout: 2))
        XCTAssertFalse(element("friends.section").exists)
    }

    /// m07: the button at the top right, the page, a wrong link, a request.
    func testAskingWithALink() {
        open("empty")
        expect("friends.join").click()
        let ask: XCUIElement = expect("friends.join.ask")
        XCTAssertFalse(ask.isEnabled, "An empty field can be asked with")
        expect("friends.join.whoSees")
        let field: XCUIElement = expect("friends.join.field")
        field.click()
        field.typeText("https://example.com/abc")
        ask.click()
        expect("friends.join.notice")
        XCTAssertFalse(ask.isEnabled)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText("https://www.icloud.com/share/demo-ask")
        ask.click()
        XCTAssertTrue(element("friends.join.sheet").waitForNonExistence(timeout: timeout), "The page stayed open")
        // The shelf builds only what is near the window.
        for _ in 0 ..< 12 where !element("friends.asked").exists { expect("trips.shelf").scroll(byDeltaX: 0, deltaY: -600) }
        expect("friends.asked.check").click()
        let looked: XCUIElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "现在还没有看到同意", "现在还没有看到同意")).firstMatch
        XCTAssertTrue(looked.waitForExistence(timeout: timeout), "The click gets no answer")
    }

    /// 28-m4: macOS 15 can't ask, and says so instead of a button.
    func testAnOlderMacSaysWhereToJoin() {
        open("oldSystem")
        expect("trips.shelf")
        for _ in 0 ..< 12 where !element("friends.join.needsNewerSystem").exists { expect("trips.shelf").scroll(byDeltaX: 0, deltaY: -600) }
        expect("friends.join.needsNewerSystem")
        XCTAssertFalse(element("friends.join").exists)
    }

    /// A link from outside opens the page; nobody goes in without a yes.
    func testALinkFromOutsideAsksBeforeGoingIn() {
        open("empty", link: "demo-yes")
        expect("friends.join.before")
        expect("friends.join.goIn").click()
        XCTAssertTrue(element("friends.join.sheet").waitForNonExistence(timeout: timeout), "The page stayed open")
        for _ in 0 ..< 12 where !element("friends.card").exists { expect("trips.shelf").scroll(byDeltaX: 0, deltaY: -600) }
        expect("friends.card")
    }

    // MARK: Starting a chapter

    private func openStart(_ state: String) {
        launchStart(state)
        expect("trips.card.journeyA").click()
        expect("friends.start").click()
    }

    private func launchStart(_ state: String) {
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-MomentsFriendDemo", "empty", "-MomentsFriendStartDemo", state,
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        expect("sidebar.trips").click()
    }

    /// Words that can be a label or a value.
    private func expectWords(_ identifier: String, _ words: String, file: StaticString = #filePath, line: UInt = #line) {
        let found: XCUIElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR value CONTAINS %@)", identifier, words, words)).firstMatch
        XCTAssertTrue(found.waitForExistence(timeout: timeout), "Missing \(identifier) with \(words)", file: file, line: line)
    }

    /// The first photo.
    private func expectNotTicked() {
        let photo: XCUIElement = expect("friends.start.photo")
        let isOff = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "未选择"), object: photo)
        XCTAssertEqual(XCTWaiter.wait(for: [isOff], timeout: timeout), .completed, "The photo is still ticked")
    }

    private func expectGone(_ identifier: String) {
        XCTAssertTrue(element(identifier).waitForNonExistence(timeout: timeout), "\(identifier) is still there")
    }

    func testWithoutTheSwitchAChapterHasNoFriendsButton() {
        open(nil)
        expect("trips.card.journeyA").click()
        expect("trips.more")
        XCTAssertFalse(element("friends.start").exists)
    }

    /// m01 to m06 without m03: choose, name and size, create, the link.
    func testStartingAChapter() {
        openStart("plain")
        let next: XCUIElement = expect("friends.start.next")
        let counts: XCUIElement = expect("friends.start.counts")
        let before: String = counts.label + String(describing: counts.value)
        let photo: XCUIElement = expect("friends.start.photo")
        XCTAssertEqual(photo.value as? String, "已选择", "Photos are ticked at the start")
        photo.click()
        expectNotTicked()
        XCTAssertNotEqual(counts.label + String(describing: counts.value), before)
        next.click()
        let name: XCUIElement = expect("friends.start.name")
        XCTAssertFalse((name.value as? String ?? "").isEmpty, "The chapter's own name is there")
        expect("friends.start.fact.what")
        expect("friends.start.fact.size")
        expect("friends.start.back").click()
        expectNotTicked()
        expect("friends.start.next").click()
        expect("friends.start.create").click()
        expect("friends.start.link")
        expect("friends.start.send")
        expect("friends.start.later").click()
        expectGone("friends.start.sheet")
    }

    /// m03: what can't go along, and why.
    func testWhatStaysOutIsNamed() {
        openStart("leftOut")
        expect("friends.start.omissions").click()
        expect("friends.start.fact.videos")
        expectWords("friends.start.fact.syncing", "段还没同步好的字")
        expect("friends.start.omissions.close").click()
        expectGone("friends.start.omissions.close")
        expect("friends.start.next")
    }

    /// m16: the question first, and nothing ticked when not all is theirs.
    func testWhoseWordsIsAskedFirst() {
        openStart("asks")
        let notAll: XCUIElement = app.buttons["不全是"].firstMatch
        XCTAssertTrue(notAll.waitForExistence(timeout: timeout), "The question didn't come")
        XCTAssertFalse(element("friends.start.photo").exists, "Photos and words show before the answer")
        notAll.click()
        expectNotTicked()
        XCTAssertFalse(element("friends.start.word").exists)
        XCTAssertFalse(expect("friends.start.next").isEnabled)
        expect("friends.start.cancel").click()
        expectGone("friends.start.sheet")
    }

    /// 29-m1: after a restore, with its own reason.
    func testWhoseWordsIsAskedAfterARestoreToo() {
        openStart("restored")
        let words: XCUIElement = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "从备份恢复", "从备份恢复")).firstMatch
        XCTAssertTrue(words.waitForExistence(timeout: timeout), "It doesn't say why it asks")
        app.buttons["不全是"].firstMatch.click()
        expectNotTicked()
        expect("friends.start.cancel").click()
        expectGone("friends.start.sheet")
    }

    /// 29-m4: whose iCloud is full, how much it needs, and that nothing is lost.
    func testAFullICloudSaysWhatToDo() {
        openStart("full")
        expect("friends.start.next").click()
        expect("friends.start.create").click()
        expectWords("friends.start.fact.reason", "你的 iCloud 空间不够了")
        expectWords("friends.start.fact.reason", "MB")
        expectWords("friends.start.nothingAdded", "还没有加进篇章")
        // Back to what friends will see: nothing is sent before the person says so again.
        expect("friends.start.again").click()
        XCTAssertTrue(element("friends.start.trouble").waitForNonExistence(timeout: timeout), "The page stayed open")
        expect("friends.start.create").click()
        expect("friends.start.trouble")
    }

    /// 29-m5: it stays out, with its words, and is counted.
    func testAPhotoThatCannotBeLoadedIsCounted() {
        openStart("missing")
        expect("friends.start.next").click()
        expectWords("friends.start.fact.failed", "1 张照片现在加载不了")
        expectWords("friends.start.fact.failed", "照片下面的字也会一起等")
    }

    /// 29-m3: the two cards of starts that were cut off.
    func testStartsThatWereCutOffSayWhatIsThere() {
        launchStart("interrupted")
        expect("trips.shelf")
        for _ in 0 ..< 12 where !element("friends.start.unknown").exists { expect("trips.shelf").scroll(byDeltaX: 0, deltaY: -600) }
        expect("friends.start.unfinished")
        expect("friends.start.unknown")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "friends.start.remove").count, 1, "Only what is empty can go")
    }

    func testCancellingWhilePreparingGoesBack() {
        openStart("slow")
        expect("friends.start.next").click()
        expect("friends.start.preparing")
        expect("friends.start.cancel").click()
        expect("friends.start.photo")
    }

    /// What isn't known isn't called sent or lost, and nothing goes on alone.
    func testNoAnswerOffersOnlyToLook() {
        openStart("unknown")
        expect("friends.start.next").click()
        expect("friends.start.create").click()
        expect("friends.start.trouble")
        XCTAssertFalse(element("friends.start.removeEmpty").exists)
        expect("friends.start.again").click()
        expect("friends.start.trouble")
        expect("friends.start.again").click()
        expect("friends.start.link")
    }

    func testAnUnfinishedStartCanBeTakenAway() {
        openStart("unfinished")
        expect("friends.start.next").click()
        expect("friends.start.create").click()
        expect("friends.start.trouble")
        expect("friends.start.removeEmpty").click()
        expectGone("friends.start.sheet")
    }

    func testMorePhotosWaitForAnotherClick() {
        openStart("rounds")
        expect("friends.start.next").click()
        expectWords("friends.start.fact.what", "先加 2 张照片，1 段字")
        expectWords("friends.start.fact.what", "一次最多加 60 张")
        expect("friends.start.create").click()
        expect("friends.start.link")
        expect("friends.start.left")
        expect("friends.start.more").click()
        expect("friends.start.create")
        XCTAssertFalse(element("friends.start.name").exists, "The name can't change any more")
        expect("friends.start.back").click()
        expect("friends.start.link")
    }

    // MARK: Reading

    private func read(_ state: String) {
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", state,
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        expect("sidebar.trips").click()
        openCard()
    }

    private func openCard() {
        expect("trips.shelf")
        for _ in 0 ..< 12 where !element("friends.card").exists { expect("trips.shelf").scroll(byDeltaX: 0, deltaY: -600) }
        expect("friends.card").click()
    }

    /// Scrolls the chapter until it is there.
    private func reach(_ identifier: String, _ words: String) {
        let found: XCUIElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR value CONTAINS %@)", identifier, words, words)).firstMatch
        for _ in 0 ..< 14 where !found.exists { expect("friends.read").scroll(byDeltaX: 0, deltaY: -400) }
        XCTAssertTrue(found.exists, "Missing \(identifier) with \(words)")
    }

    /// m09: days, who added it, the words; a removed photo keeps its place.
    func testReadingAChapter() {
        read("whole")
        expect("friends.read.range")
        XCTAssertFalse(element("friends.read.note").exists, "A whole chapter needs no note")
        reach("friends.read.words", "豆腐比雨还好喝")
        reach("friends.read.removed", "照片已移除")
        reach("friends.read.words", "竹子比我想的高好多")
        reach("friends.read.day", "没有日期")
        expect("window.back").click()
        expectGone("friends.read")
        expect("trips.shelf")
    }

    /// m12: the photo beside its words, the arrow keys, Escape.
    func testOpeningAPhoto() {
        read("whole")
        expect("friends.read.photo").click()
        expect("friends.photo.close")
        expect("friends.photo.name")
        app.typeKey(.rightArrow, modifierFlags: [])
        expect("friends.photo.name")
        app.typeKey(.escape, modifierFlags: [])
        expectGone("friends.photo.close")
        expect("friends.read.photo").click()
        expect("friends.photo.close")
        let page: XCUIElement = expect("friends.photo")
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).doubleClick()
        expectGone("friends.photo.close")
        expect("friends.read")
    }

    func testAnotherAccountClosesThePage() {
        read("account")
        expectGone("friends.read")
        expect("trips.shelf")
        XCTAssertFalse(element("friends.card").exists)
    }

    /// What was seen before stays, and it says when; what wasn't read is not
    /// called removed.
    func testOfflineAndNotEverythingRead() {
        read("offline")
        expect("friends.read.range")
        expect("window.back").click()
        expectGone("friends.read")
        openCard()
        expect("friends.read.note")
        expect("friends.read.range")
        read("missing")
        expect("friends.read.note")
        expect("friends.read.retry")
        reach("friends.read.notLoaded", "这张照片现在读不到")
    }

    /// The page goes, and the list says why.
    func testAChapterThatClosed() {
        read("closed")
        let button: XCUIElement = app.buttons["好"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: timeout), "It does not say why the page went away")
        XCTAssertFalse(element("friends.read").exists, "It says so while the page is still there")
        XCTAssertFalse(button.waitForNonExistence(timeout: 3), "Nobody can read it that fast")
        button.click()
        expect("trips.shelf")
    }
}
