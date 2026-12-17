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
}
