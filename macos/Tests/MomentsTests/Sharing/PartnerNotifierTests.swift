import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// What the Mac notifications for the other person's words say (issue #28).
@MainActor
final class PartnerNotifierTests: XCTestCase {
    func testEachKindHasItsOwnTitleAndTheWordsAsBody() {
        let memory = PartnerNotifier.content(
            for: .single(SyncArrival(kind: .memory, recordID: "mem", memoryID: "mem", text: "Synthetic words")),
            partner: "Sam"
        )
        XCTAssertEqual(memory, PartnerNotifier.Content(title: "Sam wrote a memory", body: "Synthetic words", memoryID: "mem"))
        let comment = PartnerNotifier.content(
            for: .single(SyncArrival(kind: .comment, recordID: "c", memoryID: "mem", text: "Nice")),
            partner: "Sam"
        )
        XCTAssertEqual(comment.title, "Sam replied to your memory")
        let reply = PartnerNotifier.content(
            for: .single(SyncArrival(kind: .reply, recordID: "r", memoryID: "mem", text: "Yes")),
            partner: "Sam"
        )
        XCTAssertEqual(reply.title, "Sam replied to you")
        XCTAssertEqual(reply.memoryID, "mem")
    }

    func testManyAtOnceIsOneSummary() {
        let summary = PartnerNotifier.content(for: .summary(count: 7), partner: "Sam")
        XCTAssertEqual(summary.title, "Sam wrote 7 memories and replies")
        XCTAssertEqual(summary.body, "Open Moments to see them.")
        XCTAssertNil(summary.memoryID)
    }

    func testLongWordsAreCutToOneLine() {
        let long = String(repeating: "word ", count: 60) + "\nsecond line"
        let body = PartnerNotifier.shortened(long)
        XCTAssertLessThanOrEqual(body.count, PartnerNotifier.bodyLimit)
        XCTAssertTrue(body.hasSuffix("…"))
        XCTAssertFalse(body.contains("\n"))
        XCTAssertEqual(PartnerNotifier.shortened("one\ntwo"), "one two")
    }

    func testHerNewMemoryComesInLikeInkButABatchDoesNot() {
        let memoryID: String = "ink-\(UUID().uuidString)"
        let commentID: String = "ink-\(UUID().uuidString)"
        PartnerNotifier.armInk(for: [
            .single(SyncArrival(kind: .memory, recordID: memoryID, memoryID: memoryID, text: "Synthetic words")),
            .single(SyncArrival(kind: .comment, recordID: "c", memoryID: commentID, text: "Nice")),
            .summary(count: 7),
        ])
        XCTAssertTrue(InkReveal.consume(InkReveal.memoryKey(memoryID)))
        XCTAssertFalse(InkReveal.isArmed(InkReveal.memoryKey(commentID)), "A comment is not her memory")
    }

    func testDailyMomentAndReplyNoticesCarryDailyMomentIDAndCircleContext() {
        let couplePhoto = PartnerNotifier.content(
            for: .single(SyncArrival(
                kind: .dailyMoment, recordID: "dm-1", memoryID: nil,
                text: "Sunset walk", dailyMomentID: "dm-1", authorName: "Lina", circleName: nil
            )),
            partner: "Sam"
        )
        XCTAssertEqual(couplePhoto.title, "Lina shared a photo")
        XCTAssertEqual(couplePhoto.body, "Sunset walk")
        XCTAssertNil(couplePhoto.memoryID)
        XCTAssertEqual(couplePhoto.dailyMomentID, "dm-1")

        let circlePhotoOnly = PartnerNotifier.content(
            for: .single(SyncArrival(
                kind: .dailyMoment, recordID: "dm-2", memoryID: nil,
                text: "", dailyMomentID: "dm-2", authorName: "Ajie", circleName: "Good Friends"
            )),
            partner: "Sam"
        )
        XCTAssertEqual(circlePhotoOnly.title, "Ajie (Good Friends) shared a photo")
        XCTAssertEqual(circlePhotoOnly.body, "Open Moments to see it.")
        XCTAssertEqual(circlePhotoOnly.dailyMomentID, "dm-2")

        let circleReply = PartnerNotifier.content(
            for: .single(SyncArrival(
                kind: .dailyReply, recordID: "dr-1", memoryID: nil,
                text: "Love this!", dailyMomentID: "dm-2", authorName: "Mia", circleName: "Good Friends"
            )),
            partner: "Sam"
        )
        XCTAssertEqual(circleReply.title, "Mia (Good Friends) replied in Daily")
        XCTAssertEqual(circleReply.body, "Love this!")
        XCTAssertEqual(circleReply.dailyMomentID, "dm-2")
    }
}
