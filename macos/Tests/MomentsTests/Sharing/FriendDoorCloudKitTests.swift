import CloudKit
import MomentsCore
import XCTest
@testable import Moments

/// What of letting people into a friend chapter needs no iCloud.
@MainActor
final class FriendDoorCloudKitTests: XCTestCase {
    func testAnAnswerNeedsTheRequestThatWasSeen() throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Requests to join need macOS 26") }
        let zone = CKRecordZone.ID(zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", ownerName: CKCurrentUserDefaultName)
        let nobody = FriendAsker(id: 0, account: "_anna", name: nil, contact: nil)
        XCTAssertThrowsError(try FriendDoorCloudKit.requester(nobody, in: FriendChapterCloudHost.newShare(in: zone), me: "_starter")) {
            XCTAssertEqual($0 as? FriendSendTrouble, .other("no such request"))
        }
    }
}
