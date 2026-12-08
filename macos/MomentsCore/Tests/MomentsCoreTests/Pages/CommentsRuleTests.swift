import Foundation
import XCTest
@testable import MomentsCore

/// Pure rules for comments under a photo's memories: notification arrival
/// highlight and focus (mock-up B6), sending validation, inline thread
/// matching, and delete warnings.
final class CommentsRuleTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    func testNotificationOnPartnerMemoryWithoutCommentsHighlightsMemoryAndFocusesReply() {
        let memories: [CommentsMemoryInfo] = [
            CommentsMemoryInfo(memoryID: "m-me", isOwn: true, text: "My note."),
            CommentsMemoryInfo(memoryID: "m-partner", isOwn: false, text: "Partner note.")
        ]
        let arrival: CommentsNotificationArrival? = CommentsRule.notificationArrival(
            openedMemoryID: "m-partner",
            memories: memories,
            commentsByMemory: [:]
        )

        XCTAssertEqual(
            arrival,
            CommentsNotificationArrival(
                memoryID: "m-partner",
                highlight: .memory("m-partner"),
                composerTarget: CommentsComposerTarget(memoryID: "m-partner", parentCommentID: nil)
            )
        )
    }

    func testNotificationOnOwnMemoryHighlightsLatestPartnerCommentAndTargetsIt() {
        let memories: [CommentsMemoryInfo] = [
            CommentsMemoryInfo(memoryID: "m-me", isOwn: true, text: "Rain all afternoon.")
        ]
        let comments: [CommentsEntryInfo] = [
            CommentsEntryInfo(id: "c-1", memoryID: "m-me", parentCommentID: nil, isOwn: false, createdAt: baseDate),
            CommentsEntryInfo(id: "c-2", memoryID: "m-me", parentCommentID: "c-1", isOwn: true, createdAt: baseDate.addingTimeInterval(60)),
            CommentsEntryInfo(id: "c-3", memoryID: "m-me", parentCommentID: "c-1", isOwn: false, createdAt: baseDate.addingTimeInterval(120))
        ]
        let arrival: CommentsNotificationArrival? = CommentsRule.notificationArrival(
            openedMemoryID: "m-me",
            memories: memories,
            commentsByMemory: ["m-me": comments]
        )

        XCTAssertEqual(
            arrival,
            CommentsNotificationArrival(
                memoryID: "m-me",
                highlight: .comment("c-3"),
                composerTarget: CommentsComposerTarget(memoryID: "m-me", parentCommentID: "c-3")
            )
        )
    }

    func testNotificationOnPartnerMemoryWithPartnerCommentHighlightsLatestPartnerComment() {
        let memories: [CommentsMemoryInfo] = [
            CommentsMemoryInfo(memoryID: "m-partner", isOwn: false, text: "Partner note.")
        ]
        let comments: [CommentsEntryInfo] = [
            CommentsEntryInfo(id: "c-1", memoryID: "m-partner", parentCommentID: nil, isOwn: true, createdAt: baseDate),
            CommentsEntryInfo(id: "c-2", memoryID: "m-partner", parentCommentID: "c-1", isOwn: false, createdAt: baseDate.addingTimeInterval(30))
        ]
        let arrival: CommentsNotificationArrival? = CommentsRule.notificationArrival(
            openedMemoryID: "m-partner",
            memories: memories,
            commentsByMemory: ["m-partner": comments]
        )

        XCTAssertEqual(
            arrival,
            CommentsNotificationArrival(
                memoryID: "m-partner",
                highlight: .comment("c-2"),
                composerTarget: CommentsComposerTarget(memoryID: "m-partner", parentCommentID: "c-2")
            )
        )
    }

    func testNotificationWithoutMatchingMemoryReturnsNil() {
        let memories: [CommentsMemoryInfo] = [
            CommentsMemoryInfo(memoryID: "m-me", isOwn: true, text: "Note.")
        ]
        XCTAssertNil(CommentsRule.notificationArrival(openedMemoryID: nil, memories: memories, commentsByMemory: [:]))
        XCTAssertNil(CommentsRule.notificationArrival(openedMemoryID: "", memories: memories, commentsByMemory: [:]))
        XCTAssertNil(CommentsRule.notificationArrival(openedMemoryID: "other", memories: memories, commentsByMemory: [:]))
    }

    func testNotificationOnOwnMemoryWithoutPartnerCommentsStillFocusesComposer() {
        let memories: [CommentsMemoryInfo] = [
            CommentsMemoryInfo(memoryID: "m-me", isOwn: true, text: "Note.")
        ]
        let comments: [CommentsEntryInfo] = [
            CommentsEntryInfo(id: "c-own", memoryID: "m-me", parentCommentID: nil, isOwn: true, createdAt: baseDate)
        ]
        let arrival: CommentsNotificationArrival? = CommentsRule.notificationArrival(
            openedMemoryID: "m-me",
            memories: memories,
            commentsByMemory: ["m-me": comments]
        )

        XCTAssertEqual(
            arrival,
            CommentsNotificationArrival(
                memoryID: "m-me",
                highlight: .none,
                composerTarget: CommentsComposerTarget(memoryID: "m-me", parentCommentID: nil)
            )
        )
    }

    func testNormalizedTextAndCanSendTrimWhitespace() {
        XCTAssertFalse(CommentsRule.canSend(""))
        XCTAssertFalse(CommentsRule.canSend("   \n\t  "))
        XCTAssertNil(CommentsRule.normalizedText("  \n "))

        XCTAssertTrue(CommentsRule.canSend("Next time!"))
        XCTAssertEqual(CommentsRule.normalizedText("  Next time! \n"), "Next time!")
    }

    func testTargetBelongsToThreadMatchesRootOrAnyReplyInSameMemory() {
        let rootTarget = CommentsComposerTarget(memoryID: "m-1", parentCommentID: "c-root")
        let replyTarget = CommentsComposerTarget(memoryID: "m-1", parentCommentID: "c-reply-2")
        let topLevelTarget = CommentsComposerTarget(memoryID: "m-1", parentCommentID: nil)
        let otherMemoryTarget = CommentsComposerTarget(memoryID: "m-2", parentCommentID: "c-root")

        XCTAssertTrue(CommentsRule.targetBelongsToThread(rootTarget, memoryID: "m-1", rootID: "c-root", replyIDs: ["c-reply-1", "c-reply-2"]))
        XCTAssertTrue(CommentsRule.targetBelongsToThread(replyTarget, memoryID: "m-1", rootID: "c-root", replyIDs: ["c-reply-1", "c-reply-2"]))
        XCTAssertFalse(CommentsRule.targetBelongsToThread(topLevelTarget, memoryID: "m-1", rootID: "c-root", replyIDs: ["c-reply-1"]))
        XCTAssertFalse(CommentsRule.targetBelongsToThread(otherMemoryTarget, memoryID: "m-1", rootID: "c-root", replyIDs: ["c-reply-1"]))
        XCTAssertFalse(CommentsRule.targetBelongsToThread(nil, memoryID: "m-1", rootID: "c-root", replyIDs: ["c-reply-1"]))
    }

    func testPartnerRepliesStayAfterDeletingDetectsPartnerChildrenOnly() {
        let entries: [CommentsEntryInfo] = [
            CommentsEntryInfo(id: "c-own", memoryID: "m-1", parentCommentID: nil, isOwn: true, createdAt: baseDate),
            CommentsEntryInfo(id: "c-partner-reply", memoryID: "m-1", parentCommentID: "c-own", isOwn: false, createdAt: baseDate.addingTimeInterval(10)),
            CommentsEntryInfo(id: "c-own-2", memoryID: "m-1", parentCommentID: nil, isOwn: true, createdAt: baseDate.addingTimeInterval(20)),
            CommentsEntryInfo(id: "c-own-reply", memoryID: "m-1", parentCommentID: "c-own-2", isOwn: true, createdAt: baseDate.addingTimeInterval(30))
        ]

        XCTAssertTrue(CommentsRule.partnerRepliesStayAfterDeleting(commentID: "c-own", in: entries))
        XCTAssertFalse(CommentsRule.partnerRepliesStayAfterDeleting(commentID: "c-own-2", in: entries))
        XCTAssertFalse(CommentsRule.partnerRepliesStayAfterDeleting(commentID: "c-partner-reply", in: entries))
    }

    func testWrittenMemoriesDropsBlankEntriesAndPreservesOrder() {
        let memories: [CommentsMemoryInfo] = [
            CommentsMemoryInfo(memoryID: "m-1", isOwn: true, text: "First"),
            CommentsMemoryInfo(memoryID: "m-blank", isOwn: false, text: "   \n "),
            CommentsMemoryInfo(memoryID: "m-2", isOwn: false, text: "Second")
        ]
        XCTAssertEqual(CommentsRule.writtenMemories(memories).map(\.memoryID), ["m-1", "m-2"])
    }
}
