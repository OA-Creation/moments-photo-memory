import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Verifies backward compatibility when unknown record types appear in
/// `moments-shared` (mirroring what 1.0.2 devices see when a newer device
/// writes `DailyMoment` / `DailyReply` / `DailyReaction`), and verifies
/// `CloudKitRecordCoding` encryption & isolation rules for `.circle`.
final class CircleCompatibilityAndCodingTests: XCTestCase {
    private var folder: URL!
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let circleZoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "circle-1"), ownerName: CKCurrentUserDefaultName)
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000.123)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "moments-circle-compat-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// Simulates an older client receiving an unknown record type (and deletion
    /// of an unknown record type) mixed into the same `moments-shared` fetch
    /// batch as valid library records. The unknown type must be skipped
    /// silently without throwing, without blocking the batch, without raising
    /// `needsUpdate`, and without deleting any existing local data.
    @MainActor
    func testUnknownRecordTypeAndDeletionInSharedZoneAreSafelySkippedWhileValidRecordsApply() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let existingTrip = Trip(id: "existing-trip-1", name: "Existing Trip")
        container.mainContext.insert(existingTrip)
        try container.mainContext.save()

        let accounts = SyncAccountMap(currentAccountID: "_partner", partnerAccountID: "_owner")
        let stateFolder = folder.appending(path: "shared-state", directoryHint: .isDirectory)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews", directoryHint: .isDirectory))
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: stateFolder,
                    phonePushOnly: false
                )
            ],
            accounts: accounts,
            previews: previews
        )

        // Unknown future record type in `moments-shared` stamped with format 1.
        let unknownRecord = CKRecord(
            recordType: "FutureUnknownDailyCard",
            recordID: CKRecord.ID(recordName: "FutureUnknownDailyCard-u1", zoneID: sharedZoneID)
        )
        unknownRecord["mid"] = "u1" as NSString
        unknownRecord["fmt"] = NSNumber(value: Int64(1))
        unknownRecord["remarkText"] = "Synthetic future note" as NSString

        // Confirm coding layer returns nil for the unknown type without error.
        XCTAssertNil(CloudKitRecordCoding.syncRecord(from: unknownRecord, expectedSpace: .shared, storeAsset: { _, _, _ in nil }))

        // Valid Trip + MediaItem + Memory in the exact same fetched batch.
        var tripSync = SyncRecord(type: .trip, id: "arrived-trip-1")
        tripSync["name"] = .string("Arrived Shared Trip")
        tripSync["updatedAt"] = .date(t0)
        tripSync["updatedBy"] = .string("_owner")
        tripSync[SyncSchema.idField] = .string("arrived-trip-1")
        tripSync[SyncSchema.formatField] = .int(1)

        var mediaSync = SyncRecord(type: .mediaItem, id: "arrived-photo-1")
        mediaSync["kindRaw"] = .string("photo")
        mediaSync["width"] = .int(1200)
        mediaSync["height"] = .int(900)
        mediaSync["isScreenshot"] = .bool(false)
        mediaSync["tripID"] = .reference("arrived-trip-1")
        mediaSync["ownerAccountID"] = .string("_owner")
        mediaSync["updatedAt"] = .date(t0)
        mediaSync["updatedBy"] = .string("_owner")
        mediaSync[SyncSchema.idField] = .string("arrived-photo-1")
        mediaSync[SyncSchema.formatField] = .int(1)

        var memorySync = SyncRecord(type: .memory, id: "arrived-memory-1")
        memorySync["mediaID"] = .reference("arrived-photo-1")
        memorySync["text"] = .string("Valid memory in same batch")
        memorySync["authorAccountID"] = .string("_owner")
        memorySync["createdAt"] = .date(t0)
        memorySync["revision"] = .int(1)
        memorySync["updatedAt"] = .date(t0)
        memorySync["updatedBy"] = .string("_owner")
        memorySync[SyncSchema.idField] = .string("arrived-memory-1")
        memorySync[SyncSchema.formatField] = .int(1)

        let tripCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: tripSync, space: .shared, recordName: "Trip-arrived-trip-1",
            zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let mediaCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: mediaSync, space: .shared, recordName: "MediaItem-arrived-photo-1",
            zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let memoryCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: memorySync, space: .shared, recordName: "Memory-arrived-memory-1",
            zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
        ))

        let unknownDeletion = (
            id: CKRecord.ID(recordName: "FutureUnknownDailyCard-u0", zoneID: sharedZoneID),
            type: "FutureUnknownDailyCard"
        )

        await engine.testApplyFetched(
            modifications: [unknownRecord, tripCK, mediaCK, memoryCK],
            deletions: [unknownDeletion]
        )

        // Verify the engine raised no trouble and did not halt sync (`needsUpdate == false`).
        let status = await engine.status(for: .shared)
        XCTAssertNil(status.trouble, "unknown record type must not record a sync trouble")
        XCTAssertFalse(status.needsUpdate, "format-1 unknown record type must not trigger needsUpdate")

        // Verify existing local data stays intact and all valid records in the batch applied cleanly.
        let verifyContext = ModelContext(container)
        let trips = try verifyContext.fetch(FetchDescriptor<Trip>(sortBy: [SortDescriptor(\.id)]))
        XCTAssertEqual(trips.map(\.id), ["arrived-trip-1", "existing-trip-1"])
        let items = try verifyContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.map(\.id), ["arrived-photo-1"])
        let memories = try verifyContext.fetch(FetchDescriptor<Memory>())
        XCTAssertEqual(memories.map(\.text), ["Valid memory in same batch"])
    }

    func testCircleSpaceCloudKitCodingRoundTripsUnencryptedAndBlocksLibraryAndPeopleTypes() throws {
        let previewFile = folder.appending(path: "preview.jpg")
        let previewBytes = Data("synthetic daily preview".utf8)
        try previewBytes.write(to: previewFile)
        let ref = SyncAssetRef(sha256: SharedPreview.sha256(previewBytes), byteCount: previewBytes.count, pixelWidth: 0, pixelHeight: 0)
        let storeAsset: (URL, SyncRecordType, String) -> SyncAssetRef? = { url, _, _ in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
        }

        // 1. All four circle-allowed types encode & decode cleanly in `.circle` with zero encryptedValues.
        let circleRecords: [SyncRecord] = [
            SyncRecord(type: .circleMeta, id: "circle-1", fields: [
                "name": .string("Coffee Friends"),
                "kindRaw": .string("group"),
                "iconGlyph": .string("cup.and.saucer"),
                "ownerAccountID": .string("_owner"),
                "memberNamesJSON": .string("{}"),
                "createdAt": .date(t0),
                "updatedAt": .date(t0),
                SyncSchema.idField: .string("circle-1"),
                SyncSchema.formatField: .int(1)
            ]),
            SyncRecord(type: .dailyMoment, id: "dm-1", fields: [
                "authorAccountID": .string("_owner"),
                "authorDisplayName": .string("Owner"),
                "captureDate": .date(t0),
                "createdAt": .date(t0),
                "updatedAt": .date(t0),
                "preview": .asset(ref),
                "mediaKindRaw": .string("photo"),
                "originalContentHash": .string("sha256-synthetic"),
                "placeName": .string("Synthetic Cafe"),
                "remarkText": .string("Morning light"),
                SyncSchema.idField: .string("dm-1"),
                SyncSchema.formatField: .int(1)
            ]),
            SyncRecord(type: .dailyReply, id: "dr-1", fields: [
                "dailyMomentID": .reference("dm-1"),
                "authorAccountID": .string("_partner"),
                "authorDisplayName": .string("Partner"),
                "text": .string("Love this"),
                "createdAt": .date(t0),
                "updatedAt": .date(t0),
                SyncSchema.idField: .string("dr-1"),
                SyncSchema.formatField: .int(1)
            ]),
            SyncRecord(type: .dailyReaction, id: "dm-1:_partner", fields: [
                "dailyMomentID": .reference("dm-1"),
                "accountID": .string("_partner"),
                "isLiked": .bool(true),
                "changedAt": .date(t0),
                SyncSchema.idField: .string("dm-1:_partner"),
                SyncSchema.formatField: .int(1)
            ])
        ]

        for record in circleRecords {
            let name = SyncRecordName.make(type: record.type, id: record.id)
            let ck = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: record,
                space: .circle,
                recordName: name,
                zoneID: circleZoneID,
                systemFields: nil,
                assetFile: { _ in previewFile }
            ), "\(record.type.rawValue) must encode in .circle")

            XCTAssertEqual(ck.recordType, record.type.rawValue)
            XCTAssertTrue(ck.encryptedValues.allKeys().isEmpty, "\(record.type.rawValue) in .circle must never populate encryptedValues")

            let decoded = try XCTUnwrap(
                CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .circle, storeAsset: storeAsset),
                "\(record.type.rawValue) must decode in .circle"
            )
            XCTAssertEqual(decoded.type, record.type)
            XCTAssertEqual(decoded.fields, record.fields)

            // DailyMoment / DailyReply / DailyReaction also round-trip in `.shared`, whereas CircleMeta is rejected.
            if record.type == .circleMeta {
                XCTAssertNil(CloudKitRecordCoding.ckRecord(
                    from: record, space: .shared, recordName: name, zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
                ))
                XCTAssertNil(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .shared, storeAsset: storeAsset))
            } else {
                let sharedDecoded = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .shared, storeAsset: storeAsset))
                XCTAssertEqual(sharedDecoded.fields, record.fields)
            }
        }

        // 2. L5 hard guard: library & people types return nil for `.circle`.
        let forbiddenTypes: [SyncRecordType] = [
            .trip, .mediaItem, .memory, .comment, .person, .faceObservation, .peopleGroup, .knownPlaceBook
        ]
        for type in forbiddenTypes {
            let record = SyncRecord(type: type, id: "blocked-\(type.rawValue)")
            let ck = CloudKitRecordCoding.ckRecord(
                from: record,
                space: .circle,
                recordName: SyncRecordName.make(type: type, id: record.id),
                zoneID: circleZoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
            XCTAssertNil(ck, "\(type.rawValue) must never instantiate a CKRecord in .circle")
        }
    }
}
