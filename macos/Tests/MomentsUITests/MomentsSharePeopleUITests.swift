import XCTest

/// Sharing with chosen people (`docs/design/approved/mac-share-people.md`),
/// with made-up people around the demo chapters; nothing talks to iCloud.
/// `people`: today's partner 小鹿 sees both chapters, a second person only
/// journeyA; one link waits, one person left, and one shares with this Mac.
final class MomentsSharePeopleUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testPickingAPersonSharesTheChapterWithThem() {
        let app = launch("people", ["-MomentsUITestSmallWindow"])
        openPicker(of: "journeyB", in: app)
        XCTAssertTrue(words(of: "share.people", in: app).contains("共享给谁"))
        XCTAssertTrue(words(of: "share.people", in: app).contains("已经结伴的人"))
        let share = element(app, "share.people.share")
        XCTAssertFalse(share.isEnabled, "Nobody new is ticked, yet Share can be pressed")
        let second = element(app, "share.people.person.guest.second")
        XCTAssertFalse(sees(second), "The second person sees the chapter already")
        second.click()
        XCTAssertTrue(share.isEnabled)
        XCTAssertTrue(share.label.contains("共享给对方") || share.title.contains("共享给对方"), "The button does not say with whom: \(share.label)")
        capture(app, "share-people-pick-small")
        let window: CGRect = app.windows.firstMatch.frame
        XCTAssertLessThanOrEqual(element(app, "share.people").frame.width, window.width)

        // Closed and opened again without sharing: no tick is left.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(gone(element(app, "share.people")))
        element(app, "trips.share").click()
        XCTAssertTrue(second.waitForExistence(timeout: timeout))
        XCTAssertFalse(share.isEnabled, "The tick of last time is still there")

        second.click()
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(gone(element(app, "share.people")), "Sharing did not close the picker")
        element(app, "trips.share").click()
        XCTAssertTrue(second.waitForExistence(timeout: timeout))
        XCTAssertTrue(sees(second), "The chapter was not shared")
        app.terminate()
    }

    func testTakingAChapterBackAsksAndNamesWhoKeepsIt() {
        let app = launch("people")
        openPicker(of: "journeyA", in: app)
        let second = element(app, "share.people.person.guest.second")
        XCTAssertTrue(sees(second))
        second.click()
        XCTAssertTrue(says("这个篇章会从对方的设备上消失。对方写过的字留在你这里。小鹿照常看得到。", in: app), "The question does not say what happens and who keeps it")
        capture(app, "share-people-unshare")
        question(app).buttons["取消"].firstMatch.click()

        element(app, "trips.share").click()
        XCTAssertTrue(second.waitForExistence(timeout: timeout))
        XCTAssertTrue(sees(second), "Cancel took the chapter back")
        second.click()
        let confirm = question(app).buttons["不再和对方共享"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: timeout))
        confirm.click()
        element(app, "trips.share").click()
        XCTAssertTrue(second.waitForExistence(timeout: timeout))
        XCTAssertFalse(sees(second), "The chapter is still shared")
        XCTAssertTrue(sees(element(app, "share.people.person.first")), "The other person lost it too")
        app.terminate()
    }

    func testNobodyJoinedYetAndNoConnection() {
        let app = launch("emptyOffline")
        openPicker(of: "journeyA", in: app)
        XCTAssertTrue(words(of: "share.people", in: app).contains("一个链接只有一个人能用。对方只看得到你选的篇章。"))
        XCTAssertFalse(element(app, "share.people.share").exists, "A Share button with nobody to share with")
        capture(app, "share-people-empty")
        element(app, "share.people.link").click()
        XCTAssertTrue(element(app, "share.people.problem").waitForExistence(timeout: timeout))
        XCTAssertTrue(words(of: "share.people", in: app).contains("没联网，链接还没做好。联网后再试一次。"))
        XCTAssertTrue(element(app, "share.people.retry").exists)
        capture(app, "share-people-offline")
        app.terminate()
    }

    /// A record of who sees what can't be read: no tick is offered for them.
    func testUnreadChaptersLockTheTick() {
        let app = launch("unread")
        openPicker(of: "journeyA", in: app)
        XCTAssertTrue(element(app, "share.people.waiting").waitForExistence(timeout: timeout), "Nothing says that sharing waits")
        XCTAssertFalse(element(app, "share.people.person.guest.second").isEnabled, "A tick is offered though nobody knows what they see")
        XCTAssertTrue(element(app, "share.people.person.first").isEnabled)
        capture(app, "share-people-unread")
        app.terminate()
    }

    func testSettingsListsEverybodyAndStopsWithOne() {
        let app = launch("people")
        app.openSettings()
        app.showSettingsTab(.sharing)
        let second = element(app, "sharing.people.guest.second")
        XCTAssertTrue(second.waitForExistence(timeout: timeout), "Settings does not list the people")
        XCTAssertTrue(element(app, "sharing.people.first").exists)
        XCTAssertTrue(element(app, "sharing.people.host.host").exists)
        XCTAssertTrue(element(app, "sharing.people.guest.left.again").exists, "Someone who left can't be sent a new link")
        capture(app, "share-people-settings")

        let withdraw = element(app, "sharing.people.guest.waiting.withdraw")
        withdraw.click()
        let confirm = question(app).buttons["撤回邀请"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: timeout), "Withdrawing did not ask first")
        confirm.click()
        XCTAssertTrue(gone(withdraw), "The withdrawn link is still listed")

        second.click()
        let stop = element(app, "sharing.person.stop")
        XCTAssertTrue(stop.waitForExistence(timeout: timeout), "The person's page did not open")
        XCTAssertTrue(element(app, "sharing.person.unshare.journeyA").exists)
        capture(app, "share-people-person")
        stop.click()
        XCTAssertTrue(says("想再共享，要重新发链接。", in: app))
        capture(app, "share-people-stop")
        question(app).buttons["停止和对方共享"].firstMatch.click()
        XCTAssertTrue(gone(second), "The person is still listed")
        XCTAssertTrue(element(app, "sharing.people.first").exists, "Stopping with one took the other away")
        app.terminate()
    }

    func testAnOpenedLinkAsksBeforeJoining() {
        let app = launch("invited")
        let join = element(app, "sharing.join")
        XCTAssertTrue(join.waitForExistence(timeout: timeout), "No card for the opened link")
        capture(app, "share-people-join")
        join.click()
        XCTAssertTrue(gone(join), "The card stayed after joining")
        app.terminate()
    }

    /// Off, with nobody but today's partner: today's button and page.
    func testOffShowsTodaysPages() {
        let app = launch("off", ["-MomentsUITestStorageFull"])
        openChapter("journeyA", in: app)
        let share = element(app, "trips.share")
        XCTAssertTrue(share.waitForExistence(timeout: timeout))
        share.click()
        XCTAssertFalse(element(app, "share.people").waitForExistence(timeout: 3), "The picker opened while the feature is off")
        app.openSettings()
        app.showSettingsTab(.sharing)
        XCTAssertTrue(element(app, "sharing.author.partner-name").waitForExistence(timeout: timeout))
        XCTAssertFalse(element(app, "sharing.people.first").exists, "Settings lists people while the feature is off")
        app.terminate()
    }

    // MARK: Helpers

    private func launch(_ state: String, _ more: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-MomentsUITestPeople", "-MomentsUITestSharePeople", state, "-moments.people.partnerName", "小鹿",
        ] + more
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments opened no window")
        return app
    }

    private func openChapter(_ id: String, in app: XCUIApplication) {
        let trips = element(app, "sidebar.trips")
        XCTAssertTrue(trips.waitForExistence(timeout: timeout), "Missing sidebar.trips")
        trips.click()
        let card = element(app, "trips.card.\(id)")
        XCTAssertTrue(card.waitForExistence(timeout: 25), "Missing the card of \(id)")
        card.click()
    }

    private func openPicker(of id: String, in app: XCUIApplication) {
        openChapter(id, in: app)
        let share = element(app, "trips.share")
        XCTAssertTrue(share.waitForExistence(timeout: timeout), "The chapter has no Share button")
        share.click()
        XCTAssertTrue(element(app, "share.people").waitForExistence(timeout: timeout), "Share did not ask with whom")
    }

    private func element(_ root: XCUIElement, _ id: String) -> XCUIElement {
        root.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// Whether a row of the picker says that the person sees the chapter now.
    private func sees(_ row: XCUIElement) -> Bool {
        var words: [String] = [row.label, row.title, (row.value as? String) ?? ""]
        for text in row.staticTexts.allElementsBoundByIndex {
            words.append(text.label)
            words.append((text.value as? String) ?? "")
        }
        return words.joined(separator: " ").contains("正在看")
    }

    private func gone(_ element: XCUIElement) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    private func words(of id: String, in app: XCUIApplication) -> String {
        let texts: [XCUIElement] = element(app, id).staticTexts.allElementsBoundByIndex
        return texts.map { (text: XCUIElement) -> String in text.label + " " + ((text.value as? String) ?? "") }.joined(separator: " ")
    }

    private func question(_ app: XCUIApplication) -> XCUIElement {
        let types: [UInt] = [XCUIElement.ElementType.dialog.rawValue, XCUIElement.ElementType.alert.rawValue, XCUIElement.ElementType.sheet.rawValue]
        // The question is the innermost one: a person's page is a sheet itself.
        let open = app.descendants(matching: .any).matching(NSPredicate(format: "elementType IN %@", types))
        return open.element(boundBy: max(0, open.count - 1))
    }

    private func says(_ text: String, in app: XCUIApplication) -> Bool {
        let match = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        _ = app.descendants(matching: .any).matching(NSPredicate(format: "elementType IN %@", [XCUIElement.ElementType.dialog.rawValue, XCUIElement.ElementType.alert.rawValue, XCUIElement.ElementType.sheet.rawValue])).firstMatch.waitForExistence(timeout: timeout)
        return question(app).staticTexts.matching(match).firstMatch.waitForExistence(timeout: timeout)
    }

    /// The part of the screen Moments covers, popovers and questions included.
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
