import XCTest

/// The owner's pages for sharing a chapter with friends, on made-up chapters
/// (`ChapterFriendsSamples`): nothing here talks to iCloud. `journeyB` is
/// shared with Ben and has an open invitation; `journeyA` is not shared.
final class MomentsChapterFriendsOwnerUITests: XCTestCase {
    private let timeout: TimeInterval = 15
    private var app = XCUIApplication()

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    override func tearDown() {
        app.terminate()
        super.tearDown()
    }

    /// The page names what goes and what stays out, shares only what is
    /// ticked, and says before the link is made what the person will see.
    func testChoosesPhotosSharesThemAndMakesALink() {
        openShareSheet(of: "journeyA")
        let share = expect("owner-chapter.share")
        XCTAssertEqual(share.label, "共享 6 张照片")
        XCTAssertTrue(text(expect("owner-chapter.left-out")).contains("8"), "The page hides that 8 photos stay out")
        app.disclosureTriangles.firstMatch.click()
        XCTAssertTrue(app.staticTexts["The first cold morning."].waitForExistence(timeout: timeout), "The words cannot be read before they are shared")
        expect("owner-chapter.photo.D0002").click()
        XCTAssertTrue(expect("owner-chapter.words-with-photos").waitForNonExistence(timeout: timeout), "Words stay on the page without their photo")
        XCTAssertEqual(share.label, "共享 5 张照片")
        capture("owner-chapter-choose")
        share.click()

        let invite = expect("owner-chapter.invite")
        XCTAssertTrue(app.staticTexts["共享的照片 · 5 张"].exists, "The page does not show the 5 photos shared")
        invite.click()
        let make = app.buttons["做链接"].firstMatch
        XCTAssertTrue(make.waitForExistence(timeout: timeout), "Inviting asks nothing first")
        capture("owner-chapter-invite")
        make.click()
        expect("owner-chapter.send-link")
        XCTAssertTrue(app.staticTexts["等对方打开链接"].firstMatch.exists)
    }

    func testAddsTakesOutRemovesAndStops() {
        openShareSheet(of: "journeyB")
        expect("owner-chapter.add").click()
        let add = expect("owner-chapter.add.confirm")
        XCTAssertFalse(add.isEnabled, "Nothing is chosen yet")
        XCTAssertFalse(app.descendants(matching: .any)["owner-chapter.photo.D0015"].exists, "A photo already shared is offered again")
        expect("owner-chapter.photo.D0020").click()
        add.click()
        expect("owner-chapter.take-out")
        XCTAssertTrue(app.staticTexts["共享的照片 · 6 张"].waitForExistence(timeout: timeout))

        expect("owner-chapter.take-out").click()
        expect("owner-chapter.photo.D0015").click()
        expect("owner-chapter.take-out.confirm").click()
        XCTAssertTrue(app.staticTexts["共享的照片 · 5 张"].waitForExistence(timeout: timeout))

        let removeBen = expect("owner-chapter.remove.ben")
        removeBen.click()
        answer("移出")
        XCTAssertTrue(removeBen.waitForNonExistence(timeout: timeout), "Ben is still in the list")

        expect("owner-chapter.stop").click()
        capture("owner-chapter-stop")
        answer("停止共享")
        XCTAssertTrue(app.descendants(matching: .any)["owner-chapter.stop"].waitForNonExistence(timeout: timeout), "The page stays open after its chapter ended")
    }

    /// With no connection nobody is let in or removed, and the page says so;
    /// a photo taken out is told as still seen by the friends.
    func testOfflineSaysWhatHasNotHappened() {
        openShareSheet(of: "journeyB", more: ["-MomentsUITestChapterFriendsOffline"])
        expect("owner-chapter.remove.ben").click()
        answer("移出")
        let problem: String = text(expect("owner-chapter.problem"))
        XCTAssertTrue(problem.contains("Ben还没有移出"), "The page does not say Ben is still in: \(problem)")
        XCTAssertTrue(app.descendants(matching: .any)["owner-chapter.remove.ben"].exists)

        expect("owner-chapter.take-out").click()
        expect("owner-chapter.photo.D0015").click()
        expect("owner-chapter.take-out.confirm").click()
        let waiting: String = text(expect("owner-chapter.waiting"))
        XCTAssertTrue(waiting.contains("还看得到"), "The page does not say friends still see the photo: \(waiting)")
        capture("owner-chapter-offline")
    }

    /// Deleting a shared chapter asks about the friends first; with no
    /// connection the end is kept and told in Settings.
    func testDeletingASharedChapterAsksFirst() {
        launch(["-MomentsUITestChapterFriends"])
        openChapter("journeyB")
        expect("trips.more").click()
        let delete = app.menuItems["删除这个篇章"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: timeout))
        delete.click()
        XCTAssertTrue(app.buttons["停止共享并删除"].firstMatch.waitForExistence(timeout: timeout), "The chapter goes without a word about the friends")
        capture("owner-chapter-delete")
        answer("取消")
        expect("trips.more")
        expect("trips.more").click()
        delete.click()
        answer("停止共享并删除")
        XCTAssertTrue(app.descendants(matching: .any)["trips.card.journeyB"].waitForNonExistence(timeout: timeout))
    }

    /// The other way out of the library asks too, and goes on afterwards.
    func testASharedChapterThatIsNoTripAsksFirst() {
        launch(["-MomentsUITestChapterFriends"])
        openChapter("journeyB")
        expect("trips.more").click()
        let notTrip = app.menuItems["这不是旅行…"].firstMatch
        XCTAssertTrue(notTrip.waitForExistence(timeout: timeout))
        notTrip.click()
        answer("停止共享并继续")
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: timeout), "Nothing goes on after the sharing was stopped")
        capture("owner-chapter-not-a-trip")
    }

    /// From the Settings window the same page shows the photos to be added.
    func testAddsPhotosFromSettings() {
        launch(["-MomentsUITestChapterFriends"])
        expect("sidebar.trips")
        app.typeKey(",", modifierFlags: .command)
        app.showSettingsTab(.sharing)
        expect("owner-chapters.moments-chapter-made-up-mine").click()
        expect("owner-chapter.add").click()
        let photo: String = expect("owner-chapter.photo.D0020").label
        XCTAssertTrue(photo.contains("年"), "The photo is not known in Settings, only its place: \(photo)")
        capture("owner-chapter-add-from-settings")
    }

    /// The switch is off: the page of a chapter is as it was.
    func testSwitchedOffShowsNothingNew() {
        launch([])
        openChapter("journeyA")
        expect("trips.more")
        if let share = Optional(app.descendants(matching: .any)["trips.share"]), share.exists { share.click() }
        XCTAssertFalse(app.descendants(matching: .any)["trips.share.friends"].waitForExistence(timeout: 2))
        XCTAssertFalse(app.menuItems["共享给朋友…"].exists)
    }

    /// Its name is the partner's: the menu says why friends can't be asked in.
    func testAChapterThePartnerSharedIsNotOffered() {
        launch(["-MomentsUITestChapterFriends", "-MomentsUITestPartnerSharedChapter", "journeyA", "-moments.people.partnerName", "Lin"])
        openChapter("journeyA")
        expect("trips.share").click()
        let item = app.menuItems["Lin 共享的篇章，只有 Lin 能共享给朋友"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: timeout), "The menu does not say why")
        XCTAssertFalse(item.isEnabled)
    }

    /// Gone from the library but not deleted here: nothing ends unasked, and
    /// Settings still has it.
    func testAChapterGoneFromTheLibraryAsks() {
        launch(["-MomentsUITestChapterFriends", "-MomentsUITestChapterFriendsMissing"])
        expect("sidebar.trips").click()
        XCTAssertTrue(app.buttons["继续共享"].firstMatch.waitForExistence(timeout: timeout), "Nobody asks about the chapter")
        capture("owner-chapter-missing")
        answer("继续共享")
        app.typeKey(",", modifierFlags: .command)
        app.showSettingsTab(.sharing)
        expect("owner-chapters.moments-chapter-made-up-mine").click()
        expect("owner-chapter.missing")
        XCTAssertFalse(expect("owner-chapter.add").isEnabled)
        expect("owner-chapter.stop").click()
        answer("停止共享")
        XCTAssertTrue(app.descendants(matching: .any)["owner-chapter.stop"].waitForNonExistence(timeout: timeout))
    }

    // MARK: Helpers

    private func openShareSheet(of chapterID: String, more: [String] = []) {
        launch(["-MomentsUITestChapterFriends"] + more)
        openChapter(chapterID)
        expect("trips.share").click()
        let item = app.menuItems.matching(NSPredicate(format: "title CONTAINS %@", "朋友")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: timeout), "The Share menu has nothing about friends")
        item.click()
    }

    private func launch(_ arguments: [String]) {
        app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + arguments
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout))
        app.assertForeground()
    }

    private func openChapter(_ id: String) {
        expect("sidebar.trips").click()
        expect("trips.card.\(id)").click()
    }

    private func answer(_ title: String) {
        let button = app.buttons[title].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: timeout), "No answer \(title)")
        button.click()
    }

    @discardableResult
    private func expect(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let element: XCUIElement = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "Missing \(identifier)", file: file, line: line)
        return element
    }

    private func text(_ element: XCUIElement) -> String {
        element.label + " " + (element.value as? String ?? "")
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
