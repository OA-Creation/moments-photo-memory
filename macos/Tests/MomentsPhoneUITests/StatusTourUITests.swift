import XCTest

/// Release tour, the notices over every page (package U7).
final class StatusTourUITests: PhoneTourCase {
    func test07Status() {
        begin("07", "提示条", scenario: "offline")
        shot("01", "没有网络", when: "status.offline", else: "没网时没出提示条")
        relaunch(scenario: "syncing")
        shot("02", "正在同步", when: "status.syncing", else: "同步中没出提示条")
        relaunch(scenario: "updateNeeded")
        shot("03", "需要更新 App", when: "status.updateNeeded", else: "要更新时没出提示条")
        finish()
    }
}
