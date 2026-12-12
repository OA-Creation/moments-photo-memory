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
                app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap()
            } else {
                missing("04", "长按照片", "「时刻」里没有照片网格")
            }
        } else {
            missing("01", "时刻（全部照片）", "底栏没有「时刻」")
            missing("03", "时刻筛选面板", "底栏没有「时刻」")
            missing("04", "长按照片", "底栏没有「时刻」")
        }
        relaunch(scenario: "empty")
        if openTab("tab.moments") {
            shot("02", "时刻（空的）")
        } else {
            missing("02", "时刻（空的）", "底栏没有「时刻」")
        }
        finish()
    }
}
