import XCTest

/// Release tour, the replies under a photo's memories (package U4):
/// - `06-01`: indented replies under a memory with "Reply" (mock-up A4b)
/// - `06-02`: arriving from a notification to reply right away (mock-up B6)
/// - `06-03`, `06-04`: a line from a notification that was not sent (mock-up A8)
/// - `06-05`: a comment written without a network (mock-up A6)
final class CommentsTourUITests: PhoneTourCase {
    func test06Comments() {
        begin("06", "留言", open: "photo/D0017")
        if find("writing.memory") != nil, scrollTo("comments.row.demo-comment-1") != nil {
            shot("01", "回忆下的留言")
        } else {
            missing("01", "回忆下的留言", "打开照片后没找到回忆下面缩进的留言")
        }

        relaunch(open: "memory/demo-memory-D0017-partner")
        if find("writing.memory.opened") != nil,
           scrollTo("comments.notificationCard") != nil,
           find("comments.newDot", timeout: 5) != nil,
           find("comments.composer.send", timeout: 5) != nil {
            shot("02", "点通知进来回留言")
        } else {
            missing("02", "点通知进来回留言", "从对方回忆的通知链接打开后没出现新动态圆点或回复框")
        }

        relaunch(more: ["-MomentsPhoneDebugUnsentReply", "targetGone"])
        shot("03", "没发出去的那句还在", when: "unsentReply.words", else: "打开后没弹出「你写的这句还在」")
        relaunch(more: ["-MomentsPhoneDebugUnsentReply", "notSaved"])
        shot("04", "存不进资料库的那句还在", when: "unsentReply.words", else: "打开后没弹出「你写的这句还在」")

        relaunch(scenario: "offline", open: "photo/D0017")
        if scrollTo("comments.row.demo-comment-2") != nil, find("status.unsent", timeout: 5) != nil {
            shot("05", "没网时写的留言")
        } else {
            missing("05", "没网时写的留言", "没网时自己的留言下面没有「还没同步」")
        }
        finish()
    }

    private func scrollTo(_ identifier: String, maxSwipes: Int = 4) -> XCUIElement? {
        if let found = find(identifier, timeout: 6), found.isHittable {
            return found
        }
        for _ in 0..<maxSwipes {
            app.swipeUp()
            settle(0.3)
            if let found = find(identifier, timeout: 2), found.isHittable {
                return found
            }
        }
        return find(identifier, timeout: 2)
    }
}
