import XCTest

/// Release tour, the replies under a photo's memories (package U4). Until
/// U4 gives the replies their own identifier, the stop is the photo page
/// scrolled to its end, where they go.
final class CommentsTourUITests: PhoneTourCase {
    func test06Comments() {
        begin("06", "留言", open: "memory/demo-memory-D0017-me")
        if find("writing.memory.opened") != nil {
            app.swipeUp()
            shot("01", "回忆下面的留言")
        } else {
            missing("01", "回忆下面的留言", "从回忆链接打开后没找到那条回忆")
        }
        finish()
    }
}
