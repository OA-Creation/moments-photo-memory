import Foundation
import XCTest
@testable import MomentsCore

final class SyncArrivalsDailyTests: XCTestCase {
    private let accounts = SyncAccountMap(currentAccountID: "me-1", partnerAccountID: "partner-1")

    func testDailyMomentArrivalFromPartnerOrFriendProducesNoticeAndIgnoresOwnOrDeleted() {
        var friendMoment = SyncRecord(type: .dailyMoment, id: "dm-1")
        friendMoment.fields["authorAccountID"] = .string("friend-ajie")
        friendMoment.fields["authorDisplayName"] = .string("Ajie")
        friendMoment.fields["remarkText"] = .string("  Orange cat by the window  ")

        let arrival = SyncArrivalNotices.dailyArrival(
            of: friendMoment, known: false, accounts: accounts, circleName: "Good Friends"
        )
        XCTAssertEqual(arrival, SyncArrival(
            kind: .dailyMoment, recordID: "dm-1", memoryID: nil,
            text: "Orange cat by the window", dailyMomentID: "dm-1",
            authorName: "Ajie", circleName: "Good Friends"
        ))

        // Already known never re-notifies.
        XCTAssertNil(SyncArrivalNotices.dailyArrival(of: friendMoment, known: true, accounts: accounts))

        // Photo-only daily share with empty remark still notifies.
        var photoOnly = friendMoment
        photoOnly.fields["remarkText"] = .string("   ")
        let photoArrival = SyncArrivalNotices.dailyArrival(of: photoOnly, known: false, accounts: accounts)
        XCTAssertEqual(photoArrival?.kind, SyncArrival.Kind.dailyMoment)
        XCTAssertEqual(photoArrival?.text, "")
        XCTAssertEqual(photoArrival?.dailyMomentID, "dm-1")

        // Deleted daily moment never notifies.
        var deleted = friendMoment
        deleted.fields["deletedAt"] = .date(Date())
        XCTAssertNil(SyncArrivalNotices.dailyArrival(of: deleted, known: false, accounts: accounts))

        // Own daily moment never notifies.
        var own = friendMoment
        own.fields["authorAccountID"] = .string("me-1")
        XCTAssertNil(SyncArrivalNotices.dailyArrival(of: own, known: false, accounts: accounts))
    }

    func testDailyReplyArrivalRequiresTextAndDailyMomentID() {
        var reply = SyncRecord(type: .dailyReply, id: "dr-1")
        reply.fields["authorAccountID"] = .string("partner-1")
        reply.fields["authorDisplayName"] = .string("Lina")
        reply.fields["dailyMomentID"] = .string("dm-1")
        reply.fields["text"] = .string("See you tonight!")

        let arrival = SyncArrivalNotices.dailyArrival(of: reply, known: false, accounts: accounts)
        XCTAssertEqual(arrival, SyncArrival(
            kind: .dailyReply, recordID: "dr-1", memoryID: nil,
            text: "See you tonight!", dailyMomentID: "dm-1",
            authorName: "Lina", circleName: nil
        ))

        var blank = reply
        blank.fields["text"] = .string("   ")
        XCTAssertNil(SyncArrivalNotices.dailyArrival(of: blank, known: false, accounts: accounts))

        var missingMoment = reply
        missingMoment.fields.removeValue(forKey: "dailyMomentID")
        XCTAssertNil(SyncArrivalNotices.dailyArrival(of: missingMoment, known: false, accounts: accounts))
    }

    func testNoticesSeparateDailySummariesDedupeByKindAndRateLimitCatchUpBursts() {
        let dailyFive = (1...5).map { i in
            SyncArrival(kind: .dailyMoment, recordID: "dm-\(i)", memoryID: nil, text: "Photo \(i)", dailyMomentID: "dm-\(i)", authorName: "Ajie", circleName: "Friends")
        }
        XCTAssertEqual(SyncArrivalNotices.notices(for: dailyFive), [.dailySummary(count: 5)])

        let mixed: [SyncArrival] = [
            SyncArrival(kind: .memory, recordID: "shared-id", memoryID: "shared-id", text: "Memory 1"),
            SyncArrival(kind: .memory, recordID: "m-2", memoryID: "m-2", text: "Memory 2"),
            SyncArrival(kind: .dailyMoment, recordID: "shared-id", memoryID: nil, text: "Daily 1", dailyMomentID: "shared-id"),
            SyncArrival(kind: .dailyReply, recordID: "dr-1", memoryID: nil, text: "Reply 1", dailyMomentID: "shared-id"),
        ]
        // Same recordID across distinct kinds (.memory vs .dailyMoment) is kept distinct; >3 collapses per category.
        XCTAssertEqual(SyncArrivalNotices.notices(for: mixed), [.summary(count: 2), .dailySummary(count: 2)])

        // Multi-batch catch-up across consecutive pages within the 30 s window caps individual notices and collapses overflow.
        let t0 = Date(timeIntervalSince1970: 1_770_600_000)
        var limiter = SyncArrivalBurstLimiter(window: 30, maxIndividualPerWindow: 3)
        let batch1 = limiter.consume(Array(dailyFive.prefix(2)), now: t0)
        XCTAssertEqual(batch1.count, 2)
        // Re-delivering the exact same arrival is ignored; 2 more fresh arrivals exceed the remaining 1-notice budget and collapse into 1 dailySummary.
        let batch2 = limiter.consume([dailyFive[0], dailyFive[2], dailyFive[3]], now: t0.addingTimeInterval(5))
        XCTAssertEqual(batch2, [.dailySummary(count: 2)])
        // Subsequent arrival inside the same window also collapses instead of storming.
        let batch3 = limiter.consume([dailyFive[4]], now: t0.addingTimeInterval(10))
        XCTAssertEqual(batch3, [.dailySummary(count: 1)])
        // After the 30 s window expires, budget resets cleanly.
        let afterWindow = SyncArrival(kind: .dailyMoment, recordID: "dm-6", memoryID: nil, text: "Later", dailyMomentID: "dm-6")
        XCTAssertEqual(limiter.consume([afterWindow], now: t0.addingTimeInterval(35)), [.single(afterWindow)])
    }

    func testScrubsRawAccountIDsFallsBackToCircleMemberNameAndSuppressesRepliesOnDeletedMoment() {
        var rawIDMoment = SyncRecord(type: .dailyMoment, id: "dm-raw")
        rawIDMoment.fields["authorAccountID"] = .string("_0123456789abcdef0123456789abcdef")
        rawIDMoment.fields["authorDisplayName"] = .string("_0123456789abcdef0123456789abcdef")
        rawIDMoment.fields["remarkText"] = .string("Walk in the park")

        // Raw CloudKit account ID is scrubbed; falls back to sanitized CircleMeta member name.
        let resolvedFromMemberMap = SyncArrivalNotices.dailyArrival(
            of: rawIDMoment, known: false, accounts: accounts,
            circleName: "Good\nFriends", isCircle: true,
            circleMemberName: { $0 == "_0123456789abcdef0123456789abcdef" ? "Ajie" : nil }
        )
        XCTAssertEqual(resolvedFromMemberMap?.authorName, "Ajie")
        XCTAssertEqual(resolvedFromMemberMap?.circleName, "Good Friends")
        XCTAssertEqual(resolvedFromMemberMap?.isCircle, true)

        // When member map also has no usable name (or sentinel __defaultOwner__), authorName stays nil (never raw ID).
        var sentinelMoment = rawIDMoment
        sentinelMoment.fields["authorDisplayName"] = .string("__defaultOwner__")
        let scrubbed = SyncArrivalNotices.dailyArrival(
            of: sentinelMoment, known: false, accounts: accounts,
            circleName: "_fedcba9876543210fedcba9876543210", isCircle: true
        )
        XCTAssertNil(scrubbed?.authorName)
        XCTAssertNil(scrubbed?.circleName)
        XCTAssertEqual(scrubbed?.isCircle, true)

        // Reply on a soft-deleted parent DailyMoment must never notify.
        var reply = SyncRecord(type: .dailyReply, id: "dr-del")
        reply.fields["authorAccountID"] = .string("friend-mia")
        reply.fields["authorDisplayName"] = .string("Mia")
        reply.fields["dailyMomentID"] = .string("dm-deleted")
        reply.fields["text"] = .string("Still here?")
        XCTAssertNil(SyncArrivalNotices.dailyArrival(
            of: reply, known: false, accounts: accounts,
            isParentMomentDeleted: { $0 == "dm-deleted" }
        ))
    }
}
