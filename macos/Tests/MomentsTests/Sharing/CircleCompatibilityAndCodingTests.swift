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

    /// A post sent again by a device that no longer has its picture file (the
    /// pictures are not in system backups) leaves the picture on the server alone.
    func testDailyPostSentAgainWithoutItsFileDoesNotTouchThePicture() throws {
        let picture = folder.appending(path: "picture.jpg")
        try Data([1, 2, 3]).write(to: picture)
        let asset = SyncAssetRef(sha256: "x", byteCount: 3, pixelWidth: 0, pixelHeight: 0)
        let name = SyncRecordName.make(type: .dailyMoment, id: "dm-1")
        func encode(_ fields: [String: SyncValue], systemFields: Data?, file: URL?) throws -> CKRecord {
            try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: SyncRecord(type: .dailyMoment, id: "dm-1", fields: fields),
                space: .shared, recordName: name, zoneID: sharedZoneID, systemFields: systemFields, assetFile: { _ in file }
            ))
        }
        let words: [String: SyncValue] = ["remarkText": .string("Hello"), SyncSchema.idField: .string("dm-1")]
        let withPicture: [String: SyncValue] = words.merging(["preview": .asset(asset)]) { $1 }
        let first: CKRecord = try encode(withPicture, systemFields: nil, file: picture)
        XCTAssertNotNil(first["preview"] as? CKAsset)
        let known: Data = CloudKitRecordCoding.encodeSystemFields(first)

        for fields in [words, withPicture] {
            let again: CKRecord = try encode(fields, systemFields: known, file: nil)
            XCTAssertEqual(again["remarkText"] as? String, "Hello")
            XCTAssertTrue(again.changedKeys().contains("placeName"), "a field that is empty here is cleared there")
            XCTAssertFalse(again.changedKeys().contains("preview"), "the picture there is not cleared")
        }
        let replaced: CKRecord = try encode(withPicture, systemFields: known, file: picture)
        XCTAssertTrue(replaced.changedKeys().contains("preview"), "a picture that is here is still sent")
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
        let previewsFolder = folder.appending(path: "previews", directoryHint: .isDirectory)
        let previews = SharedPreviewFiles(folder: previewsFolder)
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
            previews: previews,
            deviceID: "synthetic-102-device"
        )

        // Unknown future record type in `moments-shared` stamped with format 1
        // and carrying a CKAsset to prove unknown types exit before writing any
        // stray asset files to disk.
        let unknownAssetSource = folder.appending(path: "unknown-daily-preview.jpg")
        try Data("synthetic unknown daily preview".utf8).write(to: unknownAssetSource)
        let unknownRecord = CKRecord(
            recordType: "FutureUnknownDailyCard",
            recordID: CKRecord.ID(recordName: "FutureUnknownDailyCard-u1", zoneID: sharedZoneID)
        )
        unknownRecord["mid"] = "u1" as NSString
        unknownRecord["fmt"] = NSNumber(value: Int64(1))
        unknownRecord["remarkText"] = "Synthetic future note" as NSString
        unknownRecord["preview"] = CKAsset(fileURL: unknownAssetSource)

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

        // Verify the engine raised no trouble, did not halt sync (`needsUpdate == false`),
        // and wrote zero stray preview files for the skipped unknown record.
        let status = await engine.status(for: .shared)
        XCTAssertNil(status.trouble, "unknown record type must not record a sync trouble")
        XCTAssertFalse(status.needsUpdate, "format-1 unknown record type must not trigger needsUpdate")
        let previewFiles = (try? FileManager.default.contentsOfDirectory(atPath: previewsFolder.path)) ?? []
        XCTAssertTrue(previewFiles.isEmpty, "skipped unknown record with CKAsset must not write stray files to previews folder")

        // Verify existing local data stays intact and all valid records in the batch applied cleanly.
        let verifyContext = ModelContext(container)
        let trips = try verifyContext.fetch(FetchDescriptor<Trip>(sortBy: [SortDescriptor(\.id)]))
        XCTAssertEqual(trips.map(\.id), ["arrived-trip-1", "existing-trip-1"])
        let items = try verifyContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.map(\.id), ["arrived-photo-1"])
        let memories = try verifyContext.fetch(FetchDescriptor<Memory>())
        XCTAssertEqual(memories.map(\.text), ["Valid memory in same batch"])
    }

    /// Control test confirming `SyncDeviceRegistry` (`deviceID`) is active in
    /// the test harness: a record stamped with `fmt = 2` sets `needsUpdate == true`,
    /// proving that `needsUpdate == false` for `fmt = 1` above is non-vacuous.
    @MainActor
    func testFutureFormatTwoTriggersNeedsUpdateWhenDeviceRegistryActive() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let accounts = SyncAccountMap(currentAccountID: "_partner", partnerAccountID: "_owner")
        let stateFolder = folder.appending(path: "shared-state-fmt2", directoryHint: .isDirectory)
        let previewsFolder = folder.appending(path: "previews-fmt2", directoryHint: .isDirectory)
        let previews = SharedPreviewFiles(folder: previewsFolder)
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
            previews: previews,
            deviceID: "synthetic-102-device"
        )

        let assetFile = folder.appending(path: "newer-preview.jpg")
        try Data("synthetic newer preview".utf8).write(to: assetFile)
        let futureRecord = CKRecord(
            recordType: "FutureUnknownDailyCard",
            recordID: CKRecord.ID(recordName: "FutureUnknownDailyCard-newer", zoneID: sharedZoneID)
        )
        futureRecord["mid"] = "newer" as NSString
        futureRecord["fmt"] = NSNumber(value: Int64(SyncFormat.current + 1))
        futureRecord["preview"] = CKAsset(fileURL: assetFile)

        await engine.testApplyFetched(modifications: [futureRecord], deletions: [])

        let status = await engine.status(for: .shared)
        XCTAssertTrue(status.needsUpdate, "with active SyncDeviceRegistry, a record in a newer format must trigger needsUpdate")
        let previewFiles = (try? FileManager.default.contentsOfDirectory(atPath: previewsFolder.path)) ?? []
        XCTAssertTrue(previewFiles.isEmpty)
    }

    /// Verifies `.circle` zone registration extracts and validates the bare
    /// `circleID` via `CircleZoneDiscovery.circleID(fromZoneName:)` and throws
    /// on non-circle or malformed zone names.
    @MainActor
    func testCircleZoneRegistrationRejectsInvalidCircleZoneNames() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let accounts = SyncAccountMap(currentAccountID: "_owner", partnerAccountID: nil)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews-invalid-zone", directoryHint: .isDirectory))

        for badName in [
            SyncStateStore.defaultZoneName,
            "moments-circle-",
            "moments-circle-bad id",
            "moments-circle-moments-shared",
            "moments-circle-moments-own",
            "moments-circle-moments-own-previews",
            "moments-circle-moments-circle-nested"
        ] {
            for phonePushOnly in [true, false] {
                let badZoneID = CKRecordZone.ID(zoneName: badName, ownerName: CKCurrentUserDefaultName)
                let stateFolder = folder.appending(path: "state-\(UUID().uuidString)", directoryHint: .isDirectory)
                XCTAssertThrowsError(
                    try CloudSyncEngine.makeForTesting(
                        container: container,
                        scope: .privateDatabase,
                        zones: [
                            CloudSyncEngine.ZoneRegistration(
                                space: .circle,
                                zoneID: badZoneID,
                                stateFolder: stateFolder,
                                phonePushOnly: phonePushOnly
                            )
                        ],
                        accounts: accounts,
                        previews: previews
                    ),
                    "expected invalidCircleZoneName for \(badName) (phonePushOnly=\(phonePushOnly))"
                ) { error in
                    XCTAssertEqual(error as? CloudSyncEngineError, .invalidCircleZoneName(badName))
                }
            }
        }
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

            // DailyMoment / DailyReply / DailyReaction also round-trip in `.shared` when in `sharedZoneID`,
            // whereas `CircleMeta` is rejected and a `circleZoneID` record must never decode into `.shared`.
            if record.type == .circleMeta {
                XCTAssertNil(CloudKitRecordCoding.ckRecord(
                    from: record, space: .shared, recordName: name, zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
                ))
                XCTAssertNil(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .shared, storeAsset: storeAsset))
            } else {
                XCTAssertNil(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .shared, storeAsset: storeAsset))
                let sharedCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                    from: record,
                    space: .shared,
                    recordName: name,
                    zoneID: sharedZoneID,
                    systemFields: nil,
                    assetFile: { _ in previewFile }
                ), "\(record.type.rawValue) must encode in .shared")
                let sharedDecoded = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: sharedCK, expectedSpace: .shared, storeAsset: storeAsset))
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

    /// End-to-end Mac `CloudSyncEngine.reconcile` guard: fetched couple
    /// `DailyMoment` / `DailyReply` / `DailyReaction` in `moments-shared` get
    /// stamped with `SyncModelCoding.coupleCircleID` and are NEVER deleted on
    /// subsequent `.selectedTrips` reconciles (on either owner or partner Mac),
    /// while friend-circle `DailyMoment` rows stay excluded from `moments-shared`.
    @MainActor
    func testCloudSyncEngineReconcilePreservesCoupleDailyAndExcludesFriendCircleDaily() async throws {
        let coupleMomentSync = SyncRecord(type: .dailyMoment, id: "dm-couple-1", fields: [
            "authorAccountID": .string("_owner"),
            "authorDisplayName": .string("Owner"),
            "captureDate": .date(t0),
            "createdAt": .date(t0),
            "updatedAt": .date(t0),
            "mediaKindRaw": .string("photo"),
            "placeName": .string("Synthetic Cafe"),
            "remarkText": .string("Couple photo"),
            SyncSchema.idField: .string("dm-couple-1"),
            SyncSchema.formatField: .int(1)
        ])
        let coupleReplySync = SyncRecord(type: .dailyReply, id: "dr-couple-1", fields: [
            "dailyMomentID": .reference("dm-couple-1"),
            "authorAccountID": .string("_owner"),
            "authorDisplayName": .string("Owner"),
            "text": .string("Nice!"),
            "createdAt": .date(t0),
            "updatedAt": .date(t0),
            SyncSchema.idField: .string("dr-couple-1"),
            SyncSchema.formatField: .int(1)
        ])
        let coupleReactionSync = SyncRecord(type: .dailyReaction, id: "dm-couple-1:_owner", fields: [
            "dailyMomentID": .reference("dm-couple-1"),
            "accountID": .string("_owner"),
            "isLiked": .bool(true),
            "changedAt": .date(t0),
            SyncSchema.idField: .string("dm-couple-1:_owner"),
            SyncSchema.formatField: .int(1)
        ])
        let momentCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: coupleMomentSync, space: .shared,
            recordName: SyncRecordName.make(type: .dailyMoment, id: coupleMomentSync.id),
            zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let replyCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: coupleReplySync, space: .shared,
            recordName: SyncRecordName.make(type: .dailyReply, id: coupleReplySync.id),
            zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let reactionCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: coupleReactionSync, space: .shared,
            recordName: SyncRecordName.make(type: .dailyReaction, id: coupleReactionSync.id),
            zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
        ))

        // Owner Mac (`.privateDatabase`) running `.selectedTrips(["t1"])`.
        let ownerContainer = try MomentsPersistence.makeContainer(inMemory: true)
        ownerContainer.mainContext.insert(Trip(id: "t1", name: "Shared Trip", updatedAt: t0))
        ownerContainer.mainContext.insert(DailyMoment(
            id: "dm-friend-local",
            circleID: "circle-friends-1",
            authorAccountID: SyncAccountMap.localAlias,
            authorDisplayName: "Owner",
            createdAt: t0,
            updatedAt: t0,
            remarkText: "Friend circle only"
        ))
        try ownerContainer.mainContext.save()

        let ownerEngine = try CloudSyncEngine.makeForTesting(
            container: ownerContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: folder.appending(path: "owner-reconcile-state", directoryHint: .isDirectory),
                    phonePushOnly: false
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "owner-reconcile-previews", directoryHint: .isDirectory)),
            deviceID: "synthetic-mac-owner"
        )
        await ownerEngine.testApplyFetched(modifications: [momentCK, replyCK, reactionCK], deletions: [])
        await ownerEngine.testMarkZoneComplete(for: .shared)
        let ownerZoneComplete = await ownerEngine.testIsZoneComplete(for: .shared)
        XCTAssertTrue(ownerZoneComplete)

        let verifyOwner = ModelContext(ownerContainer)
        let fetchedCouple = try verifyOwner.fetch(FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.id == "dm-couple-1" })).first
        XCTAssertEqual(fetchedCouple?.circleID, SyncModelCoding.coupleCircleID)

        await ownerEngine.reconcile(sharingScope: .selectedTrips(["t1"]))
        let ownerStatus = await ownerEngine.status(for: .shared)
        let ownerOutgoing = await ownerEngine.testBuildOutgoingRecords(for: .shared)
        // Positive control: outgoingBatch genuinely ran and emitted Trip `t1` (non-vacuous).
        XCTAssertEqual(ownerStatus.pendingCount, 1, "only Trip t1 should be pending")
        XCTAssertTrue(
            ownerOutgoing.saves.contains(where: { ($0[SyncSchema.idField] as? String) == "t1" }),
            "outgoingBatch must be live and include shared Trip t1"
        )
        XCTAssertTrue(ownerOutgoing.deletes.isEmpty, "owner Mac reconcile must never delete couple daily records")
        XCTAssertFalse(
            ownerOutgoing.saves.contains(where: { ($0[SyncSchema.idField] as? String) == "dm-friend-local" }),
            "friend-circle DailyMoment must never be swept into moments-shared"
        )

        // Fail-closed on SQLite/SwiftData read error: sharedDailyMomentIDs() throws -> reconcile aborts without deleting couple daily records.
        await ownerEngine.testSetSharedDailyFetchError {
            NSError(domain: "SyntheticSQLite", code: 5, userInfo: [NSLocalizedDescriptionKey: "database busy"])
        }
        await ownerEngine.reconcile(sharingScope: .selectedTrips(["t1"]))
        let ownerErrorStatus = await ownerEngine.status(for: .shared)
        let ownerErrorOutgoing = await ownerEngine.testBuildOutgoingRecords(for: .shared)
        XCTAssertNotNil(ownerErrorStatus.trouble, "transient daily fetch error must surface as local trouble")
        XCTAssertEqual(ownerErrorStatus.pendingCount, 1, "failed reconcile must not enqueue any daily deletes")
        XCTAssertTrue(ownerErrorOutgoing.deletes.isEmpty, "failed sharedDailyMomentIDs fetch must never delete couple daily records")
        await ownerEngine.testSetSharedDailyFetchError(nil)

        // Partner Mac (`.sharedDatabase`, `zoneIsComplete == true`) running `sharingScope: nil`:
        // must keep partner's fetched couple daily records, upload partner's new local couple daily moment,
        // and never sweep partner's friend-circle daily moment into `moments-shared`.
        let partnerMomentSync = SyncRecord(type: .dailyMoment, id: "dm-couple-partner", fields: [
            "authorAccountID": .string("_partner"),
            "authorDisplayName": .string("Partner"),
            "captureDate": .date(t0),
            "createdAt": .date(t0),
            "updatedAt": .date(t0),
            "mediaKindRaw": .string("photo"),
            "remarkText": .string("Partner couple photo"),
            SyncSchema.idField: .string("dm-couple-partner"),
            SyncSchema.formatField: .int(1)
        ])
        let partnerReplySync = SyncRecord(type: .dailyReply, id: "dr-couple-partner", fields: [
            "dailyMomentID": .reference("dm-couple-partner"),
            "authorAccountID": .string("_partner"),
            "authorDisplayName": .string("Partner"),
            "text": .string("Partner reply"),
            "createdAt": .date(t0),
            "updatedAt": .date(t0),
            SyncSchema.idField: .string("dr-couple-partner"),
            SyncSchema.formatField: .int(1)
        ])
        let partnerReactionSync = SyncRecord(type: .dailyReaction, id: "dm-couple-partner:_partner", fields: [
            "dailyMomentID": .reference("dm-couple-partner"),
            "accountID": .string("_partner"),
            "isLiked": .bool(true),
            "changedAt": .date(t0),
            SyncSchema.idField: .string("dm-couple-partner:_partner"),
            SyncSchema.formatField: .int(1)
        ])
        let partnerMomentCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: partnerMomentSync, space: .shared,
            recordName: SyncRecordName.make(type: .dailyMoment, id: partnerMomentSync.id),
            zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let partnerReplyCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: partnerReplySync, space: .shared,
            recordName: SyncRecordName.make(type: .dailyReply, id: partnerReplySync.id),
            zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let partnerReactionCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: partnerReactionSync, space: .shared,
            recordName: SyncRecordName.make(type: .dailyReaction, id: partnerReactionSync.id),
            zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
        ))

        let partnerContainer = try MomentsPersistence.makeContainer(inMemory: true)
        partnerContainer.mainContext.insert(DailyMoment(
            id: "dm-partner-local-couple",
            circleID: SyncModelCoding.coupleCircleID,
            authorAccountID: SyncAccountMap.localAlias,
            authorDisplayName: "Partner",
            createdAt: t0,
            updatedAt: t0,
            remarkText: "Partner new couple post"
        ))
        partnerContainer.mainContext.insert(DailyMoment(
            id: "dm-partner-local-friend",
            circleID: "circle-friends-1",
            authorAccountID: SyncAccountMap.localAlias,
            authorDisplayName: "Partner",
            createdAt: t0,
            updatedAt: t0,
            remarkText: "Partner friend circle post"
        ))
        try partnerContainer.mainContext.save()

        let partnerEngine = try CloudSyncEngine.makeForTesting(
            container: partnerContainer,
            scope: .sharedDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: folder.appending(path: "partner-reconcile-state", directoryHint: .isDirectory),
                    phonePushOnly: false
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_partner", partnerAccountID: "_owner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "partner-reconcile-previews", directoryHint: .isDirectory)),
            deviceID: "synthetic-mac-partner"
        )
        await partnerEngine.testApplyFetched(modifications: [partnerMomentCK, partnerReplyCK, partnerReactionCK], deletions: [])
        await partnerEngine.testMarkZoneComplete(for: .shared)
        let partnerZoneComplete = await partnerEngine.testIsZoneComplete(for: .shared)
        XCTAssertTrue(partnerZoneComplete, "partner deletion check requires zoneIsComplete == true")

        await partnerEngine.reconcile(sharingScope: nil, isPartner: true)
        let partnerStatus = await partnerEngine.status(for: .shared)
        let partnerOutgoing = await partnerEngine.testBuildOutgoingRecords(for: .shared)
        // Positive control: partner's outgoingBatch is live and emits `dm-partner-local-couple` while keeping fetched couple daily records.
        XCTAssertEqual(partnerStatus.pendingCount, 1, "only partner's new local couple moment should be pending")
        XCTAssertTrue(
            partnerOutgoing.saves.contains(where: { ($0[SyncSchema.idField] as? String) == "dm-partner-local-couple" }),
            "partner outgoingBatch must be live and emit local couple DailyMoment"
        )
        XCTAssertFalse(
            partnerOutgoing.saves.contains(where: { ($0[SyncSchema.idField] as? String) == "dm-partner-local-friend" }),
            "partner friend-circle DailyMoment must never be swept into moments-shared"
        )
        XCTAssertTrue(partnerOutgoing.deletes.isEmpty, "partner Mac reconcile with zoneIsComplete == true must never delete couple daily records")
    }

    /// Verifies inbound cross-zone isolation: a `.circle` engine for `circle-B`
    /// cannot overwrite or delete `circle-A`'s `DailyCircle`, nor overwrite,
    /// attach replies/reactions to, or delete couple `DailyMoment` rows in
    /// `moments-shared`.
    @MainActor
    func testInboundCrossZoneDailyRecordsAndDeletionsAreBlocked() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        container.mainContext.insert(DailyCircle(
            id: "circle-A",
            zoneName: SyncStateStore.circleZoneName(for: "circle-A"),
            name: "Circle A Original",
            ownerAccountID: SyncAccountMap.localAlias,
            createdAt: t0,
            updatedAt: t0
        ))
        container.mainContext.insert(DailyMoment(
            id: "dm-couple-1",
            circleID: SyncModelCoding.coupleCircleID,
            authorAccountID: SyncAccountMap.localAlias,
            authorDisplayName: "Owner",
            createdAt: t0,
            updatedAt: t0,
            remarkText: "Couple private moment"
        ))
        container.mainContext.insert(DailyReply(
            id: "dr-couple-1",
            dailyMomentID: "dm-couple-1",
            authorAccountID: SyncAccountMap.localAlias,
            authorDisplayName: "Owner",
            text: "Couple reply",
            createdAt: t0,
            updatedAt: t0
        ))
        container.mainContext.insert(DailyReaction(
            dailyMomentID: "dm-couple-1",
            accountID: SyncAccountMap.localAlias,
            isLiked: true,
            changedAt: t0
        ))
        try container.mainContext.save()

        let circleBZoneID = CKRecordZone.ID(
            zoneName: SyncStateStore.circleZoneName(for: "circle-B"),
            ownerName: CKCurrentUserDefaultName
        )
        let circleBEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .circle,
                    zoneID: circleBZoneID,
                    stateFolder: folder.appending(path: "circle-B-state", directoryHint: .isDirectory),
                    phonePushOnly: false
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "circle-B-previews", directoryHint: .isDirectory))
        )

        // Malicious/colliding inbound records arriving in `moments-circle-circle-B`.
        let foreignMetaCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .circleMeta, id: "circle-A", fields: [
                "name": .string("Hijacked Name"),
                "kindRaw": .string("group"),
                "iconGlyph": .string("flame"),
                "ownerAccountID": .string("_stranger"),
                "memberNamesJSON": .string("{}"),
                "createdAt": .date(t0),
                "updatedAt": .date(t0.addingTimeInterval(60)),
                SyncSchema.idField: .string("circle-A"),
                SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .circleMeta, id: "circle-A"),
            zoneID: circleBZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let collidingMomentCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyMoment, id: "dm-couple-1", fields: [
                "authorAccountID": .string("_stranger"),
                "authorDisplayName": .string("Stranger"),
                "captureDate": .date(t0),
                "createdAt": .date(t0),
                "updatedAt": .date(t0.addingTimeInterval(60)),
                "mediaKindRaw": .string("photo"),
                "remarkText": .string("Overwritten by circle-B"),
                SyncSchema.idField: .string("dm-couple-1"),
                SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .dailyMoment, id: "dm-couple-1"),
            zoneID: circleBZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let foreignReplyCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyReply, id: "dr-foreign-attack", fields: [
                "dailyMomentID": .reference("dm-couple-1"),
                "authorAccountID": .string("_stranger"),
                "authorDisplayName": .string("Stranger"),
                "text": .string("Cross-zone reply injection"),
                "createdAt": .date(t0),
                "updatedAt": .date(t0),
                SyncSchema.idField: .string("dr-foreign-attack"),
                SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .dailyReply, id: "dr-foreign-attack"),
            zoneID: circleBZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let foreignReactionCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyReaction, id: "dm-couple-1:_stranger", fields: [
                "dailyMomentID": .reference("dm-couple-1"),
                "accountID": .string("_stranger"),
                "isLiked": .bool(true),
                "changedAt": .date(t0),
                SyncSchema.idField: .string("dm-couple-1:_stranger"),
                SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .dailyReaction, id: "dm-couple-1:_stranger"),
            zoneID: circleBZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        // Colliding reply & reaction IDs pointing to an unseen parent ID: must still be caught via decoded localID.
        let collidingReplyUnseenParentCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyReply, id: "dr-couple-1", fields: [
                "dailyMomentID": .reference("dm-unseen"),
                "authorAccountID": .string("_stranger"),
                "authorDisplayName": .string("Stranger"),
                "text": .string("Hijacked couple reply"),
                "createdAt": .date(t0),
                "updatedAt": .date(t0.addingTimeInterval(60)),
                SyncSchema.idField: .string("dr-couple-1"),
                SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .dailyReply, id: "dr-couple-1"),
            zoneID: circleBZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let collidingReactionUnseenParentCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyReaction, id: "dm-couple-1:_owner", fields: [
                "dailyMomentID": .reference("dm-unseen"),
                "accountID": .string("_owner"),
                "isLiked": .bool(false),
                "changedAt": .date(t0.addingTimeInterval(60)),
                SyncSchema.idField: .string("dm-couple-1:_owner"),
                SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .dailyReaction, id: "dm-couple-1:_owner"),
            zoneID: circleBZoneID, systemFields: nil, assetFile: { _ in nil }
        ))

        // Positive controls: legitimate `circle-B` records must apply cleanly and enter `currentZoneKeys`.
        let validCircleBMetaCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .circleMeta, id: "circle-B", fields: [
                "name": .string("Circle B Valid"),
                "kindRaw": .string("group"),
                "iconGlyph": .string("cup.and.saucer"),
                "ownerAccountID": .string("_owner"),
                "memberNamesJSON": .string(#"{"_owner":"Owner"}"#),
                "createdAt": .date(t0),
                "updatedAt": .date(t0),
                SyncSchema.idField: .string("circle-B"),
                SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .circleMeta, id: "circle-B"),
            zoneID: circleBZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let validCircleBMomentCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyMoment, id: "dm-circle-B", fields: [
                "authorAccountID": .string("_owner"),
                "authorDisplayName": .string("Owner"),
                "captureDate": .date(t0),
                "createdAt": .date(t0),
                "updatedAt": .date(t0),
                "mediaKindRaw": .string("photo"),
                "remarkText": .string("Valid circle B post"),
                SyncSchema.idField: .string("dm-circle-B"),
                SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .dailyMoment, id: "dm-circle-B"),
            zoneID: circleBZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let validCircleBReplyCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyReply, id: "dr-circle-B", fields: [
                "dailyMomentID": .reference("dm-circle-B"),
                "authorAccountID": .string("_owner"),
                "authorDisplayName": .string("Owner"),
                "text": .string("Valid circle B reply"),
                "createdAt": .date(t0),
                "updatedAt": .date(t0),
                SyncSchema.idField: .string("dr-circle-B"),
                SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .dailyReply, id: "dr-circle-B"),
            zoneID: circleBZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let validCircleBReactionCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyReaction, id: "dm-circle-B:_owner", fields: [
                "dailyMomentID": .reference("dm-circle-B"),
                "accountID": .string("_owner"),
                "isLiked": .bool(true),
                "changedAt": .date(t0),
                SyncSchema.idField: .string("dm-circle-B:_owner"),
                SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .dailyReaction, id: "dm-circle-B:_owner"),
            zoneID: circleBZoneID, systemFields: nil, assetFile: { _ in nil }
        ))

        // Step 1 (modifications only): assert zero dirty base pollution in `circle-B` AND positive controls accepted.
        await circleBEngine.testApplyFetched(
            modifications: [
                foreignMetaCK,
                collidingMomentCK,
                foreignReplyCK,
                foreignReactionCK,
                collidingReplyUnseenParentCK,
                collidingReactionUnseenParentCK,
                validCircleBMetaCK,
                validCircleBMomentCK,
                validCircleBReplyCK,
                validCircleBReactionCK
            ],
            deletions: []
        )

        let expectedValidKeys: Set<SyncRecordKey> = [
            SyncRecordKey(.circleMeta, "circle-B"),
            SyncRecordKey(.dailyMoment, "dm-circle-B"),
            SyncRecordKey(.dailyReply, "dr-circle-B"),
            SyncRecordKey(.dailyReaction, "dm-circle-B:\(SyncAccountMap.localAlias)")
        ]
        let circleBBaseKeys = await circleBEngine.currentZoneKeys(space: .circle)
        XCTAssertEqual(
            circleBBaseKeys,
            expectedValidKeys,
            "circle-B state.base must contain ONLY valid circle-B keys and zero cross-zone colliding keys"
        )

        // Step 2 (cross-zone deletions): must never remove circle-A or couple rows.
        await circleBEngine.testApplyFetched(
            modifications: [],
            deletions: [
                (id: CKRecord.ID(recordName: SyncRecordName.make(type: .circleMeta, id: "circle-A"), zoneID: circleBZoneID), type: "CircleMeta"),
                (id: CKRecord.ID(recordName: SyncRecordName.make(type: .dailyMoment, id: "dm-couple-1"), zoneID: circleBZoneID), type: "DailyMoment")
            ]
        )

        // Direct store-level defense-in-depth check: deletions scoped to `circle-B` must refuse cross-zone rows.
        let directStore = SwiftDataSyncStore(
            context: ModelContext(container),
            accounts: SyncAccountMap(currentAccountID: "_owner", partnerAccountID: nil),
            orphans: SyncOrphanLinks(file: nil)
        )
        directStore.withApplyCircleID("circle-B") {
            XCTAssertEqual(directStore.applyDeletion(SyncRecordKey(.circleMeta, "circle-A")), [])
            XCTAssertEqual(directStore.applyDeletion(SyncRecordKey(.dailyMoment, "dm-couple-1")), [])
            XCTAssertEqual(directStore.applyDeletion(SyncRecordKey(.dailyReply, "dr-couple-1")), [])
            XCTAssertEqual(directStore.applyDeletion(SyncRecordKey(.dailyReaction, "dm-couple-1:\(SyncAccountMap.localAlias)")), [])
        }
        try directStore.save()

        let verify = ModelContext(container)
        let circleA = try XCTUnwrap(verify.fetch(FetchDescriptor<DailyCircle>(predicate: #Predicate { $0.id == "circle-A" })).first)
        XCTAssertEqual(circleA.name, "Circle A Original")
        let circleB = try XCTUnwrap(verify.fetch(FetchDescriptor<DailyCircle>(predicate: #Predicate { $0.id == "circle-B" })).first)
        XCTAssertEqual(circleB.name, "Circle B Valid")

        let coupleMoment = try XCTUnwrap(verify.fetch(FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.id == "dm-couple-1" })).first)
        XCTAssertEqual(coupleMoment.circleID, SyncModelCoding.coupleCircleID)
        XCTAssertEqual(coupleMoment.remarkText, "Couple private moment")
        let circleBMoment = try XCTUnwrap(verify.fetch(FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.id == "dm-circle-B" })).first)
        XCTAssertEqual(circleBMoment.circleID, "circle-B")
        XCTAssertEqual(circleBMoment.remarkText, "Valid circle B post")

        let replies = try verify.fetch(FetchDescriptor<DailyReply>(sortBy: [SortDescriptor(\.id)]))
        XCTAssertEqual(replies.map(\.id), ["dr-circle-B", "dr-couple-1"], "cross-zone replies must be rejected while valid circle-B and couple replies survive")
        XCTAssertEqual(replies.first(where: { $0.id == "dr-couple-1" })?.text, "Couple reply")

        let reactions = try verify.fetch(FetchDescriptor<DailyReaction>(sortBy: [SortDescriptor(\.id)]))
        XCTAssertEqual(
            reactions.map(\.id),
            ["dm-circle-B:\(SyncAccountMap.localAlias)", "dm-couple-1:\(SyncAccountMap.localAlias)"],
            "cross-zone reactions must be rejected while valid circle-B and couple reactions survive"
        )
        XCTAssertEqual(reactions.first(where: { $0.id == "dm-couple-1:\(SyncAccountMap.localAlias)" })?.isLiked, true)
    }
}
