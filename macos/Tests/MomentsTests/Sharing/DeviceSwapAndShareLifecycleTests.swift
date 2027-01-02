import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// W1b backend hardening tests covering:
/// - X-04: Device-swap Apple Photos re-binding of own synced `MediaItem`s in place;
/// - X-12: Complete `removeReceivedRecords()` cleanup, `forgetSyncing` resilience
///   (cancels `ownPreviewSyncTask` and resets persisted settings even on ENOSPC),
///   and partner offline re-invite stale state reset.
@MainActor
final class DeviceSwapAndShareLifecycleTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_767_225_600)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "DeviceSwapAndShareLifecycleTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - X-04: Device-swap Apple Photos re-binding

    func testDeviceSwapPhotosImportRebindsOwnSyncedItemInPlaceAndPreservesUserData() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = ModelContext(container)

        let thumbnail = try XCTUnwrap(Self.makeSyntheticGradientImage(seed: 7))
        let expectedHash = try XCTUnwrap(PerceptualHash.dHash(thumbnail))

        let syncedTrip = Trip(id: "trip-synced-kyoto", name: "Synced Kyoto", startDate: t0, endDate: t0, updatedAt: t0)
        let syncedPlace = Place(id: "place-kyoto", name: "Kyoto", kind: .city, latitude: 35.0116, longitude: 135.7681)
        let syncedItem = MediaItem(
            id: "own-synced-uuid-1",
            captureDate: t0,
            latitude: 35.0116,
            longitude: 135.7681,
            kind: .photo,
            width: 1200,
            height: 800,
            source: .file,
            title: "",
            tripID: syncedTrip.id,
            place: syncedPlace,
            trip: syncedTrip,
            updatedAt: t0,
            localDayKey: "2026-01-01",
            photosLocalIdentifier: nil,
            perceptualHash: expectedHash
        )
        syncedItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        syncedItem.ownerAccountID = MomentsAccount.localID

        let memory = Memory(id: "mem-own-1", text: "Sunset at the shrine", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: syncedItem)
        let tag = Tag(id: "tag-travel", displayName: "Travel")
        let face = FaceObservation(
            id: "face-own-1",
            mediaID: syncedItem.id,
            rect: (x: 0.2, y: 0.2, w: 0.3, h: 0.3),
            embedding: Data([1, 2, 3]),
            cropData: Data([4, 5, 6]),
            quality: 0.9,
            personID: "person-1",
            confirmed: true
        )

        context.insert(syncedTrip)
        context.insert(syncedPlace)
        context.insert(syncedItem)
        context.insert(memory)
        context.insert(tag)
        context.insert(face)
        syncedItem.addTag(tag, context: context)
        syncedItem.setFavorite(true, accountID: MomentsAccount.localID, context: context)
        try context.save()

        let asset = PhotosAssetDescriptor(
            localIdentifier: "new-mac-local-id-1",
            cloudIdentifier: "cloud-id-kyoto-1",
            creationDate: t0,
            location: GeoPoint(latitude: 35.0116, longitude: 135.7681),
            mediaType: .image,
            pixelWidth: 1200,
            pixelHeight: 800,
            isFavorite: false
        )
        let source = DeviceSwapPhotosSource(assets: [asset], thumbnails: ["new-mac-local-id-1": thumbnail])
        let importer = PhotosImporter(source: source, geocoder: DeviceSwapGeocoder(), geocodeCache: ImportGeocodeCache())

        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 0)
        XCTAssertEqual(summary.skippedCount, 1)
        XCTAssertEqual(summary.tripCount, 0)

        let verify = ModelContext(container)
        let allItems = try verify.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(allItems.count, 1, "re-binding must not insert a duplicate MediaItem")
        let rebound = try XCTUnwrap(allItems.first)
        XCTAssertEqual(rebound.id, "own-synced-uuid-1", "existing UUID must be preserved")
        XCTAssertEqual(rebound.photosLocalIdentifier, "new-mac-local-id-1")
        XCTAssertEqual(rebound.photosCloudIdentifier, "cloud-id-kyoto-1")
        XCTAssertGreaterThan(rebound.updatedAt, t0, "a new cloud identifier is synced, so it counts as a change")
        XCTAssertEqual(rebound.source, .photos)
        XCTAssertEqual(rebound.sourceRaw, MediaSource.photos.rawValue)
        XCTAssertEqual(rebound.photosAssetMissing, false)
        XCTAssertEqual(rebound.trip?.id, "trip-synced-kyoto")
        XCTAssertEqual(rebound.memories.map(\.text), ["Sunset at the shrine"])
        XCTAssertTrue(rebound.isFavorite, "existing favorite must be preserved")
        XCTAssertEqual(rebound.tags.map(\.displayName), ["Travel"])

        let allTrips = try verify.fetch(FetchDescriptor<Trip>())
        XCTAssertEqual(allTrips.count, 1, "must not create a duplicate trip for re-bound photos")
        let allFaces = try verify.fetch(FetchDescriptor<FaceObservation>())
        XCTAssertEqual(allFaces.map(\.mediaID), ["own-synced-uuid-1"])
    }

    func testDeviceSwapPhotosImportDoesNotRebindPartnerSharedItem() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = ModelContext(container)

        let thumbnail = try XCTUnwrap(Self.makeSyntheticGradientImage(seed: 13))
        let hash = try XCTUnwrap(PerceptualHash.dHash(thumbnail))

        let partnerItem = MediaItem(
            id: "partner-shared-uuid-1",
            captureDate: t0,
            latitude: 35.0116,
            longitude: 135.7681,
            kind: .photo,
            width: 1200,
            height: 800,
            source: .file,
            updatedAt: t0,
            photosLocalIdentifier: nil,
            perceptualHash: hash
        )
        partnerItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerItem.ownerAccountID = "partner-account-id"
        context.insert(partnerItem)
        try context.save()

        let asset = PhotosAssetDescriptor(
            localIdentifier: "my-local-id-1",
            creationDate: t0,
            location: GeoPoint(latitude: 35.0116, longitude: 135.7681),
            mediaType: .image,
            pixelWidth: 1200,
            pixelHeight: 800
        )
        let source = DeviceSwapPhotosSource(assets: [asset], thumbnails: ["my-local-id-1": thumbnail])
        let importer = PhotosImporter(source: source, geocoder: DeviceSwapGeocoder(), geocodeCache: ImportGeocodeCache())

        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 1)

        let verify = ModelContext(container)
        let allItems = try verify.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(allItems.count, 2, "partner photo must never be hijacked by local Apple Photos import")
        let partnerAfter = try XCTUnwrap(allItems.first { $0.id == "partner-shared-uuid-1" })
        XCTAssertNil(partnerAfter.photosLocalIdentifier)
        XCTAssertEqual(partnerAfter.sourceRaw, SyncModelCoding.sharedSourceRaw)
    }

    func testDeviceSwapPhotosImportRebindsByCloudIDAndStillImportsTrulyNewAsset() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = ModelContext(container)

        let syncedItem = MediaItem(
            id: "own-synced-cloud-1",
            captureDate: t0,
            kind: .photo,
            width: 1000,
            height: 750,
            source: .file,
            updatedAt: t0,
            photosLocalIdentifier: nil,
            photosCloudIdentifier: "cloud-asset-42"
        )
        syncedItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        syncedItem.ownerAccountID = MomentsAccount.localID
        context.insert(syncedItem)
        try context.save()

        let assets = [
            PhotosAssetDescriptor(
                localIdentifier: "new-mac-local-42",
                cloudIdentifier: "cloud-asset-42",
                creationDate: t0,
                mediaType: .image,
                pixelWidth: 1000,
                pixelHeight: 750
            ),
            PhotosAssetDescriptor(
                localIdentifier: "new-mac-brand-new",
                cloudIdentifier: "cloud-asset-99",
                creationDate: t0.addingTimeInterval(3600),
                mediaType: .image,
                pixelWidth: 800,
                pixelHeight: 600
            )
        ]
        let source = DeviceSwapPhotosSource(assets: assets, thumbnails: [:])
        let importer = PhotosImporter(source: source, geocoder: DeviceSwapGeocoder(), geocodeCache: ImportGeocodeCache())

        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 1)
        XCTAssertEqual(summary.skippedCount, 1)

        let verify = ModelContext(container)
        let allItems = try verify.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(allItems.count, 2)
        let rebound = try XCTUnwrap(allItems.first { $0.id == "own-synced-cloud-1" })
        XCTAssertEqual(rebound.photosLocalIdentifier, "new-mac-local-42")
        XCTAssertEqual(rebound.updatedAt, t0, "claiming a photo changes nothing synced, so it is no later than an edit elsewhere")
        XCTAssertEqual(rebound.source, .photos)
        XCTAssertTrue(allItems.contains { $0.photosLocalIdentifier == "new-mac-brand-new" })
    }

    func testClaimingAPhotoFromRecentlyDeletedCountsAsAChange() async throws {
        let claimed = try await claimSyncedPhoto(cloudID: "cloud-claim", assetCloudID: "cloud-claim", deletedAt: t0)
        XCTAssertNil(claimed.deletedAt, "choosing it to import brings it back")
        XCTAssertGreaterThan(claimed.updatedAt, t0, "or another device's deletion could win over the return")
    }

    func testClaimingAPhotoThatGetsItsFingerprintCountsAsAChange() async throws {
        let thumbnail: CGImage = try XCTUnwrap(Self.makeSyntheticGradientImage(seed: 21))
        let claimed = try await claimSyncedPhoto(cloudID: "cloud-claim", assetCloudID: "cloud-claim", thumbnail: thumbnail)
        XCTAssertEqual(claimed.perceptualHash, try XCTUnwrap(PerceptualHash.dHash(thumbnail)))
        XCTAssertGreaterThan(claimed.updatedAt, t0)
    }

    func testClaimingAPhotoWithoutACloudIdentifierFromPhotosKeepsTheSyncedOne() async throws {
        let thumbnail: CGImage = try XCTUnwrap(Self.makeSyntheticGradientImage(seed: 22))
        let hash: String = try XCTUnwrap(PerceptualHash.dHash(thumbnail))
        let claimed = try await claimSyncedPhoto(cloudID: "cloud-claim", assetCloudID: nil, hash: hash, thumbnail: thumbnail)
        XCTAssertEqual(claimed.photosCloudIdentifier, "cloud-claim")
        XCTAssertEqual(claimed.updatedAt, t0, "nothing synced changed")
    }

    /// Imports one Photos asset that is the person's own synced photo, last
    /// changed at `t0`, and returns the photo as it is saved afterwards.
    private func claimSyncedPhoto(
        cloudID: String, assetCloudID: String?, hash: String? = nil, deletedAt: Date? = nil, thumbnail: CGImage? = nil
    ) async throws -> MediaItem {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = ModelContext(container)
        let synced = MediaItem(
            id: "own-synced-claim",
            captureDate: t0,
            kind: .photo,
            width: 1000,
            height: 750,
            source: .file,
            updatedAt: t0,
            photosLocalIdentifier: nil,
            photosCloudIdentifier: cloudID,
            perceptualHash: hash
        )
        synced.sourceRaw = SyncModelCoding.sharedSourceRaw
        synced.ownerAccountID = MomentsAccount.localID
        synced.deletedAt = deletedAt
        context.insert(synced)
        try context.save()

        let asset = PhotosAssetDescriptor(
            localIdentifier: "new-mac-claim",
            cloudIdentifier: assetCloudID,
            creationDate: t0,
            mediaType: .image,
            pixelWidth: 1000,
            pixelHeight: 750
        )
        var thumbnails: [String: CGImage] = [:]
        if let thumbnail { thumbnails["new-mac-claim"] = thumbnail }
        let source = DeviceSwapPhotosSource(assets: [asset], thumbnails: thumbnails)
        let importer = PhotosImporter(source: source, geocoder: DeviceSwapGeocoder(), geocodeCache: ImportGeocodeCache())
        _ = try await importer.importPhotos(selection: .all, container: container)

        // The container's own context, which lives as long as the test does:
        // the returned photo must not outlive its context.
        let items: [MediaItem] = try container.mainContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, 1, "claimed, not imported twice")
        let claimed: MediaItem = try XCTUnwrap(items.first)
        XCTAssertEqual(claimed.photosLocalIdentifier, "new-mac-claim")
        return claimed
    }

    // MARK: - X-12: Complete removeReceivedRecords(), forgetSyncing safety, and offline re-invite reset

    func testRemoveReceivedRecordsCleansAllPartnerOrphansAndPreservesOwnData() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = ModelContext(container)
        let partnerID = "partner-account-id"

        // Partner shared trip, photo, memory, comments, notes, group item, face rows, preview file.
        let partnerPlace = Place(id: "place-partner", name: "Partner Cafe", kind: .spot)
        let partnerTrip = Trip(id: "trip-partner", name: "Partner Trip", startDate: t0, endDate: t0)
        let partnerPhoto = MediaItem(
            id: "media-partner",
            captureDate: t0,
            width: 800,
            height: 600,
            source: .file,
            tripID: partnerTrip.id,
            place: partnerPlace,
            trip: partnerTrip,
            localDayKey: "2026-04-01"
        )
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerPhoto.ownerAccountID = partnerID

        let partnerMemory = Memory(id: "mem-partner", text: "Partner memory", author: .partner, authorAccountID: partnerID, mediaItem: partnerPhoto)
        let commentOnPartnerMem = Comment(id: "comment-partner-mem", memoryID: partnerMemory.id, text: "Nice shot!", authorAccountID: MomentsAccount.localID)
        let orphanPartnerComment = Comment(id: "comment-partner-orphan", memoryID: "missing-mem-id", text: "Ghost", authorAccountID: partnerID)
        let partnerPhotoNote = PhotoNote(id: "pnote-partner", mediaID: partnerPhoto.id, authorAccountID: partnerID, text: "Partner note", status: .done)
        let partnerTripCollectionMem = CollectionMemory(id: "cm-partner-trip", scope: .trip, scopeKey: partnerTrip.id, text: "Great trip", authorAccountID: partnerID)
        let partnerDayCollectionMem = CollectionMemory(id: "cm-partner-day", scope: .day, scopeKey: "2026-04-01", text: "Great day", authorAccountID: partnerID)
        let partnerPlaceNote = PlaceNote(id: "placenote-partner", placeName: "Partner Cafe", text: "Best latte", authorAccountID: partnerID, sourceNoteID: partnerPhotoNote.id)
        let standalonePartnerPlaceNote = PlaceNote(id: "placenote-partner-standalone", placeName: "Partner Only Spot", text: "Hidden gem", authorAccountID: partnerID)
        let partnerGroupItem = UserGroupItem(id: "ugi-partner", groupID: "g-1", mediaID: partnerPhoto.id, addedBy: partnerID)
        let partnerFace = FaceObservation(id: "face-partner", mediaID: partnerPhoto.id, rect: (0, 0, 0.5, 0.5), embedding: Data(), cropData: Data(), quality: 0.8)
        let partnerFaceScan = FaceScanRecord(id: partnerPhoto.id)
        let partnerFavorite = Favorite(mediaID: partnerPhoto.id, accountID: partnerID, isFavorite: true, mediaItem: partnerPhoto)
        let partnerTag = Tag(id: "tag-partner", displayName: "Coffee")
        let partnerPlaceOverride = PlaceOverride(mediaID: partnerPhoto.id, accountID: partnerID, nameOverride: "Partner Override", mediaItem: partnerPhoto)

        // Own synced photo (`sourceRaw == "shared"`, `ownerAccountID == localID`) and all its attached records.
        let ownPlace = Place(id: "place-own", name: "My Home Cafe", kind: .spot)
        let ownTrip = Trip(id: "trip-own", name: "Own Trip", startDate: t0.addingTimeInterval(86_400), endDate: t0.addingTimeInterval(86_400))
        let ownPhoto = MediaItem(
            id: "media-own",
            captureDate: t0.addingTimeInterval(86_400),
            width: 800,
            height: 600,
            source: .file,
            tripID: ownTrip.id,
            place: ownPlace,
            trip: ownTrip,
            localDayKey: "2026-05-01"
        )
        ownPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        ownPhoto.ownerAccountID = MomentsAccount.localID

        let ownMemory = Memory(id: "mem-own", text: "Own memory", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: ownPhoto)
        let ownComment = Comment(id: "comment-own", memoryID: ownMemory.id, text: "My comment", authorAccountID: MomentsAccount.localID)
        let ownPhotoNote = PhotoNote(id: "pnote-own", mediaID: ownPhoto.id, authorAccountID: MomentsAccount.localID, text: "Own note", status: .done)
        let ownTripCollectionMem = CollectionMemory(id: "cm-own-trip", scope: .trip, scopeKey: ownTrip.id, text: "My trip memory", authorAccountID: MomentsAccount.localID)
        let ownDayCollectionMem = CollectionMemory(id: "cm-own-day", scope: .day, scopeKey: "2026-05-01", text: "My day memory", authorAccountID: MomentsAccount.localID)
        // Made from this person's note on the partner's photo: rewritten since, or as AI wrote it.
        let ownNoteThere = PhotoNote(id: "pnote-own-there", mediaID: partnerPhoto.id, authorAccountID: MomentsAccount.localID, text: "Own note there", status: .done)
        let ownRewritten = CollectionMemory(id: "cm-own-rewritten", scope: .day, scopeKey: "2026-04-01", text: "In my words", authorAccountID: MomentsAccount.localID, createdAt: t0, sourceNoteID: ownNoteThere.id)
        ownRewritten.rewrite("In my own words", inChapter: ownTrip.id, now: t0.addingTimeInterval(60))
        let ownAsWritten = CollectionMemory(id: "cm-own-as-written", scope: .day, scopeKey: "2026-04-01", text: "As written", authorAccountID: MomentsAccount.localID, createdAt: t0, sourceNoteID: ownNoteThere.id)
        let ownPlaceNote = PlaceNote(id: "placenote-own", placeName: "My Home Cafe", text: "Own place note", authorAccountID: MomentsAccount.localID)
        let ownGroupItem = UserGroupItem(id: "ugi-own", groupID: "g-1", mediaID: ownPhoto.id, addedBy: MomentsAccount.localID)
        let ownFace = FaceObservation(id: "face-own", mediaID: ownPhoto.id, rect: (0, 0, 0.5, 0.5), embedding: Data(), cropData: Data(), quality: 0.9)
        let ownFaceScan = FaceScanRecord(id: ownPhoto.id)
        let ownFavorite = Favorite(mediaID: ownPhoto.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: ownPhoto)

        for model in [
            partnerPlace, ownPlace, partnerTrip, ownTrip, partnerPhoto, ownPhoto,
            partnerMemory, ownMemory, commentOnPartnerMem, orphanPartnerComment, ownComment,
            partnerPhotoNote, ownPhotoNote, partnerTripCollectionMem, partnerDayCollectionMem,
            ownNoteThere, ownRewritten, ownAsWritten,
            ownTripCollectionMem, ownDayCollectionMem, partnerPlaceNote, standalonePartnerPlaceNote,
            ownPlaceNote, partnerGroupItem, ownGroupItem, partnerFace, ownFace,
            partnerFaceScan, ownFaceScan, partnerFavorite, ownFavorite, partnerTag, partnerPlaceOverride
        ] as [any PersistentModel] {
            context.insert(model)
        }
        partnerPhoto.addTag(partnerTag, context: context)
        try context.save()

        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews", directoryHint: .isDirectory))
        _ = try previews.write(Data("partner-jpg".utf8), mediaID: partnerPhoto.id)
        _ = try previews.write(Data("own-jpg".utf8), mediaID: ownPhoto.id)

        try SharingController.removeReceivedRecords(in: container, previews: previews, removeThumbnails: false)

        let verify = ModelContext(container)
        XCTAssertEqual(try verify.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["media-own"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<Trip>()).map(\.id), ["trip-own"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<Memory>()).map(\.id), ["mem-own"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<Comment>()).map(\.id), ["comment-own"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<PhotoNote>()).map(\.id), ["pnote-own"])
        XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<CollectionMemory>()).map(\.id)), ["cm-own-trip", "cm-own-day", "cm-own-rewritten"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<PlaceNote>()).map(\.id), ["placenote-own"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<UserGroupItem>()).map(\.id), ["ugi-own"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<FaceObservation>()).map(\.id), ["face-own"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<FaceScanRecord>()).map(\.id), ["media-own"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<Favorite>()).map(\.mediaID), ["media-own"])
        XCTAssertTrue(try verify.fetch(FetchDescriptor<MediaTag>()).isEmpty)
        XCTAssertTrue(try verify.fetch(FetchDescriptor<Moments.PlaceOverride>()).isEmpty)

        XCTAssertFalse(FileManager.default.fileExists(atPath: previews.url(mediaID: partnerPhoto.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: previews.url(mediaID: ownPhoto.id).path))
    }

    func testForgetSyncingCancelsPreviewTaskAndResetsPersistedSettingsEvenOnStorageError() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)

        let accountFolder = folder.appending(path: "account-forget", directoryHint: .isDirectory)
        let settingsStore = try SyncStateStore(folder: accountFolder)
        let initialSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["trip-1"]),
            partnerAccountID: "partner-1",
            role: .participant,
            zoneOwnerName: "owner-1",
            sharingSince: t0
        )
        try settingsStore.saveSettings(initialSettings)

        // Seed stale participant engine state on disk to verify reset.
        let participantFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, role: .participant)
        let participantStore = try SyncStateStore(folder: participantFolder)
        var pending = SyncPendingQueue()
        pending.enqueueSave(SyncRecordKey(.trip, "trip-1"))
        try participantStore.savePending(pending)

        let previewTask = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(60))
        }

        let controller = SharingController()
        controller.testConfigureLifecycleState(
            container: container,
            settingsStore: settingsStore,
            settings: initialSettings,
            phase: .shared(isOwner: false),
            ownPreviewSyncTask: previewTask
        )
        controller.testRemoveReceivedOverride = {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }

        await controller.testForgetSyncing(removingReceived: true)

        XCTAssertTrue(previewTask.isCancelled, "forgetSyncing must cancel any in-flight ownPreviewSyncTask")
        XCTAssertFalse(controller.testHasOwnPreviewSyncTask)
        XCTAssertEqual(controller.phase, .notShared)
        XCTAssertNil(controller.testSettingsSnapshot.role, "in-memory settings must reset even when removeReceivedRecords fails")
        XCTAssertNil(settingsStore.loadSettings().role, "persisted settings.json must reset even when removeReceivedRecords fails")

        let reloadedParticipantStore = try SyncStateStore(folder: participantFolder)
        XCTAssertTrue(reloadedParticipantStore.loadPending().isEmpty, "stale participant pending queue must be cleared")
    }

    func testResetStaleParticipantStateClearsOldShareOnOfflineReInviteAndPreservesSameActiveShare() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = ModelContext(container)

        let partnerPhoto = MediaItem(id: "old-share-photo", captureDate: t0, width: 100, height: 100, source: .file)
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerPhoto.ownerAccountID = "owner-1"
        let ownPhoto = MediaItem(id: "my-own-photo", captureDate: t0, width: 100, height: 100, source: .file)
        ownPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        ownPhoto.ownerAccountID = MomentsAccount.localID
        context.insert(partnerPhoto)
        context.insert(ownPhoto)
        try context.save()

        let accountFolder = folder.appending(path: "account-reinvite", directoryHint: .isDirectory)
        let settingsStore = try SyncStateStore(folder: accountFolder)
        let oldSettings = SyncStateStore.Settings(
            partnerAccountID: "owner-1",
            role: .participant,
            zoneOwnerName: "owner-1",
            sharingSince: t0
        )
        try settingsStore.saveSettings(oldSettings)

        let participantFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, role: .participant)
        let participantStore = try SyncStateStore(folder: participantFolder)
        var pending = SyncPendingQueue()
        pending.enqueueSave(SyncRecordKey(.mediaItem, "old-share-photo"))
        try participantStore.savePending(pending)

        let controller = SharingController()
        controller.testConfigureLifecycleState(
            container: container,
            settingsStore: settingsStore,
            settings: oldSettings,
            phase: .shared(isOwner: false)
        )

        // Re-opening the exact same active share link must NOT wipe state or received records.
        try await controller.resetStaleParticipantStateIfNeeded(
            store: settingsStore,
            newZoneOwnerName: "owner-1",
            newSharingSince: t0
        )
        XCTAssertEqual(try SyncStateStore(folder: participantFolder).loadPending().count, 1)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).count, 2)

        // Accepting a recreated share from the same owner (newer creationDate) MUST wipe stale state & received records.
        try await controller.resetStaleParticipantStateIfNeeded(
            store: settingsStore,
            newZoneOwnerName: "owner-1",
            newSharingSince: t0.addingTimeInterval(3600)
        )
        XCTAssertTrue(try SyncStateStore(folder: participantFolder).loadPending().isEmpty)
        let remaining = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(remaining.map(\.id), ["my-own-photo"], "stale partner records must be cleared while own synced photos survive")
    }

    func testForgetSyncingAndResetStaleParticipantStateClearPartnerBindingsAndQueuePhoneSync() async throws {
        let bindingKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)

        // 1. phonePushOnly participant forgetSyncing (partial delete: circle binding survives -> saved key).
        let container1 = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container1)
        let ctx1 = ModelContext(container1)
        var initial1 = try PersonRecipientBindings().setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        initial1 = try initial1.setting(.circle("c-friends"), autoSend: false, for: "p-friend", relation: .kind(.friend), updatedAt: t0)
        PersonBindingStore.write(initial1, in: ctx1, now: t0)
        try ctx1.save()

        let store1 = try SyncStateStore(folder: folder.appending(path: "acct-phone-partial", directoryHint: .isDirectory))
        let participantSettings = SyncStateStore.Settings(
            partnerAccountID: "owner-1", role: .participant, zoneOwnerName: "owner-1", sharingSince: t0
        )
        try store1.saveSettings(participantSettings)

        let controller1 = SharingController(phonePushOnly: true)
        controller1.testConfigureLifecycleState(
            container: container1, settingsStore: store1, settings: participantSettings, phase: .shared(isOwner: false)
        )
        await controller1.testForgetSyncing(removingReceived: true)

        let after1 = PersonBindingStore.bindings(in: ModelContext(container1))
        XCTAssertNil(after1.binding(for: "p-partner"))
        XCTAssertEqual(after1.binding(for: "p-friend")?.target, .circle("c-friends"))
        let marks1 = try shareMarks(in: container1, endedWith: "owner-1")
        XCTAssertEqual(controller1.testPendingPhoneSavedKeys, marks1.union([bindingKey]), "partial binding cleanup on phonePushOnly must queue saved key")
        XCTAssertTrue(controller1.testPendingPhoneDeletedKeys.isEmpty)

        // 2. phonePushOnly owner forgetSyncing(removingReceived: false) removing last binding -> deleted key.
        let container2 = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container2)
        let ctx2 = ModelContext(container2)
        let onlyPartner = try PersonRecipientBindings().setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        PersonBindingStore.write(onlyPartner, in: ctx2, now: t0)
        try ctx2.save()

        let store2 = try SyncStateStore(folder: folder.appending(path: "acct-phone-owner-last", directoryHint: .isDirectory))
        let ownerSettings = SyncStateStore.Settings(partnerAccountID: "partner-1", role: .owner, sharingSince: t0)
        try store2.saveSettings(ownerSettings)

        let controller2 = SharingController(phonePushOnly: true)
        controller2.testConfigureLifecycleState(
            container: container2, settingsStore: store2, settings: ownerSettings, phase: .shared(isOwner: true)
        )
        await controller2.testForgetSyncing(removingReceived: false)

        XCTAssertTrue(PersonBindingStore.bindings(in: ModelContext(container2)).isEmpty)
        let marks2 = try shareMarks(in: container2, endedWith: "partner-1")
        XCTAssertEqual(controller2.testPendingPhoneSavedKeys, marks2)
        XCTAssertEqual(controller2.testPendingPhoneDeletedKeys, [bindingKey], "last-binding cleanup on phonePushOnly must queue deleted key")

        // 3. Storage error in removeReceivedRecords falls back to clearPartnerBindings and still queues deleted key.
        let container3 = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container3)
        let ctx3 = ModelContext(container3)
        PersonBindingStore.write(onlyPartner, in: ctx3, now: t0)
        try ctx3.save()

        let store3 = try SyncStateStore(folder: folder.appending(path: "acct-phone-err-fallback", directoryHint: .isDirectory))
        try store3.saveSettings(participantSettings)
        let controller3 = SharingController(phonePushOnly: true)
        controller3.testConfigureLifecycleState(
            container: container3, settingsStore: store3, settings: participantSettings, phase: .shared(isOwner: false)
        )
        controller3.testRemoveReceivedOverride = { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
        await controller3.testForgetSyncing(removingReceived: true)

        XCTAssertTrue(PersonBindingStore.bindings(in: ModelContext(container3)).isEmpty, "storage-error fallback must still clear partner bindings")
        XCTAssertEqual(controller3.testPendingPhoneDeletedKeys, [bindingKey])

        // 4. phonePushOnly resetStaleParticipantStateIfNeeded on replacement share clears partner bindings & queues deleted key.
        let container4 = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container4)
        let ctx4 = ModelContext(container4)
        PersonBindingStore.write(onlyPartner, in: ctx4, now: t0)
        try ctx4.save()

        let store4 = try SyncStateStore(folder: folder.appending(path: "acct-phone-reinvite", directoryHint: .isDirectory))
        try store4.saveSettings(participantSettings)
        let controller4 = SharingController(phonePushOnly: true)
        controller4.testConfigureLifecycleState(
            container: container4, settingsStore: store4, settings: participantSettings, phase: .shared(isOwner: false)
        )
        try await controller4.resetStaleParticipantStateIfNeeded(
            store: store4,
            newZoneOwnerName: "owner-2",
            newSharingSince: t0.addingTimeInterval(3600)
        )
        XCTAssertTrue(PersonBindingStore.bindings(in: ModelContext(container4)).isEmpty)
        XCTAssertEqual(controller4.testPendingPhoneDeletedKeys, [bindingKey], "re-invite stale reset on phonePushOnly must queue deleted key so old partner autoSend cannot sync back")
    }

    // MARK: - Helpers

    /// The start and the end of a share that is over, which go to this
    /// person's other devices (`ShareHistory`): exactly these two.
    private func shareMarks(in container: ModelContainer, endedWith account: String) throws -> Set<SyncRecordKey> {
        let entries: Set<ShareHistory.Entry> = try ShareHistoryMarks.entries(in: ModelContext(container))
        let partner: String = SharingController.accountMark(of: account)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries.contains(.init(.start, partner: partner, at: Date(timeIntervalSince1970: 0))))
        XCTAssertTrue(ShareHistory(entries).hasEnded(partner))
        return Set(entries.map { CrossDeviceSyncKeys.syncedDecisionRecordKey(forKey: $0.key) })
    }

    private static func makeSyntheticGradientImage(seed: UInt8) -> CGImage? {
        let width = 32
        let height = 32
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                pixels[offset] = UInt8((x * 7 + Int(seed) * 19) % 256)
                pixels[offset + 1] = UInt8((y * 7 + Int(seed) * 11) % 256)
                pixels[offset + 2] = UInt8(((x + y) * 5 + Int(seed) * 3) % 256)
                pixels[offset + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

private final class DeviceSwapPhotosSource: PhotosAssetSource {
    var authorizationStatus: PhotosAuthorizationStatus = .authorized
    var assets: [PhotosAssetDescriptor]
    let thumbnails: [String: CGImage]

    init(assets: [PhotosAssetDescriptor], thumbnails: [String: CGImage]) {
        self.assets = assets
        self.thumbnails = thumbnails
    }

    func requestAuthorization() async -> PhotosAuthorizationStatus { authorizationStatus }

    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        switch selection {
        case .all:
            return assets
        case .identifiers(let ids):
            let idSet = Set(ids)
            return assets.filter { idSet.contains($0.localIdentifier) }
        case .albums, .dateRange:
            return assets
        }
    }

    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        DummyObservation()
    }

    func assetFacts(for identifiers: [String]) async throws -> [PhotosAssetFacts] { [] }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        nil
    }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        thumbnails[localIdentifier]
    }

    func currentChangeToken() -> Data? { nil }
    func history(since token: Data) async throws -> PhotosHistory { throw PhotosHistoryError.unavailable }
    func presentLocalIdentifiers(_ identifiers: [String]) async throws -> Set<String> { Set(assets.map(\.localIdentifier)) }
    func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String] { [:] }

    private final class DummyObservation: PhotosChangeObservation {
        func invalidate() {}
    }
}

private struct DeviceSwapGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", spot: "Synthetic Spot", timeZoneIdentifier: "Asia/Tokyo")
    }
}
