import CoreGraphics
import Foundation
import MomentsCore
import Photos
import SwiftData
import XCTest
@testable import Moments

/// Verifies 2-B1a (import pipeline):
/// - Deduplicating against existing photos before per-asset filename/cloud-ID enrichment
/// - Newest-first batched disk commits (product #16) with cross-batch trip/place reuse
/// - Mid-batch interruption and resume (in-session, across relaunch, and after an app update)
/// - Idempotency when the same photos arrive twice (within one pass or on re-import)
/// - Background perceptual hash deferral and backfill (S-07)
@MainActor
final class PhotosFirstImportSpeedupTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_767_225_600)

    private func makeDefaults() throws -> UserDefaults {
        let name = "Moments-PhotosSpeedupTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(temporaryDefaults(name))
        return defaults
    }

    func testDedupeRunsBeforeEnrichmentSoAlreadyImportedAssetsAreNotEnrichedAgain() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let source = SpeedupPhotosSource(assets: [
            makeAsset("synthetic-dedupe-1", offset: 0),
            makeAsset("synthetic-dedupe-2", offset: 60)
        ])
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil)
        )

        let first = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(first.importedCount, 2)
        XCTAssertEqual(source.enrichedBatches.flatMap { $0 }.sorted(), ["synthetic-dedupe-1", "synthetic-dedupe-2"])

        source.resetEnrichmentLog()
        source.assets.append(makeAsset("synthetic-dedupe-3", offset: 120))
        let second = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(second.importedCount, 1)
        XCTAssertEqual(second.skippedCount, 2)
        XCTAssertEqual(
            source.enrichedBatches,
            [["synthetic-dedupe-3"]],
            "re-importing .all must enrich only the newly added asset, never already-imported ones"
        )
    }

    func testLargeImportWritesNewestBatchToDiskFirstAndReusesBoundaryTrip() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let location = GeoPoint(latitude: 35.0116, longitude: 135.7681)
        // 6 photos from the same trip (10 min apart) spanning two batches of 3.
        let assets: [PhotosAssetDescriptor] = (0..<6).map { index in
            makeAsset(
                "synthetic-batch-\(index)",
                offset: TimeInterval(index * 600),
                location: location
            )
        }
        let source = SpeedupPhotosSource(assets: assets)
        let captured = LockedBox<Set<String>>([])
        source.onEnrichBatch = { batchIndex, _ in
            if batchIndex == 1 {
                let verify = ModelContext(container)
                let saved = (try? verify.fetch(FetchDescriptor<MediaItem>())) ?? []
                captured.set(Set(saved.compactMap(\.photosLocalIdentifier)))
            }
        }
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 3,
            inlinePerceptualHashLimit: 0
        )

        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 6)
        // Batch 0 enriched and wrote the 3 newest photos (indices 5, 4, 3) before Batch 1 started.
        XCTAssertEqual(
            source.enrichedBatches,
            [
                ["synthetic-batch-5", "synthetic-batch-4", "synthetic-batch-3"],
                ["synthetic-batch-2", "synthetic-batch-1", "synthetic-batch-0"]
            ]
        )
        XCTAssertEqual(
            captured.value,
            ["synthetic-batch-5", "synthetic-batch-4", "synthetic-batch-3"],
            "newest batch must be committed to disk before older batches begin"
        )

        let verify = ModelContext(container)
        let allItems = try verify.fetch(FetchDescriptor<MediaItem>())
        let allTrips = try verify.fetch(FetchDescriptor<Trip>())
        XCTAssertEqual(allItems.count, 6)
        XCTAssertEqual(allTrips.count, 1, "a trip spanning a batch boundary must reuse the first batch's trip")
        XCTAssertEqual(allTrips.first?.startDate, baseDate)
        XCTAssertEqual(allTrips.first?.endDate, baseDate.addingTimeInterval(5 * 600))
    }

    func testResumeAfterCancellationKeepsFirstBatchAndImportsOnlyRemainingBatches() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let location = GeoPoint(latitude: 48.8566, longitude: 2.3522)
        let assets: [PhotosAssetDescriptor] = (0..<6).map { index in
            makeAsset("synthetic-resume-\(index)", offset: TimeInterval(index * 600), location: location)
        }
        let source = SpeedupPhotosSource(assets: assets)
        let gate = AsyncBatchGate()
        source.onEnrichBatchAsync = { batchIndex, _ in
            if batchIndex == 1 {
                await gate.enterAndWait()
            }
        }
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 3,
            inlinePerceptualHashLimit: 0
        )
        let defaults = try makeDefaults()
        let controller = PhotosImportController(importer: importer, userDefaults: defaults)
        controller.configure(container: container)

        controller.start(selection: .all)
        await gate.waitUntilEntered()
        controller.cancel()
        await gate.release()
        try await waitFor(controller) { $0.state == .cancelled }

        // First batch (newest 3) is already persisted on disk.
        let midContext = ModelContext(container)
        let midSaved = Set((try midContext.fetch(FetchDescriptor<MediaItem>())).compactMap(\.photosLocalIdentifier))
        XCTAssertEqual(midSaved, ["synthetic-resume-5", "synthetic-resume-4", "synthetic-resume-3"])

        // Resume only enriches and imports the remaining 3 older photos and merges their boundary trip.
        source.onEnrichBatchAsync = nil
        source.resetEnrichmentLog()
        controller.retry()
        try await waitFor(controller) { $0.state == .finished }

        XCTAssertEqual(
            source.enrichedBatches,
            [["synthetic-resume-2", "synthetic-resume-1", "synthetic-resume-0"]],
            "Resume must skip the already-committed first batch without re-enriching it"
        )
        let finalContext = ModelContext(container)
        XCTAssertEqual(try finalContext.fetchCount(FetchDescriptor<MediaItem>()), 6)
        XCTAssertEqual(try finalContext.fetchCount(FetchDescriptor<Trip>()), 1)
    }

    func testIncompleteScopePersistsForRelaunchResumeWithoutAssetIdentifiers() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let defaults = try makeDefaults()
        let source = SpeedupPhotosSource(assets: [
            makeAsset("synthetic-secret-id-1", offset: 0),
            makeAsset("synthetic-secret-id-2", offset: 60),
            makeAsset("synthetic-secret-id-3", offset: 120),
            makeAsset("synthetic-secret-id-4", offset: 180)
        ])
        let gate = AsyncBatchGate()
        source.onEnrichBatchAsync = { batchIndex, _ in
            if batchIndex == 1 { await gate.enterAndWait() }
        }
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 2,
            inlinePerceptualHashLimit: 0
        )

        let first = PhotosImportController(importer: importer, userDefaults: defaults)
        first.configure(container: container)
        first.start(selection: .all)
        await gate.waitUntilEntered()
        first.cancel()
        await gate.release()
        try await waitFor(first) { $0.state == .cancelled }

        let stored = try XCTUnwrap(defaults.data(forKey: "Moments.photosImport.incompleteScope"))
        let storedText = String(decoding: stored, as: UTF8.self)
        XCTAssertFalse(storedText.contains("synthetic-secret-id"), "checkpoint must never persist asset identifiers")

        // Simulated relaunch restores the interrupted import with Resume ready.
        source.onEnrichBatchAsync = nil
        source.resetEnrichmentLog()
        let relaunched = PhotosImportController(importer: importer, userDefaults: defaults)
        relaunched.configure(container: container)
        guard case .cancelled = relaunched.statusResult else {
            return XCTFail("relaunched controller should offer Resume, got \(String(describing: relaunched.statusResult))")
        }

        relaunched.retry()
        try await waitFor(relaunched) { $0.state == .finished }
        XCTAssertNil(defaults.data(forKey: "Moments.photosImport.incompleteScope"), "checkpoint must clear after completion")
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<MediaItem>()), 4)
        XCTAssertEqual(source.enrichedBatches, [["synthetic-secret-id-2", "synthetic-secret-id-1"]])
    }

    func testLargeImportDefersPerceptualHashesAndBackfillFillsThemNewestFirst() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let assets: [PhotosAssetDescriptor] = (0..<4).map { index in
            makeAsset("synthetic-hash-\(index)", offset: TimeInterval(index * 60))
        }
        let source = SpeedupPhotosSource(assets: assets)
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 2,
            inlinePerceptualHashLimit: 0
        )

        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 4)
        XCTAssertEqual(source.thumbnailRequests, [], "large import must not block on thumbnail decoding")

        let beforeBackfill = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertTrue(beforeBackfill.allSatisfy { $0.perceptualHash == nil })

        // Backfill pauses immediately when power/thermal gate is active.
        let backfill = PhotosPerceptualHashBackfill(source: source, batchSize: 2)
        let pausedFilled = try await backfill.run(container: container, shouldPause: { true })
        XCTAssertEqual(pausedFilled, 0)
        XCTAssertEqual(source.thumbnailRequests, [])

        // Unpaused backfill fills all 4 hashes, newest batch first. Inside a
        // batch the requests run at once, so only the batches have an order.
        let filled = try await backfill.run(container: container, shouldPause: { false })
        XCTAssertEqual(filled, 4)
        let requests: [String] = source.thumbnailRequests
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests.prefix(2).sorted(), ["synthetic-hash-2", "synthetic-hash-3"])
        XCTAssertEqual(requests.dropFirst(2).sorted(), ["synthetic-hash-0", "synthetic-hash-1"])
        let afterBackfill = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertTrue(afterBackfill.allSatisfy { $0.perceptualHash != nil })
    }

    func testResumeAfterAppUpdateHandlesChangedBatchSizeAndCorruptCheckpoint() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let defaults = try makeDefaults()
        let location = GeoPoint(latitude: 35.6762, longitude: 139.6503)
        let assets: [PhotosAssetDescriptor] = (0..<7).map { index in
            makeAsset("synthetic-update-\(index)", offset: TimeInterval(index * 600), location: location)
        }
        let source = SpeedupPhotosSource(assets: assets)
        let gate = AsyncBatchGate()
        source.onEnrichBatchAsync = { batchIndex, _ in
            if batchIndex == 1 { await gate.enterAndWait() }
        }

        // Version 1 interrupted after committing batch 0 with batchSize = 2 (newest 2 photos saved).
        let oldImporter = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 2,
            inlinePerceptualHashLimit: 0
        )
        let oldController = PhotosImportController(importer: oldImporter, userDefaults: defaults)
        oldController.configure(container: container)
        oldController.start(selection: .all)
        await gate.waitUntilEntered()
        oldController.cancel()
        await gate.release()
        try await waitFor(oldController) { $0.state == .cancelled }
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<MediaItem>()), 2)

        // Simulated app update: relaunched with a different batchSize (3 instead of 2).
        source.onEnrichBatchAsync = nil
        source.resetEnrichmentLog()
        let updatedImporter = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 3,
            inlinePerceptualHashLimit: 0
        )
        let updatedController = PhotosImportController(importer: updatedImporter, userDefaults: defaults)
        updatedController.configure(container: container)
        guard case .cancelled = updatedController.statusResult else {
            return XCTFail("updated app should restore Resume prompt, got \(String(describing: updatedController.statusResult))")
        }

        updatedController.retry()
        try await waitFor(updatedController) { $0.state == .finished }
        XCTAssertEqual(
            source.enrichedBatches,
            [
                ["synthetic-update-4", "synthetic-update-3", "synthetic-update-2"],
                ["synthetic-update-1", "synthetic-update-0"]
            ],
            "resume after app update must rely on saved photosLocalIdentifier, not batch offsets"
        )
        let verify = ModelContext(container)
        XCTAssertEqual(try verify.fetchCount(FetchDescriptor<MediaItem>()), 7)
        XCTAssertEqual(try verify.fetchCount(FetchDescriptor<Trip>()), 1)
        XCTAssertNil(defaults.data(forKey: "Moments.photosImport.incompleteScope"))

        // Corrupt / incompatible checkpoint from an older or damaged write is ignored safely.
        let corruptDefaults = try makeDefaults()
        corruptDefaults.set(Data("{not-valid-json".utf8), forKey: "Moments.photosImport.incompleteScope")
        let safeController = PhotosImportController(importer: updatedImporter, userDefaults: corruptDefaults)
        safeController.configure(container: container)
        XCTAssertNil(safeController.statusResult, "unreadable checkpoint must not crash or show broken Resume")
    }

    func testSamePhotosArrivingTwiceAreIdempotentWithoutDuplicateMediaTripsOrPlaces() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let location = GeoPoint(latitude: 52.5200, longitude: 13.4050)
        let a = makeAsset("synthetic-dup-a", offset: 0, location: location)
        let b = makeAsset("synthetic-dup-b", offset: 300, location: location)
        let c = makeAsset("synthetic-dup-c", offset: 600, location: location)
        // Same photos delivered twice inside one fetch result (e.g. overlapping selection).
        let source = SpeedupPhotosSource(assets: [a, b, a, c, b])
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 2,
            inlinePerceptualHashLimit: 0
        )

        let first = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(first.importedCount, 3)
        XCTAssertEqual(first.importedItemIDs.count, 3)
        XCTAssertEqual(source.enrichedBatches.flatMap { $0 }.count, 3, "duplicates within one pass must be deduped before enrichment")

        let afterFirst = ModelContext(container)
        let tripsAfterFirst = try afterFirst.fetchCount(FetchDescriptor<Trip>())
        let placesAfterFirst = try afterFirst.fetchCount(FetchDescriptor<Place>())
        XCTAssertEqual(try afterFirst.fetchCount(FetchDescriptor<MediaItem>()), 3)
        XCTAssertEqual(tripsAfterFirst, 1)
        XCTAssertGreaterThan(placesAfterFirst, 0)

        // Second pass with the exact same photos produces zero duplicates and zero enrich calls.
        source.resetEnrichmentLog()
        let second = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(second.importedCount, 0)
        XCTAssertEqual(second.skippedCount, 5)
        XCTAssertEqual(source.enrichedBatches, [], "re-importing identical photos must not call enrichAssets")

        let afterSecond = ModelContext(container)
        XCTAssertEqual(try afterSecond.fetchCount(FetchDescriptor<MediaItem>()), 3)
        XCTAssertEqual(try afterSecond.fetchCount(FetchDescriptor<Trip>()), tripsAfterFirst)
        XCTAssertEqual(try afterSecond.fetchCount(FetchDescriptor<Place>()), placesAfterFirst)
    }

    // MARK: - Group 1 regressions (PR #666 review items #1-#4)

    func testIncrementalRefreshUpdatesReboundOwnSyncedItemInPlaceWithoutDuplicating() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let seed = ModelContext(container)
        let rebound = MediaItem(
            id: "own-synced-item-1",
            captureDate: baseDate,
            latitude: 35.0116,
            longitude: 135.7681,
            kind: .photo,
            width: 800,
            height: 600,
            source: .photos,
            title: "Original Synced Title",
            photosLocalIdentifier: "local-rebound-1",
            photosAssetMissing: true
        )
        rebound.sourceRaw = SyncModelCoding.sharedSourceRaw
        rebound.ownerAccountID = MomentsAccount.localID
        seed.insert(rebound)
        try seed.save()

        let updatedAsset = PhotosAssetDescriptor(
            localIdentifier: "local-rebound-1",
            cloudIdentifier: "cloud-rebound-1",
            creationDate: baseDate,
            location: GeoPoint(latitude: 35.0116, longitude: 135.7681),
            mediaType: .image,
            pixelWidth: 4032,
            pixelHeight: 3024,
            originalFilename: "IMG_REBOUND.JPG"
        )
        let source = SpeedupPhotosSource(assets: [updatedAsset])
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil)
        )

        _ = try await importer.importPhotos(selection: .identifiers(["local-rebound-1"]), container: container)

        let verify = ModelContext(container)
        let items = try verify.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, 1, "rebound own-zone item must update in place instead of inserting a duplicate")
        XCTAssertEqual(items.first?.id, "own-synced-item-1")
        XCTAssertEqual(items.first?.width, 4032)
        XCTAssertEqual(items.first?.photosAssetMissing, false)
    }

    func testMultiBatchAndResumedImportsDoNotMutateConfirmedOrSharedChapters() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let kyoto = GeoPoint(latitude: 35.0116, longitude: 135.7681)
        let paris = GeoPoint(latitude: 48.8566, longitude: 2.3522)
        let osaka = GeoPoint(latitude: 34.6937, longitude: 135.5023)

        let seed = ModelContext(container)
        let confirmedStart = baseDate.addingTimeInterval(600)
        let confirmedEnd = baseDate.addingTimeInterval(1_800)
        let confirmedTrip = Trip(
            id: "trip-confirmed-kyoto",
            name: "Kyoto Honeymoon",
            startDate: confirmedStart,
            endDate: confirmedEnd,
            overrideName: "Kyoto Honeymoon",
            suggestionStatusRaw: "confirmed"
        )
        let confirmedAnchor = MediaItem(
            id: "existing-confirmed-anchor",
            captureDate: confirmedStart,
            latitude: kyoto.latitude,
            longitude: kyoto.longitude,
            kind: .photo,
            width: 1200,
            height: 800,
            source: .photos,
            title: "anchor.jpg",
            tripID: confirmedTrip.id,
            trip: confirmedTrip,
            photosLocalIdentifier: "existing-confirmed-local"
        )
        let sharedStart = baseDate.addingTimeInterval(1_000_000)
        let sharedEnd = baseDate.addingTimeInterval(1_001_200)
        let sharedTrip = Trip(
            id: "trip-shared-paris",
            name: "Paris",
            startDate: sharedStart,
            endDate: sharedEnd,
            suggestionStatusRaw: "suggestion"
        )
        let sharedAnchor = MediaItem(
            id: "existing-shared-anchor",
            captureDate: sharedStart,
            latitude: paris.latitude,
            longitude: paris.longitude,
            kind: .photo,
            width: 1200,
            height: 800,
            source: .photos,
            title: "paris.jpg",
            tripID: sharedTrip.id,
            trip: sharedTrip,
            photosLocalIdentifier: "existing-shared-local"
        )
        let untouchedStart = baseDate.addingTimeInterval(2_000_600)
        let untouchedEnd = baseDate.addingTimeInterval(2_001_200)
        let oldUpdatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let untouchedTrip = Trip(
            id: "trip-untouched-osaka",
            name: "Osaka",
            startDate: untouchedStart,
            endDate: untouchedEnd,
            suggestionStatusRaw: "suggestion"
        )
        untouchedTrip.updatedAt = oldUpdatedAt
        let untouchedAnchor = MediaItem(
            id: "existing-untouched-anchor",
            captureDate: untouchedStart,
            latitude: osaka.latitude,
            longitude: osaka.longitude,
            kind: .photo,
            width: 1200,
            height: 800,
            source: .photos,
            title: "osaka.jpg",
            tripID: untouchedTrip.id,
            trip: untouchedTrip,
            photosLocalIdentifier: "existing-untouched-local"
        )
        seed.insert(confirmedTrip)
        seed.insert(confirmedAnchor)
        seed.insert(sharedTrip)
        seed.insert(sharedAnchor)
        seed.insert(untouchedTrip)
        seed.insert(untouchedAnchor)
        try seed.save()

        let defaults = try makeDefaults()
        let setting = SameTripImport.Setting(
            sharing: TripRegrouping.Sharing(tripIDs: [sharedTrip.id]),
            decisions: defaults,
            correctionLog: nil
        )

        // Batch 0 gets the 2 newest (Paris), Batch 1 gets the 2 older (Kyoto, overlapping confirmedTrip).
        let batchAssets = [
            makeAsset("synthetic-paris-new-1", offset: 1_001_800, location: paris),
            makeAsset("synthetic-paris-new-2", offset: 1_002_400, location: paris),
            makeAsset("synthetic-kyoto-new-1", offset: 0, location: kyoto),
            makeAsset("synthetic-kyoto-new-2", offset: 2_400, location: kyoto)
        ]
        let source = SpeedupPhotosSource(assets: batchAssets)
        var importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 2,
            inlinePerceptualHashLimit: 0
        )
        importer.sameTrip = setting

        _ = try await importer.importPhotos(selection: .all, container: container)

        let afterMultiBatch = ModelContext(container)
        let tripsAfterMulti = Dictionary(
            (try afterMultiBatch.fetch(FetchDescriptor<Trip>())).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let confirmedAfterMulti = try XCTUnwrap(tripsAfterMulti[confirmedTrip.id])
        XCTAssertEqual(confirmedAfterMulti.items.count, 1, "Batch 1 must never silently insert into a confirmed chapter")
        XCTAssertEqual(confirmedAfterMulti.startDate, confirmedStart)
        XCTAssertEqual(confirmedAfterMulti.endDate, confirmedEnd)
        let sharedAfterMulti = try XCTUnwrap(tripsAfterMulti[sharedTrip.id])
        XCTAssertEqual(sharedAfterMulti.items.count, 1, "Batch 0/1 must never silently insert into a shared chapter")
        XCTAssertEqual(sharedAfterMulti.startDate, sharedStart)
        XCTAssertEqual(sharedAfterMulti.endDate, sharedEnd)

        // Resumed import (`reusingExistingClusters: true`): must still protect confirmed & shared chapters,
        // while reusing the untouched suggestion chapter and bumping its `updatedAt`.
        source.assets.append(contentsOf: [
            makeAsset("synthetic-resume-kyoto", offset: 3_000, location: kyoto),
            makeAsset("synthetic-resume-paris", offset: 1_003_000, location: paris),
            makeAsset("synthetic-resume-osaka", offset: 2_000_000, location: osaka)
        ])
        _ = try await importer.importPhotos(selection: .all, container: container, reusingExistingClusters: true)

        let afterResume = ModelContext(container)
        let tripsAfterResume = Dictionary(
            (try afterResume.fetch(FetchDescriptor<Trip>())).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let confirmedAfterResume = try XCTUnwrap(tripsAfterResume[confirmedTrip.id])
        XCTAssertEqual(confirmedAfterResume.items.count, 1, "Resume must never silently mutate a confirmed chapter")
        XCTAssertEqual(confirmedAfterResume.startDate, confirmedStart)
        XCTAssertEqual(confirmedAfterResume.endDate, confirmedEnd)

        let sharedAfterResume = try XCTUnwrap(tripsAfterResume[sharedTrip.id])
        XCTAssertEqual(sharedAfterResume.items.count, 1, "Resume must never silently mutate a shared chapter")
        XCTAssertEqual(sharedAfterResume.startDate, sharedStart)
        XCTAssertEqual(sharedAfterResume.endDate, sharedEnd)

        let untouchedAfterResume = try XCTUnwrap(tripsAfterResume[untouchedTrip.id])
        XCTAssertEqual(untouchedAfterResume.items.count, 2, "Resume may reuse an untouched suggestion chapter")
        XCTAssertEqual(untouchedAfterResume.startDate, baseDate.addingTimeInterval(2_000_000))
        XCTAssertGreaterThan(untouchedAfterResume.updatedAt, oldUpdatedAt, "widenTripDates must bump updatedAt")
    }

    func testPartnerSharedPhotoDoesNotForceInlinePerceptualHashingOnLargeImport() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let seed = ModelContext(container)
        let partnerPhoto = MediaItem(
            id: "partner-shared-photo-1",
            captureDate: baseDate,
            kind: .photo,
            width: 1200,
            height: 800,
            source: .photos,
            title: "partner.jpg",
            photosLocalIdentifier: nil
        )
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerPhoto.ownerAccountID = "partner-account"
        seed.insert(partnerPhoto)
        try seed.save()

        let assets: [PhotosAssetDescriptor] = (0..<4).map { index in
            makeAsset("synthetic-partner-defer-\(index)", offset: TimeInterval(index * 60))
        }
        let source = SpeedupPhotosSource(assets: assets)
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 2,
            inlinePerceptualHashLimit: 0
        )

        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 4)
        XCTAssertEqual(
            source.thumbnailRequests,
            [],
            "partner-shared photos must not disable S-07 deferred perceptual hashing"
        )
    }

    func testPhotoKitChunksDeduplicateCrossChunkIdentifiersAndAssetCacheHandlesDuplicates() {
        let identifiers = (0..<2_050).map { "synthetic-chunk-\($0)" } + ["synthetic-chunk-0", "synthetic-chunk-42", "synthetic-chunk-2001"]
        let chunks = PhotoKitAssetSource.chunks(identifiers, size: 2_000)
        XCTAssertEqual(chunks.count, 2)
        let flattened = chunks.flatMap { $0 }
        XCTAssertEqual(flattened.count, 2_050)
        XCTAssertEqual(Set(flattened).count, 2_050, "cross-chunk duplicate local identifiers must be deduplicated")

        let first = StubLocalIDPHAsset(stubID: "dup-local-id")
        let second = StubLocalIDPHAsset(stubID: "dup-local-id")
        let cache = PhotoKitAssetSource.assetCacheDictionary(from: [first, second])
        XCTAssertEqual(cache.count, 1)
        XCTAssertTrue(cache["dup-local-id"] === second)
    }

    // MARK: - Group 2 regressions (PR #666 review items #5-#7)

    func testImportPendingChangesPreservesInterruptedScopeCheckpoint() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let defaults = try makeDefaults()
        let assets: [PhotosAssetDescriptor] = (0..<4).map { index in
            makeAsset("synthetic-pending-keep-\(index)", offset: TimeInterval(index * 60))
        }
        let source = SpeedupPhotosSource(assets: assets)
        let gate = AsyncBatchGate()
        source.onEnrichBatchAsync = { batchIndex, _ in
            if batchIndex == 1 { await gate.enterAndWait() }
        }
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 2,
            inlinePerceptualHashLimit: 0
        )
        let controller = PhotosImportController(importer: importer, userDefaults: defaults)
        controller.addsNewPhotosAutomatically = false
        controller.configure(container: container)

        controller.start(selection: .all)
        await gate.waitUntilEntered()
        controller.cancel()
        await gate.release()
        try await waitFor(controller) { $0.state == .cancelled }
        XCTAssertNotNil(defaults.data(forKey: "Moments.photosImport.incompleteScope"))

        // A new photo arrives and the user clicks "Import new photos" (`importPendingChanges()`).
        source.onEnrichBatchAsync = nil
        source.assets.append(makeAsset("synthetic-pending-arrival", offset: 600))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-pending-arrival"]))
        try await waitFor(controller) { $0.pendingNewAssetIdentifiers == ["synthetic-pending-arrival"] }

        controller.importPendingChanges()
        try await waitFor(controller) { $0.state == .finished }

        XCTAssertNotNil(
            defaults.data(forKey: "Moments.photosImport.incompleteScope"),
            "importPendingChanges() must never erase an unfinished .all scope checkpoint"
        )

        // Closing the #671 green completion bar for `importPendingChanges()` must preserve the .all checkpoint.
        controller.dismissResult()
        XCTAssertNotNil(
            defaults.data(forKey: "Moments.photosImport.incompleteScope"),
            "dismissResult() on a finished .identifiers completion bar must preserve an unrelated .all checkpoint"
        )

        // Dismissing a failed non-scope `.identifiers` import must also preserve the .all checkpoint.
        source.resetEnrichmentLog()
        source.failBatchIndex = 0
        source.assets.append(makeAsset("synthetic-pending-fail", offset: 660))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-pending-fail"]))
        try await waitFor(controller) { $0.pendingNewAssetIdentifiers == ["synthetic-pending-fail"] }
        controller.importPendingChanges()
        try await waitFor(controller) { if case .failed = $0.state { return true }; return false }
        controller.dismissResult()
        XCTAssertNotNil(
            defaults.data(forKey: "Moments.photosImport.incompleteScope"),
            "dismissResult() on a failed .identifiers banner must preserve an unrelated .all checkpoint"
        )

        // Relaunch restores the interrupted .all Resume banner, and dismissing THAT banner clears the checkpoint.
        source.failBatchIndex = nil
        let relaunched = PhotosImportController(importer: importer, userDefaults: defaults)
        relaunched.configure(container: container)
        guard case .cancelled = relaunched.statusResult else {
            return XCTFail("relaunched controller should restore .all Resume prompt, got \(String(describing: relaunched.statusResult))")
        }
        relaunched.dismissResult()
        XCTAssertNil(
            defaults.data(forKey: "Moments.photosImport.incompleteScope"),
            "dismissResult() directly on the interrupted .all Resume prompt must clear its checkpoint"
        )
    }

    func testMidBatchFailureRetryReusesFirstBatchBoundaryTrip() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let defaults = try makeDefaults()
        let location = GeoPoint(latitude: 35.0116, longitude: 135.7681)
        let assets: [PhotosAssetDescriptor] = (0..<6).map { index in
            makeAsset("synthetic-retry-trip-\(index)", offset: TimeInterval(index * 600), location: location)
        }
        let source = SpeedupPhotosSource(assets: assets)
        source.failBatchIndex = 1
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 3,
            inlinePerceptualHashLimit: 0
        )
        let controller = PhotosImportController(importer: importer, userDefaults: defaults)
        controller.configure(container: container)

        controller.start(selection: .all)
        try await waitFor(controller) { if case .failed = $0.state { return true }; return false }
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<MediaItem>()), 3)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Trip>()), 1)

        // Retry after Batch 1 failure must reuse Batch 0's boundary trip directly without SameTripImport joins.
        source.failBatchIndex = nil
        controller.retry()
        try await waitFor(controller) { $0.state == .finished }

        let verify = ModelContext(container)
        XCTAssertEqual(try verify.fetchCount(FetchDescriptor<MediaItem>()), 6)
        XCTAssertEqual(
            try verify.fetchCount(FetchDescriptor<Trip>()),
            1,
            "retrying after a mid-batch failure must reuse the committed boundary trip"
        )
        XCTAssertEqual(
            controller.joinedResult,
            [],
            "retrying must reuse the boundary trip directly rather than splitting and triggering SameTripImport"
        )
    }

    func testPermissionDeniedDoesNotPersistStaleResumeCheckpointAndCorruptCheckpointIsCleared() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let defaults = try makeDefaults()
        let source = SpeedupPhotosSource(assets: [makeAsset("synthetic-denied-1", offset: 0)])
        source.authStatus = .denied
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil)
        )
        let controller = PhotosImportController(importer: importer, userDefaults: defaults)
        controller.configure(container: container)

        controller.start(selection: .all)
        try await waitFor(controller) { if case .failed = $0.state { return true }; return false }
        XCTAssertNil(
            defaults.data(forKey: "Moments.photosImport.incompleteScope"),
            "permissionDenied before import starts must not leave a stale Resume checkpoint"
        )

        let relaunched = PhotosImportController(importer: importer, userDefaults: defaults)
        relaunched.configure(container: container)
        XCTAssertNil(relaunched.statusResult)

        // Corrupt checkpoint bytes must be removed on configure(container:).
        let corruptDefaults = try makeDefaults()
        corruptDefaults.set(Data("{not-json".utf8), forKey: "Moments.photosImport.incompleteScope")
        let corruptController = PhotosImportController(importer: importer, userDefaults: corruptDefaults)
        corruptController.configure(container: container)
        XCTAssertNil(corruptDefaults.data(forKey: "Moments.photosImport.incompleteScope"))
    }

    func testOfflineMultiBatchImportCapsGeocodeFailuresAcrossAllBatches() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        // 6 distinct cities (>100 km apart) spanning 3 batches of 2.
        let coords: [GeoPoint] = [
            GeoPoint(latitude: 35.6762, longitude: 139.6503),
            GeoPoint(latitude: 34.6937, longitude: 135.5023),
            GeoPoint(latitude: 48.8566, longitude: 2.3522),
            GeoPoint(latitude: 51.5074, longitude: -0.1278),
            GeoPoint(latitude: 52.5200, longitude: 13.4050),
            GeoPoint(latitude: 40.7128, longitude: -74.0060)
        ]
        let assets: [PhotosAssetDescriptor] = coords.enumerated().map { idx, coord in
            makeAsset("synthetic-offline-\(idx)", offset: TimeInterval(idx * 86_400 * 10), location: coord)
        }
        let source = SpeedupPhotosSource(assets: assets)
        let failingGeocoder = CountingFailingGeocoder()
        let importer = PhotosImporter(
            source: source,
            geocoder: failingGeocoder,
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 2,
            inlinePerceptualHashLimit: 0
        )

        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 6)
        XCTAssertLessThanOrEqual(
            failingGeocoder.callCount,
            3,
            "shared ImportGeocodeGate must stop after 3 consecutive failures across all batches, not reset per batch"
        )
    }

    func testPerceptualHashBackfillSkipsMissingAssetsAndIncludesNilMissingFlag() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let seed = ModelContext(container)
        let missing = MediaItem(
            id: "backfill-missing",
            captureDate: baseDate.addingTimeInterval(180),
            kind: .photo,
            source: .photos,
            title: "missing.jpg",
            photosLocalIdentifier: "local-missing",
            photosAssetMissing: true
        )
        let nilFlag = MediaItem(
            id: "backfill-nil-flag",
            captureDate: baseDate.addingTimeInterval(120),
            kind: .photo,
            source: .photos,
            title: "nilflag.jpg",
            photosLocalIdentifier: "local-nil-flag",
            photosAssetMissing: nil
        )
        let present = MediaItem(
            id: "backfill-present",
            captureDate: baseDate.addingTimeInterval(60),
            kind: .photo,
            source: .photos,
            title: "present.jpg",
            photosLocalIdentifier: "local-present",
            photosAssetMissing: false
        )
        seed.insert(missing)
        seed.insert(nilFlag)
        seed.insert(present)
        try seed.save()

        let source = SpeedupPhotosSource(assets: [])
        // One photo per batch: requests inside a batch run at once and may
        // arrive in any order, batches are asked for newest first.
        let backfill = PhotosPerceptualHashBackfill(source: source, batchSize: 1)
        let filled = try await backfill.run(container: container, shouldPause: { false })
        XCTAssertEqual(filled, 2)
        XCTAssertEqual(
            source.thumbnailRequests,
            ["local-nil-flag", "local-present"],
            "backfill must skip photosAssetMissing == true while still hashing nil and false"
        )
    }

    func testBackfillSchedulerGenerationGuardPreventsRaceAndLogsErrors() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let source = SpeedupPhotosSource(assets: [])
        let run1Gate = AsyncBatchGate()
        let run2Gate = AsyncBatchGate()
        let runCount = LockedBox<Int>(0)
        let scheduler = PhotosPerceptualHashBackfillScheduler(
            runInUnitTests: true,
            shouldPause: { false },
            runBackfill: { _, _ in
                let idx = runCount.modify { current -> Int in
                    current += 1
                    return current
                }
                if idx == 1 {
                    await run1Gate.enterAndWait()
                } else if idx == 2 {
                    await run2Gate.enterAndWait()
                }
                return 0
            }
        )

        // Start Run 1, then interrupt with beginImport/endImport to launch Run 2 before Run 1 exits.
        scheduler.start(container: container, source: source)
        await run1Gate.waitUntilEntered()
        scheduler.beginImport()
        scheduler.endImport()
        await run2Gate.waitUntilEntered()
        XCTAssertTrue(scheduler.isRunning)

        // Let cancelled Run 1 exit; generation guard must keep Run 2's task slot intact.
        await run1Gate.release()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(scheduler.isRunning, "cancelled older run must never clear a newer run's task handle")
        scheduler.start(container: container, source: source)
        XCTAssertEqual(runCount.value, 2, "must not launch a third concurrent backfill while Run 2 is active")

        await run2Gate.release()
        for _ in 0..<100 where scheduler.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(scheduler.isRunning)

        // Non-cancellation error must be surfaced to error handler / MomentsLog, never silently swallowed.
        let recordedError = LockedBox<Bool>(false)
        let failingScheduler = PhotosPerceptualHashBackfillScheduler(
            runInUnitTests: true,
            shouldPause: { false },
            runBackfill: { _, _ in throw NSError(domain: "BackfillTestError", code: 99) },
            onError: { _ in recordedError.set(true) }
        )
        failingScheduler.start(container: container, source: source)
        for _ in 0..<100 where !recordedError.value {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(recordedError.value, "non-cancellation backfill errors must be logged, not swallowed")
    }

    // MARK: - Group 3 regressions (PR #666 review items #8-#9)

    func testFirstMultiBatchImportClassifiesBatch0HomePhotosAsDailyLifeUsingOlderBatchContext() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let home = GeoPoint(latitude: 48.1351, longitude: 11.5820)
        let day: TimeInterval = 86_400

        // 16 home photos across 6 months (2 photos per month for months 0..5,
        // plus 4 newest home photos in month 6 that land alone in Batch 0).
        var assets: [PhotosAssetDescriptor] = []
        for month in 0..<6 {
            let monthStart = TimeInterval(month * 30) * day
            assets.append(makeAsset("synthetic-home-m\(month)-a", offset: monthStart, location: home))
            assets.append(makeAsset("synthetic-home-m\(month)-b", offset: monthStart + 10 * day, location: home))
        }
        let recentStart = TimeInterval(6 * 30) * day
        for idx in 0..<4 {
            assets.append(makeAsset("synthetic-home-recent-\(idx)", offset: recentStart + TimeInterval(idx) * day, location: home))
        }

        let source = SpeedupPhotosSource(assets: assets)
        let batch0TripCount = LockedBox<Int>(-1)
        source.onEnrichBatch = { batchIndex, _ in
            if batchIndex == 1 {
                let verify = ModelContext(container)
                batch0TripCount.set((try? verify.fetchCount(FetchDescriptor<Trip>())) ?? -1)
            }
        }
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 4,
            inlinePerceptualHashLimit: 0
        )

        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 16)
        XCTAssertEqual(
            batch0TripCount.value,
            0,
            "Batch 0 must see older batches' usual-place context so recent home photos are not misclassified as a bogus trip"
        )
        let verify = ModelContext(container)
        XCTAssertEqual(try verify.fetchCount(FetchDescriptor<Trip>()), 0)
        let saved = try verify.fetch(FetchDescriptor<MediaItem>())
        XCTAssertTrue(saved.allSatisfy { $0.tripID == nil })
    }

    func testLargeImportEvictsSkippedAndProcessedAssetCacheEntriesAndBoundsOffPoolEnrichment() async throws {
        // 1. PhotoKitAssetSource cache retention/eviction drops skipped and completed handles.
        let photoKitSource = PhotoKitAssetSource()
        photoKitSource.storeCachedAssetsForTesting([
            "skip-1": StubLocalIDPHAsset(stubID: "skip-1"),
            "fresh-1": StubLocalIDPHAsset(stubID: "fresh-1"),
            "fresh-2": StubLocalIDPHAsset(stubID: "fresh-2")
        ])
        photoKitSource.retainCachedAssets(for: ["fresh-1", "fresh-2"])
        XCTAssertEqual(photoKitSource.cachedAssetCount, 2)
        photoKitSource.evictCachedAssets(for: ["fresh-1"])
        XCTAssertEqual(photoKitSource.cachedAssetCount, 1)
        photoKitSource.clearAssetCache()
        XCTAssertEqual(photoKitSource.cachedAssetCount, 0)

        // 2. PhotosImporter trims skipped IDs before Batch 0 and evicts each batch as it finishes.
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let seed = ModelContext(container)
        seed.insert(MediaItem(
            id: "existing-evict-1",
            captureDate: baseDate,
            kind: .photo,
            source: .photos,
            title: "old.jpg",
            photosLocalIdentifier: "synthetic-evict-old"
        ))
        try seed.save()

        let source = SpeedupPhotosSource(assets: [
            makeAsset("synthetic-evict-old", offset: 0),
            makeAsset("synthetic-evict-1", offset: 60),
            makeAsset("synthetic-evict-2", offset: 120),
            makeAsset("synthetic-evict-3", offset: 180),
            makeAsset("synthetic-evict-4", offset: 240)
        ])
        let importer = PhotosImporter(
            source: source,
            geocoder: SpeedupGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil),
            batchSize: 2,
            inlinePerceptualHashLimit: 0
        )
        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 4)
        XCTAssertEqual(
            source.retainedCacheSets,
            [Set(["synthetic-evict-1", "synthetic-evict-2", "synthetic-evict-3", "synthetic-evict-4"])],
            "skipped already-imported IDs must be evicted before Batch 0 starts"
        )
        XCTAssertEqual(
            source.evictedCacheBatches,
            [
                ["synthetic-evict-4", "synthetic-evict-3"],
                ["synthetic-evict-2", "synthetic-evict-1"]
            ],
            "each batch's PHAsset handles must be evicted as soon as that batch commits"
        )

        // 3. mapOffCooperativePool bounds concurrency to maxConcurrency and preserves order.
        let active = LockedBox<Int>(0)
        let peak = LockedBox<Int>(0)
        let outputs = try await PhotoKitAssetSource.mapOffCooperativePool(Array(0..<12), maxConcurrency: 4) { value in
            let current = active.modify { count -> Int in
                count += 1
                return count
            }
            peak.modify { maxSeen in maxSeen = max(maxSeen, current) }
            Thread.sleep(forTimeInterval: 0.015)
            active.modify { $0 -= 1 }
            return value * 10
        }
        XCTAssertEqual(outputs, (0..<12).map { $0 * 10 })
        XCTAssertLessThanOrEqual(peak.value, 4, "enrichment concurrency must stay bounded off the cooperative pool")
        XCTAssertGreaterThan(peak.value, 1, "enrichment should still run concurrently up to the cap")
    }

    // MARK: - Helpers

    private func makeAsset(_ id: String, offset: TimeInterval, location: GeoPoint? = nil) -> PhotosAssetDescriptor {
        PhotosAssetDescriptor(
            localIdentifier: id,
            cloudIdentifier: nil,
            creationDate: baseDate.addingTimeInterval(offset),
            location: location,
            mediaType: .image,
            pixelWidth: 1200,
            pixelHeight: 800,
            originalFilename: nil
        )
    }

    private func waitFor(
        _ controller: PhotosImportController,
        _ predicate: @escaping (PhotosImportController) -> Bool
    ) async throws {
        for _ in 0..<300 {
            if predicate(controller) { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for PhotosImportController")
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ initial: Value) { storage = initial }
    var value: Value { lock.withLock { storage } }
    func set(_ newValue: Value) { lock.withLock { storage = newValue } }
    func modify<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&storage) } }
}

private actor AsyncBatchGate {
    private var entered = false
    private var released = false
    private var enterContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        for continuation in enterContinuations { continuation.resume() }
        enterContinuations.removeAll()
        if !released {
            await withCheckedContinuation { continuation in
                releaseContinuations.append(continuation)
            }
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enterContinuations.append(continuation)
        }
    }

    func release() {
        released = true
        for continuation in releaseContinuations { continuation.resume() }
        releaseContinuations.removeAll()
    }
}

private final class SpeedupPhotosSource: PhotosAssetSource, @unchecked Sendable {
    var assets: [PhotosAssetDescriptor]
    var authStatus: PhotosAuthorizationStatus = .authorized
    var failBatchIndex: Int?
    private let lock = NSLock()
    private var _enrichedBatches: [[String]] = []
    private var _thumbnailRequests: [String] = []
    private var _retainedCacheSets: [Set<String>] = []
    private var _evictedCacheBatches: [[String]] = []
    private var changeHandler: (@Sendable (PhotosChangeEvent) -> Void)?
    var onEnrichBatch: (@Sendable (Int, [PhotosAssetDescriptor]) -> Void)?
    var onEnrichBatchAsync: (@Sendable (Int, [PhotosAssetDescriptor]) async -> Void)?

    init(assets: [PhotosAssetDescriptor]) {
        self.assets = assets
    }

    var enrichedBatches: [[String]] {
        lock.withLock { _enrichedBatches }
    }

    var thumbnailRequests: [String] {
        lock.withLock { _thumbnailRequests }
    }

    var retainedCacheSets: [Set<String>] {
        lock.withLock { _retainedCacheSets }
    }

    var evictedCacheBatches: [[String]] {
        lock.withLock { _evictedCacheBatches }
    }

    func retainCachedAssets(for localIdentifiers: Set<String>) {
        lock.withLock { _retainedCacheSets.append(localIdentifiers) }
    }

    func evictCachedAssets(for localIdentifiers: [String]) {
        lock.withLock { _evictedCacheBatches.append(localIdentifiers) }
    }

    func resetEnrichmentLog() {
        lock.withLock { _enrichedBatches = [] }
    }

    func emit(_ event: PhotosChangeEvent) {
        let handler = lock.withLock { changeHandler }
        handler?(event)
    }

    var authorizationStatus: PhotosAuthorizationStatus { authStatus }
    func requestAuthorization() async -> PhotosAuthorizationStatus { authStatus }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        switch selection {
        case .identifiers(let ids):
            let wanted = Set(ids)
            return assets.filter { wanted.contains($0.localIdentifier) }
        default:
            return assets
        }
    }

    func fetchLightweightAssets(selection: PhotosImportSelection, includesScreenshots: Bool) async throws -> [PhotosAssetDescriptor] {
        try await fetchAssets(selection: selection)
    }

    func enrichAssets(_ batch: [PhotosAssetDescriptor]) async throws -> [PhotosAssetDescriptor] {
        let batchIndex = lock.withLock { () -> Int in
            let idx = _enrichedBatches.count
            _enrichedBatches.append(batch.map(\.localIdentifier))
            return idx
        }
        onEnrichBatch?(batchIndex, batch)
        if let onEnrichBatchAsync {
            await onEnrichBatchAsync(batchIndex, batch)
        }
        if failBatchIndex == batchIndex {
            throw NSError(domain: "PhotosFirstImportSpeedupTests", code: 42)
        }
        try Task.checkCancellation()
        return batch.map { asset in
            PhotosAssetDescriptor(
                localIdentifier: asset.localIdentifier,
                cloudIdentifier: "cloud-\(asset.localIdentifier)",
                creationDate: asset.creationDate,
                modificationDate: asset.modificationDate,
                location: asset.location,
                mediaType: asset.mediaType,
                mediaSubtypes: asset.mediaSubtypes,
                duration: asset.duration,
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight,
                isFavorite: asset.isFavorite,
                albumIdentifiers: asset.albumIdentifiers,
                originalFilename: "\(asset.localIdentifier).jpg"
            )
        }
    }

    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        lock.withLock { changeHandler = handler }
        return SpeedupObservation()
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? { nil }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        lock.withLock { _thumbnailRequests.append(localIdentifier) }
        let seed = localIdentifier.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        let context = CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        for x in 0..<16 {
            let level = CGFloat((x * 16 + seed) % 256) / 255
            context.setFillColor(gray: (seed % 2 == 0) ? level : 1 - level, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 1, height: 16))
        }
        return context.makeImage()
    }
}

private final class SpeedupObservation: PhotosChangeObservation {
    func invalidate() {}
}

private struct SpeedupGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", timeZoneIdentifier: "UTC")
    }
}

private final class CountingFailingGeocoder: ImportGeocoder, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var callCount: Int { lock.withLock { count } }

    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        lock.withLock { count += 1 }
        throw URLError(.notConnectedToInternet)
    }
}

private final class StubLocalIDPHAsset: PHAsset, @unchecked Sendable {
    private let stubID: String
    init(stubID: String) {
        self.stubID = stubID
        super.init()
    }
    override var localIdentifier: String { stubID }
}
