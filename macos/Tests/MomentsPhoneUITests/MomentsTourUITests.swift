import XCTest

/// Release tour, Moments (stage 3 · tab 3): the 3-column photo grid grouped by
/// chapter, the filter sheet, the long-press menu on a photo, and the empty
/// state.
final class MomentsTourUITests: PhoneTourCase {
    func test09Moments() {
        begin("09", "时刻")
        if openTab("tab.moments") {
            shot("01", "时刻（全部照片）", when: "moments.photo", else: "「时刻」里没有照片网格")
            if let filterButton = find("moments.filter.open") {
                filterButton.tap()
                shot("03", "时刻筛选面板", when: "chapters.filter.sheet", else: "点「筛选」后没有弹出筛选面板")
                if let closeButton = find("chapters.filter.close", timeout: 5) {
                    closeButton.tap()
                }
            } else {
                missing("03", "时刻筛选面板", "「时刻」右上角没有筛选按钮")
            }
            if let photo = find("moments.photo", timeout: 5) {
                photo.press(forDuration: 1.2)
                shot("04", "长按照片", when: "moments.photo.favorite", else: "长按照片后没有浮起预览和菜单")
                closePhotoMenu()
            } else {
                missing("04", "长按照片", "「时刻」里没有照片网格")
            }
            if let selectButton = find("moments.select.enter", timeout: 5) {
                selectButton.tap()
                if let first = find("moments.photo", timeout: 5) {
                    first.tap()
                }
                shot("05", "时刻选择模式", when: "moments.select.bar", else: "点「选择」后没有进入多选批量操作栏")
                if let doneButton = find("moments.select.done", timeout: 5) {
                    doneButton.tap()
                }
            } else {
                missing("05", "时刻选择模式", "「时刻」右上角没有「选择」按钮")
            }
            if let switcher = find("moments.browseMode", timeout: 5) {
                let segments = switcher.buttons
                if segments.count >= 2 {
                    segments.element(boundBy: 1).tap()
                    shot("06", "时刻月历", when: "moments.calendar.month.grid", else: "切到「月历」后没有显示月历网格")
                    if let yearOpen = find("moments.calendar.year.open", timeout: 5) {
                        yearOpen.tap()
                        shot("07", "四季时光", when: "moments.calendar.year.title", else: "点「四季时光」后没有显示年览")
                        if let backButton = find("moments.calendar.year.back", timeout: 5) {
                            backButton.tap()
                        }
                    } else {
                        missing("07", "四季时光", "月历页没有「四季时光」按钮")
                    }
                    if let switchBack = find("moments.browseMode", timeout: 5), switchBack.buttons.count >= 2 {
                        switchBack.buttons.element(boundBy: 0).tap()
                    }
                } else {
                    missing("06", "时刻月历", "「网格 | 月历」切换分段不完整")
                    missing("07", "四季时光", "「网格 | 月历」切换分段不完整")
                }
            } else {
                missing("06", "时刻月历", "「时刻」页没有「网格 | 月历」切换")
                missing("07", "四季时光", "「时刻」页没有「网格 | 月历」切换")
            }
        } else {
            missing("01", "时刻（全部照片）", "底栏没有「时刻」")
            missing("03", "时刻筛选面板", "底栏没有「时刻」")
            missing("04", "长按照片", "底栏没有「时刻」")
            missing("05", "时刻选择模式", "底栏没有「时刻」")
            missing("06", "时刻月历", "底栏没有「时刻」")
            missing("07", "四季时光", "底栏没有「时刻」")
        }
        relaunch(scenario: "empty")
        if openTab("tab.moments") {
            shot("02", "时刻（空的）")
        } else {
            missing("02", "时刻（空的）", "底栏没有「时刻」")
        }
        finish()
    }

    /// Closes the long-press menu by tapping the dimmed backdrop. On recent
    /// iPhones a tap at the very top lands in the status bar and leaves the
    /// menu open, which made every later stop miss (Select had no hit point
    /// and the next tap opened a photo), so tap the empty strip between the
    /// account button and the Select/Filter capsule, and check it closed.
    private func closePhotoMenu() {
        let window: XCUIElement = app.windows.firstMatch
        let favorite: XCUIElement = app.descendants(matching: .any).matching(identifier: "moments.photo.favorite").firstMatch
        for dy in [0.15, 0.06] {
            guard favorite.exists else { return }
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy)).tap()
            if favorite.waitForNonExistence(timeout: 3) { return }
        }
    }
}
