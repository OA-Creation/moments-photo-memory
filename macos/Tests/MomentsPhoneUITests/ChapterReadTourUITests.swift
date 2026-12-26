import XCTest

/// Release tour, reading a chapter (package U2): cover header, scrolled
/// reading state with collapsed title and replies, the in-chapter filter
/// sheet, and the long-press menu on a photo.
final class ChapterReadTourUITests: PhoneTourCase {
    func test04ChapterRead() {
        begin("04", "读篇章", open: "chapter/journeyB")
        shot("01", "打开一个篇章", when: "chapter.cover", else: "打开篇章后没有封面")

        if let expandRoute = find("chapter.route.expand", timeout: 5) {
            expandRoute.tap()
            shot("05", "篇章小路线大图", when: "chapter.route.map", else: "点展开地图后没有打开篇章路线大图")
            if let closeMap = find("chapter.route.map.close", timeout: 5) {
                closeMap.tap()
                settle(0.4)
            }
        } else {
            missing("05", "篇章小路线大图", "篇章页封面下没有小路线卡展开按钮")
        }

        let scrollView: XCUIElement = app.scrollViews.firstMatch
        _ = scrollToHittable("chapter.comment", in: scrollView, requiring: "chapter.bar.title")
        shot("02", "往下读篇章", when: "chapter.bar.title", else: "往下滑后顶栏没有收起篇章标题")

        if let filterButton = find("chapter.filter", timeout: 5) {
            filterButton.tap()
            shot("03", "篇章筛选", when: "chapter.filterSheet", else: "点筛选后没有弹出筛选面板")
            if let closeButton = find("chapter.filter.close", timeout: 5) {
                closeButton.tap()
            }
        } else {
            missing("03", "篇章筛选", "篇章页顶栏没有筛选按钮")
        }

        if let photo = scrollToHittable("chapter.photo", in: scrollView) {
            photo.press(forDuration: 1.2)
            shot("04", "长按照片", when: "chapter.photo.favorite", else: "长按照片后没有浮起预览和菜单")
            let favoriteMenuItem = app.descendants(matching: .any).matching(identifier: "chapter.photo.favorite").firstMatch
            if favoriteMenuItem.exists {
                app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.16)).tap()
                if !favoriteMenuItem.waitForNonExistence(timeout: 3) {
                    app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92)).tap()
                    _ = favoriteMenuItem.waitForNonExistence(timeout: 3)
                }
            }
        } else {
            missing("04", "长按照片", "篇章里没有照片")
        }

        if let slideshowButton = find("chapter.slideshow", timeout: 5) {
            slideshowButton.tap()
            shot("06", "篇章回忆放映", when: "slideshow.root", else: "点放映后没有打开篇章放映")
            if let closeButton = find("slideshow.close", timeout: 5) {
                closeButton.tap()
            }
        } else {
            missing("06", "篇章回忆放映", "篇章封面右上没有放映按钮")
        }

        // Batch 5 CA3: five memory stamps, partner stamp badge, and blind-box veil in Chapter Read.
        relaunch(open: "chapter/journeyC", more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestBlindBoxSeed", "-MomentsUITestCoupleStamps"])
        _ = scrollToHittable("memory.blindbox.opened.D0029", in: app.scrollViews.firstMatch)
        shot("07", "篇章阅读心意小印与已一起拆开", when: "memory.blindbox.opened.D0029", else: "篇章阅读页没看到已一起拆开与心意小印")

        // V14-7b: compact voice memory playback strips inside Chapter Read.
        relaunch(open: "chapter/journeyC", more: ["-MomentsVoiceMemories", "YES", "-MomentsUITestVoiceSeed"])
        let voiceScroll: XCUIElement = app.scrollViews.firstMatch
        if voiceScroll.waitForExistence(timeout: 5) {
            for _ in 0..<6 {
                if let strip = find("voice.strip.demo-voice-D0029-me.play", timeout: 0.8), strip.isHittable { break }
                voiceScroll.swipeUp()
                settle(0.3)
            }
        }
        shot("08", "篇章阅读紧凑语音波形条", when: "voice.strip.demo-voice-D0029-me.play", else: "篇章阅读页没看到紧凑语音波形条")
        // PS-6: Partner reading a received shared chapter with private alias & ⋯ menu "Rename for me…".
        relaunch(
            open: "chapter/journeyB",
            more: [
                "-MomentsCoupleRituals", "NO",
                "-MomentsDailyCircles", "NO",
                "-MomentsPhoneUITestPartnerAlias",
                "-moments.people.partnerName", "小林",
                "-MomentsPhoneUITestPartnerAliasSeed", "journeyB", "和阿川的第一次秋游",
            ]
        )
        if let moreBtn = find("chapter.more", timeout: 5) {
            moreBtn.tap()
            let menuLabel = language.hasPrefix("zh") ? "只给自己改名…" : "Rename for me…"
            if app.buttons[menuLabel].firstMatch.waitForExistence(timeout: 5)
                || app.buttons.matching(identifier: "chapter.more.renameForMe").firstMatch.exists {
                shot("09", "对方阅读页备注名与只给自己改名菜单")
            } else {
                missing("09", "对方阅读页备注名与只给自己改名菜单", "对方阅读页 ⋯ 菜单里没有「只给自己改名…」")
            }
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.16)).tap()
        } else {
            missing("09", "对方阅读页备注名与只给自己改名菜单", "对方阅读页顶栏没有更多菜单按钮")
        }

        tourOwnMusic()
        finish()
    }

    /// The slideshow's own music: menu, list, removal, a song that cannot come in.
    private func tourOwnMusic() {
        relaunch(open: "chapter/journeyB", more: ["-MomentsUITestSlideshowSongs", "-MomentsUITestSlideshowMusicFails"])
        find("chapter.slideshow", timeout: 5)?.tap()
        find("slideshow.playPause", timeout: 5)?.tap()
        guard let music = find("slideshow.music", timeout: 5) else {
            for (id, title) in [("10", "音乐菜单"), ("11", "我的音乐"), ("12", "移除前确认"), ("13", "这首歌没能导入"), ("14", "正在导入")] {
                missing(id, "放映：\(title)", "没有打开放映")
            }
            return
        }
        settle(0.4)
        music.tap()
        if let manage = menuItem(["Manage My Music…", "管理我的音乐…", "Meine Musik verwalten …"]) {
            shot("10", "放映：音乐菜单")
            manage.tap()
        } else {
            missing("10", "放映：音乐菜单", "点音乐没有出菜单")
        }
        shot("11", "放映：我的音乐", when: "slideshow.songs.menu", else: "没有打开「我的音乐」")
        find("slideshow.songs.menu", timeout: 3)?.tap()
        if let remove = menuItem(["Remove", "移除", "Entfernen"]) {
            remove.tap()
            let cancel: XCUIElement = app.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "取消", "Abbrechen"])).firstMatch
            if cancel.waitForExistence(timeout: timeout) {
                shot("12", "放映：移除前确认")
                cancel.tap()
            } else {
                missing("12", "放映：移除前确认", "确认里没有「取消」")
            }
        } else {
            missing("12", "放映：移除前确认", "「···」里没有「移除」")
        }
        find("slideshow.songs.done", timeout: 5)?.tap()
        settle(0.8)
        music.tap()
        if let item = menuItem(["Import Music…", "导入音乐…", "Musik importieren …"]) {
            item.tap()
            settle(0.8)
            shot("14", "放映：正在导入")
            if app.alerts.firstMatch.waitForExistence(timeout: 10) {
                shot("13", "放映：这首歌没能导入")
            } else {
                missing("13", "放映：这首歌没能导入", "没有出提示")
            }
        } else {
            missing("13", "放映：这首歌没能导入", "菜单里没有「导入音乐」")
            missing("14", "放映：正在导入", "菜单里没有「导入音乐」")
        }
    }

    /// An item of the open menu by its words in the tour's languages, as
    /// `ChapterSlideshowUITests` finds them.
    private func menuItem(_ titles: [String]) -> XCUIElement? {
        let item: XCUIElement = app.buttons.matching(NSPredicate(format: "label IN %@", titles)).firstMatch
        return item.waitForExistence(timeout: timeout) ? item : nil
    }

    /// Scrolls `scrollView` until an element with `identifier` exists, is hittable,
    /// and its center is clear of the floating top and bottom bars.
    private func scrollToHittable(
        _ identifier: String,
        in scrollView: XCUIElement,
        maxSwipes: Int = 8,
        requiring requiredIdentifier: String? = nil
    ) -> XCUIElement? {
        func readyMatch() -> XCUIElement? {
            if let requiredIdentifier, find(requiredIdentifier, timeout: 0.5) == nil {
                return nil
            }
            let windowFrame: CGRect = app.windows.firstMatch.frame
            let safeBounds: CGRect = windowFrame.insetBy(dx: 0, dy: 120)
            let matches: [XCUIElement] = app.descendants(matching: .any)
                .matching(identifier: identifier)
                .allElementsBoundByIndex
            let hittable: [XCUIElement] = matches.filter { element in
                guard element.exists, element.isHittable else { return false }
                let center = CGPoint(x: element.frame.midX, y: element.frame.midY)
                return safeBounds.contains(center)
            }
            return hittable.min { lhs, rhs in
                abs(lhs.frame.midY - windowFrame.midY) < abs(rhs.frame.midY - windowFrame.midY)
            }
        }

        if let ready = readyMatch() {
            return ready
        }
        guard scrollView.waitForExistence(timeout: 5) else {
            return find(identifier, timeout: 5)
        }
        for _ in 0..<maxSwipes {
            scrollView.swipeUp()
            settle(0.3)
            if let ready = readyMatch() {
                return ready
            }
        }
        for _ in 0..<maxSwipes {
            scrollView.swipeDown()
            settle(0.3)
            if let ready = readyMatch() {
                return ready
            }
        }
        return nil
    }
}
