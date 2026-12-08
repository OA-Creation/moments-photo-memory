import CloudKit
import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// `SyncRecord` <-> `CKRecord` with real CloudKit types and no container or
/// network. Synthetic values only.
final class CloudKitRecordCodingTests: XCTestCase {
    private let zoneID = CKRecordZone.ID(zoneName: "moments-shared", ownerName: CKCurrentUserDefaultName)
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000.123)
    private let previewBytes = Data("synthetic preview bytes".utf8)
    private var folder: URL!
    private var previewFile: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "moments-ck-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        previewFile = folder.appending(path: "preview.jpg")
        try previewBytes.write(to: previewFile)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// What `storeAsset` reports for a preview file, as the engine does
    /// (sizes in pixels are not read back).
    private func ref(for data: Data) -> SyncAssetRef {
        SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
    }

    private func storeAsset(_ url: URL) -> SyncAssetRef? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return ref(for: data)
    }

    private func sample(_ field: SyncFieldSpec, index: Int) -> SyncValue {
        switch field.kind {
        case .string: return .string("value-\(field.name)")
        case .int: return .int(index + 1)
        case .double: return .double(0.25 + Double(index))
        case .bool: return .bool(index % 2 == 0)
        case .date: return .date(t0.addingTimeInterval(Double(index)))
        case .data: return .data(Data("data-\(field.name)".utf8))
        case .reference: return .reference("ref-\(field.name)")
        case .asset: return .asset(ref(for: previewBytes))
        }
    }

    /// A record with a value in every schema field.
    private func fullRecord(_ type: SyncRecordType, id: String) -> SyncRecord {
        var record = SyncRecord(type: type, id: id)
        for (index, field) in type.spec.fields.enumerated() {
            record.fields[field.name] = sample(field, index: index)
        }
        record.fields[SyncSchema.idField] = .string(id)
        return record
    }

    private func encode(_ record: SyncRecord, name: String, systemFields: Data? = nil) -> CKRecord {
        CloudKitRecordCoding.ckRecord(
            from: record, recordName: name, zoneID: zoneID, systemFields: systemFields,
            assetFile: { (_: SyncAssetRef) -> URL? in self.previewFile }
        )
    }

    func testEveryFieldOfEveryTypeSurvivesACloudKitRecord() throws {
        for type in SyncRecordType.allCases {
            let id = "synthetic-\(type.rawValue.lowercased())"
            let record: SyncRecord = fullRecord(type, id: id)
            let name: String = SyncRecordName.make(type: type, id: id)
            let ckRecord: CKRecord = encode(record, name: name)

            XCTAssertEqual(ckRecord.recordType, type.rawValue)
            XCTAssertEqual(ckRecord.recordID.recordName, name)
            XCTAssertEqual(ckRecord.recordID.zoneID, zoneID)
            let expectedKeys: Set<String> = type.spec.fieldNames.union([SyncSchema.idField])
            XCTAssertEqual(Set(ckRecord.allKeys()), expectedKeys, "\(type)")

            let back: SyncRecord = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: ckRecord, storeAsset: storeAsset))
            XCTAssertEqual(back.type, type)
            XCTAssertEqual(back.id, name, "a fetched record is named by its record name; the coordinator restores the ID")
            XCTAssertEqual(back.fields, record.fields, "\(type)")
        }
    }

    func testAPreviewTravelsAsAFile() throws {
        let record: SyncRecord = fullRecord(.previewAsset, id: "m1")
        let ckRecord: CKRecord = encode(record, name: SyncRecordName.make(type: .previewAsset, id: "m1"))
        let asset: CKAsset = try XCTUnwrap(ckRecord["preview"] as? CKAsset)
        XCTAssertEqual(asset.fileURL, previewFile)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(asset.fileURL)), previewBytes)

        let missing: CKRecord = CloudKitRecordCoding.ckRecord(
            from: record, recordName: "PreviewAsset-m1", zoneID: zoneID, systemFields: nil,
            assetFile: { (_: SyncAssetRef) -> URL? in nil }
        )
        XCTAssertNil(missing["preview"], "no file, no asset")
        XCTAssertEqual(missing["mediaID"] as? String, "ref-mediaID")
    }

    func testOnlySchemaFieldsLeaveAndClearedFieldsAreSentAsCleared() throws {
        let name: String = SyncRecordName.make(type: .mediaItem, id: "m1")
        let first: CKRecord = encode(fullRecord(.mediaItem, id: "m1"), name: name)
        let systemFields: Data = CloudKitRecordCoding.encodeSystemFields(first)

        var edited: SyncRecord = fullRecord(.mediaItem, id: "m1")
        edited.fields["latitude"] = nil
        edited.fields["longitude"] = nil
        edited.fields["title"] = .string("IMG_0001.HEIC")
        edited.fields["originalFileName"] = .string("IMG_0001.HEIC")
        let second: CKRecord = encode(edited, name: name, systemFields: systemFields)

        XCTAssertEqual(second.recordID, first.recordID)
        XCTAssertNil(second["title"], "file names stay on this Mac")
        XCTAssertNil(second["originalFileName"])
        XCTAssertNil(second["latitude"])
        XCTAssertFalse(second.allKeys().contains("title"))
        let changed: Set<String> = Set(second.changedKeys())
        XCTAssertTrue(changed.contains("latitude"), "a removed location is sent, so the server clears it")
        XCTAssertTrue(changed.contains("longitude"))
        XCTAssertFalse(changed.contains("title"))
    }

    func testSystemFieldsKeepTheRecordItsZoneAndNothingElse() throws {
        let name: String = SyncRecordName.make(type: .memory, id: "mem1")
        let first: CKRecord = encode(fullRecord(.memory, id: "mem1"), name: name)
        let data: Data = CloudKitRecordCoding.encodeSystemFields(first)

        let decoded: CKRecord = try XCTUnwrap(CloudKitRecordCoding.decodeSystemFields(data))
        XCTAssertEqual(decoded.recordID, first.recordID)
        XCTAssertEqual(decoded.recordID.zoneID, zoneID)
        XCTAssertEqual(decoded.recordType, "Memory")
        XCTAssertTrue(decoded.allKeys().isEmpty, "system fields carry no words")
        let archived: String = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(archived.contains("value-text"))

        XCTAssertNil(CloudKitRecordCoding.decodeSystemFields(Data("not an archive".utf8)))
        let fresh: CKRecord = encode(fullRecord(.memory, id: "mem1"), name: name, systemFields: Data("not an archive".utf8))
        XCTAssertEqual(fresh.recordID.recordName, name, "unreadable bookkeeping falls back to a new record")
    }

    func testUnknownTypesAndMistypedFieldsAreDropped() throws {
        let person = CKRecord(recordType: "Person", recordID: CKRecord.ID(recordName: "Person-p1", zoneID: zoneID))
        person["name"] = "Someone" as NSString
        XCTAssertNil(CloudKitRecordCoding.syncRecord(from: person, storeAsset: storeAsset), "face data types never sync")

        let item = CKRecord(recordType: "MediaItem", recordID: CKRecord.ID(recordName: "MediaItem-m1", zoneID: zoneID))
        item["width"] = "wide" as NSString
        item["faceprint"] = Data([1, 2, 3]) as NSData
        item["latitude"] = NSNumber(value: 1.5)
        item[SyncSchema.idField] = "m1" as NSString
        let back: SyncRecord = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: item, storeAsset: storeAsset))
        XCTAssertEqual(back.fields, ["latitude": .double(1.5), SyncSchema.idField: .string("m1")])
    }

    func testTheSyncFormatTravelsWithTheRecordAndIsNeverClearedByASaveWithoutIt() throws {
        let name: String = SyncRecordName.make(type: .trip, id: "t1")
        let stamped: SyncRecord = SyncFormat.stamped(fullRecord(.trip, id: "t1"), format: 2)
        let first: CKRecord = encode(stamped, name: name)
        XCTAssertEqual(first[SyncSchema.formatField] as? NSNumber, NSNumber(value: 2))
        let back: SyncRecord = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: first, storeAsset: storeAsset))
        XCTAssertEqual(SyncFormat.format(of: back), 2)
        XCTAssertEqual(back.fields, stamped.fields)

        let unstamped: CKRecord = encode(fullRecord(.trip, id: "t1"), name: name,
                                         systemFields: CloudKitRecordCoding.encodeSystemFields(first))
        XCTAssertFalse(unstamped.changedKeys().contains(SyncSchema.formatField), "the stamp on the server stays")
        let old: SyncRecord = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: encode(fullRecord(.trip, id: "t1"), name: name), storeAsset: storeAsset))
        XCTAssertEqual(SyncFormat.format(of: old), 1, "a record without a stamp is the first format")
    }

    func testADeviceEntryRoundTripsWithItsBookkeeping() throws {
        let entry = SyncDeviceRegistration(
            deviceID: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0", platform: "macOS", appVersion: "0.11.0 (400)",
            reads: 1, writes: 1, lastSeen: t0
        )
        let ckRecord: CKRecord = CloudKitRecordCoding.ckRecord(device: entry, zoneID: zoneID, systemFields: nil)
        XCTAssertEqual(ckRecord.recordType, SyncSchema.deviceRecordType)
        XCTAssertEqual(ckRecord.recordID.recordName, entry.recordName)
        XCTAssertEqual(ckRecord.recordID.zoneID, zoneID)
        XCTAssertEqual(Set(ckRecord.allKeys()), Set(SyncSchema.deviceFields.map(\.name)), "nothing else about the device")

        let fetched = try XCTUnwrap(CloudKitRecordCoding.device(from: ckRecord))
        XCTAssertEqual(fetched.recordName, entry.recordName)
        XCTAssertEqual(SyncDeviceRegistration(recordName: fetched.recordName, fields: fetched.fields), entry)
        let again: CKRecord = CloudKitRecordCoding.ckRecord(device: entry, zoneID: zoneID, systemFields: fetched.systemFields)
        XCTAssertEqual(again.recordID, ckRecord.recordID, "the next save quotes the same record")

        XCTAssertNil(CloudKitRecordCoding.device(from: encode(fullRecord(.trip, id: "t1"), name: "Trip-t1")))
        XCTAssertNil(CloudKitRecordCoding.syncRecord(from: ckRecord, storeAsset: storeAsset), "not a library record")
    }

    func testHashedNamesKeepTheirMomentsIDInsideTheRecord() throws {
        let id = "Beach day / 2023"
        let name: String = SyncRecordName.make(type: .tag, id: id)
        XCTAssertTrue(SyncRecordName.isHashed(name))
        let back: SyncRecord = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: encode(fullRecord(.tag, id: id), name: name), storeAsset: storeAsset))
        XCTAssertEqual(back.fields[SyncSchema.idField], .string(id))
    }
}
