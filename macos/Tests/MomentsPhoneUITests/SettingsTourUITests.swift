import XCTest

/// Release tour, Settings (packages U7 and S5): the sheet from the toolbar,
/// its Send Diagnostics preview sheet, and its AI Model setup sheet.
final class SettingsTourUITests: PhoneTourCase {
    func test08Settings() {
        begin("08", "设置")
        if let button = find("settings.open") {
            button.tap()
            shot("01", "设置", when: "settings", else: "点设置按钮没打开设置")
            if let diagnostics = scrollToFind("settings.sendDiagnostics", swipeUp: true) {
                diagnostics.tap()
                shot("02", "发送诊断", when: "diagnostics.send-sheet", else: "点发送诊断没打开预览页")
                app.navigationBars.firstMatch.buttons.firstMatch.tap()
            } else {
                missing("02", "发送诊断", "设置里没有发送诊断按钮")
            }
            if let privacy = scrollToFind("settings.privacy", swipeUp: true) {
                privacy.tap()
                shot("12", "隐私说明", when: "privacy.page", else: "点隐私说明没打开那一页")
                app.navigationBars.firstMatch.buttons.firstMatch.tap()
            } else {
                missing("12", "隐私说明", "设置里没有隐私说明")
            }
            if let aiModel = scrollToFind("settings.ai-model", swipeUp: false) {
                aiModel.tap()
                shot("03", "AI 模型", when: "settings.ai-model-sheet", else: "点模型行没打开 AI 模型页")
                app.navigationBars.firstMatch.buttons.firstMatch.tap()
            } else {
                missing("03", "AI 模型", "设置里没有 AI 模型入口")
            }
            find("settings.close", timeout: 5)?.tap()
        } else {
            missing("01", "设置", "工具栏没有设置按钮")
            missing("02", "发送诊断", "工具栏没有设置按钮")
            missing("03", "AI 模型", "工具栏没有设置按钮")
            missing("12", "隐私说明", "工具栏没有设置按钮")
        }

        // S6-iOS: People auto-send bindings table (partner/other groups + local-only note).
        if app.state != .notRunning { app.terminate() }
        launch(scenario: nil, open: nil, language: language, more: ["-MomentsDailyCircles", "YES", "-MomentsPhoneUITestPersonBindings"])
        if let button = find("settings.open") {
            button.tap()
            if let bindings = scrollToFind("settings.personBindings", swipeUp: true) {
                bindings.tap()
                shot("04", "人物自动发给谁", when: "settings.personBindings.page", else: "点人物自动发给谁没打开绑定设置页")
            } else {
                missing("04", "人物自动发给谁", "设置里没有人物自动发给谁入口")
            }
        } else {
            missing("04", "人物自动发给谁", "工具栏没有设置按钮")
        }

        // PS-4 & PS-5: Sharing management subpages (08-05 not-shared, 08-06 invited, 08-07 owner, 08-08 partner, 08-09 picker).
        openSharingManageInTour(mode: "notSharedOwnChapters") {
            find("sharing.not-shared.chapter.journeyC", timeout: 5)?.tap()
            find("sharing.not-shared.chapter.journeyB", timeout: 5)?.tap()
            shot("05", "共享 · 未共享发起", when: "settings.sharing.page", else: "点结伴的人没打开未共享发起页")
        } onMissing: {
            missing("05", "共享 · 未共享发起", $0)
        }
        openSharingManageInTour(mode: "invitedWaiting") {
            shot("06", "共享 · 等待接受", when: "settings.sharing.page", else: "点结伴的人没打开共享管理页")
        } onMissing: {
            missing("06", "共享 · 等待接受", $0)
        }
        openSharingManageInTour(mode: "ownerSharing") {
            shot("07", "共享 · 拥有者", when: "settings.sharing.page", else: "点结伴的人没打开共享管理页")
        } onMissing: {
            missing("07", "共享 · 拥有者", $0)
        }
        openSharingManageInTour(mode: "partnerOfflineUnsent") {
            shot("08", "共享 · 对方", when: "settings.sharing.page", else: "点结伴的人没打开共享管理页")
        } onMissing: {
            missing("08", "共享 · 对方", $0)
        }
        openSharingManageInTour(mode: "ownerPartialSharing") {
            if let add = find("sharing.chapters.add", timeout: 5) {
                add.tap()
                shot("09", "共享 · 选择结伴的篇章", when: "sharing.picker.sheet", else: "点添加篇章没打开多选面板")
                find("sharing.picker.close", timeout: 5)?.tap()
            } else {
                missing("09", "共享 · 选择结伴的篇章", "共享管理页没有添加篇章按钮")
            }
        } onMissing: {
            missing("09", "共享 · 选择结伴的篇章", $0)
        }
        openSharingManageInTour(mode: "invitationCard") {
            shot("10", "共享 · 邀请卡片", when: "sharing.card.send", else: "没打开邀请卡片")
            find("sharing.card.style.receipt")?.tap()
            let chosen: Bool = find("sharing.card.style.receipt")?.isSelected == true
            if chosen { shot("11", "共享 · 换一张邀请卡片") } else { missing("11", "共享 · 换一张邀请卡片", "点小票那张没有选中") }
        } onMissing: {
            missing("10", "共享 · 邀请卡片", $0)
            missing("11", "共享 · 换一张邀请卡片", $0)
        }
        finish()
    }

    private func openSharingManageInTour(mode: String, onOpen: () -> Void, onMissing: (String) -> Void) {
        relaunch(more: ["-MomentsPhoneSharingDemo", mode])
        guard let button = find("settings.open") else {
            onMissing("工具栏没有设置按钮")
            return
        }
        button.tap()
        guard let partner = find("settings.partner") else {
            onMissing("设置里没有结伴的人入口")
            return
        }
        partner.tap()
        onOpen()
    }

    private func scrollToFind(_ identifier: String, swipeUp: Bool) -> XCUIElement? {
        if let found = find(identifier, timeout: 1.5), found.isHittable {
            return found
        }
        let list: XCUIElement = app.collectionViews["settings"].firstMatch
        let scrollTarget: XCUIElement = list.exists ? list : app
        for _ in 0..<5 {
            if swipeUp { scrollTarget.swipeUp() } else { scrollTarget.swipeDown() }
            if let found = find(identifier, timeout: 1.0), found.isHittable {
                return found
            }
        }
        return find(identifier, timeout: 1.0)
    }
}
