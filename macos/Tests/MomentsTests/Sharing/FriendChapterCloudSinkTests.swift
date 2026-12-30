import CloudKit
@testable import MomentsCore
import XCTest
@testable import Moments

/// What of sending to a friend chapter needs no iCloud.
final class FriendChapterCloudSinkTests: XCTestCase {
    private typealias Sink = FriendChapterCloudSink
    private let zoneID = CKRecordZone.ID(zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", ownerName: "_starter")
    private let picture = SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 1, pixelHeight: 1)

    private func save(_ type: String, _ name: String, old: Data? = nil, _ fields: [String: SyncValue]) -> FriendSave {
        FriendSave(type: type, name: name, systemFields: old, fields: fields)
    }

    private func records(_ save: FriendSave, file: URL? = nil) throws -> [CKRecord] {
        try Sink.records([save], in: zoneID, account: "_anna", pictureFile: { _ in file })
    }

    private func id(_ name: String) -> CKRecord.ID { CKRecord.ID(recordName: name, zoneID: zoneID) }

    func testRecordsAreMadeExactlyAsAsked() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "sink-\(UUID().uuidString).jpg")
        try Data([1]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let words = try XCTUnwrap(records(save("Memory", "entry1_a", ["text": .string("One"), "mediaID": .reference("photo1_x")])).first)
        XCTAssertEqual(words.recordID, id("entry1_a"))
        XCTAssertEqual(words["text"] as? String, "One")
        XCTAssertEqual(words["mediaID"] as? String, "photo1_x")
        let photo = try XCTUnwrap(records(save("PreviewAsset", "photo1_x", ["preview": .asset(picture)]), file: file).first)
        XCTAssertEqual((photo["preview"] as? CKAsset)?.fileURL, file)
        let old = CloudKitRecordCoding.encodeSystemFields(CKRecord(recordType: "Trip", recordID: id("writer1_a")))
        let writer = try XCTUnwrap(records(save("Trip", "writer1_a", old: old, ["name": .string("1 open")])).first)
        XCTAssertEqual(writer.recordID, id("writer1_a"))
        XCTAssertEqual(writer["name"] as? String, "1 open")
    }

    /// The iPhone asks this for each record. A starter's own zone has two spellings.
    func testThePhoneMayNotEndAChapterForEverybody() {
        for owner in ["_starter", CKCurrentUserDefaultName] {
            let zone = CKRecordZone.ID(zoneName: zoneID.zoneName, ownerName: owner)
            XCTAssertThrowsError(try Sink.checkPhone([], deleting: [FriendRecordName.share], in: zone, account: "_starter"), owner)
        }
        XCTAssertNoThrow(try Sink.checkPhone([], deleting: [FriendRecordName.share], in: zoneID, account: "_anna"))
        XCTAssertThrowsError(try Sink.checkPhone([save("Trip", "chapter1", [:])], deleting: [], in: zoneID, account: "_starter"))
    }

    /// An old version that can't be used never turns into a new record.
    func testAMissingPictureOrABadOldVersionIsAnError() {
        let other = CloudKitRecordCoding.encodeSystemFields(CKRecord(recordType: "Trip", recordID: id("writer1_b")))
        let elsewhere = CloudKitRecordCoding.encodeSystemFields(CKRecord(recordType: "Trip", recordID: CKRecord.ID(recordName: "writer1_a")))
        for old in [Data([1, 2]), other, elsewhere] {
            XCTAssertThrowsError(try records(save("Trip", "writer1_a", old: old, [:])))
        }
        let photo = save("PreviewAsset", "photo1_x", ["preview": .asset(picture)])
        XCTAssertThrowsError(try records(photo))
        XCTAssertThrowsError(try records(photo, file: URL(fileURLWithPath: "/nowhere/x.jpg")))
    }

    /// The starter's own zone comes back under either spelling of its owner.
    func testOneRequestNamesOneZone() throws {
        for (asked, stored) in [(CKCurrentUserDefaultName, "_starter"), ("_starter", CKCurrentUserDefaultName)] {
            let zone = CKRecordZone.ID(zoneName: zoneID.zoneName, ownerName: asked)
            let old = CKRecordZone.ID(zoneName: zoneID.zoneName, ownerName: stored)
            let writer = CKRecord(recordType: "Trip", recordID: CKRecord.ID(recordName: "writer1_a", zoneID: old))
            let made = try Sink.records([
                save("Memory", "entry1_a", ["text": .string("One")]),
                save("Trip", "writer1_a", old: CloudKitRecordCoding.encodeSystemFields(writer), ["name": .string("1 open")])
            ], in: zone, account: "_starter", pictureFile: { _ in nil })
            XCTAssertEqual(made.map(\.recordID.zoneID.ownerName), [stored, stored])
        }
    }

    /// iCloud takes such a request apart, and still calls it a success.
    func testTwoSpellingsAreNeverSentTogether() throws {
        let own = CKRecordZone.ID(zoneName: zoneID.zoneName, ownerName: CKCurrentUserDefaultName)
        let share = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: own)
        XCTAssertNoThrow(try Sink.checkOneZone([share, CKRecord.ID(recordName: "writer1_a", zoneID: own)]))
        XCTAssertThrowsError(try Sink.checkOneZone([share, id("writer1_a")])) {
            XCTAssertEqual($0 as? FriendSendTrouble, .other("zone spelling"))
        }
        let zone = try XCTUnwrap(FriendChapterZone(zoneName: zoneID.zoneName, zoneOwnerName: "_starter", database: .privateDatabase))
        XCTAssertEqual(zone.cloudID, own)
    }

    func testAnswersAreJoinedPerRecord() {
        let partial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [
            id("a"): CKError(.serverRecordChanged), id("b"): CKError(.batchRequestFailed)
        ]])
        XCTAssertEqual(
            Sink.answer(["b": .saved], whole: partial, names: ["a", "b", "c"]).records,
            ["a": .refused(.conflict), "b": .saved], "What came for a record itself stands, and c is not known"
        )
        XCTAssertEqual(Sink.answer([:], whole: CKError(.serverRecordChanged), names: ["a"]).records, ["a": .refused(.conflict)])
        XCTAssertEqual(Sink.answer([:], whole: CKError(.serverRecordChanged), names: ["a", "b"]).records, [:])
        XCTAssertEqual(Sink.answer([:], whole: nil, names: ["a"]), FriendAnswer(records: [:], whole: nil))
    }

    func testTroubles() {
        for (code, expected) in [
            (CKError.Code.unknownItem, FriendSendTrouble.gone), (.zoneNotFound, .noAccess), (.permissionFailure, .noAccess),
            (.quotaExceeded, .storageFull), (.limitExceeded, .tooLarge), (.operationCancelled, .stopped),
            (.notAuthenticated, .wrongAccount), (.networkFailure, .wait(seconds: 0)), (.internalError, .other("CKErrorDomain 1"))
        ] {
            XCTAssertEqual(Sink.trouble(of: CKError(code)), expected)
        }
    }
}
