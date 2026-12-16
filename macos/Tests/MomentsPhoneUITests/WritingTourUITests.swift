import XCTest

/// Release tour, a photo and its memories, where one writes (package U3).
/// Covers B1/B2/E3/offline (05-01..05-04), B3 AI settled + "About this place"
/// (05-05), and C10 "Earlier versions" sheet (05-06).
final class WritingTourUITests: PhoneTourCase {
    func test05Writing() {
        begin("05", "写回忆", open: "memory/demo-memory-D0017-me")
        shot("01", "照片和两人的回忆", when: "writing.memory.opened", else: "从回忆链接打开后没找到那条回忆")

        relaunch(open: "photo/D0028")
        if let prompt = find("writing.prompt") {
            prompt.tap()
        }
        if let editor = find("writing.editor") {
            editor.tap()
            editor.typeText("Synthetic draft note.")
            _ = find("writing.draftSaved", timeout: 5)
            shot("02", "点照片直接打字")

            let blankArea = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))
            blankArea.tap()
            shot("03", "离开输入框后落底", when: "writing.panel.reading", else: "点空白处离开后没切回阅读面板")
        } else {
            missing("02", "点照片直接打字", "打开未写回忆的照片后没进入打字状态")
            missing("03", "离开输入框后落底", "因为没进入打字状态，无法离开输入框")
        }

        relaunch(scenario: "offline", open: "memory/demo-memory-D0029-me")
        shot("04", "没同步的回忆小云朵", when: "writing.unsent", else: "离线模式下没看到未同步小云朵")

        relaunch(open: "photo/D0024")
        if let toggle = find("writing.place.aboutToggle") {
            toggle.tap()
            shot("05", "AI 整理好和关于这个地方", when: "writing.place.aboutCard", else: "点开引号后没看到关于这个地方")
        } else {
            missing("05", "AI 整理好和关于这个地方", "没找到地点介绍的引号按钮")
        }

        relaunch(open: "photo/D0003")
        if let earlier = find("writing.earlierVersions.own") {
            earlier.tap()
            shot("06", "以前的版本", when: "writing.earlierVersions.sheet", else: "点开以前的版本后没弹出面板")
        } else {
            missing("06", "以前的版本", "没找到以前的版本入口按钮")
        }
        finish()
    }
}
