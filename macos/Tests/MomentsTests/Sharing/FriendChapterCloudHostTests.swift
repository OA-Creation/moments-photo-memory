import CloudKit
import MomentsCore
import XCTest
@testable import Moments

/// What of setting up a friend chapter needs no iCloud.
final class FriendChapterCloudHostTests: XCTestCase {
    func testANewShareIsPrivateAndItsTitleSaysNothing() {
        let zoneID = CKRecordZone.ID(zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", ownerName: CKCurrentUserDefaultName)
        let share = FriendChapterCloudHost.newShare(in: zoneID)
        XCTAssertEqual(share.publicPermission, .none)
        XCTAssertEqual(share[CKShare.SystemFieldKey.title] as? String, "Moments")
        XCTAssertEqual(share.recordID, CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID))
        XCTAssertEqual(share.participants.filter { $0.role != .owner }.count, 0)
    }
}
