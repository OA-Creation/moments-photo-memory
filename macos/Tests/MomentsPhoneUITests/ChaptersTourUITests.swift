import XCTest

/// Release tour, Chapters (package U1): the list of chapters, the filter
/// sheet and its pushed Place page, the long-press menu on a card, and the
/// empty state.
final class ChaptersTourUITests: PhoneTourCase {
    func test03Chapters() {
        begin("03", "篇章", more: ["-MomentsCoupleRituals", "NO"])
        if openTab("tab.chapters") {
            shot("01", "篇章（三个篇章）", when: "chapters.card", else: "「篇章」里没有篇章卡")
            if let footprintsBar = find("chapters.footprints.bar", timeout: 5) {
                footprintsBar.tap()
                shot("06", "足迹世界地图", when: "footprints.map.screen", else: "点足迹条后没有打开全屏世界地图")
                if let closeMap = find("footprints.map.close", timeout: 5) {
                    closeMap.tap()
                }
            } else {
                missing("06", "足迹世界地图", "「篇章」顶部没有足迹条")
            }
            if let filterButton = find("chapters.filter.open") {
                filterButton.tap()
                shot("03", "筛选面板", when: "chapters.filter.sheet", else: "点「筛选」后没有弹出筛选面板")
                if let placeRow = find("chapters.filter.place", timeout: 5) {
                    placeRow.tap()
                    shot("05", "筛选面板推入的地点页", when: "chapters.filter.choice.all", else: "点「地点」后没有推入地点页")
                    app.navigationBars.buttons.firstMatch.tap()
                } else {
                    missing("05", "筛选面板推入的地点页", "筛选面板里没有「地点」一行")
                }
                if let closeButton = find("chapters.filter.close", timeout: 5) {
                    closeButton.tap()
                }
            } else {
                missing("03", "筛选面板", "「篇章」右上角没有筛选按钮")
                missing("05", "筛选面板推入的地点页", "「篇章」右上角没有筛选按钮")
            }
            if let card = find("chapters.card", timeout: 5) {
                card.press(forDuration: 1.2)
                shot("04", "长按篇章卡片", when: "chapters.card.preview", else: "长按篇章卡片后没有浮起预览和菜单")
                app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap()
            } else {
                missing("04", "长按篇章卡片", "「篇章」里没有篇章卡")
            }
        } else {
            missing("01", "篇章（三个篇章）", "底栏没有「篇章」")
            missing("03", "筛选面板", "底栏没有「篇章」")
            missing("04", "长按篇章卡片", "底栏没有「篇章」")
            missing("05", "筛选面板推入的地点页", "底栏没有「篇章」")
            missing("06", "足迹世界地图", "底栏没有「篇章」")
        }
        relaunch(scenario: "empty")
        if openTab("tab.chapters") {
            shot("02", "篇章（空的）")
        } else {
            missing("02", "篇章（空的）", "底栏没有「篇章」")
        }
        if app.state != .notRunning { app.terminate() }
        launch(language: language, more: ["-MomentsCoupleRituals", "YES", "-MomentsPhoneUITestFootprintsSamples", "-MomentsPhoneUITestWishlistSamples"])
        if openTab("tab.chapters"), let footprintsBar = find("chapters.footprints.bar", timeout: 5) {
            footprintsBar.tap()
            if let wishlistButton = find("footprints.map.wishlist", timeout: 5) {
                wishlistButton.tap()
                shot("07", "想去的地方半屏清单", when: "footprints.wishlist.sheet", else: "点想去按钮后没有弹半屏心愿单")
                if let addButton = find("footprints.wishlist.add", timeout: 5) {
                    addButton.tap()
                    shot("08", "添加一个想去的地方", when: "footprints.wishlist.add.page", else: "点加号后没有打开添加心愿页")
                } else {
                    missing("08", "添加一个想去的地方", "心愿单里没有添加按钮")
                }
            } else {
                missing("07", "想去的地方半屏清单", "足迹地图顶部没有想去按钮")
                missing("08", "添加一个想去的地方", "足迹地图顶部没有想去按钮")
            }
        } else {
            missing("07", "想去的地方半屏清单", "未能打开足迹地图")
            missing("08", "添加一个想去的地方", "未能打开足迹地图")
        }
        if app.state != .notRunning { app.terminate() }
        launch(language: language, more: ["-MomentsCoupleRituals", "NO", "-MomentsUITestRecapHintDate", "2000-12-15", "-MomentsPhoneUITestRecapSamples"])
        if openTab("tab.chapters"), let switcher = find("chapters.modePicker", timeout: 5), switcher.buttons.count >= 2 {
            switcher.buttons.element(boundBy: 1).tap()
            shot("09", "篇章 · 年度回顾与三组自动专题", when: "recap.page", else: "切到「回顾」后没有显示年度回顾页")
            if let bothFav = find("recap.smart.bothFavorited", timeout: 5) {
                bothFav.tap()
                shot("10", "自动专题 · 两人都收藏", when: "recap.smart.page", else: "点「两人都收藏」后没有打开专题页")
            } else {
                missing("10", "自动专题 · 两人都收藏", "年度回顾页没有「两人都收藏」卡片")
            }
        } else {
            missing("09", "篇章 · 年度回顾与三组自动专题", "「篇章」顶部没有「书架 | 回顾」切换")
            missing("10", "自动专题 · 两人都收藏", "「篇章」顶部没有「书架 | 回顾」切换")
        }
        if app.state != .notRunning { app.terminate() }
        launch(
            language: language,
            more: [
                "-MomentsCoupleRituals", "NO",
                "-MomentsPhoneUITestPartnerAlias",
                "-MomentsPhoneUITestPartnerAliasOwnerName", "小林",
                "-MomentsPhoneUITestPartnerAliasSeed", "journeyC", "和阿川的第一次秋游",
            ]
        )
        if openTab("tab.chapters"), let card = find("chapters.card", timeout: 5) {
            card.press(forDuration: 1.2)
            let menuLabel = language.hasPrefix("zh") ? "只给自己改名…" : "Rename for me…"
            let renameForMe = app.buttons[menuLabel].firstMatch.waitForExistence(timeout: 5)
                ? app.buttons[menuLabel].firstMatch
                : app.buttons.matching(identifier: "chapters.card.menu.renameForMe").firstMatch
            if renameForMe.exists {
                renameForMe.tap()
                shot("11", "对方只给自己改名面板与备注名卡片", when: "chapter.alias.sheet", else: "点「只给自己改名…」后没有弹出改名面板")
                if let closeBtn = find("chapter.alias.close", timeout: 3) { closeBtn.tap() }
            } else {
                missing("11", "对方只给自己改名面板与备注名卡片", "对方长按收到的共享篇章没有看到「只给自己改名…」")
            }
        } else {
            missing("11", "对方只给自己改名面板与备注名卡片", "对方模式下未能打开篇章列表")
        }
        finish()
    }
}
