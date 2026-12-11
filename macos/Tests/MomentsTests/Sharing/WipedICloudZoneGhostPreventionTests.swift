import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// Verifies that purging or remotely deleting `moments-own` ("Delete from iCloud"
/// in System Settings) evicts unbacked synced shell records instead of re-queuing
/// them for upload, while preserving 100% of locally backed photos, accessible
/// Apple Photos assets, shared-zone records, and user-written memories.
final class WipedICloudZoneGhostPreventionTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_765_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "WipedICloudZoneGhostPreventionTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    @MainActor
    func testPurgedOwnZoneEvicts100UnbackedGhostShellsAndQueuesZeroUploads() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x61, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "ghost-previews", directoryHint: .isDirectory))
        let avatars = PersonAvatarFiles(folder: folder.appending(path: "ghost-avatars", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil)
        let photos = GhostTestPhotosSource(status: .notDetermined)

        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "ghost-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: accounts,
            previews: previews,
            avatars: avatars,
            photosSource: photos
        )

        // Simulate syncing 100 unbacked shell MediaItems + FaceObservations + Persons + Trip + Place + Tag + KnownPlaceBook.
        var fetched: [CKRecord] = []
        fetched.append(try makeOwnCKRecord(
            type: .trip,
            id: "t-ghost",
            fields: ["name": .string("Ghost Trip"), "updatedAt": .date(t0)],
            key: key,
            zoneID: ownZoneID
        ))
        fetched.append(try makeOwnCKRecord(
            type: .place,
            id: "pl-ghost",
            fields: ["name": .string("Ghost Place"), "kindRaw": .string(PlaceKind.spot.rawValue), "updatedAt": .date(t0)],
            key: key,
            zoneID: ownZoneID
        ))
        fetched.append(try makeOwnCKRecord(
            type: .tag,
            id: "tag-ghost",
            fields: ["displayName": .string("GhostTag"), "normalizedName": .string("ghosttag"), "updatedAt": .date(t0)],
            key: key,
            zoneID: ownZoneID
        ))
        fetched.append(try makeOwnCKRecord(
            type: .person,
            id: "p-named-ghost",
            fields: ["name": .string("Alex"), "hidden": .bool(false), "ownerAccountID": .string(SyncAccountMap.localAlias), "createdAt": .date(t0), "updatedAt": .date(t0)],
            key: key,
            zoneID: ownZoneID
        ))
        fetched.append(try makeOwnCKRecord(
            type: .person,
            id: "p-unnamed-ghost",
            fields: ["hidden": .bool(false), "ownerAccountID": .string(SyncAccountMap.localAlias), "createdAt": .date(t0), "updatedAt": .date(t0)],
            key: key,
            zoneID: ownZoneID
        ))
        fetched.append(try makeOwnCKRecord(
            type: .knownPlaceBook,
            id: OwnZonePeopleCodec.knownPlaceBookRecordID,
            fields: ["payloadData": .data(Data("{}".utf8)), "ownerAccountID": .string(SyncAccountMap.localAlias), "updatedAt": .date(t0)],
            key: key,
            zoneID: ownZoneID
        ))

        for i in 0..<100 {
            let mediaID = "m-ghost-\(i)"
            fetched.append(try makeOwnCKRecord(
                type: .mediaItem,
                id: mediaID,
                fields: [
                    "captureDate": .date(t0.addingTimeInterval(Double(i))),
                    "kindRaw": .string(MediaKind.photo.rawValue),
                    "width": .int(1000),
                    "height": .int(800),
                    "isScreenshot": .bool(false),
                    "tripID": .reference("t-ghost"),
                    "placeID": .reference("pl-ghost"),
                    "ownerAccountID": .string(SyncAccountMap.localAlias),
                    "updatedAt": .date(t0)
                ],
                key: key,
                zoneID: ownZoneID
            ))
            fetched.append(try makeOwnCKRecord(
                type: .faceObservation,
                id: "f-ghost-\(i)",
                fields: [
                    "mediaID": .reference(mediaID),
                    "personID": .reference(i % 2 == 0 ? "p-named-ghost" : "p-unnamed-ghost"),
                    "rectX": .double(0.2),
                    "rectY": .double(0.2),
                    "rectWidth": .double(0.3),
                    "rectHeight": .double(0.3),
                    "quality": .double(0.9),
                    "confirmed": .bool(false),
                    "assignmentSource": .string("auto"),
                    "ownerAccountID": .string(SyncAccountMap.localAlias),
                    "createdAt": .date(t0),
                    "updatedAt": .date(t0)
                ],
                key: key,
                zoneID: ownZoneID
            ))
            fetched.append(try makeOwnCKRecord(
                type: .mediaTag,
                id: "\(mediaID):tag-ghost",
                fields: [
                    "mediaID": .reference(mediaID),
                    "tagID": .reference("tag-ghost"),
                    "updatedAt": .date(t0)
                ],
                key: key,
                zoneID: ownZoneID
            ))
        }

        await engine.testApplyFetched(modifications: fetched)
        let beforeItems = try modelContainer.mainContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(beforeItems.count, 100)
        let beforeFaces = try modelContainer.mainContext.fetch(FetchDescriptor<FaceObservation>())
        XCTAssertEqual(beforeFaces.count, 100)

        // User wipes Moments from iCloud ("Delete from iCloud" -> .purged / .userDeletedZone).
        let eviction = await engine.testHandleOwnZoneRemotelyDeleted(reason: .userPurged)
        XCTAssertEqual(eviction.evictedMediaCount, 100)
        XCTAssertEqual(eviction.evictedFaceCount, 100)
        XCTAssertEqual(eviction.evictedPersonCount, 2)
        XCTAssertEqual(eviction.evictedTripCount, 1)
        XCTAssertFalse(photos.requestedAuthorization, "must never prompt for Apple Photos authorization")

        let remainingOwn = await engine.testHasRemainingOwnZoneRecords()
        XCTAssertFalse(remainingOwn, "no own-zone records should remain after pure ghost wipe")

        // Next reconcile must queue ZERO uploads and desire ZERO own previews.
        let output = await engine.reconcile(sharingScope: nil)
        XCTAssertTrue(output.desiredOwnMediaIDs.isEmpty)
        let statusAfter = await engine.status(for: .own)
        XCTAssertEqual(statusAfter.pendingCount, 0, "ghost shells must never be re-queued into iCloud")

        let verifyContext = ModelContext(modelContainer)
        XCTAssertTrue(try verifyContext.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        XCTAssertTrue(try verifyContext.fetch(FetchDescriptor<FaceObservation>()).isEmpty)
        XCTAssertTrue(try verifyContext.fetch(FetchDescriptor<Person>()).isEmpty)
        XCTAssertTrue(try verifyContext.fetch(FetchDescriptor<Trip>()).isEmpty)
    }

    @MainActor
    func testPurgedOwnZonePreservesAllBackedPhotosAndWrittenMemoriesWhileEvictingGhosts() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x72, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "mixed-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner")

        let photos = GhostTestPhotosSource(status: .authorized)
        photos.presentLocalIDs = ["pk-local-backed"]
        photos.cloudToLocal = ["pk-cloud-backed": "pk-resolved-local"]

        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "mixed-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: accounts,
            previews: previews,
            photosSource: photos
        )

        // Seed 20 unbacked ghost shells + 6 backed/written items via fetched own-zone records.
        var fetched: [CKRecord] = [
            try makeOwnCKRecord(type: .trip, id: "t-ghost-only", fields: ["name": .string("Ghost Only"), "updatedAt": .date(t0)], key: key, zoneID: ownZoneID),
            try makeOwnCKRecord(type: .trip, id: "t-written-chapter", fields: ["name": .string("Written Chapter"), "updatedAt": .date(t0)], key: key, zoneID: ownZoneID),
            try makeOwnCKRecord(type: .collectionMemory, id: "cm-trip", fields: [
                "scopeRaw": .string(NoteMemoryScope.trip.rawValue),
                "scopeKey": .string("t-written-chapter"),
                "text": .string("We watched the harbor lights from the ferry."),
                "authorAccountID": .string(SyncAccountMap.localAlias),
                "createdAt": .date(t0),
                "updatedAt": .date(t0)
            ], key: key, zoneID: ownZoneID)
        ]

        for i in 0..<20 {
            fetched.append(try makeOwnCKRecord(
                type: .mediaItem,
                id: "m-unbacked-\(i)",
                fields: [
                    "captureDate": .date(t0),
                    "kindRaw": .string(MediaKind.photo.rawValue),
                    "width": .int(800),
                    "height": .int(600),
                    "isScreenshot": .bool(false),
                    "tripID": .reference("t-ghost-only"),
                    "ownerAccountID": .string(SyncAccountMap.localAlias),
                    "updatedAt": .date(t0)
                ],
                key: key,
                zoneID: ownZoneID
            ))
        }

        let keptIDs = [
            "m-keep-bookmark",
            "m-keep-preview",
            "m-keep-photos-local",
            "m-keep-photos-cloud",
            "m-keep-note",
            "m-keep-trip-memory"
        ]
        for mediaID in keptIDs {
            let tripRef = mediaID == "m-keep-trip-memory" ? "t-written-chapter" : "t-ghost-only"
            fetched.append(try makeOwnCKRecord(
                type: .mediaItem,
                id: mediaID,
                fields: [
                    "captureDate": .date(t0),
                    "kindRaw": .string(MediaKind.photo.rawValue),
                    "width": .int(1200),
                    "height": .int(900),
                    "isScreenshot": .bool(false),
                    "tripID": .reference(tripRef),
                    "ownerAccountID": .string(SyncAccountMap.localAlias),
                    "updatedAt": .date(t0)
                ],
                key: key,
                zoneID: ownZoneID
            ))
        }
        fetched.append(try makeOwnCKRecord(
            type: .photoNote,
            id: "pn-keep",
            fields: [
                "mediaID": .reference("m-keep-note"),
                "authorAccountID": .string(SyncAccountMap.localAlias),
                "text": .string("Morning espresso by the window."),
                "createdAt": .date(t0),
                "updatedAt": .date(t0)
            ],
            key: key,
            zoneID: ownZoneID
        ))

        await engine.testApplyFetched(modifications: fetched)

        // Attach real local backing to each preserved photo on disk / in SwiftData.
        let ctx = modelContainer.mainContext
        let realFile = folder.appending(path: "real-original.jpg")
        try Data("real-photo-bytes".utf8).write(to: realFile)
        _ = try previews.write(Data("real-preview-bytes".utf8), mediaID: "m-keep-preview")

        let allItems = try ctx.fetch(FetchDescriptor<MediaItem>())
        for item in allItems {
            switch item.id {
            case "m-keep-bookmark":
                item.originalBookmarkData = Data((OriginalMediaBookmark.pathFallbackPrefix + realFile.path).utf8)
            case "m-keep-photos-local":
                item.photosLocalIdentifier = "pk-local-backed"
            case "m-keep-photos-cloud":
                item.photosCloudIdentifier = "pk-cloud-backed"
            default:
                break
            }
        }
        // Also add a locally imported file photo (sourceRaw == "file") with no preview yet.
        let localImport = MediaItem(id: "m-local-import", captureDate: t0, width: 1000, height: 1000, source: .file, updatedAt: t0)
        localImport.ownerAccountID = MomentsAccount.localID
        ctx.insert(localImport)
        try ctx.save()

        // Purge via simulated direct-read `CKError.userDeletedZone`.
        await engine.testSimulateDirectReadZoneGone(CKError(.userDeletedZone), in: .own)

        let verifyContext = ModelContext(modelContainer)
        let survivingIDs = Set(try verifyContext.fetch(FetchDescriptor<MediaItem>()).map(\.id))
        let expectedKept = Set(keptIDs + ["m-local-import"])
        XCTAssertEqual(survivingIDs, expectedKept, "every backed/written/local photo must survive while all 20 ghosts are evicted")

        let survivingTrips = Set(try verifyContext.fetch(FetchDescriptor<Trip>()).map(\.id))
        XCTAssertTrue(survivingTrips.contains("t-written-chapter"))
        XCTAssertTrue(survivingTrips.contains("t-ghost-only"), "trip still holding preserved photos must stay")

        // Next reconcile queues ONLY preserved items, zero ghosts.
        let output = await engine.reconcile(sharingScope: nil)
        XCTAssertEqual(output.desiredOwnMediaIDs, expectedKept)
    }

    // MARK: - Helpers

    private func makeOwnCKRecord(
        type: SyncRecordType,
        id: String,
        fields: [String: SyncValue],
        key: Data,
        zoneID: CKRecordZone.ID
    ) throws -> CKRecord {
        var record = SyncRecord(type: type, id: id)
        for (fieldName, value) in fields {
            record.fields[fieldName] = value
        }
        record.fields[SyncSchema.idField] = .string(id)
        let name = OwnZoneRecordName.make(type: type, wireID: id, key: key)
        return try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: record,
                space: .own,
                recordName: name,
                zoneID: zoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
        )
    }
}

private final class GhostTestPhotosSource: PhotosAssetSource, @unchecked Sendable {
    var status: PhotosAuthorizationStatus
    var presentLocalIDs: Set<String> = []
    var cloudToLocal: [String: String] = [:]
    private(set) var requestedAuthorization = false

    init(status: PhotosAuthorizationStatus) {
        self.status = status
    }

    var authorizationStatus: PhotosAuthorizationStatus { status }

    func requestAuthorization() async -> PhotosAuthorizationStatus {
        requestedAuthorization = true
        return status
    }

    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        GhostTestPhotosObservation()
    }
    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? { nil }
    func presentLocalIdentifiers(_ identifiers: [String]) async throws -> Set<String> {
        presentLocalIDs.intersection(identifiers)
    }
    func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String] {
        var result: [String: String] = [:]
        for id in identifiers {
            if let local = cloudToLocal[id] { result[id] = local }
        }
        return result
    }
}

private final class GhostTestPhotosObservation: PhotosChangeObservation {
    func invalidate() {}
}
