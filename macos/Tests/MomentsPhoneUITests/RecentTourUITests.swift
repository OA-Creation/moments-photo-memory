import XCTest

/// Release tour, Recent (U5 + stage 2 R1): the first tab across stage 1
/// (mock-ups A2, N1) and stage 2 (mock-ups A1, B4, C4, C5).
final class RecentTourUITests: PhoneTourCase {
    func test02Recent() {
        begin("02", "最近")
        if openTab("tab.recent") {
            shot("01", "最近（三个篇章）", when: "recent.whatsNew.card", else: "「最近」里没有出「新动态」卡片")
        } else {
            missing("01", "最近（三个篇章）", "底栏没有「最近」")
        }
        relaunch(scenario: "empty")
        if openTab("tab.recent") {
            shot("02", "最近（空的）", when: "recent.empty", else: "空资料库时「最近」没出空状态")
        } else {
            missing("02", "最近（空的）", "底栏没有「最近」")
        }

        // Stage 2: collapsed people filter + day-grouped phone photos (A1) & Write about this day (B4).
        relaunchWithArgs(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "authorized"])
        if openTab("tab.recent") {
            shot("03", "最近（按天照片与人物）", when: "recent.days.list", else: "阶段 2「最近」没有按天展示照片")
            if let filterButton = find("recent.people.filter.open") {
                filterButton.tap()
                shot("18", "最近（人物筛选面板）", when: "recent.people.filter.sheet", else: "点「筛选」没打开人物筛选面板")
                if let close = find("recent.people.filter.close", timeout: 3) {
                    close.tap()
                }
            } else {
                missing("18", "最近（人物筛选面板）", "有可见人物时顶部缺少「筛选」按钮")
            }
            if let writeDay = find("recent.day.writeButton") {
                writeDay.tap()
                shot("04", "最近（写下这一天）", when: "recent.writeDay.editor", else: "点「写下这一天…」没打开编辑面板")
                if let close = find("recent.writeDay.close", timeout: 3) {
                    close.tap()
                }
            } else {
                missing("04", "最近（写下这一天）", "按天卡片下方缺少「写下这一天…」入口")
            }
        } else {
            missing("03", "最近（按天照片与人物）", "底栏没有「最近」")
            missing("04", "最近（写下这一天）", "底栏没有「最近」")
        }

        // Stage 2: limited Photos access notice (C4).
        relaunchWithArgs(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "limited", "-MomentsPhoneLimitedCount", "4"])
        if openTab("tab.recent") {
            shot("05", "最近（照片权限只选了部分）", when: "recent.photos.limited", else: "限权状态没有出现顶部提示卡")
        } else {
            missing("05", "最近（照片权限只选了部分）", "底栏没有「最近」")
        }

        // Stage 2: denied Photos access guidance (C5).
        relaunchWithArgs(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "denied"])
        if openTab("tab.recent") {
            shot("06", "最近（照片权限被拒）", when: "recent.photos.denied", else: "权限被拒状态没有出现引导卡片")
        } else {
            missing("06", "最近（照片权限被拒）", "底栏没有「最近」")
        }

        // Stage 2: soft-prompt Photos guidance before system prompt (#13).
        relaunchWithArgs(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "notDetermined"])
        if openTab("tab.recent") {
            shot("07", "最近（照片权限软提示）", when: "recent.photos.softPrompt", else: "照片权限未询问状态没有出现软提示卡")
        } else {
            missing("07", "最近（照片权限软提示）", "底栏没有「最近」")
        }

        // Daily shares preview card + DailyFeedPage with circle filter and translation (S5b).
        relaunchWithArgs(
            scenario: "threeChapters",
            more: ["-MomentsDailyCircles", "YES", "-MomentsDailyFeedDemo", "YES", "-MomentsPhoneUITestTranslation"]
        )
        if openTab("tab.recent"), let openAll = find("recent.daily.all") {
            openAll.tap()
            shot("08", "日常（圈子筛选与译文）", when: "daily.feed.list", else: "点「全部 ›」没推入日常流页面")
            if let coupleChip = find("daily.filter.couple", timeout: 3) {
                coupleChip.tap()
            }
            for _ in 0..<5 {
                if let btn = find("daily.card.promote.demo-daily-own-1", timeout: 1), btn.isHittable {
                    btn.tap()
                    break
                }
                app.swipeUp()
            }
            shot("09", "日常（收进篇章）", when: "daily.promote.sheet", else: "点「＋ 收进篇章」没打开收进篇章面板")
            if let close = find("daily.promote.close", timeout: 3) {
                close.tap()
            }
        } else {
            missing("08", "日常（圈子筛选与译文）", "「最近」顶部缺少日常分享预览卡的「全部 ›」入口")
            missing("09", "日常（收进篇章）", "「最近」顶部缺少日常分享预览卡的「全部 ›」入口")
        }

        // S6-iOS: long-press bind menu on Recent people avatars.
        relaunchWithArgs(scenario: "threeChapters", more: ["-MomentsDailyCircles", "YES", "-MomentsPhoneUITestPersonBindings"])
        if openTab("tab.recent"), let filterButton = find("recent.people.filter.open", timeout: 8) {
            filterButton.tap()
            if let avatar = find("recent.people.avatar.demo-person-alex", timeout: 8) {
                avatar.press(forDuration: 1.2)
                if app.buttons["Friends"].firstMatch.waitForExistence(timeout: timeout) {
                    shot("10", "最近（长按人物绑定菜单）")
                    app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92)).tap()
                } else {
                    missing("10", "最近（长按人物绑定菜单）", "长按人物头像没弹出绑定菜单")
                }
            } else {
                missing("10", "最近（长按人物绑定菜单）", "打开「筛选」后人物面板里没有 Alex")
            }
        } else {
            missing("10", "最近（长按人物绑定菜单）", "「最近」顶部缺少「筛选」按钮")
        }

        // Couple rituals: days-together capsule, Important Days, Time Capsule open & seal (CA2).
        relaunchWithArgs(
            scenario: "threeChapters",
            more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestCoupleRitualsSeed"]
        )
        if openTab("tab.recent") {
            shot("11", "最近（天数一行与到期胶囊）", when: "recent.daysTogether", else: "「最近」大标题下缺少在一起天数一行胶囊")
            if let daysCapsule = find("recent.daysTogether", timeout: 4) {
                daysCapsule.tap()
                shot("12", "最近（重要日子）", when: "milestones.sheet", else: "点天数胶囊没打开重要日子面板")
                if let done = find("milestones.done", timeout: 3) {
                    done.tap()
                }
            } else {
                missing("12", "最近（重要日子）", "缺少在一起天数胶囊入口")
            }
            if let openDue = find("recent.todayCapsule.open", timeout: 4) {
                openDue.tap()
                shot("13", "最近（拆封时光胶囊）", when: "capsule.read.sheet", else: "点到期时光胶囊没打开暖纸读信页")
                if let done = find("capsule.read.done", timeout: 3) {
                    done.tap()
                }
            } else {
                missing("13", "最近（拆封时光胶囊）", "「最近」今天卡缺少到期时光胶囊「拆封」按钮")
            }
            if let more = find("recent.more", timeout: 4) {
                more.tap()
                shot("20", "最近（⋯ 菜单）", when: "recent.more.capsules", else: "点「⋯」没弹出菜单")
                find("recent.more.capsules", timeout: 3)?.tap()
                shot("19", "最近（时光胶囊列表）", when: "capsules.list.sheet", else: "菜单里点「时光胶囊」没打开列表")
            } else {
                missing("19", "最近（时光胶囊列表）", "「最近」右上角缺少「⋯」按钮")
                missing("20", "最近（⋯ 菜单）", "「最近」右上角缺少「⋯」按钮")
            }
            find("recent.capsule.retract.seed-sealed", timeout: 4)?.tap()
            shot("14", "最近（封进时光胶囊）", when: "capsule.seal.sheet", else: "点 24 小时撤回修改没打开时光胶囊封存面板")
            find("capsule.seal.chapter", timeout: 3)?.tap()
            shot("21", "最近（选关于哪个篇章）", when: "capsule.chapter.page", else: "点「关于哪个篇章」没打开选择页")
            find("capsule.chapter.option.journeyB", timeout: 3)?.tap()
            shot("22", "最近（写信时选了篇章）", when: "capsule.seal.chapter", else: "选完篇章没回到写信页")
            if let close = find("capsule.seal.close", timeout: 3) {
                close.tap()
            }
            find("capsules.list.close", timeout: 3)?.tap()
        } else {
            missing("11", "最近（天数一行与到期胶囊）", "底栏没有「最近」")
            missing("12", "最近（重要日子）", "底栏没有「最近」")
            missing("13", "最近（拆封时光胶囊）", "底栏没有「最近」")
            missing("14", "最近（封进时光胶囊）", "底栏没有「最近」")
            missing("19", "最近（时光胶囊列表）", "底栏没有「最近」")
            missing("20", "最近（⋯ 菜单）", "底栏没有「最近」")
            missing("21", "最近（选关于哪个篇章）", "底栏没有「最近」")
            missing("22", "最近（写信时选了篇章）", "底栏没有「最近」")
        }

        // V14-7b: Recent partner voice memory row with waveform chip + duration + transcript preview.
        relaunchWithArgs(
            scenario: "threeChapters",
            more: ["-MomentsVoiceMemories", "YES", "-MomentsUITestVoiceSeed"]
        )
        if openTab("tab.recent") {
            shot("15", "最近（对方语音动态行）", when: "recent.update.voiceChip", else: "「最近」新动态卡没看到对方语音波形徽标")
        } else {
            missing("15", "最近（对方语音动态行）", "底栏没有「最近」")
        }

        // Held Share Extension photos and their native discard confirmation.
        relaunchWithArgs(scenario: "empty", more: ["-MomentsPhoneHeldShareInboxUITest"])
        if openTab("tab.recent"), let discard = find("recent.heldShare.discard") {
            shot("16", "最近（未导入照片）", when: "recent.heldShare.banner", else: "未导入照片提示没有出现")
            discard.tap()
            if app.sheets.buttons["丢弃"].waitForExistence(timeout: timeout) {
                shot("17", "最近 · 未导入照片 · 丢弃确认")
                app.swipeDown()
                XCTAssertTrue(app.sheets.buttons["丢弃"].waitForNonExistence(timeout: timeout), "swiping down should cancel the native confirmation")
            } else {
                missing("17", "最近 · 未导入照片 · 丢弃确认", "点丢弃后没有出现系统确认")
            }
        } else {
            missing("16", "最近（未导入照片）", "底栏没有最近或未导入照片提示没有出现")
            missing("17", "最近 · 未导入照片 · 丢弃确认", "没有打开丢弃确认")
        }
        finish()
    }

    private func relaunchWithArgs(scenario: String? = nil, more: [String] = []) {
        if app.state != .notRunning { app.terminate() }
        launch(scenario: scenario, open: nil, language: language, more: more)
    }
}
