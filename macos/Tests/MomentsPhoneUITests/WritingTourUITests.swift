import XCTest

/// Release tour, a photo and its memories, where one writes (package U3).
/// Part 2 adds B3 (AI settled + "About this place") and C10 (`EarlierVersionsSheet`);
/// tour stops 05-05 and 05-06 join once `App/` (`PhoneActions` + `DemoSeeder`)
/// seeds an AI place fix, a `PlaceNote`, and a `MemoryRevision` for the tour.
final class WritingTourUITests: PhoneTourCase {
    func test05Writing() {
        begin("05", "写回忆", open: "memory/demo-memory-D0017-me")
        shot("01", "照片和两人的回忆", when: "writing.memory.opened", else: "从回忆链接打开后没找到那条回忆")

        relaunch(open: "photo/D0001")
        if let editor = find("writing.editor") {
            editor.tap()
            editor.typeText("Synthetic draft note.")
            _ = find("writing.draftSaved", timeout: 5)
            shot("02", "点照片直接打字")

            if let done = find("writing.done") {
                done.tap()
                shot("03", "点完成后落底", when: "writing.panel.reading", else: "点完成后没切回阅读面板")
            } else {
                missing("03", "点完成后落底", "打字状态没找到完成按钮")
            }
        } else {
            missing("02", "点照片直接打字", "打开未写回忆的照片后没进入打字状态")
            missing("03", "点完成后落底", "因为没进入打字状态，无法点完成")
        }

        relaunch(scenario: "offline", open: "memory/demo-memory-D0029-me")
        shot("04", "没同步的回忆小云朵", when: "writing.unsent", else: "离线模式下没看到未同步小云朵")
        finish()
    }
}
