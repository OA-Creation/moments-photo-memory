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
        joining()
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

    /// What was not drawn at first (proposals 28).
    private func joining() {
        chapters("asked")
        find("friends.asked.check")?.tap()
        shot("36", "看过了，还没有同意", when: "friends.asked", else: "点了没有回答")
        openLink("demo-gone")
        shot("55", "链接打不开了", when: "friends.join.notice", else: "没有写为什么")
        openLink("demo-newer")
        shot("56", "先更新才能加入", when: "friends.join.notice", else: "没有写为什么")
    }

    private func openLink(_ link: String) {
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", "empty", "-MomentsFriendDemoLink", "https://www.icloud.com/share/" + link])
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
        read("offlineSince")
        if find("friends.read.range") != nil { find("friends.read.back")?.tap() }
        find("friends.card")?.tap()
        shot("57", "没联网，上次看是前几天", when: "friends.read.note", else: "没有写没联网")
        read("nameless")
        down(to: "friends.read.words", "一位朋友", "A friend")
        shot("58", "读不到名字的朋友", when: "friends.read.words", else: "照片下面没有字")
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
        writing()
    }

    /// Writing, changing and taking out, with everything that can come between.
    private func writing() {
        read("whole")
        write("friends.write.chapter", "Red wherever we walked.")
        shot("19", "写几句", when: "friends.write.field", else: "点了「写几句…」没有出现格子")
        read("whole")
        down(to: "friends.words.edit", "")
        find("friends.words.edit")?.tap()
        shot("20", "改自己的字", when: "friends.write.delete", else: "点了铅笔没有出现「删除这段字…」")
        find("friends.write.delete", timeout: 5)?.tap()
        if app.alerts.firstMatch.waitForExistence(timeout: 10) {
            shot("21", "删自己的字前")
        } else {
            missing("21", "删自己的字前", "点了「删除这段字…」没有问")
        }
        read("lost")
        write("friends.write.chapter", "Red wherever we walked.")
        find("friends.write.send", timeout: 5)?.tap()
        shot("22", "不知道字有没有加进去", when: "friends.unsent.check", else: "没有写不知道")
        read("offline")
        write("friends.write.chapter", "Red wherever we walked.")
        find("friends.write.send", timeout: 5)?.tap()
        shot("23", "字没有加进去", when: "friends.unsent.again", else: "没有写没加进去")
        read("changed")
        down(to: "friends.words.edit", "")
        find("friends.words.edit")?.tap()
        find("friends.write.field")?.typeText(" Really.")
        find("friends.write.send", timeout: 5)?.tap()
        shot("24", "同一段字在别处改过", when: "friends.compare.useMine", else: "没有让人选用哪个")
        read("gone")
        down(to: "friends.write.photo", "")
        write("friends.write.photo", "The tea was so good.")
        find("friends.write.send", timeout: 5)?.tap()
        shot("25", "写的时候照片被移除", when: "friends.read.removedMeanwhile", else: "没有写照片被移除了")
        read("full")
        write("friends.write.chapter", "Red wherever we walked.")
        find("friends.write.send", timeout: 5)?.tap()
        _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
        shot("26", "开始的人 iCloud 满了", when: "friends.write.footnote", else: "没有写空间满了")
        read("whole")
        down(to: "friends.read.photo", "15:20", "3:20")
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR label CONTAINS %@)", "friends.read.photo", "15:20", "3:20")).firstMatch.tap()
        find("friends.photo.remove")?.tap()
        if app.alerts.firstMatch.waitForExistence(timeout: 10) {
            shot("27", "移除照片前")
        } else {
            missing("27", "移除照片前", "点了「移除」没有问")
        }
        read("goneBefore")
        down(to: "friends.write.photo", "")
        write("friends.write.photo", "The tea was so good.")
        find("friends.write.send", timeout: 5)?.tap()
        shot("59", "照片没了，字可以写在篇章开头", when: "friends.unsent.toStart", else: "没有「写在篇章开头」")
        read("offline")
        down(to: "friends.read.photo", "15:20", "3:20")
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR label CONTAINS %@)", "friends.read.photo", "15:20", "3:20")).firstMatch.tap()
        find("friends.photo.remove")?.tap()
        if app.alerts.firstMatch.waitForExistence(timeout: 10) { app.alerts.buttons.element(boundBy: 1).tap() }
        if app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@", "不知道", "Not known", "Unklar")).firstMatch.waitForExistence(timeout: 15) {
            shot("60", "不知道有没有移除")
        } else {
            missing("60", "不知道有没有移除", "没有写不知道")
        }
        addingPhotos()
    }

    /// Photos of one's own, from the picked ones to what became of them.
    private func addingPhotos() {
        add("plain", in: "whole")
        shot("28", "加照片前", when: "friends.add.send", else: "点了「加照片…」没有出现选中的照片")
        add("slow", in: "whole")
        shot("29", "正在准备照片", when: "friends.add.preparing", else: "没有写正在准备")
        add("plain", in: "full")
        find("friends.add.send", timeout: 20)?.tap()
        shot("30", "照片没有加进去，iCloud 满了", when: "friends.add.reason", else: "没有写空间满了")
        add("plain", in: "lost")
        find("friends.add.send", timeout: 20)?.tap()
        shot("31", "不知道照片有没有加进去", when: "friends.add.check", else: "没有写不知道")
        find("friends.add.close")?.tap()
        shot("32", "回到篇章，照片还不确定", when: "friends.interrupted.check", else: "篇章里没有写不确定的照片")
        people()
    }

    /// The chapter that I started: who asks, who is in, and what somebody
    /// left behind.
    private func people() {
        openPeople("asks")
        shot("33", "有人想加入", when: "friends.people.asker", else: "没有写谁想加入")
        find("friends.people.approve")?.tap()
        _ = app.descendants(matching: .any).matching(identifier: "friends.people.asker").firstMatch.waitForNonExistence(timeout: 10)
        shot("34", "篇章里的人", when: "friends.people.remove", else: "没有「移出…」")
        find("friends.people.remove")?.tap()
        if app.alerts.firstMatch.waitForExistence(timeout: 10) {
            shot("35", "移出一个人前")
        } else {
            missing("35", "移出一个人前", "点了「移出…」没有问")
        }
        openPeople("unanswered")
        find("friends.people.approve")?.tap()
        shot("37", "不知道同意到了没有", when: "friends.people.goOn", else: "没有写还没弄清楚")
        readMine("gone")
        shot("38", "名单里少了人", when: "friends.people.goOn", else: "没有写他可能退出了")
        readMine("halfway")
        shot("39", "移出后照片没清完", when: "friends.people.goOn", else: "没有写还剩几张")
        readMine("back")
        find("friends.people.goOn")?.tap()
        _ = app.descendants(matching: .any).matching(identifier: "friends.people.keep").firstMatch.waitForNonExistence(timeout: 10)
        shot("40", "点了移除，对方还在", when: "friends.people.card", else: "没有写对方还在")
        readMine("asks")
        down(to: "friends.read.words", "豆腐比雨还好喝", "The tofu was better")
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR label CONTAINS %@)", "friends.read.words", "豆腐比雨还好喝", "The tofu was better")
        ).firstMatch.press(forDuration: 1)
        shot("41", "移除别人的字", when: "friends.words.takeOut", else: "长按别人的字没有菜单")
        find("friends.words.takeOut")?.tap()
        if app.alerts.firstMatch.waitForExistence(timeout: 10) {
            shot("42", "移除别人的字前")
        } else {
            missing("42", "移除别人的字前", "没有问")
        }
        leaving()
    }

    /// The chapter that somebody else started: who is in, and the way out.
    private func leaving() {
        readTheirs("leaveLost")
        find("friends.people")?.tap()
        shot("43", "篇章里的人（朋友看）", when: "friends.people.person", else: "没有写谁在里面")
        find("friends.people.leave")?.tap()
        shot("44", "退出前", when: "friends.stay.leave", else: "点了「退出」没有问")
        find("friends.stay.leave")?.tap()
        _ = find("friends.stay.card", timeout: 20)
        find("friends.people.close")?.tap()
        _ = app.descendants(matching: .any).matching(identifier: "friends.people.sheet").firstMatch.waitForNonExistence(timeout: 10)
        shot("45", "不确定退出了没有", when: "friends.stay.goOn", else: "没有写不确定")
        readTheirs("cameBack")
        shot("46", "以前加的照片还留着吗", when: "friends.stay.keep", else: "没有问")
        myWords()
    }

    private func myWords() {
        openMyWords("some")
        shot("47", "我写过的字", when: "friends.mine.footnote", else: "没有打开")
        openMyWords("damaged")
        shot("48", "我写过的字，有打不开的", when: "friends.mine.damaged", else: "没有打开")
        bringing()
    }

    /// Words and photos from a chapter of one's own.
    private func bringing() {
        bring("plain", pick: false)
        shot("49", "从我的篇章里带：选篇章", when: "friends.bring.chapter", else: "没有列出自己的篇章")
        find("friends.bring.chapter")?.tap()
        shot("50", "从我的篇章里带：看一遍", when: "friends.bring.choose", else: "选了篇章没有出现字和照片")
        find("friends.bring.place")?.tap()
        shot("51", "从我的篇章里带：换一张照片", when: "friends.bring.candidate", else: "没有篇章里的照片可选")
        bring("nothing")
        shot("52", "从我的篇章里带：没有可以带的字", when: "friends.bring.nothing", else: "没有写没有可以带的字")
        bring("missing")
        find("friends.bring.send")?.tap()
        shot("53", "从我的篇章里带：有的照片读不到", when: "friends.bring.round", else: "没有再问一次")
        bring("asks", pick: false)
        if app.alerts.firstMatch.waitForExistence(timeout: 10) {
            shot("54", "这里的字都是你写的吗")
        } else {
            missing("54", "这里的字都是你写的吗", "没有问")
        }
    }

    private func bring(_ demo: String, pick: Bool = true) {
        read("whole", more: ["-MomentsFriendBringDemo", demo])
        down(to: "friends.bring", "")
        find("friends.bring")?.tap()
        if pick { find("friends.bring.chapter")?.tap() }
    }

    private func openMyWords(_ state: String) {
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", "whole", "-MomentsFriendWordsDemo", state])
        _ = openTab("tab.chapters")
        find("friends.card")?.tap()
        _ = find("friends.read.range")
        find("friends.people")?.tap()
        find("friends.mine.open")?.tap()
    }

    private func readTheirs(_ end: String) {
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", "whole", "-MomentsFriendEndDemo", end])
        _ = openTab("tab.chapters")
        find("friends.card")?.tap()
        _ = find("friends.read.back")
    }

    private func readMine(_ people: String) {
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", "asks", "-MomentsFriendReadDemo", "whole", "-MomentsFriendPeopleDemo", people])
        _ = openTab("tab.chapters")
        find("friends.card")?.tap()
        _ = find("friends.read.back")
    }

    private func openPeople(_ people: String) {
        readMine(people)
        find("friends.people")?.tap()
        _ = find("friends.people.person")
    }

    private func add(_ picks: String, in state: String) {
        read(state, more: ["-MomentsFriendAddDemo", picks])
        down(to: "friends.add", "")
        find("friends.add")?.tap()
    }

    private func write(_ button: String, _ words: String) {
        let entry: XCUIElement = app.descendants(matching: .any).matching(identifier: button).firstMatch
        for _ in 0 ..< 6 where !(entry.exists && entry.isHittable) { app.swipeUp(velocity: .slow) }
        guard entry.exists else { return }
        entry.tap()
        find("friends.write.field")?.typeText(words)
    }

    private func read(_ state: String, more: [String] = []) {
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", "list", "-MomentsFriendReadDemo", state] + more)
        _ = openTab("tab.chapters")
        find("friends.card")?.tap()
        _ = find("friends.read.back")
    }

    private func down(to identifier: String, _ words: String, _ orWords: String? = nil) {
        let predicate = words.isEmpty
            ? NSPredicate(format: "identifier == %@", identifier)
            : NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR label CONTAINS %@)", identifier, words, orWords ?? words)
        let element: XCUIElement = app.descendants(matching: .any).matching(predicate).firstMatch
        for _ in 0 ..< 14 where !(element.exists && element.isHittable) { app.swipeUp() }
    }

    private func chapters(_ state: String) {
        relaunch(scenario: "empty", more: ["-MomentsFriendDemo", state])
        _ = openTab("tab.chapters")
    }
}
