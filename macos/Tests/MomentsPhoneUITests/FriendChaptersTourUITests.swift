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
        reading()
        finish()
    }

    /// One chapter, page after page.
    private func reading() {
        let absent = "点了卡片没有打开篇章"
        read("whole")
        shot("11", "打开篇章", when: "friends.read.range", else: absent)
        down(to: "friends.read.words", "阿哲")
        shot("12", "照片和大家写的字", when: "friends.read.words", else: "照片下面没有字")
        down(to: "friends.read.day", "没有日期")
        shot("13", "没有日期的照片", when: "friends.read.day", else: "最后没有「没有日期」")
        read("whole")
        down(to: "friends.read.removed", "")
        shot("14", "照片已移除", when: "friends.read.removed", else: "移除的照片没有留下位置")
        read("missing")
        shot("15", "没读完", when: "friends.read.note", else: "没有写可能不全")
        read("offline")
        if find("friends.read.range") != nil { find("friends.read.back")?.tap() }
        find("friends.card")?.tap()
        shot("16", "没联网", when: "friends.read.note", else: "没有写没联网")
        read("closed")
        if app.alerts.firstMatch.waitForExistence(timeout: 20) {
            shot("17", "篇章打不开了")
        } else {
            missing("17", "篇章打不开了", "篇章关了以后没有说明")
        }
        read("whole")
        down(to: "friends.read.photo", "")
        find("friends.read.photo")?.tap()
        shot("18", "看一张照片", when: "friends.photo.close", else: "点了照片没有打开")
    }

    private func read(_ state: String) {
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", state])
        _ = openTab("tab.chapters")
        find("friends.card")?.tap()
        _ = find("friends.read.back")
    }

    private func down(to identifier: String, _ words: String) {
        let predicate = words.isEmpty
            ? NSPredicate(format: "identifier == %@", identifier)
            : NSPredicate(format: "identifier == %@ AND label CONTAINS %@", identifier, words)
        let element: XCUIElement = app.descendants(matching: .any).matching(predicate).firstMatch
        for _ in 0 ..< 14 where !(element.exists && element.isHittable) { app.swipeUp() }
    }

    private func chapters(_ state: String) {
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", state])
        _ = openTab("tab.chapters")
    }
}
