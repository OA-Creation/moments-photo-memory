import XCTest

/// Release tour, Recent (package U5): the first tab in stage 1 (mock-ups A2
/// and N1), with shared chapters and empty.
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
        finish()
    }
}
