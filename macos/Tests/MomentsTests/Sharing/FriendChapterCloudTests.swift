import CloudKit
import MomentsCore
import XCTest
@testable import Moments

/// What of the iCloud side of a friend chapter's read needs no iCloud.
final class FriendChapterCloudTests: XCTestCase {
    private let zoneID = CKRecordZone.ID(zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", ownerName: "_starter")
    private let picture = SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 1, pixelHeight: 1)

    private func record(_ type: String, _ name: String, _ fields: [String: any CKRecordValueProtocol]) -> CKRecord {
        let record = CKRecord(recordType: type, recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
        for (key, value) in fields { record[key] = value }
        return record
    }

    func testFieldsComeOverAndAWrongKindStaysVisible() async throws {
        let picture = picture
        let file = URL(fileURLWithPath: "/dev/null")
        let items = await FriendChapterCloud.items([
            record("Memory", "entry1_a", ["text": "One", "mediaID": "photo1_x", "other": "left out"]),
            record("Memory", "entry1_b", ["text": 5, "mediaID": 7]),
            record("PreviewAsset", "photo1_x", ["preview": CKAsset(fileURL: file)])
        ], missed: []) { url in
            XCTAssertEqual(url, file)
            return picture
        }
        XCTAssertEqual(items.map(\.record.type), ["Memory", "Memory", "PreviewAsset"])
        XCTAssertEqual(items.map(\.record.name), ["entry1_a", "entry1_b", "photo1_x"])
        XCTAssertEqual(items[0].record.fields, ["text": .string("One"), "mediaID": .string("photo1_x")])
        XCTAssertEqual(items[1].record.fields, ["text": .data(Data()), "mediaID": .data(Data())])
        XCTAssertEqual(items[2].record.fields, ["preview": .asset(picture)])
        XCTAssertTrue(items.allSatisfy(\.record.isRead))
        let fields = try XCTUnwrap(items[0].systemFields)
        XCTAssertEqual(CloudKitRecordCoding.decodeSystemFields(fields)?.recordID.recordName, "entry1_a")
    }

    func testAPictureThatCantBeKeptAndAMissedRecordAreNotRead() async {
        struct DiskFull: Error {}
        let items = await FriendChapterCloud.items([
            record("PreviewAsset", "photo1_x", ["preview": CKAsset(fileURL: URL(fileURLWithPath: "/dev/null"))])
        ], missed: ["entry1_b", "entry1_a"]) { _ in throw DiskFull() }
        XCTAssertEqual(items.map(\.record.name), ["photo1_x", "entry1_a", "entry1_b"])
        XCTAssertTrue(items.allSatisfy { !$0.record.isRead })
    }

    func testErrorsSayWhatIsKnown() {
        func failure(_ error: any Error) -> FriendReadFailure? {
            FriendChapterCloud.failure(of: error, in: zoneID) as? FriendReadFailure
        }
        XCTAssertEqual(failure(CKError(.zoneNotFound)), .notThere)
        XCTAssertEqual(failure(CKError(.userDeletedZone)), .notThere)
        XCTAssertEqual(failure(CKError(.changeTokenExpired)), .tokenExpired)
        XCTAssertEqual(failure(CKError(.networkUnavailable)), .wait(seconds: 0))
        XCTAssertEqual(failure(CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 3.0])), .wait(seconds: 3))
        XCTAssertEqual(failure(CKError(.notAuthenticated)), .wrongAccount)
        XCTAssertEqual(failure(CKError(.permissionFailure, userInfo: [NSLocalizedDescriptionKey: "photo1_x"])), .other("CKErrorDomain 10"))
        XCTAssertTrue(FriendChapterCloud.failure(of: CKError(.operationCancelled), in: zoneID) is CancellationError)
        XCTAssertTrue(FriendChapterCloud.failure(of: CancellationError(), in: zoneID) is CancellationError)
    }
}
