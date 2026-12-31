import XCTest

/// Release tour, chapters with friends: the list in each state and the join
/// page, on made-up chapters.
final class FriendChaptersTourUITests: PhoneTourCase {
    func test13FriendChapters() {
        let absent = "「篇章」里没有出现「和朋友的篇章」的这个状态"
        begin("13", "和朋友的篇章", scenario: "empty", more: ["-MomentsFriendDemo", "empty"])
        _ = openTab("tab.chapters")
        shot("01", "和朋友的篇章（还没有）", when: "friends.startOnMac", else: absent)
        chapters("list")
        shot("02", "和朋友的篇章（有一个）", when: "friends.card", else: absent)
        chapters("asks")
        shot("03", "有人想加入", when: "friends.card", else: absent)
        chapters("asked")
        shot("04", "申请之后", when: "friends.asked", else: absent)
        chapters("unknown")
        shot("05", "不知道申请发出去没有", when: "friends.unknown", else: absent)
        chapters("incomplete")
        shot("06", "没有读完", when: "friends.incomplete", else: absent)
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", "empty", "-MomentsFriendDemoLink", "https://www.icloud.com/share/0a7KfDemo"])
        shot("07", "用链接加入", when: "friends.join.whoSees", else: "打开链接后没有出现「用链接加入」")
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", "empty"])
        if openTab("tab.chapters"), let join = find("friends.join") {
            join.tap()
            if let field = find("friends.join.field") {
                field.tap()
                field.typeText("https://example.com/abc")
                find("friends.join.ask")?.tap()
            }
            shot("08", "用链接加入：链接不对", when: "friends.join.notice", else: "贴了不对的链接后没有提示")
        } else {
            missing("08", "用链接加入：链接不对", "没有「用链接加入…」")
        }
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", "empty", "-MomentsFriendDemoLink", "https://www.icloud.com/share/demo-yes"])
        shot("09", "加入之前", when: "friends.join.before", else: "打开已同意的链接后没有出现说明")
        // Under the own chapters, as in the approved mock-up.
        relaunch(more: ["-MomentsFriendDemo", "list"])
        if openTab("tab.chapters"), find("friends.section") != nil {
            for _ in 0 ..< 4 { app.swipeUp() }
            shot("10", "自己的篇章下面", when: "friends.join", else: "自己的篇章下面没有「和朋友的篇章」")
        } else {
            missing("10", "自己的篇章下面", "自己的篇章下面没有「和朋友的篇章」")
        }
        finish()
    }

    private func chapters(_ state: String) {
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", state])
        _ = openTab("tab.chapters")
    }
}
