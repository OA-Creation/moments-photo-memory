import XCTest

/// Release tour, Welcome (package U6): the first screens before the
/// chapters show, by how iCloud and sharing stand.
final class WelcomeTourUITests: PhoneTourCase {
    func test01Welcome() {
        begin("01", "欢迎", scenario: "signedOut")
        if find("welcome.signIn") != nil {
            // Let the 1-second paper plane intro settle before shooting.
            settle(0.6)
            shot("01", "没登录 iCloud")
        } else {
            missing("01", "没登录 iCloud", "没登录 iCloud 时没出欢迎页")
        }
        // Both show on the Chapters tab.
        relaunch(scenario: "notShared")
        if openTab("tab.chapters") {
            shot("02", "还没有结伴的篇章", when: "chapters.noShared", else: "没共享时没出「还没有结伴的篇章」")
        } else {
            missing("02", "还没有结伴的篇章", "底栏没有「篇章」")
        }
        relaunch(scenario: "joining")
        if openTab("tab.chapters") {
            shot("03", "正在加入共享", when: "chapters.joining", else: "接受邀请后没出「正在加入」")
        } else {
            missing("03", "正在加入共享", "底栏没有「篇章」")
        }
        finish()
    }
}
