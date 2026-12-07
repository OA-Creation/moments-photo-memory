import XCTest

/// Release tour, a photo and its memories, where one writes (package U3).
final class WritingTourUITests: PhoneTourCase {
    func test05Writing() {
        begin("05", "写回忆", open: "memory/demo-memory-D0017-me")
        shot("01", "照片和两人的回忆", when: "writing.memory.opened", else: "从回忆链接打开后没找到那条回忆")
        finish()
    }
}
