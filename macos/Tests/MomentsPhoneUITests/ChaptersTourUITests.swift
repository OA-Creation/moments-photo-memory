import XCTest

/// Release tour, Chapters (package U1): the list of chapters, full and
/// empty.
final class ChaptersTourUITests: PhoneTourCase {
    func test03Chapters() {
        begin("03", "篇章")
        if openTab("tab.chapters") {
            shot("01", "篇章（三个篇章）", when: "chapters.card", else: "「篇章」里没有篇章卡")
        } else {
            missing("01", "篇章（三个篇章）", "底栏没有「篇章」")
        }
        relaunch(scenario: "empty")
        if openTab("tab.chapters") {
            shot("02", "篇章（空的）")
        } else {
            missing("02", "篇章（空的）", "底栏没有「篇章」")
        }
        finish()
    }
}
