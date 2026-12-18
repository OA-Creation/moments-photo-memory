import CloudKit
import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// L5 hard coding gate tests for `.circle` zones in `CloudKitRecordCoding`:
/// - Every non-daily record type is blocked from `.circle` outbound and inbound.
/// - Mis-tagged `.shared`/`.own`/`.ownPreviews` calls targeting a
///   `moments-circle-*` zoneID and cross-zone `systemFields` smuggling are blocked.
/// - All four daily types (`CircleMeta`, `DailyMoment`, `DailyReply`,
///   `DailyReaction`) round-trip cleanly in `.circle` with zero encryption and
///   zero private-field leakage.
/// - Existing `.shared`, `.own`, and `.ownPreviews` encoding matches `main`
///   byte-for-byte.
final class CircleLeakGuardTests: XCTestCase {
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let participantSharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_owner-account-id")
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownPreviewsZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
    private let circleZoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "friends-1"), ownerName: CKCurrentUserDefaultName)
    private let otherCircleZoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "friends-2"), ownerName: CKCurrentUserDefaultName)
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000.123)
    private let previewBytes = Data("synthetic circle preview bytes".utf8)
    private let motionBytes = Data("synthetic circle motion clip bytes".utf8)
    private let ownKey = Data(repeating: 0x5A, count: 32)

    private var folder: URL!
    private var previewFile: URL!
    private var motionFile: URL!

    private static let dailyTypes: Set<SyncRecordType> = [.circleMeta, .dailyMoment, .dailyReply, .dailyReaction]
    private static let sharedDailyTypes: [SyncRecordType] = [.dailyMoment, .dailyReply, .dailyReaction]
    private static let coupleRitualTypes: [SyncRecordType] = [.memoryStamp, .timeCapsule, .milestoneDate, .wishlistPlace]
    private static let voiceMemoryTypes: [SyncRecordType] = [.voiceMemory]
    private static let legacySharedTypes: [SyncRecordType] = [
        .place, .tag, .trip, .mediaItem, .previewAsset, .memory, .memoryRevision,
        .mediaTag, .favorite, .placeOverride, .userGroup, .userGroupItem,
        .photoNote, .placeNote, .collectionMemory, .comment
    ]
    private static let legacyOwnTypes: [SyncRecordType] = [
        .place, .tag, .trip, .mediaItem, .memory, .memoryRevision,
        .mediaTag, .favorite, .placeOverride, .userGroup, .userGroupItem,
        .photoNote, .placeNote, .collectionMemory, .comment,
        .person, .peopleGroup, .knownPlaceBook, .faceObservation
    ]

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "moments-circle-leak-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        previewFile = folder.appending(path: "preview.jpg")
        motionFile = folder.appending(path: "motion.mov")
        try previewBytes.write(to: previewFile)
        try motionBytes.write(to: motionFile)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - Helpers

    private func assetRef(for data: Data) -> SyncAssetRef {
        SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
    }

    private func assetFile(for ref: SyncAssetRef) -> URL? {
        ref.sha256 == SharedPreview.sha256(motionBytes) ? motionFile : previewFile
    }

    private func storeAsset(_ url: URL) -> SyncAssetRef? {
        (try? Data(contentsOf: url)).map(assetRef(for:))
    }

    private func sampleValue(_ field: SyncFieldSpec, index: Int) -> SyncValue {
        switch field.kind {
        case .string: return .string("synthetic-\(field.name)-\(index)")
        case .int: return .int(index + 10)
        case .double: return .double(1.25 + Double(index) * 0.5)
        case .bool: return .bool(index % 2 == 0)
        case .date: return .date(t0.addingTimeInterval(Double(index * 17)))
        case .data: return .data(Data("bytes-\(field.name)-\(index)".utf8))
        case .reference: return .reference("ref-\(field.name)-\(index)")
        case .asset: return .asset(assetRef(for: field.name == "motionClip" ? motionBytes : previewBytes))
        }
    }

    private func fullRecord(_ type: SyncRecordType, id: String, format: Int? = 1) -> SyncRecord {
        var record = SyncRecord(type: type, id: id)
        for (index, field) in type.spec.fields.enumerated() {
            record.fields[field.name] = sampleValue(field, index: index)
        }
        record.fields[SyncSchema.idField] = .string(id)
        if let format { record.fields[SyncSchema.formatField] = .int(format) }
        return record
    }

    private func encode(
        _ record: SyncRecord,
        space: SyncSpace,
        name: String,
        zone: CKRecordZone.ID,
        systemFields: Data? = nil,
        currentAccountID: String? = nil,
        assetFile overrideAsset: ((SyncAssetRef) -> URL?)? = nil
    ) -> CKRecord? {
        CloudKitRecordCoding.ckRecord(
            from: record, space: space, recordName: name, zoneID: zone,
            systemFields: systemFields, currentAccountID: currentAccountID,
            assetFile: overrideAsset ?? assetFile(for:)
        )
    }

    // MARK: - 1. Every non-daily type blocked outbound in `.circle`

    func testEveryNonDailyTypeIsBlockedOutboundInCircleSpace() throws {
        let nonDaily = SyncRecordType.allCases.filter { !Self.dailyTypes.contains($0) }
        XCTAssertEqual(nonDaily.count, 25)
        XCTAssertEqual(CloudKitRecordCoding.circleAllowedTypes, Self.dailyTypes)
        XCTAssertEqual(SyncWireNames.circleAllowedTypes, Self.dailyTypes)

        for type in nonDaily {
            let id = "blocked-out-\(type.rawValue.lowercased())"
            let record = fullRecord(type, id: id)
            let plainName = SyncRecordName.make(type: type, id: id)
            var assetCalls = 0
            let countingAsset: (SyncAssetRef) -> URL? = { _ in assetCalls += 1; return self.previewFile }

            XCTAssertFalse(CloudKitRecordCoding.canEncode(type, in: .circle, zoneID: circleZoneID))
            XCTAssertNil(encode(record, space: .circle, name: plainName, zone: circleZoneID, assetFile: countingAsset), "\(type.rawValue)")
            XCTAssertEqual(assetCalls, 0, "assetFile must not run for blocked \(type.rawValue)")

            let sourceSpace: SyncSpace = type.spaces.contains(.shared) ? .shared : .own
            let sourceZone = sourceSpace == .shared ? sharedZoneID : ownZoneID
            let sourceName = sourceSpace == .shared ? plainName : OwnZoneRecordName.make(type: type, wireID: id, key: ownKey)
            let legitimate = try XCTUnwrap(encode(record, space: sourceSpace, name: sourceName, zone: sourceZone))
            let archived = CloudKitRecordCoding.encodeSystemFields(legitimate)

            XCTAssertNil(encode(record, space: .circle, name: plainName, zone: circleZoneID, systemFields: archived, assetFile: countingAsset))
            XCTAssertEqual(assetCalls, 0)
        }
    }

    // MARK: - 2. Every non-daily type blocked inbound in `.circle`

    func testEveryNonDailyTypeIsBlockedInboundInCircleSpace() {
        let nonDaily = SyncRecordType.allCases.filter { !Self.dailyTypes.contains($0) }
        XCTAssertEqual(nonDaily.count, 25)

        for type in nonDaily {
            let id = "blocked-in-\(type.rawValue.lowercased())"
            let plainWire = CKRecord(recordType: type.rawValue, recordID: CKRecord.ID(recordName: SyncRecordName.make(type: type, id: id), zoneID: circleZoneID))
            plainWire[SyncSchema.idField] = id as NSString
            plainWire[SyncSchema.formatField] = NSNumber(value: Int64(1))
            plainWire["name"] = "Private" as NSString
            plainWire["mediaID"] = "m-private" as NSString
            plainWire["preview"] = CKAsset(fileURL: previewFile)
            plainWire["avatar"] = CKAsset(fileURL: previewFile)

            let ownWire = CKRecord(recordType: SyncWireNames.ownPrefix + type.rawValue, recordID: CKRecord.ID(recordName: OwnZoneRecordName.make(type: type, wireID: id, key: ownKey), zoneID: circleZoneID))
            ownWire.encryptedValues[SyncSchema.idField] = id as NSString
            ownWire.encryptedValues["name"] = "Private" as NSString
            ownWire.encryptedValues["mediaID"] = "m-private" as NSString
            ownWire["preview"] = CKAsset(fileURL: previewFile)

            var storeCalls = 0
            let countingStore: (URL, SyncRecordType, String) -> SyncAssetRef? = { url, _, _ in storeCalls += 1; return self.storeAsset(url) }
            XCTAssertFalse(CloudKitRecordCoding.canDecode(type, from: plainWire, expectedSpace: .circle))
            XCTAssertNil(CloudKitRecordCoding.syncRecord(from: plainWire, expectedSpace: .circle, storeAsset: countingStore), "plain \(type.rawValue)")
            XCTAssertNil(CloudKitRecordCoding.syncRecord(from: ownWire, expectedSpace: .circle, storeAsset: countingStore), "Own\(type.rawValue)")
            XCTAssertEqual(storeCalls, 0)
            XCTAssertNil(CloudKitRecordCoding.stringField("mediaID", in: plainWire, type: type, space: .circle))
            XCTAssertNil(CloudKitRecordCoding.stringField("name", in: ownWire, type: type, space: .circle))
        }

        let invalidWireNames = [
            "OwnCircleMeta", "OwnDailyMoment", "OwnDailyReply", "OwnDailyReaction",
            SyncSchema.deviceRecordType, "cloudkit.share", "UnknownFutureType"
        ]
        var strayCalls = 0
        for wireName in invalidWireNames {
            let ck = CKRecord(recordType: wireName, recordID: CKRecord.ID(recordName: "bad-\(wireName)", zoneID: circleZoneID))
            ck["preview"] = CKAsset(fileURL: previewFile)
            XCTAssertNil(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .circle) { url, _, _ in strayCalls += 1; return self.storeAsset(url) })
        }
        XCTAssertEqual(strayCalls, 0)
    }

    // MARK: - 3. Circle zoneID blocks non-daily types even when mis-tagged as `.shared`/`.own`/`.ownPreviews`

    func testCircleZoneIDBlocksNonDailyTypesEvenIfMisTaggedWithOtherSpace() {
        let circleZones = [
            circleZoneID,
            CKRecordZone.ID(zoneName: SyncStateStore.circleZonePrefix, ownerName: CKCurrentUserDefaultName),
            CKRecordZone.ID(zoneName: "moments-circle-moments-shared", ownerName: CKCurrentUserDefaultName)
        ]
        let nonDaily = SyncRecordType.allCases.filter { !Self.dailyTypes.contains($0) }

        for zone in circleZones {
            for type in nonDaily {
                let id = "mistagged-\(type.rawValue.lowercased())"
                let record = fullRecord(type, id: id)
                let name = SyncRecordName.make(type: type, id: id)
                var assetCalls = 0

                for space in [SyncSpace.shared, .own, .ownPreviews] {
                    XCTAssertFalse(CloudKitRecordCoding.canEncode(type, in: space, zoneID: zone))
                    XCTAssertNil(encode(record, space: space, name: name, zone: zone, assetFile: { _ in assetCalls += 1; return self.previewFile }))

                    let isOwnSpace = (space == .own || space == .ownPreviews)
                    let wireType = isOwnSpace ? SyncWireNames.ownPrefix + type.rawValue : type.rawValue
                    let ck = CKRecord(recordType: wireType, recordID: CKRecord.ID(recordName: name, zoneID: zone))
                    if isOwnSpace {
                        ck.encryptedValues["mediaID"] = "m-1" as NSString
                    } else {
                        ck["mediaID"] = "m-1" as NSString
                    }
                    ck["preview"] = CKAsset(fileURL: previewFile)
                    XCTAssertNil(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: space) { url, _, _ in assetCalls += 1; return self.storeAsset(url) })
                    XCTAssertNil(CloudKitRecordCoding.stringField("mediaID", in: ck, type: type, space: space))
                }
                XCTAssertEqual(assetCalls, 0)
            }

            for dailyType in Self.dailyTypes {
                let record = fullRecord(dailyType, id: "daily-\(dailyType.rawValue.lowercased())")
                let name = SyncRecordName.make(type: dailyType, id: record.id)
                let ck = CKRecord(recordType: dailyType.rawValue, recordID: CKRecord.ID(recordName: name, zoneID: zone))
                ck[SyncSchema.idField] = record.id as NSString
                ck["remarkText"] = "circle-only text" as NSString
                ck["preview"] = CKAsset(fileURL: previewFile)
                var dailyAssetCalls = 0
                for nonCircleSpace in [SyncSpace.shared, .own, .ownPreviews] {
                    XCTAssertFalse(CloudKitRecordCoding.canEncode(dailyType, in: nonCircleSpace, zoneID: zone))
                    XCTAssertNil(encode(record, space: nonCircleSpace, name: name, zone: zone, assetFile: { _ in dailyAssetCalls += 1; return self.previewFile }))
                    XCTAssertFalse(CloudKitRecordCoding.canDecode(dailyType, from: ck, expectedSpace: nonCircleSpace))
                    XCTAssertNil(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: nonCircleSpace) { url, _, _ in dailyAssetCalls += 1; return self.storeAsset(url) })
                    XCTAssertNil(CloudKitRecordCoding.stringField("remarkText", in: ck, type: dailyType, space: nonCircleSpace))
                }
                XCTAssertEqual(dailyAssetCalls, 0)
            }
        }
    }

    // MARK: - 3b. Table-driven symmetry check for `canEncode` and `canDecode`

    func testCanDecodeAndCanEncodeAreSymmetricAcrossSpacesAndZones() {
        struct Row {
            let type: SyncRecordType
            let space: SyncSpace
            let zoneName: String
            let ownerName: String
            let expected: Bool
        }

        let validCircle = SyncStateStore.circleZoneName(for: "friends-1")
        let malformedCircle = SyncStateStore.circleZonePrefix
        let reservedCircle = "moments-circle-moments-shared"
        let sharedZone = SyncStateStore.defaultZoneName
        let ownZone = SyncStateStore.ownZoneName
        let ownPreviewsZone = SyncStateStore.ownPreviewsZoneName

        let rows: [Row] = [
            // Valid circle zone: only `.circle` + 4 daily types allowed (both owner & participant).
            Row(type: .circleMeta, space: .circle, zoneName: validCircle, ownerName: CKCurrentUserDefaultName, expected: true),
            Row(type: .dailyMoment, space: .circle, zoneName: validCircle, ownerName: CKCurrentUserDefaultName, expected: true),
            Row(type: .dailyReply, space: .circle, zoneName: validCircle, ownerName: "_owner-account-id", expected: true),
            Row(type: .dailyReaction, space: .circle, zoneName: validCircle, ownerName: "_owner-account-id", expected: true),
            Row(type: .mediaItem, space: .circle, zoneName: validCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .person, space: .circle, zoneName: validCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .previewAsset, space: .circle, zoneName: validCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            // Valid circle zone with non-circle space: ALWAYS refused (including daily types).
            Row(type: .dailyMoment, space: .shared, zoneName: validCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .dailyReply, space: .shared, zoneName: validCircle, ownerName: "_owner-account-id", expected: false),
            Row(type: .dailyReaction, space: .shared, zoneName: validCircle, ownerName: "_owner-account-id", expected: false),
            Row(type: .circleMeta, space: .shared, zoneName: validCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .trip, space: .shared, zoneName: validCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .trip, space: .own, zoneName: validCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .previewAsset, space: .ownPreviews, zoneName: validCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            // Malformed & reserved circle zone names: refused in EVERY space (including `.circle` and `.shared`).
            Row(type: .dailyMoment, space: .circle, zoneName: malformedCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .dailyMoment, space: .shared, zoneName: malformedCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .dailyReply, space: .shared, zoneName: malformedCircle, ownerName: "_owner-account-id", expected: false),
            Row(type: .dailyReaction, space: .shared, zoneName: reservedCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .circleMeta, space: .circle, zoneName: reservedCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .mediaItem, space: .shared, zoneName: malformedCircle, ownerName: CKCurrentUserDefaultName, expected: false),
            // Non-circle zones: `.circle` space always refused; `.shared`/`.own`/`.ownPreviews` follow `isPermitted`.
            Row(type: .dailyMoment, space: .circle, zoneName: sharedZone, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .dailyMoment, space: .shared, zoneName: sharedZone, ownerName: CKCurrentUserDefaultName, expected: true),
            Row(type: .dailyMoment, space: .shared, zoneName: sharedZone, ownerName: "_owner-account-id", expected: true),
            Row(type: .circleMeta, space: .shared, zoneName: sharedZone, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .trip, space: .shared, zoneName: sharedZone, ownerName: "_owner-account-id", expected: true),
            Row(type: .person, space: .shared, zoneName: sharedZone, ownerName: CKCurrentUserDefaultName, expected: false),
            Row(type: .person, space: .own, zoneName: ownZone, ownerName: CKCurrentUserDefaultName, expected: true),
            Row(type: .previewAsset, space: .ownPreviews, zoneName: ownPreviewsZone, ownerName: CKCurrentUserDefaultName, expected: true),
            Row(type: .previewAsset, space: .own, zoneName: ownZone, ownerName: CKCurrentUserDefaultName, expected: false)
        ]

        var blockedAssetCalls = 0
        for row in rows {
            let zoneID = CKRecordZone.ID(zoneName: row.zoneName, ownerName: row.ownerName)
            let id = "matrix-\(row.space.rawValue)-\(row.type.rawValue.lowercased())"
            let name = SyncRecordName.make(type: row.type, id: id)
            let isOwn = (row.space == .own || row.space == .ownPreviews)
            let wireType = isOwn ? SyncWireNames.ownPrefix + row.type.rawValue : row.type.rawValue
            let ck = CKRecord(recordType: wireType, recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
            if isOwn {
                ck.encryptedValues[SyncSchema.idField] = id as NSString
                ck.encryptedValues["name"] = "val" as NSString
            } else {
                ck[SyncSchema.idField] = id as NSString
                ck["name"] = "val" as NSString
            }
            ck["preview"] = CKAsset(fileURL: previewFile)

            let enc = CloudKitRecordCoding.canEncode(row.type, in: row.space, zoneID: zoneID)
            let dec = CloudKitRecordCoding.canDecode(row.type, from: ck, expectedSpace: row.space)
            XCTAssertEqual(enc, row.expected, "canEncode \(row.type) in \(row.space) zone=\(row.zoneName) owner=\(row.ownerName)")
            XCTAssertEqual(dec, row.expected, "canDecode \(row.type) in \(row.space) zone=\(row.zoneName) owner=\(row.ownerName)")
            XCTAssertEqual(enc, dec, "encode/decode gate mismatch for \(row.type) in \(row.space) zone=\(row.zoneName)")

            if !row.expected {
                XCTAssertNil(encode(fullRecord(row.type, id: id), space: row.space, name: name, zone: zoneID, assetFile: { _ in blockedAssetCalls += 1; return self.previewFile }))
                XCTAssertNil(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: row.space) { url, _, _ in blockedAssetCalls += 1; return self.storeAsset(url) })
                XCTAssertNil(CloudKitRecordCoding.stringField("name", in: ck, type: row.type, space: row.space))
            }
        }
        XCTAssertEqual(blockedAssetCalls, 0)
    }

    // MARK: - 4. `.circle` rejects non-circle and malformed zone names outbound & inbound

    func testCircleSpaceRejectsNonCircleAndMalformedZoneNames() {
        let invalidZoneNames = [
            SyncStateStore.defaultZoneName, SyncStateStore.ownZoneName, SyncStateStore.ownPreviewsZoneName,
            SyncStateStore.circleZonePrefix, "moments-circle-   ", "moments-circle-bad id",
            "moments-circle-moments-shared", "moments-circle-moments-own",
            "moments-circle-moments-own-previews", "moments-circle-moments-circle-nested",
            "Moments", "other-zone"
        ]
        var assetCalls = 0
        for zoneName in invalidZoneNames {
            let badZone = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
            for type in Self.dailyTypes {
                let id = "bad-zone-\(type.rawValue.lowercased())"
                let name = SyncRecordName.make(type: type, id: id)
                XCTAssertNil(encode(fullRecord(type, id: id), space: .circle, name: name, zone: badZone, assetFile: { _ in assetCalls += 1; return self.previewFile }))

                let ck = CKRecord(recordType: type.rawValue, recordID: CKRecord.ID(recordName: name, zoneID: badZone))
                ck[SyncSchema.idField] = id as NSString
                ck["preview"] = CKAsset(fileURL: previewFile)
                XCTAssertNil(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .circle) { url, _, _ in assetCalls += 1; return self.storeAsset(url) })
            }
        }
        XCTAssertEqual(assetCalls, 0)
    }

    // MARK: - 5. Cross-zone `systemFields` cannot divert records across zones

    func testCrossZoneSystemFieldsCannotSmuggleRecordsAcrossZones() throws {
        let moment = fullRecord(.dailyMoment, id: "dm-smuggle")
        let momentName = SyncRecordName.make(type: .dailyMoment, id: moment.id)
        let circleOneCK = try XCTUnwrap(encode(moment, space: .circle, name: momentName, zone: circleZoneID))
        let circleOneSys = CloudKitRecordCoding.encodeSystemFields(circleOneCK)

        let sharedCK = try XCTUnwrap(encode(moment, space: .shared, name: momentName, zone: sharedZoneID, systemFields: circleOneSys))
        XCTAssertEqual(sharedCK.recordID.zoneID, sharedZoneID)

        let circleTwoCK = try XCTUnwrap(encode(moment, space: .circle, name: momentName, zone: otherCircleZoneID, systemFields: circleOneSys))
        XCTAssertEqual(circleTwoCK.recordID.zoneID, otherCircleZoneID)

        let spoofedMedia = CKRecord(recordType: SyncRecordType.mediaItem.rawValue, recordID: CKRecord.ID(recordName: "MediaItem-m1", zoneID: circleZoneID))
        let mediaCK = try XCTUnwrap(encode(fullRecord(.mediaItem, id: "m1"), space: .shared, name: "MediaItem-m1", zone: sharedZoneID, systemFields: CloudKitRecordCoding.encodeSystemFields(spoofedMedia)))
        XCTAssertEqual(mediaCK.recordID.zoneID, sharedZoneID)

        let device = SyncDeviceRegistration(deviceID: "11223344-5566-7788-99AA-BBCCDDEEFF00", platform: "macOS", appVersion: "1.0.2 (1)", reads: 1, writes: 1, lastSeen: t0)
        let circleDevice = CloudKitRecordCoding.ckRecord(device: device, zoneID: circleZoneID, systemFields: nil)
        let sharedDevice = CloudKitRecordCoding.ckRecord(device: device, zoneID: sharedZoneID, systemFields: CloudKitRecordCoding.encodeSystemFields(circleDevice))
        XCTAssertEqual(sharedDevice.recordID.zoneID, sharedZoneID)
    }

    // MARK: - 5b. Private-zone `ownerName` normalization (`CKCurrentUserDefaultName` <-> `currentAccountID`)

    func testPrivateZoneOwnerNameNormalizationPreservesSystemFieldsWhileBlockingOtherOwners() throws {
        let currentUser = "_owner-real-record-name"
        let otherUser = "_partner-real-record-name"
        let defaultSharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let resolvedSharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: currentUser)
        let partnerSharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: otherUser)
        let defaultOwnZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let resolvedOwnZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: currentUser)

        let serverTrip = CKRecord(recordType: SyncRecordType.trip.rawValue, recordID: CKRecord.ID(recordName: "Trip-legacy-name", zoneID: resolvedSharedZone))
        let serverSysFields = CloudKitRecordCoding.encodeSystemFields(serverTrip)

        // Unknown currentAccountID (nil or blank): keeps strict equality and rejects ownerName mismatch.
        let strictNil = try XCTUnwrap(encode(fullRecord(.trip, id: "t1"), space: .shared, name: "Trip-t1", zone: defaultSharedZone, systemFields: serverSysFields, currentAccountID: nil))
        XCTAssertEqual(strictNil.recordID.zoneID, defaultSharedZone)
        XCTAssertEqual(strictNil.recordID.recordName, "Trip-t1")

        let strictBlank = try XCTUnwrap(encode(fullRecord(.trip, id: "t1"), space: .shared, name: "Trip-t1", zone: defaultSharedZone, systemFields: serverSysFields, currentAccountID: "   "))
        XCTAssertEqual(strictBlank.recordID.recordName, "Trip-t1")

        // Known currentAccountID: preserves archived systemFields in both directions (resolved -> default and default -> resolved).
        let normalizedForward = try XCTUnwrap(encode(fullRecord(.trip, id: "t1"), space: .shared, name: "Trip-t1", zone: defaultSharedZone, systemFields: serverSysFields, currentAccountID: currentUser))
        XCTAssertEqual(normalizedForward.recordID.recordName, "Trip-legacy-name")
        XCTAssertEqual(CloudKitRecordCoding.encodeSystemFields(normalizedForward), serverSysFields)

        let defaultTrip = CKRecord(recordType: SyncRecordType.trip.rawValue, recordID: CKRecord.ID(recordName: "Trip-default-legacy", zoneID: defaultSharedZone))
        let defaultSysFields = CloudKitRecordCoding.encodeSystemFields(defaultTrip)
        let normalizedReverse = try XCTUnwrap(encode(fullRecord(.trip, id: "t1"), space: .shared, name: "Trip-t1", zone: resolvedSharedZone, systemFields: defaultSysFields, currentAccountID: currentUser))
        XCTAssertEqual(normalizedReverse.recordID.recordName, "Trip-default-legacy")
        XCTAssertEqual(CloudKitRecordCoding.encodeSystemFields(normalizedReverse), defaultSysFields)

        // Same normalization for `.own` private zone.
        let serverOwnTrip = CKRecord(recordType: SyncWireNames.ownPrefix + SyncRecordType.trip.rawValue, recordID: CKRecord.ID(recordName: "ok-legacy-own", zoneID: resolvedOwnZone))
        let ownSysFields = CloudKitRecordCoding.encodeSystemFields(serverOwnTrip)
        let normalizedOwn = try XCTUnwrap(encode(fullRecord(.trip, id: "t1"), space: .own, name: "ok-new-own", zone: defaultOwnZone, systemFields: ownSysFields, currentAccountID: currentUser))
        XCTAssertEqual(normalizedOwn.recordID.recordName, "ok-legacy-own")
        XCTAssertEqual(CloudKitRecordCoding.encodeSystemFields(normalizedOwn), ownSysFields)

        // Device record: strict when currentAccountID is nil, normalized when currentAccountID matches.
        let device = SyncDeviceRegistration(deviceID: "11223344-5566-7788-99AA-BBCCDDEEFF00", platform: "macOS", appVersion: "1.0.2 (1)", reads: 1, writes: 1, lastSeen: t0)
        let serverDevice = CKRecord(recordType: SyncSchema.deviceRecordType, recordID: CKRecord.ID(recordName: "SyncDevice-legacy", zoneID: resolvedSharedZone))
        let serverDeviceSys = CloudKitRecordCoding.encodeSystemFields(serverDevice)

        let strictDevice = CloudKitRecordCoding.ckRecord(device: device, zoneID: defaultSharedZone, systemFields: serverDeviceSys)
        XCTAssertEqual(strictDevice.recordID.recordName, device.recordName)

        let normalizedDevice = CloudKitRecordCoding.ckRecord(device: device, zoneID: defaultSharedZone, systemFields: serverDeviceSys, currentAccountID: currentUser)
        XCTAssertEqual(normalizedDevice.recordID.recordName, "SyncDevice-legacy")
        XCTAssertEqual(CloudKitRecordCoding.encodeSystemFields(normalizedDevice), serverDeviceSys)

        // Different owner in the same zoneName MUST remain blocked (both records and device records, and across circle owners).
        let partnerTrip = CKRecord(recordType: SyncRecordType.trip.rawValue, recordID: CKRecord.ID(recordName: "Trip-partner-legacy", zoneID: partnerSharedZone))
        let isolatedTrip = try XCTUnwrap(encode(fullRecord(.trip, id: "t1"), space: .shared, name: "Trip-t1", zone: defaultSharedZone, systemFields: CloudKitRecordCoding.encodeSystemFields(partnerTrip), currentAccountID: currentUser))
        XCTAssertEqual(isolatedTrip.recordID.zoneID, defaultSharedZone)
        XCTAssertEqual(isolatedTrip.recordID.recordName, "Trip-t1")

        let partnerDevice = CKRecord(recordType: SyncSchema.deviceRecordType, recordID: CKRecord.ID(recordName: "SyncDevice-partner", zoneID: partnerSharedZone))
        let isolatedDevice = CloudKitRecordCoding.ckRecord(device: device, zoneID: defaultSharedZone, systemFields: CloudKitRecordCoding.encodeSystemFields(partnerDevice), currentAccountID: currentUser)
        XCTAssertEqual(isolatedDevice.recordID.zoneID, defaultSharedZone)
        XCTAssertEqual(isolatedDevice.recordID.recordName, device.recordName)

        let aliceCircle = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "same-id"), ownerName: "_alice")
        let bobCircle = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "same-id"), ownerName: "_bob")
        let aliceMoment = CKRecord(recordType: SyncRecordType.dailyMoment.rawValue, recordID: CKRecord.ID(recordName: "DailyMoment-alice", zoneID: aliceCircle))
        let isolatedCircle = try XCTUnwrap(encode(fullRecord(.dailyMoment, id: "dm1"), space: .circle, name: "DailyMoment-dm1", zone: bobCircle, systemFields: CloudKitRecordCoding.encodeSystemFields(aliceMoment), currentAccountID: currentUser))
        XCTAssertEqual(isolatedCircle.recordID.zoneID, bobCircle)
        XCTAssertEqual(isolatedCircle.recordID.recordName, "DailyMoment-dm1")

        // Different zoneName MUST remain blocked even when ownerName normalizes to currentUser.
        let crossZoneOwnToShared = try XCTUnwrap(encode(fullRecord(.trip, id: "t1"), space: .shared, name: "Trip-t1", zone: defaultSharedZone, systemFields: CloudKitRecordCoding.encodeSystemFields(CKRecord(recordType: SyncRecordType.trip.rawValue, recordID: CKRecord.ID(recordName: "Trip-wrong-zone", zoneID: resolvedOwnZone))), currentAccountID: currentUser))
        XCTAssertEqual(crossZoneOwnToShared.recordID.zoneID, defaultSharedZone)
        XCTAssertEqual(crossZoneOwnToShared.recordID.recordName, "Trip-t1")
    }

    // MARK: - 6. All four daily types pass cleanly in `.circle` and strip private fields

    func testAllFourDailyTypesRoundTripInCircleWithoutEncryptionOrPrivateFields() throws {
        let forbidden: [String: SyncValue] = [
            "latitude": .double(31.23), "longitude": .double(121.47),
            "personID": .string("person-secret"), "faceID": .string("face-secret"),
            "embedding": .data(Data([1, 2, 3, 4])), "originalFileName": .string("IMG_9999.HEIC"),
            "photosLocalIdentifier": .string("LOCAL-ID"), "promotedMediaID": .string("media-local-1")
        ]

        for type in [SyncRecordType.circleMeta, .dailyMoment, .dailyReply, .dailyReaction] {
            let id = "daily-\(type.rawValue.lowercased())"
            let clean = fullRecord(type, id: id, format: 1)
            var stuffed = clean
            for (k, v) in forbidden { stuffed.fields[k] = v }
            let name = SyncRecordName.make(type: type, id: id)

            let ck = try XCTUnwrap(encode(stuffed, space: .circle, name: name, zone: circleZoneID), "\(type.rawValue)")
            XCTAssertEqual(ck.recordType, type.rawValue)
            XCTAssertEqual(ck.recordID.zoneID, circleZoneID)
            XCTAssertTrue(ck.encryptedValues.allKeys().isEmpty)
            XCTAssertEqual(Set(ck.allKeys()), type.spec.fieldNames.union([SyncSchema.idField, SyncSchema.formatField]))
            for key in forbidden.keys { XCTAssertNil(ck[key]) }

            ck["latitude"] = NSNumber(value: 31.23)
            ck["personID"] = "person-secret" as NSString

            var capturedAssets: [(SyncRecordType, String)] = []
            let decoded = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .circle) { url, assetType, recordID in
                capturedAssets.append((assetType, recordID))
                return self.storeAsset(url)
            })
            XCTAssertEqual(decoded.type, type)
            XCTAssertEqual(decoded.id, name)
            XCTAssertEqual(decoded.fields, clean.fields)
            if type == .dailyMoment {
                XCTAssertEqual(capturedAssets.count, 2)
                XCTAssertTrue(capturedAssets.allSatisfy { $0.0 == .dailyMoment && $0.1 == id })
            }

            let sysFields = CloudKitRecordCoding.encodeSystemFields(ck)
            var updated = clean
            if type == .dailyMoment { updated.fields["remarkText"] = nil }
            let updatedCK = try XCTUnwrap(encode(updated, space: .circle, name: name, zone: circleZoneID, systemFields: sysFields))
            XCTAssertEqual(updatedCK.recordID, ck.recordID)
            if type == .dailyMoment {
                XCTAssertNil(updatedCK["remarkText"])
                XCTAssertTrue(Set(updatedCK.changedKeys()).contains("remarkText"))
            }

            XCTAssertNil(encode(clean, space: .own, name: name, zone: ownZoneID))
            XCTAssertNil(encode(clean, space: .ownPreviews, name: name, zone: ownPreviewsZoneID))
            if type == .circleMeta {
                XCTAssertNil(encode(clean, space: .shared, name: name, zone: sharedZoneID))
                XCTAssertNil(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .shared) { url, _, _ in self.storeAsset(url) })
            } else {
                let sharedCK = try XCTUnwrap(encode(clean, space: .shared, name: name, zone: sharedZoneID))
                XCTAssertEqual(sharedCK.recordID.zoneID, sharedZoneID)
                XCTAssertTrue(sharedCK.encryptedValues.allKeys().isEmpty)
            }
        }
    }

    // MARK: - 7. `.shared`, `.own`, and `.ownPreviews` encoding matches `main` byte-for-byte

    func testSharedOwnAndOwnPreviewsEncodingMatchesMainByteForByte() throws {
        let preV14Types = SyncRecordType.allCases.filter { $0 != .voiceMemory }
        XCTAssertEqual(preV14Types.count, 28)
        for type in preV14Types {
            XCTAssertFalse(
                type.spec.fields.contains { $0.kind == .asset && $0.merge == .immutable },
                "\(type.rawValue) has no immutable asset field, so mainReferenceCKRecord's immutable-asset update skip is a no-op for all 28 pre-V14 types"
            )
        }
        let allSharedTypes = Self.legacySharedTypes + Self.sharedDailyTypes + Self.coupleRitualTypes + Self.voiceMemoryTypes
        XCTAssertEqual(
            Set(allSharedTypes),
            Set(SyncRecordType.allCases.filter { $0.spaces.contains(.shared) }),
            "parity suite must cover every .shared type including daily records"
        )
        for type in allSharedTypes {
            try assertEncodingMatchesMain(type: type, space: .shared, zone: sharedZoneID, checkConvenience: true)
            try assertEncodingMatchesMain(type: type, space: .shared, zone: participantSharedZoneID, checkConvenience: true)
        }
        for type in Self.legacyOwnTypes + Self.coupleRitualTypes + Self.voiceMemoryTypes {
            try assertEncodingMatchesMain(type: type, space: .own, zone: ownZoneID, checkConvenience: false)
        }
        try assertEncodingMatchesMain(type: .previewAsset, space: .ownPreviews, zone: ownPreviewsZoneID, checkConvenience: false)

        let device = SyncDeviceRegistration(deviceID: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0", platform: "macOS", appVersion: "1.0.2 (1)", reads: 1, writes: 1, lastSeen: t0)
        for deviceZone in [sharedZoneID, participantSharedZoneID, ownZoneID] {
            let actualDevice = CloudKitRecordCoding.ckRecord(device: device, zoneID: deviceZone, systemFields: nil)
            let expectedDevice = mainReferenceDeviceCKRecord(device: device, zoneID: deviceZone, systemFields: nil)
            XCTAssertEqual(try canonicalWireBytes(of: actualDevice), try canonicalWireBytes(of: expectedDevice), "fresh device in \(deviceZone)")

            // Non-nil `systemFields` update: archive a legacy device record name in the same zone so
            // dropping `systemFields` immediately breaks `canonicalWireBytes` (and `recordID.recordName`).
            let legacyDeviceRecord = CKRecord(recordType: SyncSchema.deviceRecordType, recordID: CKRecord.ID(recordName: "SyncDevice-legacy-\(deviceZone.ownerName)", zoneID: deviceZone))
            let deviceSysFields = CloudKitRecordCoding.encodeSystemFields(legacyDeviceRecord)
            let actualUpdatedDevice = CloudKitRecordCoding.ckRecord(device: device, zoneID: deviceZone, systemFields: deviceSysFields)
            let expectedUpdatedDevice = mainReferenceDeviceCKRecord(device: device, zoneID: deviceZone, systemFields: deviceSysFields)
            XCTAssertEqual(actualUpdatedDevice.recordID.recordName, legacyDeviceRecord.recordID.recordName, "device save must reuse matching systemFields in \(deviceZone)")
            XCTAssertEqual(try canonicalWireBytes(of: actualUpdatedDevice), try canonicalWireBytes(of: expectedUpdatedDevice), "updated device in \(deviceZone)")
        }
    }

    private func assertEncodingMatchesMain(type: SyncRecordType, space: SyncSpace, zone: CKRecordZone.ID, checkConvenience: Bool) throws {
        let id = "main-\(space.rawValue)-\(type.rawValue.lowercased())"
        let name = (space == .shared)
            ? SyncRecordName.make(type: type, id: id)
            : OwnZoneRecordName.make(type: type, wireID: id, key: ownKey)
        let stamped = fullRecord(type, id: id, format: 2)

        let actual = try XCTUnwrap(encode(stamped, space: space, name: name, zone: zone))
        let expected = try mainReferenceCKRecord(from: stamped, space: space, recordName: name, zoneID: zone, systemFields: nil)
        XCTAssertEqual(try canonicalWireBytes(of: actual), try canonicalWireBytes(of: expected), "\(space) fresh \(type.rawValue) owner=\(zone.ownerName)")
        XCTAssertEqual(CloudKitRecordCoding.format(of: actual), 2)

        if checkConvenience {
            let convenience = CloudKitRecordCoding.ckRecord(from: stamped, recordName: name, zoneID: zone, systemFields: nil, assetFile: assetFile(for:))
            XCTAssertEqual(try canonicalWireBytes(of: convenience), try canonicalWireBytes(of: expected), ".shared convenience \(type.rawValue) owner=\(zone.ownerName)")
        }

        // Archive `systemFields` with a distinct legacy recordName in the same `zoneID` (matching
        // `CloudSyncEngine.swift`'s recordName-preservation contract) so any accidental drop of
        // `systemFields` immediately fails `canonicalWireBytes` (via `recordID.recordName` and
        // `encodeSystemFields` bytes).
        let legacyName = "legacy-\(name)"
        let wireType = try XCTUnwrap(SyncWireNames.recordTypeName(type, in: space))
        let legacyBase = CKRecord(recordType: wireType, recordID: CKRecord.ID(recordName: legacyName, zoneID: zone))
        let sysFields = CloudKitRecordCoding.encodeSystemFields(legacyBase)
        var edited = fullRecord(type, id: id, format: nil)
        if let clearField = type.spec.fields.first(where: { $0.kind != .asset }) { edited.fields[clearField.name] = nil }
        edited.fields["originalFileName"] = .string("IMG_LOCAL.HEIC")

        let actualUpdated = try XCTUnwrap(encode(edited, space: space, name: name, zone: zone, systemFields: sysFields))
        let expectedUpdated = try mainReferenceCKRecord(from: edited, space: space, recordName: name, zoneID: zone, systemFields: sysFields)
        XCTAssertEqual(actualUpdated.recordID.recordName, legacyName, "\(space) update must reuse systemFields for \(type.rawValue) owner=\(zone.ownerName)")
        XCTAssertEqual(try canonicalWireBytes(of: actualUpdated), try canonicalWireBytes(of: expectedUpdated), "\(space) update \(type.rawValue) owner=\(zone.ownerName)")

        let decoded = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: actual, expectedSpace: space) { url, _, _ in self.storeAsset(url) })
        XCTAssertEqual(decoded.type, type)
        XCTAssertEqual(decoded.id, name)
        XCTAssertEqual(decoded.fields, stamped.fields)
    }

    private func mainReferenceDeviceCKRecord(device: SyncDeviceRegistration, zoneID: CKRecordZone.ID, systemFields: Data?) -> CKRecord {
        let ckRecord = systemFields.flatMap(CloudKitRecordCoding.decodeSystemFields)
            ?? CKRecord(recordType: SyncSchema.deviceRecordType, recordID: CKRecord.ID(recordName: device.recordName, zoneID: zoneID))
        for (name, value) in device.fields {
            switch value {
            case .string(let s), .reference(let s): ckRecord[name] = s as NSString
            case .int(let i): ckRecord[name] = NSNumber(value: Int64(i))
            case .double(let d): ckRecord[name] = NSNumber(value: d)
            case .bool(let b): ckRecord[name] = NSNumber(value: b)
            case .date(let date): ckRecord[name] = date as NSDate
            case .data(let data): ckRecord[name] = data as NSData
            case .asset: ckRecord[name] = nil
            }
        }
        return ckRecord
    }

    // MARK: - Reference `main` encoder & canonical byte serializer

    private func mainReferenceCKRecord(from record: SyncRecord, space: SyncSpace, recordName: String, zoneID: CKRecordZone.ID, systemFields: Data?) throws -> CKRecord {
        let wireType: String
        let encrypted: Set<String>
        switch space {
        case .shared:
            wireType = record.type.rawValue
            encrypted = []
        case .own, .ownPreviews:
            wireType = "Own" + record.type.rawValue
            encrypted = Set(record.type.spec.fields.filter { $0.kind != .asset }.map(\.name))
                .union([SyncSchema.idField, SyncSchema.formatField])
        case .circle:
            throw XCTSkip("reference encoder only models main spaces")
        }

        let ckRecord: CKRecord
        let reusedSystemFields: Bool
        if let decoded = systemFields.flatMap(CloudKitRecordCoding.decodeSystemFields), decoded.recordType == wireType {
            ckRecord = decoded
            reusedSystemFields = true
        } else {
            ckRecord = CKRecord(recordType: wireType, recordID: CKRecord.ID(recordName: recordName, zoneID: zoneID))
            reusedSystemFields = false
        }

        func mainValue(_ value: SyncValue?) -> CKRecordValue? {
            guard let value else { return nil }
            switch value {
            case .string(let s), .reference(let s): return s as NSString
            case .int(let i): return NSNumber(value: Int64(i))
            case .double(let d): return NSNumber(value: d)
            case .bool(let b): return NSNumber(value: b)
            case .date(let date): return date as NSDate
            case .data(let data): return data as NSData
            case .asset(let ref): return assetFile(for: ref).map { CKAsset(fileURL: $0) }
            }
        }
        func write(_ value: CKRecordValue?, forKey key: String) {
            if encrypted.contains(key) { ckRecord.encryptedValues[key] = value } else { ckRecord[key] = value }
        }
        for field in record.type.spec.fields {
            if reusedSystemFields && field.kind == .asset && field.merge == .immutable { continue }
            write(mainValue(record.fields[field.name]), forKey: field.name)
        }
        write(record.fields[SyncSchema.idField]?.stringValue as NSString?, forKey: SyncSchema.idField)
        if let format = record.fields[SyncSchema.formatField]?.intValue {
            write(NSNumber(value: Int64(format)), forKey: SyncSchema.formatField)
        }
        return ckRecord
    }

    private func canonicalWireBytes(of record: CKRecord) throws -> Data {
        var out = Data()
        func appendTag(_ tag: String) { out.append(Data(tag.utf8)); out.append(0x00) }
        func appendBytes(_ bytes: Data) {
            var len = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
            out.append(bytes)
        }
        func appendString(_ value: String) { appendBytes(Data(value.utf8)) }
        func appendRaw(_ raw: Any?) throws {
            guard let raw else { appendTag("nil"); return }
            if let asset = raw as? CKAsset {
                appendTag("asset")
                appendString(asset.fileURL?.path ?? "")
                appendBytes(try asset.fileURL.map { try Data(contentsOf: $0) } ?? Data())
            } else if let str = raw as? String {
                appendTag("string"); appendString(str)
            } else if let date = raw as? Date {
                appendTag("date")
                var bits = date.timeIntervalSinceReferenceDate.bitPattern.bigEndian
                withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
            } else if let data = raw as? Data {
                appendTag("data"); appendBytes(data)
            } else if let num = raw as? NSNumber {
                if CFGetTypeID(num) == CFBooleanGetTypeID() {
                    appendTag("bool"); out.append(num.boolValue ? 1 : 0)
                } else {
                    let objCType = String(cString: num.objCType)
                    appendTag("number:\(objCType)")
                    if objCType == "d" || objCType == "f" {
                        var bits = num.doubleValue.bitPattern.bigEndian
                        withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
                    } else {
                        var val = num.int64Value.bigEndian
                        withUnsafeBytes(of: &val) { out.append(contentsOf: $0) }
                    }
                }
            } else {
                XCTFail("unexpected CKRecord value type: \(type(of: raw))")
            }
        }

        appendTag("header")
        appendString(record.recordType)
        appendString(record.recordID.recordName)
        appendString(record.recordID.zoneID.zoneName)
        appendString(record.recordID.zoneID.ownerName)
        appendTag("changeTag")
        appendString(record.recordChangeTag ?? "")
        appendTag("systemFields")
        appendBytes(CloudKitRecordCoding.encodeSystemFields(record))

        appendTag("plain")
        let encryptedSet = Set(record.encryptedValues.allKeys())
        for key in record.allKeys().sorted() where !encryptedSet.contains(key) {
            appendString(key); try appendRaw(record[key])
        }
        appendTag("encrypted")
        for key in record.encryptedValues.allKeys().sorted() {
            appendString(key); try appendRaw(record.encryptedValues[key])
        }
        appendTag("changed")
        for key in record.changedKeys().sorted() { appendString(key) }
        appendTag("encryptedChanged")
        for key in record.encryptedValues.changedKeys().sorted() { appendString(key) }
        return out
    }
}
