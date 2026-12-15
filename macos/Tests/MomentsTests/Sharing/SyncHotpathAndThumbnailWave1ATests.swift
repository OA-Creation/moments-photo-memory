import AppKit
import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import Observation
import os
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// Wave 1-A synthetic benchmarks and unit tests for:
/// - #1 (S-01): Preview degraded-file fast path + incremental reconcile check
/// - #2 (S-02): O(1) thumbnail invalidation + batched sync invalidation + sharded ThumbnailEditions
/// - #20 (S-04): Platform-tiered ThumbnailCache memory limits + memory pressure release
/// - #35a (S-17): PhotoKit continuation resume-once + cancellation guard
/// - #36 (S-18): PartnerPhotosAutoSaver batched assetExists & incremental fresh fast path + OnDemandCloudMediaStore throttled background budget
final class SyncHotpathAndThumbnailWave1ATests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_785_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "Wave1ATests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    @MainActor
    func testWave1ABenchmarkMeasurements() async throws {
        SharedPreviewProducer.clearDegradedFileCache()

        // --- 1. S-01: 2,000 >=24KB preview files degraded check + incremental reconcile ---
        let previewsFolder = folder.appending(path: "s01-previews", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: previewsFolder, withIntermediateDirectories: true)
        let previews = SharedPreviewFiles(folder: previewsFolder)
        let largeJPEG = try makeNoisyJPEGData(width: 1024, height: 768)
        XCTAssertGreaterThanOrEqual(largeJPEG.count, 24_000, "fixture must exceed 24 KB fast-path threshold")

        let previewCount = 2_000
        var urls: [URL] = []
        urls.reserveCapacity(previewCount)
        for i in 0..<previewCount {
            let mediaID = "m-bench-\(i)"
            let url = previews.url(mediaID: mediaID)
            try largeJPEG.write(to: url)
            urls.append(url)
        }

        let s01ColdStart = ContinuousClock.now
        var degradedCount = 0
        for url in urls {
            if SharedPreviewProducer.isDegradedPreviewFile(at: url, originalWidth: 4032, originalHeight: 3024) {
                degradedCount += 1
            }
        }
        let s01ColdMs = durationMs(ContinuousClock.now - s01ColdStart)
        XCTAssertEqual(degradedCount, 0)

        let s01WarmStart = ContinuousClock.now
        for url in urls {
            _ = SharedPreviewProducer.isDegradedPreviewFile(at: url, originalWidth: 4032, originalHeight: 3024)
        }
        let s01WarmMs = durationMs(ContinuousClock.now - s01WarmStart)

        // Incremental reconcile with 2,000 own items after editing 1 memory.
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let ctx = container.mainContext
        let trip = Trip(id: "t-bench", name: "Bench Trip", updatedAt: t0)
        ctx.insert(trip)
        var firstItem: MediaItem?
        for i in 0..<previewCount {
            let item = MediaItem(
                id: "m-bench-\(i)",
                captureDate: t0.addingTimeInterval(Double(i)),
                width: 4032,
                height: 3024,
                title: "",
                trip: trip,
                updatedAt: t0
            )
            item.ownerAccountID = MomentsAccount.localID
            ctx.insert(item)
            if i == 0 { firstItem = item }
        }
        try ctx.save()

        let key = Data(repeating: 0x19, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let previewsZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "s01-own-state", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            excludedZoneIDs: [previewsZoneID],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: previews
        )
        let firstOut = await engine.reconcile(sharingScope: nil)
        XCTAssertEqual(firstOut.desiredOwnMediaIDs.count, previewCount)
        XCTAssertTrue(firstOut.ownPreviewSources.isEmpty)

        // Now save 1 memory on item 0 (simulating routine daily edit).
        let mem = Memory(id: "mem-bench-1", text: "Quick note", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: firstItem)
        ctx.insert(mem)
        try ctx.save()
        let singleMemChanges = SyncLocalChanges(saved: [mem.persistentModelID], deleted: [], isKnown: true)
        let s01ReconcileStart = ContinuousClock.now
        let secondOut = await engine.reconcile(sharingScope: nil, localChanges: singleMemChanges)
        let s01ReconcileMs = durationMs(ContinuousClock.now - s01ReconcileStart)
        XCTAssertTrue(secondOut.ownPreviewSources.isEmpty)

        // --- 2. S-02: 10,000-file Thumbnails dir invalidation + 200 ThumbnailEditions observers ---
        let thumbDir = folder.appending(path: "s02-thumbs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
        let dummyBytes = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let thumbCount = 10_000
        for i in 0..<thumbCount {
            let file = thumbDir.appending(path: "thumb-\(i)-280x280.jpg")
            try dummyBytes.write(to: file)
        }
        let thumbCache = ThumbnailCache(directory: thumbDir, photos: nil)
        // Wait deterministically for the one-time startup directory index pass to complete.
        let indexDeadline = ContinuousClock.now + .seconds(5)
        while ThumbnailCache.estimatedDiskBytes(in: thumbDir) == nil && ContinuousClock.now < indexDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(ThumbnailCache.estimatedDiskBytes(in: thumbDir), "startup directory index must complete before benchmark")

        let s02InvalidateStart = ContinuousClock.now
        for i in 0..<50 {
            await thumbCache.invalidatePreviews(for: ["thumb-\(i)"])
        }
        let s02InvalidateMs = durationMs(ContinuousClock.now - s02InvalidateStart)

        XCTAssertFalse(FileManager.default.fileExists(atPath: thumbDir.appending(path: "thumb-0-280x280.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: thumbDir.appending(path: "thumb-9999-280x280.jpg").path))

        let editions = ThumbnailEditions()
        let unrelatedFires = OSAllocatedUnfairLock(initialState: 0)
        let targetFired = OSAllocatedUnfairLock(initialState: false)
        for i in 0..<200 {
            let id = "obs-\(i)"
            withObservationTracking {
                _ = editions.count(of: id)
            } onChange: {
                if i == 0 {
                    targetFired.withLock { $0 = true }
                } else {
                    unrelatedFires.withLock { $0 += 1 }
                }
            }
        }
        editions.bump(["obs-0"])
        XCTAssertTrue(targetFired.withLock { $0 })
        let s02UnrelatedFires = unrelatedFires.withLock { $0 }
        XCTAssertLessThanOrEqual(s02UnrelatedFires, 3, "sharded editions must not broadcast to the whole screen")

        // --- 3. S-18a: PartnerPhotosAutoSaver 5,000 already-bound items XPC call count ---
        let bindingStore = PartnerAssetBindingStore(localCacheURL: folder.appending(path: "s18-bindings.json"))
        let writeGuard = PartnerPhotosWriteGuard()
        let fakeLibrary = BenchPartnerLibraryClient()
        var partnerItems: [PartnerMediaDescriptor] = []
        partnerItems.reserveCapacity(5_000)
        for i in 0..<5_000 {
            let mediaID = "partner-bench-\(i)"
            let localID = "local-partner-\(i)"
            fakeLibrary.seedExisting(localID)
            let binding = PartnerAssetBinding(
                mediaID: mediaID,
                cloudIdentifier: "cloud-\(i)",
                origin: .savedByMoments,
                mediaKindRaw: MediaKind.photo.rawValue,
                assetRevision: 1,
                updatedAt: t0
            )
            try bindingStore.recordBinding(binding, localIdentifier: localID, writeGuard: writeGuard, in: nil)
            partnerItems.append(PartnerMediaDescriptor(mediaID: mediaID, captureDate: t0, width: 1000, height: 1000))
        }
        let autoSaver = PartnerPhotosAutoSaver(
            libraryClient: fakeLibrary,
            dedupBackend: BenchDedupBackend(),
            albumClient: BenchAlbumClient(),
            bindingStore: bindingStore,
            writeGuard: writeGuard,
            batchYieldNanoseconds: 0,
            now: { self.t0 }
        )
        let s18PartnerStart = ContinuousClock.now
        let partnerSummary = await autoSaver.processItems(partnerItems, forceImmediate: true)
        let s18PartnerMs = durationMs(ContinuousClock.now - s18PartnerStart)
        XCTAssertEqual(partnerSummary.savedNew, 0)
        let s18SingleXPCs = fakeLibrary.singleExistsCalls
        let s18BatchCalls = fakeLibrary.batchExistsCalls
        XCTAssertEqual(s18SingleXPCs, 0, "must use batched existingAssetLocalIdentifiers instead of per-item assetExists")
        XCTAssertEqual(s18BatchCalls, 1)

        // --- 4. S-18b: OnDemandCloudMediaStore download with 10,000-file Thumbnails dir ---
        let onDemandDir = folder.appending(path: "s18-ondemand", directoryHint: .isDirectory)
        let suiteName = "moments.wave1a.bench.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        MediaCacheBudget.save(.gb1, to: defaults)

        let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let mockBackend = BenchOnDemandBackend(storageFolder: folder.appending(path: "s18-cloud", directoryHint: .isDirectory))
        let clipFile = folder.appending(path: "clip.mp4")
        try Data(repeating: 0x22, count: 65_536).write(to: clipFile)
        try mockBackend.seedClip(logicalKey: OnDemandCloudMediaKey.motionKey(mediaID: "vid-1"), zoneID: sharedZone, fileURL: clipFile)

        let onDemandStore = OnDemandCloudMediaStore(
            cacheFolder: onDemandDir,
            thumbnailCacheFolder: thumbDir,
            defaults: defaults,
            sharedBackend: mockBackend,
            sharedZoneID: sharedZone,
            now: { self.t0 }
        )
        let s18OnDemandStart = ContinuousClock.now
        let downloaded = await onDemandStore.fetchMotionClipOnDemand(mediaID: "vid-1")
        let s18OnDemandMs = durationMs(ContinuousClock.now - s18OnDemandStart)
        XCTAssertNotNil(downloaded)

        print("""
        === WAVE1A BENCHMARK RESULTS ===
        S-01 isDegradedPreviewFile(2000 files >=24KB) cold=\(String(format: "%.2f", s01ColdMs))ms warm=\(String(format: "%.2f", s01WarmMs))ms
        S-01 CloudSyncEngine.reconcile(2000 own items, 1 Memory save)=\(String(format: "%.2f", s01ReconcileMs))ms
        S-02 invalidatePreviews(50 calls on 10,000-file Thumbnails)=\(String(format: "%.2f", s02InvalidateMs))ms (\(String(format: "%.2f", s02InvalidateMs / 50.0))ms/call)
        S-02 ThumbnailEditions.bump unrelated observer fires=\(s02UnrelatedFires)/199
        S-18a PartnerPhotosAutoSaver(5000 bound items) singleAssetExistsCalls=\(s18SingleXPCs) batchCalls=\(s18BatchCalls) elapsed=\(String(format: "%.2f", s18PartnerMs))ms
        S-18b OnDemandCloudMediaStore.fetchMotionClipOnDemand(with 10,000-file Thumbnails)=\(String(format: "%.2f", s18OnDemandMs))ms
        ================================
        """)
    }

    // MARK: - S-01 Unit Tests

    func testS01DegradedPreviewFastPathCacheAndCorruptRejection() throws {
        SharedPreviewProducer.clearDegradedFileCache()
        let previews = SharedPreviewFiles(folder: folder.appending(path: "s01-unit", directoryHint: .isDirectory))
        let largeValid = try makeNoisyJPEGData(width: 1024, height: 768)
        XCTAssertGreaterThanOrEqual(largeValid.count, 24_000)

        let validURL = try previews.write(largeValid, mediaID: "p-valid")
        XCTAssertEqual(SharedPreviewProducer.previewFileStatus(at: validURL, originalWidth: 4032, originalHeight: 3024), .valid)
        XCTAssertFalse(SharedPreviewProducer.isDegradedPreviewFile(at: validURL, originalWidth: 4032, originalHeight: 3024))

        // Corrupt >= 24 KB payload (not valid JPEG SOI/EOI) must still be caught as degraded.
        let largeCorruptURL = folder.appending(path: "corrupt-large.jpg")
        try Data(repeating: 0x5A, count: 32_768).write(to: largeCorruptURL)
        XCTAssertEqual(SharedPreviewProducer.previewFileStatus(at: largeCorruptURL, originalWidth: 4032, originalHeight: 3024), .degraded)

        // Small (< 24 KB) degraded micro-thumbnail vs genuinely small original.
        let microJPEG = try makeNoisyJPEGData(width: 96, height: 72)
        XCTAssertLessThan(microJPEG.count, 24_000)
        let microURL = try previews.write(microJPEG, mediaID: "p-micro")
        XCTAssertEqual(SharedPreviewProducer.previewFileStatus(at: microURL, originalWidth: 4032, originalHeight: 3024), .degraded)
        XCTAssertEqual(SharedPreviewProducer.previewFileStatus(at: microURL, originalWidth: 96, originalHeight: 72), .valid)

        // Overwriting via SharedPreviewFiles.write immediately forgets the cached degraded verdict.
        _ = try previews.write(largeValid, mediaID: "p-micro")
        XCTAssertEqual(SharedPreviewProducer.previewFileStatus(at: microURL, originalWidth: 4032, originalHeight: 3024), .valid)

        // Missing file reports .missing (and isDegradedPreviewFile stays false, matching existing contract).
        previews.remove(mediaID: "p-micro")
        XCTAssertEqual(SharedPreviewProducer.previewFileStatus(at: microURL, originalWidth: 4032, originalHeight: 3024), .missing)
        XCTAssertFalse(SharedPreviewProducer.isDegradedPreviewFile(at: microURL, originalWidth: 4032, originalHeight: 3024))
    }

    @MainActor
    func testS01CloudSyncEngineIncrementalReconcileEvictsOnPreviewRemoveAndMediaItemEdit() async throws {
        let previews = SharedPreviewFiles(folder: folder.appending(path: "s01-inc-previews", directoryHint: .isDirectory))
        let largeValid = try makeNoisyJPEGData(width: 1024, height: 768)

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let ctx = container.mainContext
        let trip = Trip(id: "t-inc", name: "Incremental Trip", updatedAt: t0)
        let itemA = MediaItem(id: "m-inc-a", captureDate: t0, width: 4032, height: 3024, title: "", trip: trip, updatedAt: t0)
        let itemB = MediaItem(id: "m-inc-b", captureDate: t0, width: 4032, height: 3024, title: "", trip: trip, updatedAt: t0)
        itemA.ownerAccountID = MomentsAccount.localID
        itemB.ownerAccountID = MomentsAccount.localID
        ctx.insert(trip)
        ctx.insert(itemA)
        ctx.insert(itemB)
        try ctx.save()

        _ = try previews.write(largeValid, mediaID: "m-inc-a")
        _ = try previews.write(largeValid, mediaID: "m-inc-b")

        let key = Data(repeating: 0x31, count: 32)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName),
                    stateFolder: folder.appending(path: "s01-inc-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            excludedZoneIDs: [CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: previews
        )

        let first = await engine.reconcile(sharingScope: nil)
        XCTAssertTrue(first.ownPreviewSources.isEmpty)

        // Removing preview via SharedPreviewFiles must evict m-inc-a from verified set on next reconcile.
        previews.remove(mediaID: "m-inc-a")
        let afterRemove = await engine.reconcile(sharingScope: nil)
        XCTAssertEqual(afterRemove.ownPreviewSources.map(\.mediaID), ["m-inc-a"])

        // Restoring m-inc-a makes it verified again.
        _ = try previews.write(largeValid, mediaID: "m-inc-a")
        let afterRestore = await engine.reconcile(sharingScope: nil)
        XCTAssertTrue(afterRestore.ownPreviewSources.isEmpty)

        // Corrupting m-inc-b on disk and saving itemB in localChanges must re-check m-inc-b.
        try Data().write(to: previews.url(mediaID: "m-inc-b"))
        itemB.title = "Edited"
        try ctx.save()
        let itemBChanges = SyncLocalChanges(saved: [itemB.persistentModelID], deleted: [], isKnown: true)
        let afterItemEdit = await engine.reconcile(sharingScope: nil, localChanges: itemBChanges)
        XCTAssertEqual(afterItemEdit.ownPreviewSources.map(\.mediaID), ["m-inc-b"])
    }

    // MARK: - S-02 & S-04 Unit Tests

    @MainActor
    func testS02ThumbnailCacheDirectRemoveRespectsIfSavedBeforeAndMultiSizes() async throws {
        let dir = folder.appending(path: "s02-direct", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: dir, photos: nil)

        // Write two sizes via cache.image so the index knows both suffixes.
        let red = folder.appending(path: "red.jpg")
        try makeNoisyJPEGData(width: 200, height: 150).write(to: red)
        let bookmark = Data(OriginalMediaBookmark.pathFallbackPrefix.utf8) + Data(red.path.utf8)
        let srcA = ThumbnailSource(id: "direct-a", bookmark: bookmark)
        let srcB = ThumbnailSource(id: "direct-b", bookmark: bookmark)
        _ = await cache.image(for: srcA, width: 120, height: 90)
        _ = await cache.image(for: srcA, width: 240, height: 180)
        _ = await cache.image(for: srcB, width: 120, height: 90)

        await cache.invalidatePreviews(for: ["direct-a"])
        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        XCTAssertEqual(remaining, ["direct-b-120x90.jpg"])

        // ifSavedBefore with distantPast keeps direct-b; future date removes it.
        await cache.followPhotosEdits(redo: [], ifSavedBefore: ["direct-b": Date.distantPast])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appending(path: "direct-b-120x90.jpg").path))
        await cache.followPhotosEdits(redo: [], ifSavedBefore: ["direct-b": Date.now.addingTimeInterval(60)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appending(path: "direct-b-120x90.jpg").path))
    }

    @MainActor
    func testS04PlatformMemoryCacheLimitsAndMemoryPressureEviction() async throws {
        let macLimits = ThumbnailCache.memoryCacheLimits(physicalMemoryBytes: 32 * 1024 * 1024 * 1024, isMacOS: true)
        XCTAssertEqual(macLimits.totalCostLimit, 200 * 1024 * 1024)
        XCTAssertEqual(macLimits.countLimit, 600)

        let iosSmallLimits = ThumbnailCache.memoryCacheLimits(physicalMemoryBytes: 6 * 1024 * 1024 * 1024, isMacOS: false)
        XCTAssertEqual(iosSmallLimits.totalCostLimit, 64 * 1024 * 1024)
        XCTAssertEqual(iosSmallLimits.countLimit, 240)

        let iosLargeLimits = ThumbnailCache.memoryCacheLimits(physicalMemoryBytes: 8 * 1024 * 1024 * 1024, isMacOS: false)
        XCTAssertEqual(iosLargeLimits.totalCostLimit, 80 * 1024 * 1024)
        XCTAssertEqual(iosLargeLimits.countLimit, 300)

        // Populate RAM cache and verify handleMemoryPressure evicts everything cleanly.
        let dir = folder.appending(path: "s04-pressure", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: dir, photos: nil)
        let sample = folder.appending(path: "sample.jpg")
        try makeNoisyJPEGData(width: 200, height: 150).write(to: sample)
        let bookmark = Data(OriginalMediaBookmark.pathFallbackPrefix.utf8) + Data(sample.path.utf8)
        let loaded = await cache.image(for: ThumbnailSource(id: "mem-1", bookmark: bookmark), width: 120, height: 90)
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(cache.cachedImage(for: "mem-1", width: 120, height: 90))
        XCTAssertNotNil(cache.bestCachedImage(for: "mem-1"))

        cache.handleMemoryPressure()
        XCTAssertNil(cache.cachedImage(for: "mem-1", width: 120, height: 90))
        XCTAssertNil(cache.bestCachedImage(for: "mem-1"))
    }

    // MARK: - S-17 Unit Tests

    func testS17PhotoKitContinuationGuardHandlesDoubleCallbackAndCancellation() async {
        // 1. Double callback resumes once without crashing and does not cancel.
        let cancelCount1 = OSAllocatedUnfairLock(initialState: 0)
        let value1: Int = await SharedPreviewProducer.awaitCancellablePhotoKitRequest(
            fallback: -1,
            start: { complete in
                DispatchQueue.global().async {
                    complete(42)
                    complete(99)
                }
                return Int32(101)
            },
            cancel: { _ in cancelCount1.withLock { $0 += 1 } }
        )
        XCTAssertEqual(value1, 42)
        XCTAssertEqual(cancelCount1.withLock { $0 }, 0)

        // 2. Mid-flight task cancellation invokes cancel(requestID), returns fallback immediately,
        //    and ignores a late PhotoKit completion callback.
        let cancelledIDs = OSAllocatedUnfairLock(initialState: [Int32]())
        let capturedComplete = OSAllocatedUnfairLock<(@Sendable (Int) -> Void)?>(initialState: nil)
        let started = OSAllocatedUnfairLock(initialState: false)

        let task = Task<Int, Never> {
            await SharedPreviewProducer.awaitCancellablePhotoKitRequest(
                fallback: -1,
                start: { complete in
                    capturedComplete.withLock { $0 = complete }
                    started.withLock { $0 = true }
                    return Int32(202)
                },
                cancel: { id in
                    cancelledIDs.withLock { $0.append(id) }
                }
            )
        }
        while !started.withLock({ $0 }) {
            await Task.yield()
        }
        task.cancel()
        let cancelledValue = await task.value
        XCTAssertEqual(cancelledValue, -1)
        XCTAssertEqual(cancelledIDs.withLock { $0 }, [202])

        // Late callback after cancellation must be a safe no-op (no double-resume crash).
        capturedComplete.withLock { $0 }?(777)

        // 3. Pre-cancelled task never starts the PhotoKit request.
        let startCount3 = OSAllocatedUnfairLock(initialState: 0)
        let preCancelled = Task<Int, Never> {
            await Task.yield()
            return await SharedPreviewProducer.awaitCancellablePhotoKitRequest(
                fallback: -1,
                start: { complete in
                    startCount3.withLock { $0 += 1 }
                    complete(7)
                    return Int32(303)
                },
                cancel: { _ in }
            )
        }
        preCancelled.cancel()
        let preCancelledValue = await preCancelled.value
        XCTAssertEqual(preCancelledValue, -1)
        XCTAssertEqual(startCount3.withLock { $0 }, 0)
    }

    // MARK: - S-18 Incremental Fresh Fast Path Unit Test

    @MainActor
    func testS18PartnerAutoSaverIncrementalFreshFastPathInspectsOnlyArrivingItem() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let ctx = container.mainContext

        let previews = SharedPreviewFiles(folder: folder.appending(path: "s18-inc-previews", directoryHint: .isDirectory))
        let bindingStore = PartnerAssetBindingStore(localCacheURL: folder.appending(path: "s18-inc-bindings.json"))
        let writeGuard = PartnerPhotosWriteGuard()
        let fakeLibrary = BenchPartnerLibraryClient()

        let existingCount = 200
        for i in 0..<existingCount {
            let mediaID = "p-old-\(i)"
            let localID = "local-old-\(i)"
            let item = MediaItem(id: mediaID, captureDate: t0, width: 800, height: 600, title: "", updatedAt: t0)
            item.sourceRaw = SyncModelCoding.sharedSourceRaw
            item.ownerAccountID = "_synthetic-partner"
            ctx.insert(item)
            fakeLibrary.seedExisting(localID)
            let binding = PartnerAssetBinding(
                mediaID: mediaID,
                cloudIdentifier: "cloud-old-\(i)",
                origin: .savedByMoments,
                mediaKindRaw: MediaKind.photo.rawValue,
                assetRevision: 1,
                updatedAt: t0
            )
            try bindingStore.recordBinding(binding, localIdentifier: localID, writeGuard: writeGuard, in: nil)
        }
        try ctx.save()

        let saver = PartnerPhotosAutoSaver(
            libraryClient: fakeLibrary,
            dedupBackend: BenchDedupBackend(),
            albumClient: BenchAlbumClient(),
            bindingStore: bindingStore,
            writeGuard: writeGuard,
            previewURLProvider: { mediaID in previews.url(mediaID: mediaID) },
            batchYieldNanoseconds: 0,
            now: { self.t0 }
        )
        await saver.configure(container: container)

        // Initial startup scan reconciles all 200 items in 1 batched existence check.
        let initialInspected = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        XCTAssertEqual(initialInspected, existingCount)
        XCTAssertEqual(fakeLibrary.batchExistsCalls, 1)
        XCTAssertEqual(fakeLibrary.singleExistsCalls, 0)

        // Now 1 fresh partner photo arrives!
        let freshID = "p-fresh-1"
        let freshItem = MediaItem(id: freshID, captureDate: t0.addingTimeInterval(60), width: 800, height: 600, title: "", updatedAt: t0)
        freshItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        freshItem.ownerAccountID = "_synthetic-partner"
        ctx.insert(freshItem)
        try ctx.save()
        _ = try previews.write(try makeNoisyJPEGData(width: 400, height: 300), mediaID: freshID)

        await saver.enqueueFreshMediaIDsForTesting([freshID])
        let freshInspected = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        XCTAssertEqual(freshInspected, 1, "incremental fast path must inspect only the newly arrived partner item, not all 200 historical items")
    }

    // MARK: - Review PR #611 Blocking Findings Regression Tests (B1–B5)

    func testReviewB1OwnPreviewNonHaltingUploadErrorRetriesOnNextPass() async throws {
        let key = Data(repeating: 0x61, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "b1-previews", directoryHint: .isDirectory))
        let jpeg = try makeNoisyJPEGData(width: 400, height: 300)
        _ = try previews.write(jpeg, mediaID: "m-b1-a")
        _ = try previews.write(jpeg, mediaID: "m-b1-b")

        // Case A: Whole-batch non-halting CKError(.networkFailure) must NOT mark pass clean.
        let backendA = ReviewB1OwnPreviewBackend()
        backendA.failNextBatchError = CKError(.networkFailure)
        let transportA = OwnPreviewTransport(
            backend: backendA,
            zoneID: zoneID,
            nameKey: key,
            previews: previews,
            invalidatePreview: { _ in }
        )
        await transportA.syncPreviews(desiredMediaIDs: ["m-b1-a", "m-b1-b"], sources: [], pruneStrays: false)
        XCTAssertEqual(backendA.savedRecordNames.count, 0)
        XCTAssertEqual(backendA.modifyCalls, 1)

        // Second pass with identical desiredMediaIDs and empty sources MUST retry instead of early-exiting.
        await transportA.syncPreviews(desiredMediaIDs: ["m-b1-a", "m-b1-b"], sources: [], pruneStrays: false)
        XCTAssertEqual(backendA.savedRecordNames.count, 2, "failed previews must retry on next pass after networkFailure")
        XCTAssertEqual(backendA.modifyCalls, 2)

        // Third pass with everything saved is genuinely clean and skips modify.
        await transportA.syncPreviews(desiredMediaIDs: ["m-b1-a", "m-b1-b"], sources: [], pruneStrays: false)
        XCTAssertEqual(backendA.modifyCalls, 2)

        // Case B: Per-record non-halting saveErrors on 1 of 2 records must NOT mark pass clean.
        let backendB = ReviewB1OwnPreviewBackend()
        let failName = OwnPreviewTransport.recordName(mediaID: "m-b1-b", key: key)
        backendB.failNextPerRecordErrors = [failName: CKError(.internalError)]
        let transportB = OwnPreviewTransport(
            backend: backendB,
            zoneID: zoneID,
            nameKey: key,
            previews: previews,
            invalidatePreview: { _ in }
        )
        await transportB.syncPreviews(desiredMediaIDs: ["m-b1-a", "m-b1-b"], sources: [], pruneStrays: false)
        XCTAssertEqual(backendB.savedRecordNames.count, 1)
        XCTAssertFalse(backendB.savedRecordNames.contains(failName))

        // Retry with identical desiredMediaIDs and empty sources must upload the failed record.
        await transportB.syncPreviews(desiredMediaIDs: ["m-b1-a", "m-b1-b"], sources: [], pruneStrays: false)
        XCTAssertEqual(backendB.savedRecordNames.count, 2, "per-record saveErrors must retry on next pass")
        XCTAssertTrue(backendB.savedRecordNames.contains(failName))

        // tryNow() clears clean state so an explicit Sync Now re-checks cleanly.
        await transportB.tryNow()
        await transportB.syncPreviews(desiredMediaIDs: ["m-b1-a", "m-b1-b"], sources: [], pruneStrays: false)
        XCTAssertEqual(backendB.savedRecordNames.count, 2)
    }

    @MainActor
    func testReviewB2PartnerAutoSaverPermissionWriteFailureConcurrentDrainAndSkipEmptyFullScan() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let ctx = container.mainContext

        let previews = SharedPreviewFiles(folder: folder.appending(path: "b2-previews", directoryHint: .isDirectory))
        let bindingStore = PartnerAssetBindingStore(localCacheURL: folder.appending(path: "b2-bindings.json"))
        let writeGuard = PartnerPhotosWriteGuard()
        let fakeLibrary = BenchPartnerLibraryClient()

        let item1 = MediaItem(id: "p-b2-1", captureDate: t0, width: 400, height: 300, title: "", updatedAt: t0)
        item1.sourceRaw = SyncModelCoding.sharedSourceRaw
        item1.ownerAccountID = "_synthetic-partner"
        ctx.insert(item1)
        try ctx.save()
        _ = try previews.write(try makeNoisyJPEGData(width: 400, height: 300), mediaID: "p-b2-1")

        let saver = PartnerPhotosAutoSaver(
            libraryClient: fakeLibrary,
            dedupBackend: BenchDedupBackend(),
            albumClient: BenchAlbumClient(),
            bindingStore: bindingStore,
            writeGuard: writeGuard,
            previewURLProvider: { mediaID in previews.url(mediaID: mediaID) },
            batchYieldNanoseconds: 0,
            now: { self.t0 }
        )
        await saver.configure(container: container)

        // 1. Permission denied must keep needsFullReconciliation == true.
        fakeLibrary.setPermission(.denied)
        _ = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        let needsAfterDenied = await saver.needsFullReconciliationForTesting
        XCTAssertTrue(needsAfterDenied, "denied permission must not clear needsFullReconciliation")

        // 2. writeBatch failure must keep needsFullReconciliation == true.
        fakeLibrary.setPermission(.authorized)
        fakeLibrary.setFailNextWrite(true)
        _ = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        let needsAfterFail = await saver.needsFullReconciliationForTesting
        XCTAssertTrue(needsAfterFail, "writeBatch failure must not clear needsFullReconciliation")

        // 3. Successful full reconciliation clears needsFullReconciliation.
        fakeLibrary.setFailNextWrite(false)
        let fullCount = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        XCTAssertEqual(fullCount, 1)
        let needsAfterSuccess = await saver.needsFullReconciliationForTesting
        XCTAssertFalse(needsAfterSuccess)

        // 4. Empty freshSet after clean full reconciliation must NOT fall back to full scan.
        let emptyRunInspected = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        XCTAssertEqual(emptyRunInspected, 0, "empty freshSet with needsFullReconciliation == false must not fall back to full scan")

        // 5. Concurrent arrival during in-flight writeBatch is drained by the loop without getting stranded.
        let item2 = MediaItem(id: "p-b2-2", captureDate: t0.addingTimeInterval(10), width: 400, height: 300, title: "", updatedAt: t0)
        item2.sourceRaw = SyncModelCoding.sharedSourceRaw
        item2.ownerAccountID = "_synthetic-partner"
        let item3 = MediaItem(id: "p-b2-3", captureDate: t0.addingTimeInterval(20), width: 400, height: 300, title: "", updatedAt: t0)
        item3.sourceRaw = SyncModelCoding.sharedSourceRaw
        item3.ownerAccountID = "_synthetic-partner"
        ctx.insert(item2)
        ctx.insert(item3)
        try ctx.save()
        _ = try previews.write(try makeNoisyJPEGData(width: 400, height: 300), mediaID: "p-b2-2")
        _ = try previews.write(try makeNoisyJPEGData(width: 400, height: 300), mediaID: "p-b2-3")

        fakeLibrary.setOnFirstWrite { [saver] in
            await saver.enqueueFreshMediaIDsForTesting(["p-b2-3"])
        }
        await saver.enqueueFreshMediaIDsForTesting(["p-b2-2"])
        let drainedCount = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        XCTAssertEqual(drainedCount, 2, "concurrently enqueued p-b2-3 must be drained in the same scan loop")
        XCTAssertNotNil(bindingStore.localIdentifier(for: "p-b2-2"))
        XCTAssertNotNil(bindingStore.localIdentifier(for: "p-b2-3"))
    }

    @MainActor
    func testReviewB3OwnPreviewFetchInvalidatesNSCacheAndBumpsEditions() async throws {
        let key = Data(repeating: 0x63, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let macPreviews = SharedPreviewFiles(folder: folder.appending(path: "b3-mac", directoryHint: .isDirectory))
        let phonePreviews = SharedPreviewFiles(folder: folder.appending(path: "b3-phone", directoryHint: .isDirectory))
        let thumbDir = folder.appending(path: "b3-thumbs", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: thumbDir, photos: nil)

        let mediaID = "m-b3-stale"
        let oldJPEG = try makeNoisyJPEGData(width: 120, height: 90)
        let oldFile = folder.appending(path: "b3-old.jpg")
        try oldJPEG.write(to: oldFile)
        let bookmark = Data(OriginalMediaBookmark.pathFallbackPrefix.utf8) + Data(oldFile.path.utf8)
        let seeded = await cache.image(for: ThumbnailSource(id: mediaID, bookmark: bookmark), width: 240, height: 180)
        XCTAssertNotNil(seeded)
        XCTAssertNotNil(cache.cachedImage(for: mediaID, width: 240, height: 180))
        let editionBefore = cache.editions.count(of: mediaID)

        // Upload sharp preview to mock CloudKit, then directly invoke fetchPreview (like PhotoViewer).
        let sharpJPEG = try makeNoisyJPEGData(width: 800, height: 600)
        _ = try macPreviews.write(sharpJPEG, mediaID: mediaID)
        let backend = ReviewB1OwnPreviewBackend()
        let macTransport = OwnPreviewTransport(
            backend: backend,
            zoneID: zoneID,
            nameKey: key,
            previews: macPreviews,
            invalidatePreview: { _ in }
        )
        await macTransport.syncPreviews(desiredMediaIDs: [mediaID], sources: [], pruneStrays: false)

        let receiverTransport = OwnPreviewTransport(
            backend: backend,
            zoneID: zoneID,
            nameKey: key,
            previews: phonePreviews,
            invalidatePreview: { id in
                await cache.invalidatePreviews(for: [id])
            }
        )
        let fetchedURL = await receiverTransport.fetchPreview(mediaID: mediaID)
        XCTAssertNotNil(fetchedURL)
        XCTAssertEqual(cache.editions.count(of: mediaID), editionBefore + 1, "fetchPreview must bump editions to wake mounted cells")
        XCTAssertNil(cache.cachedImage(for: mediaID, width: 240, height: 180), "stale RAM bitmap must no longer be served after fetchPreview")
    }

    @MainActor
    func testReviewB4DeletedMediaPIDAndValidatedURLCorruptEvictionReconcileSafely() async throws {
        let previews = SharedPreviewFiles(folder: folder.appending(path: "b4-previews", directoryHint: .isDirectory))
        let largeValid = try makeNoisyJPEGData(width: 1024, height: 768)

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let ctx = container.mainContext
        let trip = Trip(id: "t-b4", name: "B4 Trip", updatedAt: t0)
        let itemDeleted = MediaItem(id: "m-b4-deleted", captureDate: t0, width: 4032, height: 3024, title: "", trip: trip, updatedAt: t0)
        let itemCorrupt = MediaItem(id: "m-b4-corrupt", captureDate: t0, width: 4032, height: 3024, title: "", trip: trip, updatedAt: t0)
        itemDeleted.ownerAccountID = MomentsAccount.localID
        itemCorrupt.ownerAccountID = MomentsAccount.localID
        ctx.insert(trip)
        ctx.insert(itemDeleted)
        ctx.insert(itemCorrupt)
        try ctx.save()

        let deletedPID = itemDeleted.persistentModelID
        _ = try previews.write(largeValid, mediaID: "m-b4-deleted")

        // Craft a >= 24 KB file with valid JPEG SOI (FF D8 FF) and EOI (FF D9)
        // but corrupted interior bytes so 5-byte fast check marks .valid while
        // ImageIO validatedURL detects corruption and removes it.
        var fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0])
        fakeJPEG.append(Data(repeating: 0x42, count: 32_000))
        fakeJPEG.append(Data([0xFF, 0xD9]))
        _ = try previews.write(fakeJPEG, mediaID: "m-b4-corrupt")

        let key = Data(repeating: 0x64, count: 32)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName),
                    stateFolder: folder.appending(path: "b4-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            excludedZoneIDs: [CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: previews
        )

        // First reconcile populates verifiedPreviewReadyMediaIDs (including m-b4-corrupt via 5-byte SOI/EOI).
        let first = await engine.reconcile(sharingScope: nil)
        XCTAssertTrue(first.ownPreviewSources.isEmpty)

        // Part A: Delete itemDeleted from SwiftData, then pass its stale PID in localChanges.saved -> must NOT fault-crash!
        ctx.delete(itemDeleted)
        try ctx.save()
        let staleSavedChanges = SyncLocalChanges(saved: [deletedPID], deleted: [], isKnown: true)
        let afterStalePID = await engine.reconcile(sharingScope: nil, localChanges: staleSavedChanges)
        XCTAssertTrue(afterStalePID.ownPreviewSources.isEmpty)

        // Part B: PreviewPresence.validatedURL catches the corrupt body, deletes the file, and logs to forgotLog.
        let validated = SharedPreviewFiles.presence.validatedURL(mediaID: "m-b4-corrupt", in: previews)
        XCTAssertNil(validated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previews.url(mediaID: "m-b4-corrupt").path))

        // Next reconcile MUST notice the forgotLog eviction and re-queue m-b4-corrupt for preview generation.
        let afterEvict = await engine.reconcile(sharingScope: nil)
        XCTAssertEqual(afterEvict.ownPreviewSources.map(\.mediaID), ["m-b4-corrupt"], "corrupt preview evicted by validatedURL must not stay stuck in verifiedPreviewReadyMediaIDs")
    }

    @MainActor
    func testReviewB5NewSizeTierRegisteredAndDeletedWithEstimatedBytesDecremented() async throws {
        let dir = folder.appending(path: "b5-new-size", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: dir, photos: nil)
        let sample = folder.appending(path: "b5-sample.jpg")
        try makeNoisyJPEGData(width: 400, height: 300).write(to: sample)
        let bookmark = Data(OriginalMediaBookmark.pathFallbackPrefix.utf8) + Data(sample.path.utf8)

        let loaded = await cache.image(for: ThumbnailSource(id: "b5-item", bookmark: bookmark), width: 333, height: 222)
        XCTAssertNotNil(loaded)
        let bytesAfterWrite = try XCTUnwrap(ThumbnailCache.estimatedDiskBytes(in: dir))
        XCTAssertGreaterThan(bytesAfterWrite, 0)

        await cache.invalidatePreviews(for: ["b5-item"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appending(path: "b5-item-333x222.jpg").path))
        XCTAssertEqual(ThumbnailCache.estimatedDiskBytes(in: dir), 0, "removeFiles must decrement estimatedDiskBytes on unlink")
    }

    // MARK: - Review PR #611 Round 2 Regression Tests (R2-B1 – R2-B3)

    @MainActor
    func testReviewR2B1IncrementalFailureAndConditionDeferralFlipNeedsFullReconciliation() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let ctx = container.mainContext

        let previews = SharedPreviewFiles(folder: folder.appending(path: "r2b1-previews", directoryHint: .isDirectory))
        let bindingStore = PartnerAssetBindingStore(localCacheURL: folder.appending(path: "r2b1-bindings.json"))
        let writeGuard = PartnerPhotosWriteGuard()
        let fakeLibrary = BenchPartnerLibraryClient()
        let jpeg = try makeNoisyJPEGData(width: 400, height: 300)

        let allowBackfill = OSAllocatedUnfairLock(initialState: true)
        let saver = PartnerPhotosAutoSaver(
            libraryClient: fakeLibrary,
            dedupBackend: BenchDedupBackend(),
            albumClient: BenchAlbumClient(),
            bindingStore: bindingStore,
            writeGuard: writeGuard,
            conditionProvider: {
                let ok = allowBackfill.withLock { $0 }
                return PartnerAutoSaveConditions(isExpensive: !ok, isConstrained: false, isLowPowerMode: false)
            },
            previewURLProvider: { mediaID in previews.url(mediaID: mediaID) },
            batchYieldNanoseconds: 0,
            now: { self.t0 }
        )
        await saver.configure(container: container)

        // Complete initial full reconciliation cleanly so subsequent arrivals take the incremental path.
        _ = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        let initialNeeds = await saver.needsFullReconciliationForTesting
        XCTAssertFalse(initialNeeds)

        // Case A: Incremental writeBatch failure must flip needsFullReconciliation back to true without spinning.
        let failID = "p-r2b1-fail"
        let failItem = MediaItem(id: failID, captureDate: t0, width: 400, height: 300, title: "", updatedAt: t0)
        failItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        failItem.ownerAccountID = "_synthetic-partner"
        ctx.insert(failItem)
        try ctx.save()
        _ = try previews.write(jpeg, mediaID: failID)

        fakeLibrary.setFailNextWrite(true)
        await saver.enqueueFreshMediaIDsForTesting([failID])
        let incInspected = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        XCTAssertEqual(incInspected, 1)
        XCTAssertNil(bindingStore.localIdentifier(for: failID))
        let needsAfterIncFail = await saver.needsFullReconciliationForTesting
        XCTAssertTrue(needsAfterIncFail, "incremental writeBatch failure must flip needsFullReconciliation back to true")

        // Next scan (even with empty pendingFreshMediaIDs) recovers and saves failID once writeBatch succeeds.
        fakeLibrary.setFailNextWrite(false)
        let recoveredInspected = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        XCTAssertGreaterThanOrEqual(recoveredInspected, 1)
        XCTAssertNotNil(bindingStore.localIdentifier(for: failID), "failed incremental photo must be saved on recovery scan")
        let needsAfterRecovery = await saver.needsFullReconciliationForTesting
        XCTAssertFalse(needsAfterRecovery)

        // Case B: Incremental >20 arrival deferred under expensive network flips needsFullReconciliation back to true.
        var deferredIDs: [String] = []
        for i in 0..<22 {
            let id = "p-r2b1-defer-\(i)"
            let item = MediaItem(id: id, captureDate: t0.addingTimeInterval(Double(i + 1)), width: 400, height: 300, title: "", updatedAt: t0)
            item.sourceRaw = SyncModelCoding.sharedSourceRaw
            item.ownerAccountID = "_synthetic-partner"
            ctx.insert(item)
            _ = try previews.write(jpeg, mediaID: id)
            deferredIDs.append(id)
        }
        try ctx.save()

        allowBackfill.withLock { $0 = false }
        await saver.enqueueFreshMediaIDsForTesting(deferredIDs)
        _ = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        XCTAssertNil(bindingStore.localIdentifier(for: deferredIDs[0]))
        let needsAfterDefer = await saver.needsFullReconciliationForTesting
        XCTAssertTrue(needsAfterDefer, "incremental deferral for cellular/low-power must flip needsFullReconciliation back to true")

        // Once Wi-Fi returns, next scan (with empty pendingFreshMediaIDs) saves all 22 deferred photos.
        allowBackfill.withLock { $0 = true }
        _ = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        for id in deferredIDs {
            XCTAssertNotNil(bindingStore.localIdentifier(for: id), "deferred incremental photo \(id) must be saved once conditions allow")
        }
        let needsAfterWifi = await saver.needsFullReconciliationForTesting
        XCTAssertFalse(needsAfterWifi)
    }

    @MainActor
    func testReviewR2B2ConcurrentFullReconciliationRequestDuringFullScanIsDrained() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let ctx = container.mainContext

        let previews = SharedPreviewFiles(folder: folder.appending(path: "r2b2-previews", directoryHint: .isDirectory))
        let bindingStore = PartnerAssetBindingStore(localCacheURL: folder.appending(path: "r2b2-bindings.json"))
        let writeGuard = PartnerPhotosWriteGuard()
        let fakeLibrary = BenchPartnerLibraryClient()
        let jpeg = try makeNoisyJPEGData(width: 400, height: 300)

        let item1 = MediaItem(id: "p-r2b2-1", captureDate: t0, width: 400, height: 300, title: "", updatedAt: t0)
        item1.sourceRaw = SyncModelCoding.sharedSourceRaw
        item1.ownerAccountID = "_synthetic-partner"
        ctx.insert(item1)
        try ctx.save()
        _ = try previews.write(jpeg, mediaID: "p-r2b2-1")
        _ = try previews.write(jpeg, mediaID: "p-r2b2-2")

        let saver = PartnerPhotosAutoSaver(
            libraryClient: fakeLibrary,
            dedupBackend: BenchDedupBackend(),
            albumClient: BenchAlbumClient(),
            bindingStore: bindingStore,
            writeGuard: writeGuard,
            previewURLProvider: { mediaID in previews.url(mediaID: mediaID) },
            batchYieldNanoseconds: 0,
            now: { self.t0 }
        )
        await saver.configure(container: container)

        // While Pass 1 (doFullScan == true) is suspended in writeBatch, insert item2 and
        // trigger a concurrent full reconciliation request (simulating noteSyncedBindingsUpdated).
        let capturedContainer = container
        let capturedT0 = t0
        fakeLibrary.setOnFirstWrite { [saver] in
            let bgCtx = ModelContext(capturedContainer)
            let item2 = MediaItem(id: "p-r2b2-2", captureDate: capturedT0.addingTimeInterval(30), width: 400, height: 300, title: "", updatedAt: capturedT0)
            item2.sourceRaw = SyncModelCoding.sharedSourceRaw
            item2.ownerAccountID = "_synthetic-partner"
            bgCtx.insert(item2)
            try? bgCtx.save()
            await saver.requestFullReconciliationForTesting(rehydrateBindings: true)
        }

        let inspected = await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true)
        XCTAssertGreaterThanOrEqual(inspected, 3, "Pass 1 (1 item) + drained Pass 2 full scan (2 items) must both execute")
        XCTAssertNotNil(bindingStore.localIdentifier(for: "p-r2b2-1"))
        XCTAssertNotNil(bindingStore.localIdentifier(for: "p-r2b2-2"), "concurrent full reconciliation request during doFullScan must not be swallowed")
        let needsAfterDrain = await saver.needsFullReconciliationForTesting
        XCTAssertFalse(needsAfterDrain)
    }

    @MainActor
    func testReviewR2B3ForceImmediateChainedScanTaskTrackingAndConcurrentSaveAllNow() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let ctx = container.mainContext

        let previews = SharedPreviewFiles(folder: folder.appending(path: "r2b3-previews", directoryHint: .isDirectory))
        let bindingStore = PartnerAssetBindingStore(localCacheURL: folder.appending(path: "r2b3-bindings.json"))
        let writeGuard = PartnerPhotosWriteGuard()
        let fakeLibrary = BenchPartnerLibraryClient()
        let jpeg = try makeNoisyJPEGData(width: 400, height: 300)

        for i in 0..<2 {
            let id = "p-r2b3-\(i)"
            let item = MediaItem(id: id, captureDate: t0.addingTimeInterval(Double(i)), width: 400, height: 300, title: "", updatedAt: t0)
            item.sourceRaw = SyncModelCoding.sharedSourceRaw
            item.ownerAccountID = "_synthetic-partner"
            ctx.insert(item)
            _ = try previews.write(jpeg, mediaID: id)
        }
        try ctx.save()

        let saver = PartnerPhotosAutoSaver(
            libraryClient: fakeLibrary,
            dedupBackend: BenchDedupBackend(),
            albumClient: BenchAlbumClient(),
            bindingStore: bindingStore,
            writeGuard: writeGuard,
            previewURLProvider: { mediaID in previews.url(mediaID: mediaID) },
            batchYieldNanoseconds: 0,
            now: { self.t0 }
        )
        await saver.configure(container: container)

        // Part A: Chained forceImmediate task must NOT have its scanTask reference wiped by Task 1's defer.
        let enteredWrite1 = OSAllocatedUnfairLock(initialState: false)
        let releaseWrite1 = OSAllocatedUnfairLock(initialState: false)
        let enteredWrite2 = OSAllocatedUnfairLock(initialState: false)
        let releaseWrite2 = OSAllocatedUnfairLock(initialState: false)

        fakeLibrary.setOnFirstWrite {
            enteredWrite1.withLock { $0 = true }
            while !releaseWrite1.withLock({ $0 }) {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        let task1 = await saver.scheduleScanForTesting(forceImmediate: false, bypassEnabledCheck: true)
        while !enteredWrite1.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Insert a third photo before launching chained Task 2 so Task 2 has work to write.
        let item2 = MediaItem(id: "p-r2b3-2", captureDate: t0.addingTimeInterval(20), width: 400, height: 300, title: "", updatedAt: t0)
        item2.sourceRaw = SyncModelCoding.sharedSourceRaw
        item2.ownerAccountID = "_synthetic-partner"
        ctx.insert(item2)
        try ctx.save()
        _ = try previews.write(jpeg, mediaID: "p-r2b3-2")

        fakeLibrary.setOnFirstWrite {
            enteredWrite2.withLock { $0 = true }
            while !releaseWrite2.withLock({ $0 }) {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        let task2 = await saver.scheduleScanForTesting(forceImmediate: true, bypassEnabledCheck: true)
        // Let Task 1 finish and run its defer while Task 2 is paused inside its own writeBatch.
        releaseWrite1.withLock { $0 = true }
        _ = await task1.value
        while !enteredWrite2.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        let trackedWhileTask2Active = await saver.hasActiveScanTaskForTesting
        XCTAssertTrue(trackedWhileTask2Active, "old cancelled task defer must NOT clear newer chained scanTask")
        releaseWrite2.withLock { $0 = true }
        _ = await task2.value
        let trackedAfterTask2Done = await saver.hasActiveScanTaskForTesting
        XCTAssertFalse(trackedAfterTask2Done, "scanTask must clear once the owning task completes")
        XCTAssertNotNil(bindingStore.localIdentifier(for: "p-r2b3-2"))

        // Part B: Concurrent saveAllNow() while an in-flight scan is running must NOT be silently dropped.
        let item3 = MediaItem(id: "p-r2b3-3", captureDate: t0.addingTimeInterval(30), width: 400, height: 300, title: "", updatedAt: t0)
        let item4 = MediaItem(id: "p-r2b3-4", captureDate: t0.addingTimeInterval(40), width: 400, height: 300, title: "", updatedAt: t0)
        item3.sourceRaw = SyncModelCoding.sharedSourceRaw
        item3.ownerAccountID = "_synthetic-partner"
        item4.sourceRaw = SyncModelCoding.sharedSourceRaw
        item4.ownerAccountID = "_synthetic-partner"
        ctx.insert(item3)
        ctx.insert(item4)
        try ctx.save()
        _ = try previews.write(jpeg, mediaID: "p-r2b3-3")
        _ = try previews.write(jpeg, mediaID: "p-r2b3-4")

        let enteredBg = OSAllocatedUnfairLock(initialState: false)
        let releaseBg = OSAllocatedUnfairLock(initialState: false)
        fakeLibrary.setOnFirstWrite {
            enteredBg.withLock { $0 = true }
            while !releaseBg.withLock({ $0 }) {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        await saver.enqueueFreshMediaIDsForTesting(["p-r2b3-3"])
        let bgScan = Task { await saver.runPendingScan(forceImmediate: false, bypassEnabledCheck: true) }
        while !enteredBg.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Invoke saveAllNow() concurrently while bgScan is mid-flight (isProcessing == true).
        // item4 was NOT enqueued in pendingFreshMediaIDs, so only saveAllNow()'s forced full scan will find it.
        let saveAllTask = Task { await saver.saveAllNow() }
        try await Task.sleep(for: .milliseconds(15))
        releaseBg.withLock { $0 = true }
        _ = await bgScan.value
        await saveAllTask.value

        XCTAssertNotNil(bindingStore.localIdentifier(for: "p-r2b3-3"))
        XCTAssertNotNil(bindingStore.localIdentifier(for: "p-r2b3-4"), "saveAllNow() during an active scan must not be silently dropped")
    }

    // MARK: - Helpers

    private func durationMs(_ duration: Duration) -> Double {
        let comps = duration.components
        return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1e15
    }

    private func makeNoisyJPEGData(width: Int, height: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        for idx in stride(from: 0, to: bytes.count, by: 4) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            bytes[idx] = UInt8(truncatingIfNeeded: state >> 24)
            bytes[idx + 1] = UInt8(truncatingIfNeeded: state >> 32)
            bytes[idx + 2] = UInt8(truncatingIfNeeded: state >> 40)
            bytes[idx + 3] = 255
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let image: CGImage = try bytes.withUnsafeMutableBytes { buf in
            let ctx = try XCTUnwrap(CGContext(
                data: buf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            return try XCTUnwrap(ctx.makeImage())
        }
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }
}

private final class BenchPartnerLibraryClient: PartnerPhotosLibraryClient, @unchecked Sendable {
    private let lock = NSLock()
    private var existing: Set<String> = []
    private var _singleExistsCalls = 0
    private var _batchExistsCalls = 0
    private var _permission: PartnerPhotosPermissionState = .authorized
    private var _failNextWrite = false
    private var _onFirstWrite: (@Sendable () async -> Void)?

    var singleExistsCalls: Int { lock.withLock { _singleExistsCalls } }
    var batchExistsCalls: Int { lock.withLock { _batchExistsCalls } }

    func seedExisting(_ id: String) {
        lock.withLock { _ = existing.insert(id) }
    }

    func setPermission(_ state: PartnerPhotosPermissionState) {
        lock.withLock { _permission = state }
    }

    func setFailNextWrite(_ fail: Bool) {
        lock.withLock { _failNextWrite = fail }
    }

    func setOnFirstWrite(_ handler: (@Sendable () async -> Void)?) {
        lock.withLock { _onFirstWrite = handler }
    }

    func permissionState() -> PartnerPhotosPermissionState { lock.withLock { _permission } }
    func requestReadWritePermission() async -> PartnerPhotosPermissionState { lock.withLock { _permission } }
    func localIdentifiers(forCloudIdentifiers cloudIdentifiers: [String]) async -> [String: String] { [:] }
    func cloudIdentifiers(forLocalIdentifiers localIdentifiers: [String]) async -> [String: String] { [:] }

    func assetExists(localIdentifier: String) async -> Bool {
        lock.withLock {
            _singleExistsCalls += 1
            return existing.contains(localIdentifier)
        }
    }

    func existingAssetLocalIdentifiers(among localIdentifiers: [String]) async -> Set<String> {
        lock.withLock {
            _batchExistsCalls += 1
            return Set(localIdentifiers).intersection(existing)
        }
    }

    func writeBatch(
        _ payloads: [PartnerPhotoWritePayload],
        albumLocalIdentifier: String,
        writeGuard: PartnerPhotosWriteGuard
    ) async throws -> [String: String] {
        let (shouldFail, hook): (Bool, (@Sendable () async -> Void)?) = lock.withLock {
            let f = _failNextWrite
            let h = _onFirstWrite
            _onFirstWrite = nil
            return (f, h)
        }
        if let hook {
            await hook()
        }
        if shouldFail {
            throw NSError(domain: "Wave1ATest", code: 500, userInfo: [NSLocalizedDescriptionKey: "Simulated writeBatch failure"])
        }
        var result: [String: String] = [:]
        for payload in payloads {
            let localID = "written-\(payload.mediaID)"
            writeGuard.register(localID)
            lock.withLock { _ = existing.insert(localID) }
            result[payload.mediaID] = localID
        }
        return result
    }
}

private final class ReviewB1OwnPreviewBackend: OwnPreviewCloudBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [CKRecord.ID: CKRecord] = [:]
    private var _modifyCalls = 0
    var failNextBatchError: (any Error)?
    var failNextPerRecordErrors: [String: any Error] = [:]

    var modifyCalls: Int { lock.withLock { _modifyCalls } }
    var savedRecordNames: Set<String> { lock.withLock { Set(records.keys.map(\.recordName)) } }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {}

    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> {
        lock.withLock { Set(records.keys.filter { $0.zoneID == zoneID }.map(\.recordName)) }
    }

    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
        let outcome = try await modifyRecordsDetailed(saving: saving, deleting: deleting)
        return (outcome.saved, outcome.deleted)
    }

    func modifyRecordsDetailed(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> OwnPreviewModifyOutcome {
        try lock.withLock {
            _modifyCalls += 1
            if let error = failNextBatchError {
                failNextBatchError = nil
                throw error
            }
            let injected = failNextPerRecordErrors
            failNextPerRecordErrors = [:]
            var saved = Set<CKRecord.ID>()
            var saveErrors: [CKRecord.ID: any Error] = [:]
            for record in saving {
                if let err = injected[record.recordID.recordName] {
                    saveErrors[record.recordID] = err
                } else {
                    records[record.recordID] = record
                    saved.insert(record.recordID)
                }
            }
            var deleted = Set<CKRecord.ID>()
            for id in deleting {
                records.removeValue(forKey: id)
                deleted.insert(id)
            }
            return OwnPreviewModifyOutcome(saved: saved, deleted: deleted, saveErrors: saveErrors, deleteErrors: [:])
        }
    }

    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
        lock.withLock { records[id] }
    }
}

private final class BenchDedupBackend: PartnerPhotosDedupBackend, @unchecked Sendable {
    func fetchCandidates(kind: MediaKind, around date: Date, windowSeconds: TimeInterval) async -> [LocalPhotoCandidate] { [] }
    func offlineCGImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize) async -> CGImage? { nil }
    func offlineVideoFrames(forLocalIdentifier localIdentifier: String, fractions: [Double]) async -> [CGImage]? { nil }
}

private final class BenchAlbumClient: PartnerPhotosAlbumClient, @unchecked Sendable {
    func albumExists(localIdentifier: String) async -> Bool { true }
    func resolveAlbumLocalIdentifier(cloudIdentifier: String) async -> String? { "album-1" }
    func findAlbumLocalIdentifier(titled title: String) async -> String? { "album-1" }
    func createAlbum(titled title: String) async throws -> String { "album-1" }
    func cloudIdentifier(forAlbumLocalIdentifier localIdentifier: String) async -> String? { "cloud-album-1" }
}

private final class BenchOnDemandBackend: OnDemandCloudMediaBackend, @unchecked Sendable {
    private let storageFolder: URL
    private let lock = NSLock()
    private var records: [CKRecord.ID: CKRecord] = [:]

    init(storageFolder: URL) {
        self.storageFolder = storageFolder
        try? FileManager.default.createDirectory(at: storageFolder, withIntermediateDirectories: true)
    }

    func seedClip(logicalKey: String, zoneID: CKRecordZone.ID, fileURL: URL) throws {
        let copyURL = storageFolder.appending(path: "\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: fileURL, to: copyURL)
        let recordName = OnDemandCloudMediaKey.sharedRecordName(logicalKey: logicalKey)
        let recordID = CKRecord.ID(recordName: recordName, zoneID: zoneID)
        let record = CKRecord(recordType: SyncRecordType.previewAsset.rawValue, recordID: recordID)
        record["mediaID"] = logicalKey as NSString
        record["preview"] = CKAsset(fileURL: copyURL)
        lock.withLock { records[recordID] = record }
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {}
    func saveRecord(_ record: CKRecord) async throws {
        lock.withLock { records[record.recordID] = record }
    }
    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
        lock.withLock { records[id] }
    }
}
