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

    /// Requests to join end the app without this value (measured 12-30).
    func testTheAppAsksForTheRightToTakeRequests() throws {
        let config = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Config")
        for name in ["Moments", "MomentsPhone", "MomentsPhoneDev"] {
            let file = try Data(contentsOf: config.appending(path: "\(name).entitlements"))
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: file, format: nil) as? [String: Any])
            let values = plist["com.apple.developer.icloud-extended-share-access"] as? [String]
            XCTAssertEqual(values, ["InProcessOneTimeLinks", "InProcessShareAccessRequests"], name)
        }
    }
}
