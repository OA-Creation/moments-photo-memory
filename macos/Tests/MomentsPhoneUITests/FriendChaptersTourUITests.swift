import XCTest

/// Release tour, chapters with friends: the list in each state and the join
/// page, on made-up chapters.
final class FriendChaptersTourUITests: PhoneTourCase {
    func test13FriendChapters() {
        let stops: [(id: String, title: String, state: String, wait: String)] = [
            ("01", "和朋友的篇章（还没有）", "empty", "friends.startOnMac"),
            ("02", "和朋友的篇章（有一个）", "list", "friends.card"),
            ("03", "有人想加入", "asks", "friends.card"),
            ("04", "申请之后", "asked", "friends.asked"),
            ("05", "不知道申请发出去没有", "unknown", "friends.unknown"),
            ("06", "没有读完", "incomplete", "friends.incomplete"),
        ]
        begin("13", "和朋友的篇章", scenario: "empty", more: ["-MomentsFriendDemo", "empty"])
        for (index, stop) in stops.enumerated() {
            if index > 0 { relaunch(scenario: "empty", more: ["-MomentsFriendDemo", stop.state]) }
            if openTab("tab.chapters") {
                shot(stop.id, stop.title, when: stop.wait, else: "「篇章」里没有出现「和朋友的篇章」的这个状态")
            } else {
                missing(stop.id, stop.title, "底栏没有「篇章」")
            }
        }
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
}
