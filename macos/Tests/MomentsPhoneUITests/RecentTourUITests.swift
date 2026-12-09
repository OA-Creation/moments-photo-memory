import XCTest

/// Release tour, Recent (package U5): the first tab.
final class RecentTourUITests: PhoneTourCase {
    func test02Recent() {
        begin("02", "最近")
        if openTab("tab.recent") {
            shot("01", "最近（三个篇章）")
        } else {
            missing("01", "最近（三个篇章）", "底栏没有「最近」")
        }
        finish()
    }
}
