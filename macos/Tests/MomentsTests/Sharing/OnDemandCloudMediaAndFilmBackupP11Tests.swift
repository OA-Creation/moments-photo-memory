import AVFoundation
import CloudKit
import CoreGraphics
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// P11 (`C-05` + `C-19`) unit tests:
/// - 720p motion clip export + CloudKit `PreviewAsset` upload + 0-predownload
///   on-demand fetch with local cache hit & deduplication;
/// - `SharedPreview` / `OwnPreviewTransport` isolation of `motion-*`/`video-*`/
///   `film-*` keys and protection of `od-*` Chapter Film records during photo
///   stray cleanup;
/// - Configurable `MediaCacheBudget` (`500 MB` / `1 GB` default / `5 GB` /
///   `.unlimited`) LRU eviction across on-demand media & `ThumbnailCache`, plus
///   `localSyncAndCacheFootprintBytes`;
/// - Chapter Film `CKAsset` upload to `moments-own-previews` (encrypted
///   `OwnPreviewAsset`) and `moments-shared` (`PreviewAsset`) + on-demand pull;
/// - Lightweight 14-day `LibraryBackup` including only `Moments Films/` JSON
///   scripts/records and strictly excluding `*.mp4` / `*.mov` binaries.
final class OnDemandCloudMediaAndFilmBackupP11Tests: XCTestCase {
    private var folder: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private let t0 = Date(timeIntervalSince1970: 1_785_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "OnDemandP11Tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suiteName = "moments.p11.app.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - C-05: 720p Motion Clip Export, Upload & 0-Predownload Pull

    func testSharedMotionClipExports720pUploadsAsDeployedPreviewAssetAndFetchesOnDemand() async throws {
        // Create a synthetic 1920x1080 video (simulating high-res source) to verify 720p downscaling.
        let sourceVideo = folder.appending(path: "source-1080p.mov")
        try await writeSyntheticVideo(width: 1920, height: 1080, to: sourceVideo)

        let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let backend = MockOnDemandCloudBackend(storageFolder: folder.appending(path: "mock-cloud", directoryHint: .isDirectory))

        let senderCache = folder.appending(path: "sender-cache", directoryHint: .isDirectory)
        let sender = OnDemandCloudMediaStore(
            cacheFolder: senderCache,
            thumbnailCacheFolder: nil,
            defaults: defaults,
            sharedBackend: backend,
            sharedZoneID: sharedZone,
            now: { self.t0 }
        )

        let uploadedURL = try await sender.uploadSharedMotionClip(mediaID: "photo-vid-1", sourceFileURL: sourceVideo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: uploadedURL.path))
        let excluded = try uploadedURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excluded, true, "on-demand cache files must be excluded from device backups")

        // Verify exported clip is <= 720p.
        let exportedTracks = try await AVURLAsset(url: uploadedURL).loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(exportedTracks.first)
        let naturalSize = try await track.load(.naturalSize)
        XCTAssertLessThanOrEqual(max(naturalSize.width, naturalSize.height), 1280.5)
        XCTAssertLessThanOrEqual(min(naturalSize.width, naturalSize.height), 720.5)

        // Verify deployed CloudKit record type is used (no brand-new record types).
        XCTAssertEqual(backend.savedRecords.count, 1)
        let savedRecord = try XCTUnwrap(backend.savedRecords.first)
        XCTAssertEqual(savedRecord.recordType, "PreviewAsset")
        XCTAssertEqual(savedRecord["mediaID"] as? String, "motion-photo-vid-1")
        XCTAssertNotNil(savedRecord["preview"] as? CKAsset)

        // Partner device starts with empty cache and 0 fetches (0 pre-download).
        let receiverCache = folder.appending(path: "receiver-cache", directoryHint: .isDirectory)
        let clock = LockedClock(now: t0.addingTimeInterval(100))
        let receiver = OnDemandCloudMediaStore(
            cacheFolder: receiverCache,
            thumbnailCacheFolder: nil,
            defaults: defaults,
            sharedBackend: backend,
            sharedZoneID: sharedZone,
            now: { clock.current }
        )
        XCTAssertEqual(backend.fetchCallCount, 0)

        // Concurrent on-demand requests for the same clip deduplicate to 1 CloudKit fetch.
        backend.fetchDelayNanoseconds = 60_000_000
        async let pullA = receiver.fetchMotionClipOnDemand(mediaID: "photo-vid-1")
        async let pullB = receiver.fetchMotionClipOnDemand(mediaID: "photo-vid-1")
        let (urlA, urlB) = await (pullA, pullB)
        XCTAssertNotNil(urlA)
        XCTAssertEqual(urlA, urlB)
        XCTAssertEqual(backend.fetchCallCount, 1, "concurrent pulls must deduplicate into one on-demand CKFetch")

        // Second playback hits local cache with 0 network calls and refreshes LRU timestamp.
        let cachedURL = try XCTUnwrap(urlA)
        let firstModDate = try XCTUnwrap(
            (try FileManager.default.attributesOfItem(atPath: cachedURL.path))[.modificationDate] as? Date
        )
        clock.advance(by: 300)
        let hitURL = await receiver.fetchMotionClipOnDemand(mediaID: "photo-vid-1")
        XCTAssertEqual(hitURL, cachedURL)
        XCTAssertEqual(backend.fetchCallCount, 1, "cached clip must not re-download")
        let secondModDate = try XCTUnwrap(
            (try FileManager.default.attributesOfItem(atPath: cachedURL.path))[.modificationDate] as? Date
        )
        XCTAssertGreaterThan(secondModDate, firstModDate, "cache hit must bump LRU timestamp")
    }

    // MARK: - SharedPreview & OwnPreviewTransport Isolation

    func testSharedPreviewDecodersIgnoreAndRouteOnDemandKeysWithoutPollutingJPEGs() throws {
        let previewsDir = folder.appending(path: "SharedPreviews", directoryHint: .isDirectory)
        let previews = SharedPreviewFiles(folder: previewsDir)
        let mp4Bytes = Data("synthetic-mp4-stream".utf8)

        for key in ["motion-m1", "video-m2", "film-tripA-vjob1"] {
            let written = try previews.write(mp4Bytes, mediaID: key)
            XCTAssertTrue(written.path.contains("OnDemandMediaCache"))
            XCTAssertEqual(written.pathExtension, "mp4")
            XCTAssertFalse(FileManager.default.fileExists(atPath: previews.url(mediaID: key).path),
                           "on-demand media must never be written into SharedPreviews as .jpg")
            XCTAssertNil(previews.data(mediaID: key), "JPEG preview reader must ignore \(key)")
            XCTAssertNil(SharedPreviewFiles.presence.url(mediaID: key, in: previews))
            XCTAssertNil(SharedPreviewFiles.presence.validatedURL(mediaID: key, in: previews))
        }

        previews.remove(mediaID: "motion-m1")
        let expectedRemoved = OnDemandCloudMediaStore.cachedFileURL(
            forKey: "motion-m1",
            in: previews.onDemandMediaCacheFolder
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedRemoved.path))
    }

    func testOwnPreviewTransportStrayCleanupPreservesOnDemandFilmRecords() async throws {
        let key = Data(repeating: 0x33, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "own-previews", directoryHint: .isDirectory))
        _ = try previews.write(Data("photo-preview-jpeg".utf8), mediaID: "photo-1")

        let backend = MockLegacyOwnPreviewBackend()
        let photoStray = OwnPreviewTransport.recordName(mediaID: "photo-deleted", key: key)
        let filmRecordName = OnDemandCloudMediaKey.ownRecordName(
            logicalKey: OnDemandCloudMediaKey.filmKey(chapterID: "trip-1", version: "job-9"),
            key: key
        )
        backend.seed(recordName: photoStray)
        backend.seed(recordName: filmRecordName)

        let transport = OwnPreviewTransport(
            backend: backend,
            zoneID: zoneID,
            nameKey: key,
            previews: previews
        )

        // Photo preview fetch refuses on-demand keys directly.
        let ignored = await transport.fetchPreview(mediaID: "film-trip-1-vjob-9")
        XCTAssertNil(ignored)
        XCTAssertEqual(backend.fetchCount, 0)

        // Photo stray cleanup deletes stray photo `ok-*` record while preserving `od-*` Chapter Film record.
        await transport.syncPreviews(desiredMediaIDs: ["photo-1"], sources: [], pruneStrays: true)
        XCTAssertTrue(backend.deletedRecordNames.contains(photoStray))
        XCTAssertFalse(backend.deletedRecordNames.contains(filmRecordName),
                       "OwnPreviewTransport photo stray cleanup must never delete on-demand Chapter Films")
        XCTAssertTrue(backend.presentRecordNames.contains(filmRecordName))
    }

    // MARK: - Configurable Cache Budget, Unlimited Mode & Footprint Calculator

    func testCacheBudgetEnforcesLRUAcrossOnDemandAndThumbnailsAndRespectsUnlimited() throws {
        let onDemandDir = folder.appending(path: "OnDemandMediaCache", directoryHint: .isDirectory)
        let thumbDir = folder.appending(path: "Thumbnails", directoryHint: .isDirectory)
        let sharedDir = folder.appending(path: "SharedPreviews", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: onDemandDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)

        let oldClip = onDemandDir.appending(path: "old-clip.mp4")
        let newClip = onDemandDir.appending(path: "new-clip.mp4")
        let oldThumb = thumbDir.appending(path: "old-thumb.jpg")
        let preview = sharedDir.appending(path: "p1.jpg")
        try Data(repeating: 0x01, count: 4_000).write(to: oldClip)
        try Data(repeating: 0x02, count: 4_000).write(to: newClip)
        try Data(repeating: 0x03, count: 4_000).write(to: oldThumb)
        try Data(repeating: 0x04, count: 2_500).write(to: preview)

        try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: oldClip.path)
        try FileManager.default.setAttributes([.modificationDate: t0.addingTimeInterval(60)], ofItemAtPath: oldThumb.path)
        try FileManager.default.setAttributes([.modificationDate: t0.addingTimeInterval(120)], ofItemAtPath: newClip.path)

        // Footprint calculator sums all three directories accurately.
        let footprint = OnDemandCloudMediaStore.localSyncAndCacheFootprint(
            onDemandCacheFolder: onDemandDir,
            sharedPreviewsFolder: sharedDir,
            thumbnailCacheFolder: thumbDir
        )
        XCTAssertEqual(footprint.onDemandMediaBytes, 8_000)
        XCTAssertEqual(footprint.sharedPreviewsBytes, 2_500)
        XCTAssertEqual(footprint.thumbnailCacheBytes, 4_000)
        XCTAssertEqual(
            OnDemandCloudMediaStore.localSyncAndCacheFootprintBytes(
                onDemandCacheFolder: onDemandDir,
                sharedPreviewsFolder: sharedDir,
                thumbnailCacheFolder: thumbDir
            ),
            14_500
        )

        // `.unlimited` skips eviction in both OnDemandCloudMediaStore and ThumbnailCache.
        let unlimitedPlan = OnDemandCloudMediaStore.enforceBudget(
            in: onDemandDir,
            thumbnailCacheFolder: thumbDir,
            budget: .unlimited
        )
        XCTAssertEqual(unlimitedPlan.evictedIDs, [])
        XCTAssertEqual(ThumbnailCache.evictDiskCacheIfNeeded(in: thumbDir, budget: .unlimited), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldClip.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldThumb.path))

        // Explicit small byte cap on ThumbnailCache evicts oldest thumbnail.
        let evictedThumbs = ThumbnailCache.evictDiskCacheIfNeeded(in: thumbDir, maxBytes: 1_000)
        XCTAssertEqual(evictedThumbs, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldThumb.path))
    }

    // MARK: - C-19: Chapter Film iCloud Persistence & On-Demand Pull

    @MainActor
    func testChapterFilmUploadsEncryptedOwnAndSharedCopiesAndPullsOnDemand() async throws {
        let key = Data(repeating: 0x77, count: 32)
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownBackend = MockOnDemandCloudBackend(storageFolder: folder.appending(path: "cloud-own", directoryHint: .isDirectory))
        let sharedBackend = MockOnDemandCloudBackend(storageFolder: folder.appending(path: "cloud-shared", directoryHint: .isDirectory))

        let tripID = CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "trip-shared"), zoneID: sharedZone)
        let trip = CKRecord(recordType: SyncRecordType.trip.rawValue, recordID: tripID)
        trip[SyncSchema.idField] = "trip-shared" as NSString
        sharedBackend.seed(trip)

        let filmRoot = folder.appending(path: "Moments Films", directoryHint: .isDirectory)
        let filmFolder = FilmFolder(root: filmRoot)
        let mp4Payload = Data("synthetic-chapter-film-mp4-data".utf8)
        let privateRecord = FilmChapterRecord(chapterID: "trip-private", title: "Private", style: "ink")
        let sharedRecord = FilmChapterRecord(chapterID: "trip-shared", title: "Shared", style: "watercolor")
        _ = try filmFolder.addVersion(
            FilmChapterRecord.Version(id: "job-priv", style: "ink", madeAt: t0),
            files: ["film.mp4": mp4Payload, "script.json": Data("{\"shots\":[]}".utf8)],
            to: privateRecord
        )
        _ = try filmFolder.addVersion(
            FilmChapterRecord.Version(id: "job-share", style: "watercolor", madeAt: t0),
            files: ["film.mp4": mp4Payload, "script.json": Data("{\"shots\":[]}".utf8)],
            to: sharedRecord
        )

        let cloudStore = OnDemandCloudMediaStore(
            cacheFolder: folder.appending(path: "director-cache", directoryHint: .isDirectory),
            thumbnailCacheFolder: nil,
            defaults: defaults,
            ownBackend: ownBackend,
            ownZoneID: ownZone,
            ownNameKey: key,
            sharedBackend: sharedBackend,
            sharedZoneID: sharedZone,
            now: { self.t0 }
        )
        let studio = FilmStudio(store: FilmStandInStore(relay: FilmRelayStandIn()))
        let director = FilmDirector(studio: studio, folder: filmFolder, cloudMediaStore: cloudStore)

        // Sync unsynced local `.mp4`s to iCloud.
        let uploadedCount = await director.syncUnsyncedFilmsToCloud { $0 == "trip-shared" }
        XCTAssertEqual(uploadedCount, 2)
        XCTAssertEqual(ownBackend.savedRecords.count, 2, "both private and shared films upload encrypted OwnPreviewAsset")
        XCTAssertEqual(sharedBackend.savedRecords.count, 1, "only shared chapter films also upload to moments-shared")

        for ownRec in ownBackend.savedRecords {
            XCTAssertEqual(ownRec.recordType, "OwnPreviewAsset")
            XCTAssertTrue(OnDemandCloudMediaKey.isOnDemandOwnRecordName(ownRec.recordID.recordName))
            XCTAssertNil(ownRec["mediaID"], "own-zone film mediaID must be encrypted")
            XCTAssertNotNil(ownRec.encryptedValues["mediaID"] as? String)
            XCTAssertNotNil(ownRec["preview"] as? CKAsset)
        }
        let sharedRec = try XCTUnwrap(sharedBackend.savedRecords.first)
        XCTAssertEqual(sharedRec.recordType, "PreviewAsset")
        XCTAssertEqual(sharedRec["mediaID"] as? String, "film-trip-shared-vjob-share")

        // Second scan skips already-uploaded films.
        let secondCount = await director.syncUnsyncedFilmsToCloud { $0 == "trip-shared" }
        XCTAssertEqual(secondCount, 0)
        XCTAssertEqual(sharedBackend.metadataCallCount, 6, "Two batch probes and one confirmation, each with film and Trip")
        XCTAssertEqual(sharedBackend.fetchCallCount, 0)
        XCTAssertEqual(sharedBackend.savedRecords.count, 1)

        // Local file present -> fetchFilmOnDemand returns local file with 0 CloudKit fetches.
        let localHit = await director.fetchFilmOnDemand(chapterID: "trip-private", version: "job-priv")
        XCTAssertEqual(localHit, filmFolder.filmURL("trip-private", version: "job-priv"))
        XCTAssertEqual(ownBackend.fetchCallCount, 0)

        // Remove local `.mp4` (simulating another Mac/iPhone or cleared local render) -> pulls on demand from iCloud!
        try FileManager.default.removeItem(at: filmFolder.filmURL("trip-private", version: "job-priv"))
        let pulledURL = await director.fetchFilmOnDemand(chapterID: "trip-private", version: "job-priv")
        let unwrappedPulled = try XCTUnwrap(pulledURL)
        XCTAssertEqual(try Data(contentsOf: unwrappedPulled), mp4Payload)
        XCTAssertEqual(ownBackend.fetchCallCount, 1)

        // Partner device with only sharedBackend pulls the shared chapter film on demand.
        let partnerStore = OnDemandCloudMediaStore(
            cacheFolder: folder.appending(path: "partner-film-cache", directoryHint: .isDirectory),
            thumbnailCacheFolder: nil,
            defaults: defaults,
            sharedBackend: sharedBackend,
            sharedZoneID: sharedZone,
            now: { self.t0 }
        )
        let partnerPulled = await partnerStore.fetchFilmOnDemand(chapterID: "trip-shared", version: "job-share", preferSharedZone: true)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(partnerPulled)), mp4Payload)
        XCTAssertEqual(sharedBackend.fetchCallCount, 1)
    }

    // MARK: - C-19: Lightweight 14-Day LibraryBackup (JSON Scripts Only, Zero MP4s)

    @MainActor
    func testLibraryBackupIncludesOnlyTinyFilmJSONMetadataAndRestoresMissingScripts() throws {
        let storeURL = folder.appending(path: "Moments.store")
        let container = try MomentsPersistence.makeContainer(url: storeURL)
        container.mainContext.insert(MediaItem(id: "synthetic-photo-1"))
        try container.mainContext.save()

        let filmsDir = folder.appending(path: "Moments Films", directoryHint: .isDirectory)
        let filmFolder = FilmFolder(root: filmsDir)
        try filmFolder.keepNewCharacters([
            "character.json": Data("{\"names\":[\"A\",\"B\"]}".utf8),
            "poster.jpg": Data(repeating: 0xFF, count: 64_000)
        ])
        try filmFolder.approveNewCharacters()

        let scriptBytes = Data("{\"title\":\"Kyoto\",\"shots\":[{\"text\":\"Rainy lantern alley\"}]}".utf8)
        let bigMP4Bytes = Data(repeating: 0xAA, count: 2_000_000) // 2 MB synthetic binary
        let bigMOVBytes = Data(repeating: 0xBB, count: 1_500_000) // 1.5 MB synthetic binary
        let record = FilmChapterRecord(chapterID: "trip-kyoto", title: "Kyoto", style: "watercolor")
        _ = try filmFolder.addVersion(
            FilmChapterRecord.Version(id: "job-42", style: "watercolor", madeAt: t0),
            files: [
                "film.mp4": bigMP4Bytes,
                "poster.jpg": Data(repeating: 0xCC, count: 120_000),
                "source.zip": Data(repeating: 0xDD, count: 500_000),
                "script.json": scriptBytes
            ],
            to: record
        )
        try scriptBytes.write(to: filmFolder.scriptURL("trip-kyoto"))
        try bigMOVBytes.write(to: filmFolder.versionFolder("trip-kyoto", version: "job-42").appendingPathComponent("extra.mov"))

        let location = LibraryLocation(
            storeURL: storeURL,
            correctionLogURL: folder.appending(path: "trip-corrections.jsonl"),
            filmsFolderURL: filmsDir
        )

        // librarySize must NOT count the 3.5 MB of video binaries.
        let estimatedSize = LibraryBackup.librarySize(location)
        XCTAssertLessThan(estimatedSize, 2_000_000, "librarySize must exclude film *.mp4 / *.mov binaries")

        let backupFolder = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: t0)
        let backedUpFilms = backupFolder.appending(path: LibraryBackup.filmMetadataFolderName, directoryHint: .isDirectory)

        // Tiny JSON metadata files are present in backup.
        XCTAssertTrue(FileManager.default.fileExists(atPath: backedUpFilms.appending(path: "characters/character.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backedUpFilms.appending(path: "characters/record.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backedUpFilms.appending(path: "chapters/trip-kyoto/record.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backedUpFilms.appending(path: "chapters/trip-kyoto/script.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backedUpFilms.appending(path: "chapters/trip-kyoto/job-42/script.json").path))

        // Video binaries, zips, and posters are STRICTLY excluded.
        XCTAssertFalse(FileManager.default.fileExists(atPath: backedUpFilms.appending(path: "chapters/trip-kyoto/job-42/film.mp4").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backedUpFilms.appending(path: "chapters/trip-kyoto/job-42/extra.mov").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backedUpFilms.appending(path: "chapters/trip-kyoto/job-42/source.zip").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backedUpFilms.appending(path: "chapters/trip-kyoto/job-42/poster.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backedUpFilms.appending(path: "characters/poster.jpg").path))

        let backupFilmsSize = OnDemandCloudMediaStore.directoryByteSize(backedUpFilms)
        XCTAssertLessThan(backupFilmsSize, 30_000, "backed-up Moments Films metadata must remain KB-lightweight")

        // Delete script.json and record.json locally, keep an edited character.json, and verify restore puts missing JSONs back without clobbering existing ones or videos.
        try FileManager.default.removeItem(at: filmFolder.scriptURL("trip-kyoto"))
        try FileManager.default.removeItem(at: filmFolder.chapterFolder("trip-kyoto").appendingPathComponent("record.json"))
        let newerCharacterJSON = Data("{\"names\":[\"Updated\"]}".utf8)
        try newerCharacterJSON.write(to: filmFolder.charactersFolder.appendingPathComponent("character.json"))

        try LibraryBackup.scheduleRestore(from: backupFolder, location: location)
        let notice = LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: t0.addingTimeInterval(600))
        XCTAssertNil(notice?.failure)

        XCTAssertEqual(try Data(contentsOf: filmFolder.scriptURL("trip-kyoto")), scriptBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: filmFolder.chapterFolder("trip-kyoto").appendingPathComponent("record.json").path))
        XCTAssertEqual(
            try Data(contentsOf: filmFolder.charactersFolder.appendingPathComponent("character.json")),
            newerCharacterJSON,
            "restore must not overwrite existing local film metadata"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: filmFolder.filmURL("trip-kyoto", version: "job-42").path),
                      "restore must leave existing local .mp4 untouched")
    }

    // MARK: - Helpers

    private func writeSyntheticVideo(width: Int, height: Int, to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<15 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            if let base = CVPixelBufferGetBaseAddress(pixels) {
                memset(base, 0x66, CVPixelBufferGetBytesPerRow(pixels) * height)
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }
}

// MARK: - Test Doubles

private final class LockedClock: @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<Date>

    init(now: Date) {
        self.state = OSAllocatedUnfairLock(initialState: now)
    }

    var current: Date {
        state.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        state.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

private final class MockOnDemandCloudBackend: OnDemandCloudMediaBackend, @unchecked Sendable {
    private struct State {
        var recordsByID: [CKRecord.ID: CKRecord] = [:]
        var savedRecords: [CKRecord] = []
        var ensuredZones: [CKRecordZone.ID] = []
        var metadataCallCount = 0
        var fetchCallCount = 0
        var fetchDelayNanoseconds: UInt64 = 0
    }

    private let storageFolder: URL
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(storageFolder: URL) {
        self.storageFolder = storageFolder
        try? FileManager.default.createDirectory(at: storageFolder, withIntermediateDirectories: true)
    }

    var savedRecords: [CKRecord] { state.withLock { $0.savedRecords } }
    var metadataCallCount: Int { state.withLock { $0.metadataCallCount } }
    var fetchCallCount: Int { state.withLock { $0.fetchCallCount } }
    var fetchDelayNanoseconds: UInt64 {
        get { state.withLock { $0.fetchDelayNanoseconds } }
        set { state.withLock { $0.fetchDelayNanoseconds = newValue } }
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {
        state.withLock { $0.ensuredZones.append(zoneID) }
    }

    func saveRecord(_ record: CKRecord) async throws {
        // Persist a copy of the CKAsset file into mock-cloud storage so later
        // fetches still work even if the caller's local cache file is evicted.
        if let asset = record["preview"] as? CKAsset, let sourceURL = asset.fileURL {
            let copyURL = storageFolder.appending(path: "\(UUID().uuidString).mp4")
            try FileManager.default.copyItem(at: sourceURL, to: copyURL)
            record["preview"] = CKAsset(fileURL: copyURL)
        }
        state.withLock { state in
            state.recordsByID[record.recordID] = record
            state.savedRecords.append(record)
        }
    }

    func seed(_ record: CKRecord) {
        state.withLock { $0.recordsByID[record.recordID] = record }
    }

    func filmMetadata(with id: CKRecord.ID) async throws -> CKRecord? {
        state.withLock { state in
            state.metadataCallCount += 1
            guard let record = state.recordsByID[id] else { return nil }
            let metadata = CKRecord(recordType: record.recordType, recordID: id)
            metadata["updatedAt"] = record["updatedAt"]
            metadata[SyncSchema.idField] = record[SyncSchema.idField]
            return metadata
        }
    }

    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
        let delay = state.withLock { state -> UInt64 in
            state.fetchCallCount += 1
            return state.fetchDelayNanoseconds
        }
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }
        return state.withLock { $0.recordsByID[id] }
    }
}

private final class MockLegacyOwnPreviewBackend: OwnPreviewCloudBackend, @unchecked Sendable {
    private struct State {
        var present: Set<String> = []
        var deleted: Set<String> = []
        var fetchCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var presentRecordNames: Set<String> { state.withLock { $0.present } }
    var deletedRecordNames: Set<String> { state.withLock { $0.deleted } }
    var fetchCount: Int { state.withLock { $0.fetchCount } }

    func seed(recordName: String) {
        state.withLock { $0.present.insert(recordName) }
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {}

    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> {
        state.withLock { $0.present }
    }

    func modifyRecords(
        saving: [CKRecord],
        deleting: [CKRecord.ID]
    ) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
        state.withLock { state in
            var saved = Set<CKRecord.ID>()
            for record in saving {
                state.present.insert(record.recordID.recordName)
                saved.insert(record.recordID)
            }
            var deleted = Set<CKRecord.ID>()
            for id in deleting {
                state.present.remove(id.recordName)
                state.deleted.insert(id.recordName)
                deleted.insert(id)
            }
            return (saved, deleted)
        }
    }

    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
        state.withLock { $0.fetchCount += 1 }
        return nil
    }
}
