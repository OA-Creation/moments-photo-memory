import XCTest

/// Sharing with chosen people, on made-up people (`SharePeopleDemo`). The
/// oldest chapter, the third on the page, has photos with faces and nobody
/// sees it; everybody sees the second.
final class SharePeopleUITests: PhoneUITestCase {
    private func open(_ mode: String, owner: String = "ownerSharing", more: [String] = []) {
        launch(language: "zh-Hans", more: [
            "-MomentsPhonePeopleSharingDemo", mode, "-MomentsPhoneSharingDemo", owner,
            "-MomentsPhoneUITestPersonBindings", "-moments.people.partnerName", "小鹿",
        ] + more)
    }

    private func openMenu(chapter index: Int) {
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.card", "Chapters did not show any chapter card")
        let card: XCUIElement = app.descendants(matching: .any).matching(identifier: "chapters.card").element(boundBy: index)
        for _ in 0..<4 where !card.isHittable { app.swipeUp() }
        card.press(forDuration: 1.2)
    }

    private func openPicker(chapter index: Int) {
        openMenu(chapter: index)
        let share: XCUIElement = app.buttons["共享此篇章"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: timeout), "an own chapter should offer Share this chapter")
        share.tap()
        expect("sharePeople.pick", "Share this chapter did not ask whom to share with")
    }

    private func openSharingSettings() {
        expect("settings.open", "no settings button").tap()
        expect("settings.partner", "Settings has no sharing row").tap()
    }

    private func says(_ words: String) {
        let text: XCUIElement = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: timeout), "the page does not say \(words)")
    }

    func testChoosingAPersonSharesWithThemOnlyAndTakingBackAsksFirst() {
        open("people")
        openPicker(chapter: 2)
        let first: XCUIElement = expect("sharePeople.person.first", "today's partner is not in the list")
        let guest: XCUIElement = expect("sharePeople.person.guest.mum", "the guest is not in the list")
        XCTAssertFalse(first.isSelected, "nobody may be ticked when the page opens")
        XCTAssertFalse(guest.isSelected, "nobody may be ticked when the page opens")
        XCTAssertNil(find("sharePeople.share", timeout: 1), "there is nothing to share yet")
        says("照片里还有")
        XCTAssertNil(find("sharePeople.link.demo-person-alex", timeout: 1), "the partner has joined and needs no link")
        expect("sharePeople.link.demo-person-sam", "somebody in the photos is missing")

        first.tap()
        let share: XCUIElement = expect("sharePeople.share", "no button after choosing somebody")
        XCTAssertEqual(share.label, "共享给小鹿")
        share.tap()
        XCTAssertTrue(first.waitForNonExistence(timeout: timeout), "the page stayed open after sharing")

        openPicker(chapter: 2)
        XCTAssertTrue(expect("sharePeople.person.first", "the partner is gone").isSelected)
        XCTAssertFalse(expect("sharePeople.person.guest.mum", "the guest is gone").isSelected, "the guest was not chosen")
        app.descendants(matching: .any).matching(identifier: "sharePeople.person.first").firstMatch.tap()
        let confirm: XCUIElement = app.buttons["不再和小鹿共享"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: timeout), "taking a chapter back must ask first")
        says("这个篇章会从小鹿的设备上消失。小鹿写过的字留在你这里。")
        confirm.tap()
        says("结伴的篇章 2 个")
        XCTAssertFalse(expect("sharePeople.person.first", "the partner is gone").isSelected)
    }

    func testALinkThatCannotBeMadeOfflineKeepsTheChoice() {
        open("offline")
        openPicker(chapter: 2)
        let link: XCUIElement = expect("sharePeople.link.demo-person-sam", "somebody in the photos is missing")
        link.tap()
        says("没联网，链接还没做好。联网后再试一次。")
        XCTAssertEqual(expect("sharePeople.tryAgain", "no way to try again").label, "再试一次")
        XCTAssertTrue(link.exists, "the person must stay on the page")
    }

    func testSettingsListsEverybodyAndStoppingOneLeavesTheOthers() {
        open("people")
        expect("settings.open", "no settings button").tap()
        let row: XCUIElement = expect("settings.partner", "Settings has no sharing row")
        for words in ["小鹿", "对方", "共享 2 个篇章", "已加入"] {
            XCTAssertTrue(row.label.contains(words), "the row does not say \(words) as the page behind it does: \(row.label)")
        }
        row.tap()
        expect("sharePeople.page", "Settings › Sharing does not list people")
        let withdraw: XCUIElement = expect("sharePeople.withdraw.guest.waiting", "the open link is missing")
        withdraw.tap()
        let confirm: XCUIElement = app.buttons["撤回邀请"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: timeout), "a link must not be withdrawn before asking")
        confirm.tap()
        XCTAssertTrue(withdraw.waitForNonExistence(timeout: timeout), "the link is still there")

        expect("sharePeople.person.guest.mum", "the guest is missing").tap()
        expect("sharePeople.unshare.journeyB", "their chapter is missing")
        expect("sharePeople.end", "no way to stop").tap()
        says("1 个篇章都会从对方的设备上消失。")
        app.buttons["停止和对方共享"].firstMatch.tap()
        expect("sharePeople.page", "stopping did not go back to the list")
        XCTAssertNil(find("sharePeople.person.guest.mum", timeout: 1), "the stopped guest is still listed")
        expect("sharePeople.person.first", "stopping one person took another away")
    }

    /// At the largest text size the question is longer than its dialog. The
    /// dialog is the system's; this only proves that its text scrolls, so
    /// that nobody has to answer without having read the end.
    func testTheQuestionBeforeStoppingCanBeReadToItsEndAtTheLargestText() {
        open("people", more: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        expect("settings.open", "no settings button").tap()
        let row: XCUIElement = expect("settings.partner", "Settings has no sharing row")
        for _ in 0..<6 where !row.isHittable { app.swipeUp() }
        row.tap()
        expect("sharePeople.person.first", "the partner is missing").tap()
        let stop: XCUIElement = expect("sharePeople.end", "no way to stop")
        for _ in 0..<6 where !stop.isHittable { app.swipeUp() }
        stop.tap()

        let confirm: XCUIElement = app.buttons["停止和小鹿共享"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: timeout), "stopping must ask first")
        let words: XCUIElement = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "想再共享，要重新发链接。")).firstMatch
        XCTAssertTrue(words.waitForExistence(timeout: timeout), "the question does not say how to share again")
        let top: CGFloat = words.frame.minY
        for _ in 0..<3 { words.swipeUp() }
        let picture = XCTAttachment(screenshot: app.screenshot())
        picture.name = "stop-question-scrolled"
        picture.lifetime = .keepAlways
        add(picture)
        XCTAssertLessThan(words.frame.minY, top, "the words did not move: they do not scroll, or all of them fit now (see the picture)")
        XCTAssertLessThanOrEqual(words.frame.maxY, confirm.frame.minY + 1, "the last line stays behind the button")
        XCTAssertTrue(confirm.isHittable, "the answer must stay in reach")
    }

    func testAnOpenedLinkJoinsOnlyWhenAsked() {
        open("invitation")
        expect("sharePeople.joinCard", "no card for the opened link")
        expect("sharePeople.join", "no button to join").tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "sharePeople.join").firstMatch.waitForNonExistence(timeout: timeout))
        openSharingSettings()
        expect("sharePeople.person.host.opened", "the person who invited is not listed")
    }

    func testALinkOpenedWhileSettingsIsUpWaitsForItToClose() {
        open("invitationInSettings")
        XCTAssertNil(find("sharePeople.joinCard", timeout: 1), "the link is opened only once Settings is up")
        expect("settings.open", "no settings button").tap()
        expect("sharePeople.joinCard", "the card for the link never came")
        XCTAssertNil(find("settings.close", timeout: 1), "Settings should have made way")
        expect("sharePeople.join", "no button to join").tap()
        openSharingSettings()
        expect("sharePeople.person.host.opened", "the person who invited is not listed")
    }

    func testWithTheFeatureOffEverythingLooksAsToday() {
        open("off")
        openMenu(chapter: 0)
        XCTAssertTrue(app.buttons["不再共享此篇章…"].firstMatch.waitForExistence(timeout: timeout), "today's menu is gone")
        XCTAssertFalse(app.buttons["共享此篇章"].firstMatch.exists, "the menu of the new pages shows")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.18)).tap()
        openSharingSettings()
        expect("settings.sharing.page", "today's page for one partner is gone")
        XCTAssertNil(find("sharePeople.page", timeout: 1), "the new page shows")
    }
}
