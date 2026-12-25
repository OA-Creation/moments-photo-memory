import XCTest

/// Release tour, sharing with chosen people: the approved mock-ups 01 to 04
/// and 07 to 12 on made-up people. 03 is 01 in the dark run.
final class SharePeopleTourUITests: PhoneTourCase {
    func test13SharePeople() {
        begin("13", "选人共享", more: arguments("people"))
        openPicker(chapter: 2)
        find("sharePeople.person.first")?.tap()
        reach("sharePeople.share")
        shot("01", "共享给谁", when: "sharePeople.share", else: "勾上一个人后没有共享按钮")
        relaunch(more: arguments("empty"))
        openPicker(chapter: 2)
        reach("sharePeople.link.demo-person-sam")
        shot("02", "共享给谁 · 还没有人加入", when: "sharePeople.link.demo-person-sam", else: "没打开选人页")
        relaunch(more: arguments("invitation"))
        shot("04", "加入共享", when: "sharePeople.join", else: "没弹出加入的卡片")
        relaunch(more: arguments("people"))
        openSettings()
        shot("07", "设置 · 共享", when: "sharePeople.page", else: "没打开结伴的人")
        find("sharePeople.person.first")?.tap()
        shot("08", "一个人的一页", when: "sharePeople.end", else: "没打开一个人的页面")
        find("sharePeople.end")?.tap()
        shot("10", "停止和一个人共享")
        relaunch(more: arguments("people"))
        openPicker(chapter: 1)
        find("sharePeople.person.first")?.tap()
        shot("09", "取消一个篇章")
        relaunch(more: arguments("offline"))
        openPicker(chapter: 2)
        reach("sharePeople.link.demo-person-sam")?.tap()
        reach("sharePeople.tryAgain")
        shot("11", "发链接 · 没联网", when: "sharePeople.tryAgain", else: "没有写没联网")
        relaunch(more: arguments("left"))
        openSettings()
        reach("sharePeople.newLink.guest.mum")
        shot("12", "对方自己退出了", when: "sharePeople.newLink.guest.mum", else: "没有重新发链接")
        finish()
    }

    private func arguments(_ mode: String) -> [String] {
        ["-MomentsPhonePeopleSharingDemo", mode, "-MomentsPhoneSharingDemo", "ownerSharing", "-MomentsPhoneUITestPersonBindings",
         "-moments.people.partnerName", "小鹿"]
    }

    /// At the largest text size the end of a list lies below the screen, and
    /// a row there does not exist yet.
    @discardableResult
    private func reach(_ identifier: String) -> XCUIElement? {
        var element: XCUIElement? = find(identifier, timeout: 5)
        for _ in 0..<6 where element?.isHittable != true {
            app.swipeUp(velocity: .slow)
            element = find(identifier, timeout: 1)
        }
        return element
    }

    private func openSettings() {
        find("settings.open")?.tap()
        find("settings.partner")?.tap()
    }

    private func openPicker(chapter index: Int) {
        guard openTab("tab.chapters"), find("chapters.card") != nil else { return }
        let card: XCUIElement = app.descendants(matching: .any).matching(identifier: "chapters.card").element(boundBy: index)
        for _ in 0..<4 where !card.isHittable { app.swipeUp() }
        card.press(forDuration: 1.2)
        let label: String = ["zh-Hans": "共享此篇章", "de": "Dieses Kapitel teilen"][language] ?? "Share this chapter"
        let share: XCUIElement = app.buttons[label].firstMatch
        if share.waitForExistence(timeout: timeout) { share.tap() }
    }
}
