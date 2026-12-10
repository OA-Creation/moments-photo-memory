import XCTest

/// Release tour, the notices over every page (package U6).
final class StatusTourUITests: PhoneTourCase {
    func test07Status() {
        begin("07", "提示条", scenario: "offline", open: "memory/demo-memory-D0031-me")
        _ = find("writing.memory.opened")
        shot("01", "没有网络", when: "status.offline", else: "没网时没出提示条")
        relaunch(scenario: "syncing")
        if openTab("tab.chapters") {
            shot("02", "正在同步", when: "status.syncing", else: "同步中没出提示条")
        } else {
            missing("02", "正在同步", "底栏没有「篇章」")
        }
        relaunch(scenario: "updateNeeded")
        if openTab("tab.chapters") {
            shot("03", "需要更新 App", when: "status.updateNeeded", else: "要更新时没出提示条")
        } else {
            missing("03", "需要更新 App", "底栏没有「篇章」")
        }
        finish()
    }
}
