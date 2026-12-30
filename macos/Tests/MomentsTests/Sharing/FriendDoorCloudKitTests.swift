import CloudKit
import MomentsCore
import XCTest
@testable import Moments

/// What of letting people into a friend chapter needs no iCloud.
@MainActor
final class FriendDoorCloudKitTests: XCTestCase {
    func testOnlySomebodyWhoIsInTheShareIsRemoved() throws {
        let zone = CKRecordZone.ID(zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", ownerName: CKCurrentUserDefaultName)
        let nobody = FriendMember(id: 0, account: "_anna", name: nil, isIn: true)
        XCTAssertThrowsError(try FriendDoorCloudKit.guest(nobody, in: FriendChapterCloudHost.newShare(in: zone), me: "_starter")) {
            XCTAssertEqual($0 as? FriendSendTrouble, .other("no such member"))
        }
    }
}
