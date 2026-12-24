import XCTest

/// UI tests for replies under a photo's memories (package U4):
/// - indented replies under a memory with "Reply" and inline replying (A4b)
/// - arriving from a notification with the partner's new-entry dot and
///   reply composer ready to type and send (B6)
final class CommentsUITests: PhoneUITestCase {
    func testIndentedCommentThreadShowsReplyAndSendsInlineReply() {
        launch(open: "photo/D0017")
        _ = expect("writing.memory", "photo page did not open for D0017")

        let partnerComment: XCUIElement = expectScrolled("comments.row.demo-comment-1", "partner's comment is missing under the memory")
        XCTAssertTrue(partnerComment.exists)
        _ = expectScrolled("comments.row.demo-comment-2", "own reply in the thread is missing")

        let replyButton: XCUIElement = expectScrolled("comments.reply.demo-comment-1", "the Reply button under the partner's comment is missing")
        XCTAssertNil(find("comments.delete.demo-comment-1", timeout: 1), "partner's comment must not show a Delete button")
        XCTAssertNotNil(find("comments.delete.demo-comment-2", timeout: 2), "own reply should offer Delete")

        replyButton.tap()

        let field: XCUIElement = expectScrolled("comments.composer.field", "tapping Reply did not open the reply field")
        let send: XCUIElement = expect("comments.composer.send", "the send button is missing beside the reply field")
        XCTAssertFalse(send.isEnabled, "send button should stay disabled while the field is empty")

        field.tap()
        XCTAssertTrue(waitUntilStill(send), "the reply bar never came to rest above the keyboard")
        field.typeText("Synthetic inline reply.")
        XCTAssertTrue(waitForEnabled(send), "send button should enable once text is entered")
        send.tap()

        let posted: XCUIElement = app.staticTexts["Synthetic inline reply."].firstMatch
        XCTAssertTrue(posted.waitForExistence(timeout: timeout), "the sent inline reply did not appear under the memory")
        settle(1)
        XCTAssertEqual(app.staticTexts.matching(identifier: "Synthetic inline reply.").count, 1, "one tap must send one comment")
    }

    func testUnsentWordsAreShownWithTheReasonAndLetGo() {
        launch(language: "zh-Hans", more: ["-MomentsPhoneDebugUnsentReply", "targetGone"])
        let words: XCUIElement = expect("unsentReply.words", "the words that were not sent are missing")
        XCTAssertEqual(words.label, "下次一定带")
        XCTAssertEqual(expect("unsentReply.reason", "the reason is missing").label, "原来那条已经不在了，所以这句没有发出去。")
        XCTAssertEqual(expect("unsentReply.copy", "the copy button is missing").label, "拷贝这句话")
        expect("unsentReply.discard", "the button that lets the words go is missing").tap()
        XCTAssertTrue(words.waitForNonExistence(timeout: timeout), "the sheet stayed open")
    }

    /// A photo opened from the Moments grid covers the root view.
    func testUnsentWordsComeBackOverAPhotoOpenedFromTheGrid() {
        launch(more: ["-MomentsPhoneDebugUnsentReply", "targetGone"])
        let words: XCUIElement = expect("unsentReply.words", "the words that were not sent are missing")
        expect("unsentReply.close", "the close button is missing").tap()
        XCTAssertTrue(words.waitForNonExistence(timeout: timeout), "the sheet stayed open")

        XCTAssertTrue(openTab("tab.moments"), "Moments tab is missing")
        expect("moments.photo", "Moments shows no photos").tap()
        _ = expect("writing.back", "the photo did not open")
        XCTAssertNil(find("unsentReply.words", timeout: 1), "closed, it waits for the next visit")

        XCUIDevice.shared.press(.home)
        settle(1.0)
        app.activate()
        expect("unsentReply.discard", "the words did not come back over the photo").tap()
        XCTAssertTrue(words.waitForNonExistence(timeout: timeout), "the sheet stayed open")
        _ = expect("writing.back", "the photo is gone")
    }

    func testACommentWrittenOfflineSaysItIsNotSynced() {
        launch(scenario: "offline", open: "photo/D0017", language: "zh-Hans")
        _ = expectScrolled("comments.row.demo-comment-2", "own reply in the thread is missing")
        let marks: XCUIElementQuery = app.descendants(matching: .any).matching(identifier: "status.unsent")
        XCTAssertTrue(marks.firstMatch.waitForExistence(timeout: timeout), "the unsent comment has no mark")
        XCTAssertEqual(marks.firstMatch.label, "还没同步")
        XCTAssertEqual(marks.count, 1, "only this person's unsent comment is marked")
    }

    func testNotificationOpensWithFocusedReplyComposerAndSends() {
        launch(open: "memory/demo-memory-D0017-partner")
        _ = expect("writing.memory.opened", "photo page did not open for the notification memory")

        _ = expectScrolled("comments.notificationCard", "opening from a notification did not show the reply card")
        _ = expect("comments.newDot", "the partner's newly written memory did not show the small dot")

        let field: XCUIElement = expectScrolled("comments.composer.field", "opening from a notification did not open the reply input field")
        let send: XCUIElement = expect("comments.composer.send", "the terracotta send button is missing")
        XCTAssertFalse(send.isEnabled, "send button should stay disabled before typing")

        field.tap()
        XCTAssertTrue(waitUntilStill(send), "the reply bar never came to rest above the keyboard")
        field.typeText("Synthetic notification reply.")
        XCTAssertTrue(waitForEnabled(send), "send button should enable once text is typed")
        send.tap()

        let posted: XCUIElement = app.staticTexts["Synthetic notification reply."].firstMatch
        XCTAssertTrue(posted.waitForExistence(timeout: timeout), "the reply sent from the notification card did not appear under the memory")
        settle(1)
        XCTAssertEqual(app.staticTexts.matching(identifier: "Synthetic notification reply.").count, 1, "one tap must send one comment")
    }

    func testCommentActionButtonsMeetMinimumTouchTargetAndInlineComposerCanBeCancelled() {
        launch(open: "photo/D0017")
        _ = expect("writing.memory", "photo page did not open for D0017")

        let replyButton: XCUIElement = expectScrolled(
            "comments.reply.demo-comment-1",
            "the Reply button under the partner's comment is missing"
        )
        let deleteButton: XCUIElement = expectScrolled(
            "comments.delete.demo-comment-2",
            "the Delete button under own reply is missing"
        )
        let writeBackButton: XCUIElement = expectScrolled(
            "comments.writeBack.demo-memory-D0017-me",
            "the Write back button under the memory is missing"
        )

        let minimumTouchTarget: CGFloat = 43.9
        XCTAssertGreaterThanOrEqual(replyButton.frame.width, minimumTouchTarget, "Reply touch target width must be at least 44pt")
        XCTAssertGreaterThanOrEqual(replyButton.frame.height, minimumTouchTarget, "Reply touch target height must be at least 44pt")
        XCTAssertGreaterThanOrEqual(deleteButton.frame.width, minimumTouchTarget, "Delete touch target width must be at least 44pt")
        XCTAssertGreaterThanOrEqual(deleteButton.frame.height, minimumTouchTarget, "Delete touch target height must be at least 44pt")
        XCTAssertGreaterThanOrEqual(writeBackButton.frame.width, minimumTouchTarget, "Write back touch target width must be at least 44pt")
        XCTAssertGreaterThanOrEqual(writeBackButton.frame.height, minimumTouchTarget, "Write back touch target height must be at least 44pt")

        replyButton.tap()

        let field: XCUIElement = expectScrolled(
            "comments.composer.field",
            "tapping Reply did not open the inline composer"
        )
        let cancel: XCUIElement = expect(
            "comments.composer.cancel",
            "the inline reply composer must provide a close/cancel button"
        )
        XCTAssertGreaterThanOrEqual(cancel.frame.width, minimumTouchTarget, "Cancel touch target width must be at least 44pt")
        XCTAssertGreaterThanOrEqual(cancel.frame.height, minimumTouchTarget, "Cancel touch target height must be at least 44pt")

        cancel.tap()

        XCTAssertTrue(
            field.waitForNonExistence(timeout: timeout),
            "tapping Close did not collapse the inline reply composer"
        )
    }

    private func waitForEnabled(_ element: XCUIElement, timeout wait: TimeInterval = 5) -> Bool {
        let deadline: Date = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if element.isEnabled { return true }
            settle(0.1)
        }
        return element.isEnabled
    }

    /// The reply bar rises with the keyboard, and a person starts typing once
    /// the keyboard is there. A test would type before that. The reported
    /// frame may be ahead of what is on screen, hence a whole second.
    private func waitUntilStill(_ element: XCUIElement, timeout wait: TimeInterval = 8) -> Bool {
        let deadline: Date = Date().addingTimeInterval(wait)
        var last: CGRect = element.frame
        var stillSince: Date = Date()
        while Date() < deadline {
            settle(0.1)
            let now: CGRect = element.frame
            if now != last {
                last = now
                stillSince = Date()
            } else if Date().timeIntervalSince(stillSince) >= 1 {
                return true
            }
        }
        return false
    }

    @discardableResult
    private func expectScrolled(_ identifier: String, _ message: String, maxSwipes: Int = 4) -> XCUIElement {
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
        return expect(identifier, message, timeout: 3)
    }
}
