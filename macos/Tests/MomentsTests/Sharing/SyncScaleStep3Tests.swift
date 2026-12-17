import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import os
import SwiftData
import XCTest
@testable import Moments
@testable import MomentsCore

/// Step 3 unit tests for streaming first-share and own-zone preview uploads behind
/// ``SyncScaleFlag`` (default OFF):
/// - `SharedPreviewProducer.produceStreaming`: 4-way bounded concurrency, batching in 20s + tail,
///   deduplication, `onBatch == false` early stop, and Task cancellation.
/// - `CloudSyncEngine`: Flag OFF unchanged (synchronous preview generation); Flag ON metadata-first
///   Phase 1 + async Phase 2 streaming in 20s, cover/newest prioritization, no remote `.previewAsset`
///   deletes when cloud `base` exists but local preview files are missing/degraded, local edits not
///   interrupting a running stream, cancellation (`stop`/`forget`) + rerun, and `libraryOwesASave` guard.
/// - `OwnPreviewTransport`: Flag OFF unchanged (all previews generated before first upload); Flag ON
///   pre-existing previews uploaded first, missing/degraded streamed 4-way in 20s, early stop on
///   `.quotaExceeded`, `.requestRateLimited`, and `queuedSync` coalescing.
final class SyncScaleStep3Tests: XCTestCase {
    private let ownerAccount = "_synthetic-owner"
    private let partnerAccount = "_synthetic-partner"
    private let t0 = Date(timeIntervalSince1970: 1_786_100_000)
    private var folder: URL!
    private var containers: [ModelContainer] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "SyncScaleStep3Tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - Synthetic Media Helpers

    private static func makeSyntheticImage(width: Int, height: Int, seed: Int = 0) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let r = CGFloat((seed * 37) % 255) / 255.0
        let g = CGFloat((seed * 73 + 60) % 255) / 255.0
        let b = CGFloat((seed * 113 + 120) % 255) / 255.0
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 1 - r, green: 1 - g, blue: b, alpha: 1))
        ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        return ctx.makeImage()!
    }

    private func writeSyntheticOriginal(name: String, width: Int = 640, height: Int = 480, seed: Int = 1) throws -> (url: URL, bookmark: Data) {
        let originalsDir = folder.appending(path: "originals", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: originalsDir, withIntermediateDirectories: true)
        let url = originalsDir.appending(path: "\(name).jpg")
        let rendered = try XCTUnwrap(SharedPreview.render(Self.makeSyntheticImage(width: width, height: height, seed: seed)))
        try rendered.data.write(to: url, options: .atomic)
        let bookmark = Data((OriginalMediaBookmark.pathFallbackPrefix + url.path).utf8)
        return (url, bookmark)
    }

    private func writeDegradedPreview(mediaID: String, into previews: SharedPreviewFiles) throws {
        let tiny = try XCTUnwrap(SharedPreview.render(Self.makeSyntheticImage(width: 64, height: 48, seed: 9)))
        _ = try previews.write(tiny.data, mediaID: mediaID)
    }

    private func previewFileCount(in previews: SharedPreviewFiles) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: previews.folder.path)) ?? [])
            .filter { $0.hasSuffix(".jpg") }
            .count
    }

    @MainActor
    private func makeInMemoryContainer() throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container
    }

    // MARK: - 1. SharedPreviewProducer.produceStreaming

    func testProduceStreamingBoundsConcurrencyAt4BatchesIn20sAndDeduplicates() async throws {
        let previews = SharedPreviewFiles(folder: folder.appending(path: "stream-basic", directoryHint: .isDirectory))
        var sources: [SharedPreviewProducer.Source] = (0..<45).map { i in
            SharedPreviewProducer.Source(mediaID: "s-\(i)", photosLocalIdentifier: nil, bookmark: nil, pixelWidth: 640, pixelHeight: 480)
        }
        // Add duplicates that must be ignored.
        sources.append(sources[0])
        sources.append(sources[10])

        let metrics = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0, loadCalls: 0, batches: [[String]]()))
        let sampleImage = Self.makeSyntheticImage(width: 640, height: 480, seed: 3)

        let made = await SharedPreviewProducer.produceStreamingForTesting(
            sources,
            into: previews,
            maxConcurrency: 4,
            batchSize: 20,
            loadImage: { _ in
                metrics.withLock { box in
                    box.active += 1
                    box.loadCalls += 1
                    if box.active > box.peak { box.peak = box.active }
                }
                try? await Task.sleep(for: .milliseconds(8))
                metrics.withLock { $0.active -= 1 }
                return sampleImage
            },
            onBatch: { batch in
                metrics.withLock { $0.batches.append(batch) }
                return true
            }
        )

        let final = metrics.withLock { $0 }
        XCTAssertEqual(made, 45)
        XCTAssertEqual(final.loadCalls, 45, "duplicate mediaIDs must be deduplicated")
        XCTAssertEqual(final.active, 0)
        XCTAssertGreaterThanOrEqual(final.peak, 2, "must actually run in parallel")
        XCTAssertLessThanOrEqual(final.peak, 4, "peak concurrency must never exceed maxConcurrency (4)")
        XCTAssertEqual(final.batches.map(\.count), [20, 20, 5])
        XCTAssertEqual(Set(final.batches.flatMap { $0 }).count, 45)
        XCTAssertEqual(previewFileCount(in: previews), 45)
    }

    func testProduceStreamingStopsImmediatelyWhenOnBatchReturnsFalseOrTaskCancelled() async throws {
        let previews = SharedPreviewFiles(folder: folder.appending(path: "stream-stop", directoryHint: .isDirectory))
        let sources: [SharedPreviewProducer.Source] = (0..<60).map { i in
            SharedPreviewProducer.Source(mediaID: "stop-\(i)", photosLocalIdentifier: nil, bookmark: nil, pixelWidth: 640, pixelHeight: 480)
        }
        let sampleImage = Self.makeSyntheticImage(width: 640, height: 480, seed: 5)
        let batchCalls = OSAllocatedUnfairLock(initialState: 0)

        let made = await SharedPreviewProducer.produceStreamingForTesting(
            sources,
            into: previews,
            maxConcurrency: 4,
            batchSize: 20,
            loadImage: { _ in
                try? await Task.sleep(for: .milliseconds(4))
                return sampleImage
            },
            onBatch: { batch in
                XCTAssertEqual(batch.count, 20)
                batchCalls.withLock { $0 += 1 }
                return false
            }
        )

        XCTAssertEqual(batchCalls.withLock { $0 }, 1, "onBatch returning false must prevent subsequent batches")
        XCTAssertLessThanOrEqual(made, 23, "at most maxConcurrency-1 in-flight tasks may finish after early stop")
        XCTAssertLessThanOrEqual(previewFileCount(in: previews), 23)

        // Task cancellation stops before completing all 60 items.
        let cancelPreviews = SharedPreviewFiles(folder: folder.appending(path: "stream-cancel", directoryHint: .isDirectory))
        let startedCount = OSAllocatedUnfairLock(initialState: 0)
        let worker = Task {
            await SharedPreviewProducer.produceStreamingForTesting(
                sources,
                into: cancelPreviews,
                maxConcurrency: 4,
                batchSize: 20,
                loadImage: { _ in
                    startedCount.withLock { $0 += 1 }
                    try? await Task.sleep(for: .milliseconds(25))
                    return sampleImage
                },
                onBatch: { _ in true }
            )
        }
        try? await Task.sleep(for: .milliseconds(40))
        worker.cancel()
        let madeBeforeCancel = await worker.value
        XCTAssertLessThan(madeBeforeCancel, 40, "cancelled stream must stop early")
        XCTAssertLessThan(startedCount.withLock { $0 }, 40)
    }

    // MARK: - 2. CloudSyncEngine Flag OFF Unchanged vs Flag ON Metadata-First

    @MainActor
    func testCloudSyncEngineFlagOffUnchangedAndFlagOnMetadataFirstThenBatchesOf20() async throws {
        let sharedZoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let original = try writeSyntheticOriginal(name: "shared-photo", seed: 11)

        // Build identical synthetic library with 45 photos and a chosen cover on photo #0 (oldest date).
        func makeLibrary() throws -> ModelContainer {
            let container = try makeInMemoryContainer()
            let ctx = container.mainContext
            let trip = Trip(id: "t-first", name: "First Share", updatedAt: t0)
            ctx.insert(trip)
            for i in 0..<45 {
                let item = MediaItem(
                    id: String(format: "m-%02d", i),
                    captureDate: t0.addingTimeInterval(Double(i * 60)),
                    width: 640,
                    height: 480,
                    title: "Photo \(i)",
                    trip: trip,
                    updatedAt: t0
                )
                item.ownerAccountID = MomentsAccount.localID
                item.originalBookmarkData = original.bookmark
                ctx.insert(item)
            }
            try CrossDeviceCoverSync.applyCoverChoice(tripID: "t-first", coverPhotoID: "m-00", focus: nil, in: ctx, now: t0)
            try ctx.save()
            return container
        }

        // Flag OFF: reconcile blocks until ALL 45 previews exist and are queued immediately.
        let offContainer = try makeLibrary()
        let offPreviews = SharedPreviewFiles(folder: folder.appending(path: "off-previews", directoryHint: .isDirectory))
        let engineOff = try CloudSyncEngine.makeForTesting(
            container: offContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: folder.appending(path: "off-state", directoryHint: .isDirectory)
                )
            ],
            accounts: accounts,
            previews: offPreviews,
            scaleEnabled: { false }
        )

        _ = await engineOff.reconcile(sharingScope: .selectedTrips(["t-first"]))
        let offPending = await engineOff.testPendingKeys(for: sharedZoneID)
        let offPreviewSaves = offPending.saves.filter { $0.type == .previewAsset }
        let offActiveStream = await engineOff.testHasActiveSharedPreviewStream()
        let offStreamGen = await engineOff.testSharedPreviewStreamGeneration()
        XCTAssertEqual(offPreviewSaves.count, 45, "Flag OFF must synchronously produce and enqueue all 45 previews during reconcile")
        XCTAssertEqual(previewFileCount(in: offPreviews), 45)
        XCTAssertFalse(offActiveStream, "Flag OFF must never launch background preview stream")
        XCTAssertEqual(offStreamGen, 0)

        // Flag ON: Phase 1 returns immediately with metadata queued, then Phase 2 streams in batches of 20.
        let onContainer = try makeLibrary()
        let onPreviews = SharedPreviewFiles(folder: folder.appending(path: "on-previews", directoryHint: .isDirectory))
        let engineOn = try CloudSyncEngine.makeForTesting(
            container: onContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: folder.appending(path: "on-state", directoryHint: .isDirectory)
                )
            ],
            accounts: accounts,
            previews: onPreviews,
            scaleEnabled: { true }
        )

        let observedBatches = OSAllocatedUnfairLock(initialState: [[String]]())
        await engineOn.testSetSharedPreviewBatchObserver { batch in
            observedBatches.withLock { $0.append(batch) }
        }

        _ = await engineOn.reconcile(sharingScope: .selectedTrips(["t-first"]))
        let phase1Pending = await engineOn.testPendingKeys(for: sharedZoneID)
        let phase1MediaSaves = phase1Pending.saves.filter { $0.type == .mediaItem }
        let phase1TripSaves = phase1Pending.saves.filter { $0.type == .trip }
        let phase1PreviewSaves = phase1Pending.saves.filter { $0.type == .previewAsset }
        XCTAssertEqual(phase1TripSaves, [SyncRecordKey(.trip, "t-first")], "Phase 1 must enqueue Trip metadata immediately")
        XCTAssertEqual(phase1MediaSaves.count, 45, "Phase 1 must enqueue all 45 MediaItem metadata records immediately")
        XCTAssertEqual(phase1PreviewSaves.count, 0, "Phase 1 must not wait for preview generation before returning")
        XCTAssertTrue(phase1Pending.deletes.isEmpty)

        let waited = await engineOn.waitForSharedPreviewStream()
        XCTAssertTrue(waited)
        let batches = observedBatches.withLock { $0 }
        XCTAssertEqual(batches.map(\.count), [20, 20, 5], "Phase 2 must enqueue previews in batches of 20 + tail")
        XCTAssertTrue(batches[0].contains("m-00"), "cover photo must be prioritized into the first batch")
        XCTAssertTrue(batches[0].contains("m-44"), "newest photos must be prioritized into the first batch")

        let finalPending = await engineOn.testPendingKeys(for: sharedZoneID)
        XCTAssertEqual(finalPending.saves.filter { $0.type == .previewAsset }.count, 45)
        XCTAssertTrue(finalPending.deletes.isEmpty)
        XCTAssertEqual(previewFileCount(in: onPreviews), 45)
        // Verify pending.json on disk persisted all 45 previews too.
        let reloadedStore = try SyncStateStore(folder: folder.appending(path: "on-state", directoryHint: .isDirectory), scaleEnabled: true)
        let diskPreviewSaves = reloadedStore.loadPending().keys(for: .save).filter { $0.type == .previewAsset }
        XCTAssertEqual(diskPreviewSaves.count, 45)
    }

    // MARK: - 3. No Remote Preview Deletes When Local Files Are Missing or Degraded

    @MainActor
    func testCloudSyncEnginePhase1NeverDeletesCloudPreviewWhenLocalFileMissingOrDegraded() async throws {
        let sharedZoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let original = try writeSyntheticOriginal(name: "base-photo", seed: 21)

        let container = try makeInMemoryContainer()
        let ctx = container.mainContext
        let trip = Trip(id: "t-keep", name: "Keep Previews", updatedAt: t0)
        ctx.insert(trip)
        for i in 0..<5 {
            let item = MediaItem(
                id: "k-\(i)",
                captureDate: t0.addingTimeInterval(Double(i * 60)),
                width: 640,
                height: 480,
                title: "Keep \(i)",
                trip: trip,
                updatedAt: t0
            )
            item.ownerAccountID = MomentsAccount.localID
            item.originalBookmarkData = original.bookmark
            ctx.insert(item)
        }
        try ctx.save()

        let previews = SharedPreviewFiles(folder: folder.appending(path: "keep-previews", directoryHint: .isDirectory))
        let stateFolder = folder.appending(path: "keep-state", directoryHint: .isDirectory)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: stateFolder)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        // Initial share + wait for Phase 2 + confirm all records saved to cloud (creating bases for all 5 previews).
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-keep"]))
        _ = await engine.waitForSharedPreviewStream()
        await engine.testMarkZoneComplete(for: .shared)
        while !(await engine.testSendAndConfirmNextBatch(for: .shared).isEmpty) {}
        let afterInitial = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertTrue(afterInitial.saves.isEmpty && afterInitial.deletes.isEmpty)

        // Wipe 3 local preview files and replace 1 with a degraded 64x48 JPEG.
        previews.remove(mediaID: "k-0")
        previews.remove(mediaID: "k-1")
        previews.remove(mediaID: "k-2")
        try writeDegradedPreview(mediaID: "k-3", into: previews)

        // Reconcile on a restarted engine (fresh verifiedPreviewReadyMediaIDs and previewByMedia).
        // Also seed one degraded preview with NO cloud base (k-5, upgradeable) and one un-upgradeable
        // degraded preview (k-6, bookmark == nil) to verify Phase 1 strips degraded previews without bases.
        let extraItem = MediaItem(
            id: "k-5",
            captureDate: t0.addingTimeInterval(600),
            width: 640,
            height: 480,
            title: "Keep 5",
            trip: trip,
            updatedAt: t0
        )
        extraItem.ownerAccountID = MomentsAccount.localID
        extraItem.originalBookmarkData = original.bookmark
        ctx.insert(extraItem)
        let unupgradeableDegraded = MediaItem(
            id: "k-6",
            captureDate: t0.addingTimeInterval(660),
            width: 640,
            height: 480,
            title: "Keep 6",
            trip: trip,
            updatedAt: t0
        )
        unupgradeableDegraded.ownerAccountID = MomentsAccount.localID
        unupgradeableDegraded.originalBookmarkData = nil
        ctx.insert(unupgradeableDegraded)
        try ctx.save()
        try writeDegradedPreview(mediaID: "k-5", into: previews)
        try writeDegradedPreview(mediaID: "k-6", into: previews)

        let restarted = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: stateFolder)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )
        await restarted.testMarkZoneComplete(for: .shared)
        _ = await restarted.reconcile(sharingScope: .selectedTrips(["t-keep"]))

        let phase1 = await restarted.testPendingKeys(for: sharedZoneID)
        XCTAssertTrue(phase1.deletes.isEmpty, "Phase 1 must NEVER enqueue remote .previewAsset deletes for missing/degraded local previews")
        let k6Key = SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "k-6"))
        XCTAssertFalse(phase1.saves.contains(k6Key), "Phase 1 must not upload a degraded preview without a cloud base")
        // Verify none of the missing/degraded previews with bases were deleted, and wait for Phase 2 to restore k-0..k-5.
        _ = await restarted.waitForSharedPreviewStream()
        let afterPhase2 = await restarted.testPendingKeys(for: sharedZoneID)
        XCTAssertTrue(afterPhase2.deletes.isEmpty, "Phase 2 must still have zero preview deletes")
        XCTAssertFalse(afterPhase2.saves.contains(k6Key), "un-upgradeable degraded preview must never be uploaded")
        for i in 0..<6 {
            XCTAssertEqual(
                SharedPreviewProducer.previewFileStatus(at: previews.url(mediaID: "k-\(i)"), originalWidth: 640, originalHeight: 480),
                .valid,
                "k-\(i) preview must be restored to valid on disk"
            )
        }

        // Positive control: unsharing the trip MUST still delete the 5 cloud-backed PreviewAssets from CloudKit.
        _ = await restarted.reconcile(sharingScope: .selectedTrips([]))
        let unsharedPending = await restarted.testPendingKeys(for: sharedZoneID)
        let deletedPreviews = unsharedPending.deletes.filter { $0.type == .previewAsset }
        XCTAssertEqual(deletedPreviews.count, 5, "unsharing a trip must still emit remote deletes for its cloud-backed previews")
    }

    // MARK: - 4. Local Edits Never Interrupt Running Stream + Incremental Merge

    @MainActor
    func testLocalEditsAndAdditionalSharedTripDoNotInterruptRunningPreviewStream() async throws {
        let sharedZoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let original = try writeSyntheticOriginal(name: "edit-photo", seed: 31)

        let container = try makeInMemoryContainer()
        let ctx = container.mainContext
        let tripA = Trip(id: "t-a", name: "Trip A", updatedAt: t0)
        let tripB = Trip(id: "t-b", name: "Trip B", updatedAt: t0)
        ctx.insert(tripA)
        ctx.insert(tripB)
        var firstItem: MediaItem!
        for i in 0..<45 {
            let item = MediaItem(
                id: "a-\(i)",
                captureDate: t0.addingTimeInterval(Double(i * 60)),
                width: 640,
                height: 480,
                title: "A \(i)",
                trip: tripA,
                updatedAt: t0
            )
            item.ownerAccountID = MomentsAccount.localID
            item.originalBookmarkData = original.bookmark
            ctx.insert(item)
            if i == 0 { firstItem = item }
        }
        for i in 0..<5 {
            let item = MediaItem(
                id: "b-\(i)",
                captureDate: t0.addingTimeInterval(Double((100 + i) * 60)),
                width: 640,
                height: 480,
                title: "B \(i)",
                trip: tripB,
                updatedAt: t0
            )
            item.ownerAccountID = MomentsAccount.localID
            item.originalBookmarkData = original.bookmark
            ctx.insert(item)
        }
        try ctx.save()

        let previews = SharedPreviewFiles(folder: folder.appending(path: "edit-previews", directoryHint: .isDirectory))
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: folder.appending(path: "edit-state", directoryHint: .isDirectory)
                )
            ],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        // Gate inside batch 1 observer so we deterministically pause mid-stream.
        let gate = AsyncStreamGate()
        let batchCount = OSAllocatedUnfairLock(initialState: 0)
        await engine.testSetSharedPreviewBatchObserver { _ in
            let current = batchCount.withLock { count -> Int in
                count += 1
                return count
            }
            if current == 1 {
                gate.signalEntered()
                await gate.waitRelease()
            }
        }

        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-a"]))
        await gate.waitEntered()

        let genBeforeEdit = await engine.testSharedPreviewStreamGeneration()
        XCTAssertGreaterThan(genBeforeEdit, 0)
        let activeBeforeEdit = await engine.testHasActiveSharedPreviewStream()
        XCTAssertTrue(activeBeforeEdit)

        // Insert a local Memory edit AND share Trip B while Phase 2 is paused mid-flight.
        let memory = Memory(
            id: "mem-mid-stream",
            text: "Written during preview stream",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: t0,
            updatedAt: t0,
            mediaItem: firstItem
        )
        ctx.insert(memory)
        try ctx.save()

        _ = await engine.reconcile(
            sharingScope: .selectedTrips(["t-a", "t-b"]),
            localChanges: SyncLocalChanges(saved: [memory.persistentModelID], deleted: [])
        )
        let genAfterEdit = await engine.testSharedPreviewStreamGeneration()
        XCTAssertEqual(genAfterEdit, genBeforeEdit, "local edits and scope expansion must NOT cancel or restart the running stream")

        let pendingMid = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertTrue(pendingMid.saves.contains(SyncRecordKey(.memory, "mem-mid-stream")), "local edit must queue immediately without waiting for preview stream")
        XCTAssertTrue(pendingMid.saves.contains(SyncRecordKey(.trip, "t-b")), "newly shared trip metadata must queue immediately")

        // Release gate and wait for stream (including merged Trip B sources) to finish.
        gate.release()
        _ = await engine.waitForSharedPreviewStream()

        let finalPending = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertEqual(finalPending.saves.filter { $0.type == .previewAsset }.count, 50, "all 45 Trip A + 5 Trip B previews must be enqueued")
        XCTAssertEqual(previewFileCount(in: previews), 50)
    }

    // MARK: - 5. Cancellation (stop / forget) and Rerun + libraryOwesASave Guard

    @MainActor
    func testCloudSyncEngineCancelOnStopAndForgetThenRerunResumesCleanly() async throws {
        let sharedZoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let original = try writeSyntheticOriginal(name: "cancel-photo", seed: 41)

        let container = try makeInMemoryContainer()
        let ctx = container.mainContext
        let trip = Trip(id: "t-cancel", name: "Cancel Test", updatedAt: t0)
        ctx.insert(trip)
        for i in 0..<50 {
            let item = MediaItem(
                id: "c-\(i)",
                captureDate: t0.addingTimeInterval(Double(i * 60)),
                width: 640,
                height: 480,
                title: "C \(i)",
                trip: trip,
                updatedAt: t0
            )
            item.ownerAccountID = MomentsAccount.localID
            item.originalBookmarkData = original.bookmark
            ctx.insert(item)
        }
        try ctx.save()

        let previews = SharedPreviewFiles(folder: folder.appending(path: "cancel-previews", directoryHint: .isDirectory))
        let stateFolder = folder.appending(path: "cancel-state", directoryHint: .isDirectory)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: stateFolder)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        let gate = AsyncStreamGate()
        let hits = OSAllocatedUnfairLock(initialState: 0)
        await engine.testSetSharedPreviewBatchObserver { _ in
            let n = hits.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                gate.signalEntered()
                await gate.waitRelease()
            }
        }

        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-cancel"]))
        await gate.waitEntered()

        // stop() cancels the active preview stream immediately.
        await engine.stop()
        gate.release()
        let activeAfterStop = await engine.testHasActiveSharedPreviewStream()
        XCTAssertFalse(activeAfterStop)
        let countAfterStop = previewFileCount(in: previews)
        XCTAssertLessThan(countAfterStop, 50, "stop() must prevent producing remaining preview batches")

        // Rerun reconcile resumes and completes only the missing remainder.
        await engine.testSetSharedPreviewBatchObserver(nil)
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-cancel"]))
        _ = await engine.waitForSharedPreviewStream()
        XCTAssertEqual(previewFileCount(in: previews), 50, "rerun must finish all remaining previews")
        let finalPending = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertEqual(finalPending.saves.filter { $0.type == .previewAsset }.count, 50)

        // Also verify forget(space: .shared) cancels an active stream.
        let forgetPreviews = SharedPreviewFiles(folder: folder.appending(path: "forget-previews", directoryHint: .isDirectory))
        let engine2 = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: folder.appending(path: "forget-state", directoryHint: .isDirectory))],
            accounts: accounts,
            previews: forgetPreviews,
            scaleEnabled: { true }
        )
        let gate2 = AsyncStreamGate()
        await engine2.testSetSharedPreviewBatchObserver { _ in
            gate2.signalEntered()
            await gate2.waitRelease()
        }
        _ = await engine2.reconcile(sharingScope: .selectedTrips(["t-cancel"]))
        await gate2.waitEntered()
        try await engine2.forget(space: .shared)
        gate2.release()
        let activeAfterForget = await engine2.testHasActiveSharedPreviewStream()
        XCTAssertFalse(activeAfterForget)
        XCTAssertLessThan(previewFileCount(in: forgetPreviews), 50)
    }

    @MainActor
    func testPhase2DoesNotFlushBasesAheadOfSwiftDataWhenLibraryOwesASave() async throws {
        let sharedZoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let original = try writeSyntheticOriginal(name: "owes-save-photo", seed: 44)

        let container = try makeInMemoryContainer()
        let ctx = container.mainContext
        let trip = Trip(id: "t-owes", name: "Owes Save", updatedAt: t0)
        ctx.insert(trip)
        for i in 0..<25 {
            let item = MediaItem(
                id: "owes-\(i)",
                captureDate: t0.addingTimeInterval(Double(i * 60)),
                width: 640,
                height: 480,
                title: "Owes \(i)",
                trip: trip,
                updatedAt: t0
            )
            item.ownerAccountID = MomentsAccount.localID
            item.originalBookmarkData = original.bookmark
            ctx.insert(item)
        }
        try ctx.save()

        let stateFolder = folder.appending(path: "owes-state", directoryHint: .isDirectory)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "owes-previews", directoryHint: .isDirectory))
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: stateFolder)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        // Pause after batch 1 (20), inject SwiftData save failure + fetch remote Trip so
        // `libraryOwesASave == true` before batch 2 (5) runs `enqueueProducedSharedPreviews`.
        let gate = AsyncStreamGate()
        let batchHits = OSAllocatedUnfairLock(initialState: 0)
        await engine.testSetSharedPreviewBatchObserver { _ in
            let hit = batchHits.withLock { c -> Int in c += 1; return c }
            if hit == 1 {
                gate.signalEntered()
                await gate.waitRelease()
            }
        }
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-owes"]))
        await gate.waitEntered()

        await engine.testSetInjectSaveError { NSError(domain: "SyncScaleStep3Tests", code: 1) }
        let fetchedTrip = SyncRecord(
            type: .trip,
            id: "t-unsaved-remote",
            fields: [
                "id": .string("t-unsaved-remote"),
                "name": .string("Unsaved Remote Trip"),
                "updatedAt": .date(t0)
            ]
        )
        let stamped = SyncFormat.stamped(fetchedTrip, format: SyncFormat.current)
        let ck = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: stamped,
            space: .shared,
            recordName: "trip-t-unsaved-remote",
            zoneID: sharedZoneID,
            systemFields: nil,
            assetFile: { _ in nil }
        ))
        await engine.testApplyFetched(modifications: [ck])
        gate.release()
        _ = await engine.waitForSharedPreviewStream()
        XCTAssertEqual(batchHits.withLock { $0 }, 2, "batch 2 must have run while libraryOwesASave == true")

        // Reload SyncStateStore from disk: unsaved remote Trip base must NOT have been flushed ahead of SwiftData!
        let diskState = try SyncStateStore(folder: stateFolder, scaleEnabled: true)
        XCTAssertFalse(
            diskState.hasBase(for: SyncRecordKey(.trip, "t-unsaved-remote")),
            "Phase 2 enqueueProducedSharedPreviews must never flush dirty bases/ ahead of SwiftData when libraryOwesASave is true"
        )
    }

    // MARK: - 6. OwnPreviewTransport OFF Unchanged vs ON Ready-First Streaming

    func testOwnPreviewTransportFlagOffPreGeneratesAllWhileFlagOnUploadsReadyFirstThenStreams() async throws {
        let key = Data(repeating: 0x51, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let original = try writeSyntheticOriginal(name: "own-orig", seed: 51)
        let sources: [SharedPreviewProducer.Source] = (0..<45).map { i in
            SharedPreviewProducer.Source(
                mediaID: "own-\(i)",
                photosLocalIdentifier: nil,
                bookmark: original.bookmark,
                pixelWidth: 640,
                pixelHeight: 480
            )
        }
        let desired = Set(sources.map(\.mediaID))

        // Flag OFF: all 45 preview files exist on disk BEFORE the very first modifyRecordsDetailed call.
        let offPreviews = SharedPreviewFiles(folder: folder.appending(path: "own-off", directoryHint: .isDirectory))
        let offBackend = StreamingMockOwnPreviewBackend(previews: offPreviews)
        let offTransport = OwnPreviewTransport(
            backend: offBackend,
            zoneID: zoneID,
            nameKey: key,
            previews: offPreviews,
            uploadBatchSize: 20,
            scaleEnabled: { false }
        )
        await offTransport.syncPreviews(desiredMediaIDs: desired, sources: sources)
        let offSnapshots = offBackend.snapshotState()
        XCTAssertEqual(offSnapshots.batchSizes, [20, 20, 5])
        XCTAssertEqual(offSnapshots.diskCountAtBatch.first, 45, "Flag OFF must still generate all 45 previews before first upload")
        XCTAssertEqual(offSnapshots.presentNames.count, 45)

        // Flag ON: 10 pre-existing valid previews upload FIRST (0 generated yet), then 45 missing stream in 20s.
        let onPreviews = SharedPreviewFiles(folder: folder.appending(path: "own-on", directoryHint: .isDirectory))
        let rendered = try XCTUnwrap(SharedPreview.render(Self.makeSyntheticImage(width: 640, height: 480, seed: 52)))
        var onDesired = desired
        for i in 0..<10 {
            let id = "ready-\(i)"
            _ = try onPreviews.write(rendered.data, mediaID: id)
            onDesired.insert(id)
        }
        let onBackend = StreamingMockOwnPreviewBackend(previews: onPreviews)
        let onTransport = OwnPreviewTransport(
            backend: onBackend,
            zoneID: zoneID,
            nameKey: key,
            previews: onPreviews,
            uploadBatchSize: 20,
            scaleEnabled: { true }
        )
        await onTransport.syncPreviews(desiredMediaIDs: onDesired, sources: sources)
        let onSnapshots = onBackend.snapshotState()
        XCTAssertEqual(onSnapshots.batchSizes, [10, 20, 20, 5], "ready previews must upload first, then streamed batches of 20 + tail")
        XCTAssertEqual(onSnapshots.diskCountAtBatch[0], 10, "0 missing previews generated before ready batch uploads")
        XCTAssertLessThan(onSnapshots.diskCountAtBatch[1], 55, "first streamed batch must upload before all 45 missing previews are generated")
        XCTAssertEqual(onSnapshots.presentNames.count, 55)
    }

    // MARK: - 7. OwnPreviewTransport Storage-Full, Rate-Limit, Degraded Upgrade & Coalescing Early Stop

    func testOwnPreviewTransportStopsEarlyOnQuotaExceededRateLimitAndQueuedSyncAndUpgradesDegraded() async throws {
        let key = Data(repeating: 0x62, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let original = try writeSyntheticOriginal(name: "own-stop", seed: 62)
        let sources: [SharedPreviewProducer.Source] = (0..<60).map { i in
            SharedPreviewProducer.Source(
                mediaID: "q-\(i)",
                photosLocalIdentifier: nil,
                bookmark: original.bookmark,
                pixelWidth: 640,
                pixelHeight: 480
            )
        }
        let desired = Set(sources.map(\.mediaID))

        // 1) Storage full (.quotaExceeded) on batch 1 stops immediately without generating remaining batches.
        let quotaPreviews = SharedPreviewFiles(folder: folder.appending(path: "own-quota", directoryHint: .isDirectory))
        let quotaBackend = StreamingMockOwnPreviewBackend(previews: quotaPreviews)
        quotaBackend.setErrorOnBatch(1, CKError(.quotaExceeded))
        let quotaNotified = OSAllocatedUnfairLock(initialState: false)
        let quotaTransport = OwnPreviewTransport(
            backend: quotaBackend,
            zoneID: zoneID,
            nameKey: key,
            previews: quotaPreviews,
            uploadBatchSize: 20,
            scaleEnabled: { true }
        )
        await quotaTransport.setQuotaExceededHandler { _ in quotaNotified.withLock { $0 = true } }
        await quotaTransport.syncPreviews(desiredMediaIDs: desired, sources: sources)
        let quotaHeld = await quotaTransport.isStorageHeld
        XCTAssertTrue(quotaHeld)
        XCTAssertTrue(quotaNotified.withLock { $0 })
        XCTAssertEqual(quotaBackend.snapshotState().batchSizes.count, 1, "must stop uploading after quotaExceeded")
        XCTAssertLessThanOrEqual(previewFileCount(in: quotaPreviews), 23, "must stop generating previews after quotaExceeded")

        // 2) Rate limited (.requestRateLimited) on batch 1 stops immediately without generating remaining batches.
        let ratePreviews = SharedPreviewFiles(folder: folder.appending(path: "own-rate", directoryHint: .isDirectory))
        let rateBackend = StreamingMockOwnPreviewBackend(previews: ratePreviews)
        rateBackend.setErrorOnBatch(1, CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 30.0]))
        let rateTransport = OwnPreviewTransport(
            backend: rateBackend,
            zoneID: zoneID,
            nameKey: key,
            previews: ratePreviews,
            uploadBatchSize: 20,
            scaleEnabled: { true }
        )
        await rateTransport.syncPreviews(desiredMediaIDs: desired, sources: sources)
        let retryAt = await rateTransport.rateLimitRetryAt
        XCTAssertNotNil(retryAt)
        XCTAssertEqual(rateBackend.snapshotState().batchSizes.count, 1)
        XCTAssertLessThanOrEqual(previewFileCount(in: ratePreviews), 23)

        // 3) Degraded server preview is upgraded and re-uploaded via streaming path.
        let degPreviews = SharedPreviewFiles(folder: folder.appending(path: "own-deg", directoryHint: .isDirectory))
        try writeDegradedPreview(mediaID: "deg-1", into: degPreviews)
        let degName = OwnPreviewTransport.recordName(mediaID: "deg-1", key: key)
        let degBackend = StreamingMockOwnPreviewBackend(previews: degPreviews, initialServerNames: [degName])
        let degTransport = OwnPreviewTransport(
            backend: degBackend,
            zoneID: zoneID,
            nameKey: key,
            previews: degPreviews,
            uploadBatchSize: 20,
            scaleEnabled: { true }
        )
        let degSource = SharedPreviewProducer.Source(
            mediaID: "deg-1",
            photosLocalIdentifier: nil,
            bookmark: original.bookmark,
            pixelWidth: 640,
            pixelHeight: 480
        )
        await degTransport.syncPreviews(desiredMediaIDs: ["deg-1"], sources: [degSource])
        XCTAssertEqual(degBackend.snapshotState().batchSizes, [1], "upgraded crisp preview must re-upload")
        XCTAssertEqual(
            SharedPreviewProducer.previewFileStatus(at: degPreviews.url(mediaID: "deg-1"), originalWidth: 640, originalHeight: 480),
            .valid
        )

        // 4) New queuedSync arriving during batch 1 stops pass 1 early and runs the newer smaller set.
        let coalPreviews = SharedPreviewFiles(folder: folder.appending(path: "own-coal", directoryHint: .isDirectory))
        let coalBackend = StreamingMockOwnPreviewBackend(previews: coalPreviews)
        let coalTransport = OwnPreviewTransport(
            backend: coalBackend,
            zoneID: zoneID,
            nameKey: key,
            previews: coalPreviews,
            uploadBatchSize: 20,
            scaleEnabled: { true }
        )
        let smallerSources = Array(sources.prefix(2))
        let smallerDesired = Set(smallerSources.map(\.mediaID))
        coalBackend.setOnBatchHook(1) {
            await coalTransport.syncPreviews(desiredMediaIDs: smallerDesired, sources: smallerSources, pruneStrays: true)
        }
        await coalTransport.syncPreviews(desiredMediaIDs: desired, sources: sources, pruneStrays: false)
        XCTAssertLessThan(previewFileCount(in: coalPreviews), 50, "pass 1 must stop early once a newer sync is queued")
        let expectedFinalNames = Set(smallerDesired.map { OwnPreviewTransport.recordName(mediaID: $0, key: key) })
        XCTAssertEqual(coalBackend.snapshotState().presentNames, expectedFinalNames, "pass 2 must converge to the latest desired set")
    }

    // MARK: - 8. Group 1 Regression Tests (Review Items #1 & #2)

    func testOverlappingProduceStreamingStaysBoundedAt4ProcessWideAndReportsAlreadyValid() async throws {
        let previewsA = SharedPreviewFiles(folder: folder.appending(path: "overlap-a", directoryHint: .isDirectory))
        let previewsB = SharedPreviewFiles(folder: folder.appending(path: "overlap-b", directoryHint: .isDirectory))
        let sourcesA = (0..<16).map { i in
            SharedPreviewProducer.Source(mediaID: "oa-\(i)", photosLocalIdentifier: nil, bookmark: nil, pixelWidth: 640, pixelHeight: 480)
        }
        let sourcesB = (0..<16).map { i in
            SharedPreviewProducer.Source(mediaID: "ob-\(i)", photosLocalIdentifier: nil, bookmark: nil, pixelWidth: 640, pixelHeight: 480)
        }
        let sampleImage = Self.makeSyntheticImage(width: 640, height: 480, seed: 71)
        let metrics = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0))

        async let madeA = SharedPreviewProducer.produceStreamingForTesting(
            sourcesA,
            into: previewsA,
            maxConcurrency: 4,
            batchSize: 8,
            loadImage: { _ in
                metrics.withLock { box in
                    box.active += 1
                    if box.active > box.peak { box.peak = box.active }
                }
                try? await Task.sleep(for: .milliseconds(15))
                metrics.withLock { $0.active -= 1 }
                return sampleImage
            },
            onBatch: { _ in true }
        )
        async let madeB = SharedPreviewProducer.produceStreamingForTesting(
            sourcesB,
            into: previewsB,
            maxConcurrency: 4,
            batchSize: 8,
            loadImage: { _ in
                metrics.withLock { box in
                    box.active += 1
                    if box.active > box.peak { box.peak = box.active }
                }
                try? await Task.sleep(for: .milliseconds(15))
                metrics.withLock { $0.active -= 1 }
                return sampleImage
            },
            onBatch: { _ in true }
        )
        let (countA, countB) = await (madeA, madeB)
        XCTAssertEqual(countA, 16)
        XCTAssertEqual(countB, 16)
        let finalMetrics = metrics.withLock { $0 }
        XCTAssertEqual(finalMetrics.active, 0)
        XCTAssertLessThanOrEqual(finalMetrics.peak, 4, "overlapping streams must stay bounded at 4 workers machine-wide, never 8")
        XCTAssertGreaterThanOrEqual(finalMetrics.peak, 2)

        // Verify reportExistingValid reports files already written on disk without re-decoding them.
        let loadCalls = OSAllocatedUnfairLock(initialState: 0)
        let reported = OSAllocatedUnfairLock(initialState: [String]())
        let madeAgain = await SharedPreviewProducer.produceStreamingForTesting(
            Array(sourcesA.prefix(5)),
            into: previewsA,
            reportExistingValid: true,
            loadImage: { _ in
                loadCalls.withLock { $0 += 1 }
                return sampleImage
            },
            onBatch: { batch in
                reported.withLock { $0.append(contentsOf: batch) }
                return true
            }
        )
        XCTAssertEqual(madeAgain, 0, "already-valid files must not inflate made count")
        XCTAssertEqual(loadCalls.withLock { $0 }, 0, "already-valid files must not be re-decoded")
        XCTAssertEqual(Set(reported.withLock { $0 }), Set(sourcesA.prefix(5).map(\.mediaID)))
    }

    @MainActor
    func testCloudSyncEnginePhase2EnqueuesPreviewsEvenWhenOwnPreviewTransportWritesThemFirst() async throws {
        let sharedZoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let ownPreviewsZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let original = try writeSyntheticOriginal(name: "race-photo", seed: 72)

        let container = try makeInMemoryContainer()
        let ctx = container.mainContext
        let trip = Trip(id: "t-race", name: "Concurrent Previews", updatedAt: t0)
        ctx.insert(trip)
        var ownSources: [SharedPreviewProducer.Source] = []
        for i in 0..<30 {
            let id = String(format: "r-%02d", i)
            let item = MediaItem(
                id: id,
                captureDate: t0.addingTimeInterval(Double(i * 60)),
                width: 640,
                height: 480,
                title: "Race \(i)",
                trip: trip,
                updatedAt: t0
            )
            item.ownerAccountID = MomentsAccount.localID
            item.originalBookmarkData = original.bookmark
            ctx.insert(item)
            ownSources.append(SharedPreviewProducer.Source(
                mediaID: id,
                photosLocalIdentifier: nil,
                bookmark: original.bookmark,
                pixelWidth: 640,
                pixelHeight: 480
            ))
        }
        try ctx.save()

        let sharedPreviews = SharedPreviewFiles(folder: folder.appending(path: "race-previews", directoryHint: .isDirectory))
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: folder.appending(path: "race-state", directoryHint: .isDirectory)
                )
            ],
            accounts: accounts,
            previews: sharedPreviews,
            scaleEnabled: { true }
        )

        let gate = AsyncStreamGate()
        let hits = OSAllocatedUnfairLock(initialState: 0)
        await engine.testSetSharedPreviewBatchObserver { _ in
            let n = hits.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                gate.signalEntered()
                await gate.waitRelease()
            }
        }

        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-race"]))
        await gate.waitEntered()

        // While CloudSyncEngine Phase 2 is paused after batch 1 (20 items), OwnPreviewTransport
        // runs on the EXACT same SharedPreviewFiles folder and produces the remaining 10 files first.
        let ownBackend = StreamingMockOwnPreviewBackend(previews: sharedPreviews)
        let ownTransport = OwnPreviewTransport(
            backend: ownBackend,
            zoneID: ownPreviewsZoneID,
            nameKey: Data(repeating: 0x72, count: 32),
            previews: sharedPreviews,
            uploadBatchSize: 20,
            scaleEnabled: { true }
        )
        await ownTransport.syncPreviews(desiredMediaIDs: Set(ownSources.map(\.mediaID)), sources: ownSources)
        XCTAssertEqual(previewFileCount(in: sharedPreviews), 30, "OwnPreviewTransport wrote all remaining previews to disk first")

        gate.release()
        _ = await engine.waitForSharedPreviewStream()

        let pending = await engine.testPendingKeys(for: sharedZoneID)
        let previewSaves = pending.saves.filter { $0.type == .previewAsset }
        XCTAssertEqual(previewSaves.count, 30, "CloudSyncEngine Phase 2 must still enqueue all 30 PreviewAssets even when OwnPreviewTransport wrote the files first")
    }

    func testOwnPreviewTransportUploadsConcurrentlyUpgradedDegradedServerPreviewAndKeepsOfflineUnclean() async throws {
        let key = Data(repeating: 0x73, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let original = try writeSyntheticOriginal(name: "deg-conc", seed: 73)
        let crispData = try XCTUnwrap(SharedPreview.render(Self.makeSyntheticImage(width: 640, height: 480, seed: 74))).data

        // 1) Server holds degraded `deg-conc-1`; ready item `ready-first` uploads in batch 1, and
        // right before produceStreaming checks `deg-conc-1`, an external writer upgrades it to crisp.
        let previews = SharedPreviewFiles(folder: folder.appending(path: "deg-conc-previews", directoryHint: .isDirectory))
        _ = try previews.write(crispData, mediaID: "ready-first")
        try writeDegradedPreview(mediaID: "deg-conc-1", into: previews)
        let degName = OwnPreviewTransport.recordName(mediaID: "deg-conc-1", key: key)
        let backend = StreamingMockOwnPreviewBackend(previews: previews, initialServerNames: [degName])
        backend.setOnBatchHook(1) {
            // Simulate CloudSyncEngine Phase 2 upgrading `deg-conc-1` on disk right before
            // OwnPreviewTransport's produceStreaming inspects it.
            _ = try? previews.write(crispData, mediaID: "deg-conc-1")
        }
        let transport = OwnPreviewTransport(
            backend: backend,
            zoneID: zoneID,
            nameKey: key,
            previews: previews,
            uploadBatchSize: 20,
            scaleEnabled: { true }
        )
        let degSource = SharedPreviewProducer.Source(
            mediaID: "deg-conc-1",
            photosLocalIdentifier: nil,
            bookmark: original.bookmark,
            pixelWidth: 640,
            pixelHeight: 480
        )
        await transport.syncPreviews(desiredMediaIDs: ["ready-first", "deg-conc-1"], sources: [degSource])
        let snapshot = backend.snapshotState()
        XCTAssertEqual(snapshot.batchSizes, [1, 1], "both ready-first and concurrently upgraded deg-conc-1 must upload")
        XCTAssertTrue(snapshot.savedRecordNames.contains(degName), "concurrently upgraded degraded server preview must be re-uploaded")

        // 2) An un-upgradable degraded server preview (offline original) must NOT mark the pass clean.
        let offlinePreviews = SharedPreviewFiles(folder: folder.appending(path: "deg-offline-previews", directoryHint: .isDirectory))
        try writeDegradedPreview(mediaID: "deg-offline", into: offlinePreviews)
        let offlineName = OwnPreviewTransport.recordName(mediaID: "deg-offline", key: key)
        let offlineBackend = StreamingMockOwnPreviewBackend(previews: offlinePreviews, initialServerNames: [offlineName])
        let offlineTransport = OwnPreviewTransport(
            backend: offlineBackend,
            zoneID: zoneID,
            nameKey: key,
            previews: offlinePreviews,
            uploadBatchSize: 20,
            scaleEnabled: { true }
        )
        let offlineSource = SharedPreviewProducer.Source(
            mediaID: "deg-offline",
            photosLocalIdentifier: nil,
            bookmark: nil,
            pixelWidth: 640,
            pixelHeight: 480
        )
        await offlineTransport.syncPreviews(desiredMediaIDs: ["deg-offline"], sources: [offlineSource], pruneStrays: true)
        let cachedClean = await offlineTransport.testHasCleanDesiredCache()
        XCTAssertFalse(cachedClean, "un-upgraded degraded server preview must never mark lastCleanDesiredMediaIDs clean")
    }

    // MARK: - 9. Group 2 Regression Tests (Review Items #3, #4, #5 & Partial Failures)

    @MainActor
    func testWaitForSharedPreviewStreamSignalsTrailingSendWhenPhase2FinishedBeforeWait() async throws {
        let sharedZoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let original = try writeSyntheticOriginal(name: "sync-wait-photo", seed: 81)

        let container = try makeInMemoryContainer()
        let ctx = container.mainContext
        let trip = Trip(id: "t-wait", name: "Send And Leave", updatedAt: t0)
        ctx.insert(trip)
        for i in 0..<5 {
            let item = MediaItem(
                id: "w-\(i)",
                captureDate: t0.addingTimeInterval(Double(i * 60)),
                width: 640,
                height: 480,
                title: "Wait \(i)",
                trip: trip,
                updatedAt: t0
            )
            item.ownerAccountID = MomentsAccount.localID
            item.originalBookmarkData = original.bookmark
            ctx.insert(item)
        }
        try ctx.save()

        let previews = SharedPreviewFiles(folder: folder.appending(path: "wait-previews", directoryHint: .isDirectory))
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: folder.appending(path: "wait-state", directoryHint: .isDirectory))],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        let doneGate = AsyncStreamGate()
        await engine.testSetSharedPreviewBatchObserver { _ in
            doneGate.signalEntered()
        }
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-wait"]))
        await doneGate.waitEntered()
        // Wait until the stream task itself clears to nil WITHOUT calling waitForSharedPreviewStream().
        // This reproduces the window where sharedEngine's Phase 2 finishes while priv.syncNow is running.
        while await engine.testHasActiveSharedPreviewStream() {
            try? await Task.sleep(for: .milliseconds(5))
        }

        let needsTrailingSend = await engine.waitForSharedPreviewStream()
        XCTAssertTrue(needsTrailingSend, "waitForSharedPreviewStream must return true when Phase 2 enqueued previews since the last send pass even if the task already cleared")

        // Once the trailing send pass completes, waitForSharedPreviewStream returns false (no redundant pass).
        await engine.testMarkSharedPreviewSendPassCompleted()
        let needsSecondSend = await engine.waitForSharedPreviewStream()
        XCTAssertFalse(needsSecondSend, "after send pass covers the enqueued sequence, waitForSharedPreviewStream must return false")
    }

    @MainActor
    func testPrepareSharedPhase1RefreshesStalePreviewAfterForgotLogOverflowAndPicksUpBrandNewPreview() async throws {
        let sharedZoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let v1Data = try XCTUnwrap(SharedPreview.render(Self.makeSyntheticImage(width: 640, height: 480, seed: 82))).data
        let v2Data = try XCTUnwrap(SharedPreview.render(Self.makeSyntheticImage(width: 800, height: 600, seed: 83))).data
        XCTAssertNotEqual(v1Data, v2Data)

        let container = try makeInMemoryContainer()
        let ctx = container.mainContext
        let trip = Trip(id: "t-cache", name: "Cache Refresh", updatedAt: t0)
        ctx.insert(trip)
        let existingItem = MediaItem(id: "p-existing", captureDate: t0, width: 800, height: 600, title: "Existing", trip: trip, updatedAt: t0)
        existingItem.ownerAccountID = MomentsAccount.localID
        ctx.insert(existingItem)
        let brandNewItem = MediaItem(id: "p-brand-new", captureDate: t0.addingTimeInterval(60), width: 640, height: 480, title: "Brand New", trip: trip, updatedAt: t0)
        brandNewItem.ownerAccountID = MomentsAccount.localID
        ctx.insert(brandNewItem)
        try ctx.save()

        let previews = SharedPreviewFiles(folder: folder.appending(path: "cache-previews", directoryHint: .isDirectory))
        _ = try previews.write(v1Data, mediaID: "p-existing")
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: folder.appending(path: "cache-state", directoryHint: .isDirectory))],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        // Initial reconcile caches p-existing (v1) in store.previewByMedia and leaves p-brand-new nil (no bookmark).
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-cache"]))
        _ = await engine.waitForSharedPreviewStream()

        // Mark p-existing's v1 preview saved with its exact v1 SyncAssetRef so pending is empty for p-existing.
        let existingKey = SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "p-existing"))
        let v1Asset = SyncAssetRef(sha256: SharedPreview.sha256(v1Data), byteCount: v1Data.count, pixelWidth: 0, pixelHeight: 0)
        let v1Record = SharedPreview.record(mediaID: "p-existing", asset: v1Asset, updatedAt: Date(timeIntervalSince1970: 0))
        if let coordinator = await engine.testCoordinator(for: .shared),
           let change = coordinator.pending.pending(existingKey) {
            coordinator.didSave(change, serverRecord: v1Record, recordName: existingKey.id, systemFields: Data(), recordChangeTag: "tag-v1")
            try coordinator.flush(force: true)
        }
        let pendingBefore = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertFalse(pendingBefore.saves.contains(existingKey))
        let brandNewKey = SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "p-brand-new"))
        XCTAssertFalse(pendingBefore.saves.contains(brandNewKey))

        // Gap A: overwrite p-existing with v2 AND overflow SharedPreviewFiles.presence.forgotLog (>4,096 entries)
        // so drainPreviewPresenceForgotLog() receives nil.
        _ = try previews.write(v2Data, mediaID: "p-existing")
        for i in 0..<4_200 {
            SharedPreviewFiles.presence.forget(mediaID: "overflow-synthetic-\(i)")
        }

        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-cache"]))
        let pendingAfterOverflow = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertTrue(pendingAfterOverflow.saves.contains(existingKey), "Gap A: overwritten preview must be enqueued after forgotLog overflow invalidates stale preview cache")

        // Gap B: write a brand-new valid JPEG for p-brand-new (hasBase == false) directly to disk
        // bypassing forgotLog (simulating a file written between allRecords() and missingPreviewSources).
        try v1Data.write(to: previews.url(mediaID: "p-brand-new"), options: .atomic)
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-cache"]))
        let pendingAfterBrandNew = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertTrue(pendingAfterBrandNew.saves.contains(brandNewKey), "Gap B: brand-new preview with hasBase == false written after allRecords() must be picked up in Phase 1")
    }

    @MainActor
    func testSwappingSharedTripAToTripBMidStreamCancelsTripAAndStreamsTripB() async throws {
        let sharedZoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let original = try writeSyntheticOriginal(name: "swap-photo", seed: 85)

        let container = try makeInMemoryContainer()
        let ctx = container.mainContext
        let tripA = Trip(id: "t-swap-a", name: "Swap A", updatedAt: t0)
        let tripB = Trip(id: "t-swap-b", name: "Swap B", updatedAt: t0)
        ctx.insert(tripA)
        ctx.insert(tripB)
        for i in 0..<50 {
            let item = MediaItem(
                id: "sa-\(i)",
                captureDate: t0.addingTimeInterval(Double(i * 60)),
                width: 640,
                height: 480,
                title: "Swap A \(i)",
                trip: tripA,
                updatedAt: t0
            )
            item.ownerAccountID = MomentsAccount.localID
            item.originalBookmarkData = original.bookmark
            ctx.insert(item)
        }
        for i in 0..<5 {
            let item = MediaItem(
                id: "sb-\(i)",
                captureDate: t0.addingTimeInterval(Double((200 + i) * 60)),
                width: 640,
                height: 480,
                title: "Swap B \(i)",
                trip: tripB,
                updatedAt: t0
            )
            item.ownerAccountID = MomentsAccount.localID
            item.originalBookmarkData = original.bookmark
            ctx.insert(item)
        }
        try ctx.save()

        let previews = SharedPreviewFiles(folder: folder.appending(path: "swap-previews", directoryHint: .isDirectory))
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: folder.appending(path: "swap-state", directoryHint: .isDirectory))],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        let gate = AsyncStreamGate()
        let hits = OSAllocatedUnfairLock(initialState: 0)
        await engine.testSetSharedPreviewBatchObserver { _ in
            let n = hits.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                gate.signalEntered()
                await gate.waitRelease()
            }
        }

        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-swap-a"]))
        await gate.waitEntered()
        let genA = await engine.testSharedPreviewStreamGeneration()

        // Swap shared scope completely from Trip A to Trip B while Trip A's stream is mid-flight.
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-swap-b"]))
        let genB = await engine.testSharedPreviewStreamGeneration()
        XCTAssertGreaterThan(genB, genA, "swapping Trip A -> Trip B must cancel Trip A's stream immediately and start a new generation for Trip B")

        gate.release()
        _ = await engine.waitForSharedPreviewStream()

        // All 5 Trip B previews must be produced and enqueued, while Trip A stopped early without rendering all 50.
        let tripAFiles = (0..<50).filter { FileManager.default.fileExists(atPath: previews.url(mediaID: "sa-\($0)").path) }.count
        XCTAssertLessThan(tripAFiles, 50, "cancelled Trip A stream must not finish rendering all remaining unshared Trip A photos")
        let finalPending = await engine.testPendingKeys(for: sharedZoneID)
        for i in 0..<5 {
            let key = SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "sb-\(i)"))
            XCTAssertTrue(finalPending.saves.contains(key), "Trip B preview sb-\(i) must be produced and enqueued")
        }
    }

    func testOwnPreviewTransportHandlesPerRecordPartialFailuresAndZoneGoneMidStream() async throws {
        let key = Data(repeating: 0x86, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let original = try writeSyntheticOriginal(name: "partial-orig", seed: 86)
        let sources: [SharedPreviewProducer.Source] = (0..<40).map { i in
            SharedPreviewProducer.Source(
                mediaID: "pf-\(i)",
                photosLocalIdentifier: nil,
                bookmark: original.bookmark,
                pixelWidth: 640,
                pixelHeight: 480
            )
        }
        let desired = Set(sources.map(\.mediaID))

        // 1) Per-record partial failure with .quotaExceeded halts immediately on batch 1.
        let qPreviews = SharedPreviewFiles(folder: folder.appending(path: "partial-quota", directoryHint: .isDirectory))
        let qBackend = StreamingMockOwnPreviewBackend(previews: qPreviews)
        qBackend.setPartialSaveErrorOnBatch(1, CKError(.quotaExceeded))
        let qTransport = OwnPreviewTransport(backend: qBackend, zoneID: zoneID, nameKey: key, previews: qPreviews, uploadBatchSize: 20, scaleEnabled: { true })
        await qTransport.syncPreviews(desiredMediaIDs: desired, sources: sources)
        let qHeld = await qTransport.isStorageHeld
        XCTAssertTrue(qHeld)
        XCTAssertEqual(qBackend.snapshotState().batchSizes.count, 1)
        XCTAssertLessThanOrEqual(previewFileCount(in: qPreviews), 23)

        // 2) Per-record non-halting failure (.networkFailure) continues to batch 2 but keeps pass unclean.
        let nPreviews = SharedPreviewFiles(folder: folder.appending(path: "partial-net", directoryHint: .isDirectory))
        let nBackend = StreamingMockOwnPreviewBackend(previews: nPreviews)
        nBackend.setPartialSaveErrorOnBatch(1, CKError(.networkFailure))
        let nTransport = OwnPreviewTransport(backend: nBackend, zoneID: zoneID, nameKey: key, previews: nPreviews, uploadBatchSize: 20, scaleEnabled: { true })
        await nTransport.syncPreviews(desiredMediaIDs: desired, sources: sources)
        XCTAssertEqual(nBackend.snapshotState().batchSizes, [20, 20, 1], "non-halting per-record error must continue streaming batch 2 and retry the failed item in lateReady")
        XCTAssertEqual(nBackend.snapshotState().presentNames.count, 40)
        let nClean = await nTransport.testHasCleanDesiredCache()
        XCTAssertFalse(nClean)

        // 3) Mid-stream .zoneNotFound halts immediately without generating remaining batches.
        let zPreviews = SharedPreviewFiles(folder: folder.appending(path: "partial-zone", directoryHint: .isDirectory))
        let zBackend = StreamingMockOwnPreviewBackend(previews: zPreviews)
        zBackend.setErrorOnBatch(1, CKError(.zoneNotFound))
        let zTransport = OwnPreviewTransport(backend: zBackend, zoneID: zoneID, nameKey: key, previews: zPreviews, uploadBatchSize: 20, scaleEnabled: { true })
        await zTransport.syncPreviews(desiredMediaIDs: desired, sources: sources)
        XCTAssertEqual(zBackend.snapshotState().batchSizes.count, 1)
        XCTAssertLessThanOrEqual(previewFileCount(in: zPreviews), 23)
    }
}

// MARK: - Test Support

private final class AsyncStreamGate: @unchecked Sendable {
    private struct State {
        var entered = false
        var released = false
        var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func signalEntered() {
        let waiters = state.withLock { box -> [CheckedContinuation<Void, Never>] in
            box.entered = true
            let list = box.enteredWaiters
            box.enteredWaiters.removeAll()
            return list
        }
        for w in waiters { w.resume() }
    }

    func waitEntered() async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { box -> Bool in
                if box.entered { return true }
                box.enteredWaiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func waitRelease() async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { box -> Bool in
                if box.released { return true }
                box.releaseWaiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func release() {
        let waiters = state.withLock { box -> [CheckedContinuation<Void, Never>] in
            box.released = true
            let list = box.releaseWaiters
            box.releaseWaiters.removeAll()
            return list
        }
        for w in waiters { w.resume() }
    }
}

private final class StreamingMockOwnPreviewBackend: OwnPreviewCloudBackend, @unchecked Sendable {
    private struct State {
        var presentNames: Set<String>
        var savedRecordNames: [String] = []
        var batchSizes: [Int] = []
        var diskCountAtBatch: [Int] = []
        var errorAtBatch: [Int: any Error] = [:]
        var partialSaveErrorAtBatch: [Int: any Error] = [:]
        var hookAtBatch: [Int: @Sendable () async -> Void] = [:]
    }

    private let previews: SharedPreviewFiles
    private let state: OSAllocatedUnfairLock<State>

    init(previews: SharedPreviewFiles, initialServerNames: Set<String> = []) {
        self.previews = previews
        self.state = OSAllocatedUnfairLock(initialState: State(presentNames: initialServerNames))
    }

    func setErrorOnBatch(_ batchNumber: Int, _ error: any Error) {
        state.withLock { $0.errorAtBatch[batchNumber] = error }
    }

    func setPartialSaveErrorOnBatch(_ batchNumber: Int, _ error: any Error) {
        state.withLock { $0.partialSaveErrorAtBatch[batchNumber] = error }
    }

    func setOnBatchHook(_ batchNumber: Int, _ hook: @escaping @Sendable () async -> Void) {
        state.withLock { $0.hookAtBatch[batchNumber] = hook }
    }

    func snapshotState() -> (presentNames: Set<String>, savedRecordNames: [String], batchSizes: [Int], diskCountAtBatch: [Int]) {
        state.withLock { ($0.presentNames, $0.savedRecordNames, $0.batchSizes, $0.diskCountAtBatch) }
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {}

    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> {
        state.withLock { $0.presentNames }
    }

    func modifyRecords(
        saving: [CKRecord],
        deleting: [CKRecord.ID]
    ) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
        let outcome = try await modifyRecordsDetailed(saving: saving, deleting: deleting)
        return (outcome.saved, outcome.deleted)
    }

    func modifyRecordsDetailed(
        saving: [CKRecord],
        deleting: [CKRecord.ID]
    ) async throws -> OwnPreviewModifyOutcome {
        var partialError: (any Error)?
        if !saving.isEmpty {
            let diskCount = ((try? FileManager.default.contentsOfDirectory(atPath: previews.folder.path)) ?? [])
                .filter { $0.hasSuffix(".jpg") }
                .count
            let (error, pError, hook): ((any Error)?, (any Error)?, (@Sendable () async -> Void)?) = state.withLock { box in
                box.batchSizes.append(saving.count)
                box.diskCountAtBatch.append(diskCount)
                let index = box.batchSizes.count
                return (box.errorAtBatch[index], box.partialSaveErrorAtBatch[index], box.hookAtBatch[index])
            }
            partialError = pError
            if let hook { await hook() }
            if let error { throw error }
        }
        let (saved, deleted, saveErrors): (Set<CKRecord.ID>, Set<CKRecord.ID>, [CKRecord.ID: any Error]) = state.withLock { box in
            var saved = Set<CKRecord.ID>()
            var deleted = Set<CKRecord.ID>()
            var saveErrors: [CKRecord.ID: any Error] = [:]
            for (idx, record) in saving.enumerated() {
                if idx == saving.count - 1, let partialError {
                    saveErrors[record.recordID] = partialError
                    continue
                }
                box.presentNames.insert(record.recordID.recordName)
                box.savedRecordNames.append(record.recordID.recordName)
                saved.insert(record.recordID)
            }
            for id in deleting {
                box.presentNames.remove(id.recordName)
                deleted.insert(id)
            }
            return (saved, deleted, saveErrors)
        }
        return OwnPreviewModifyOutcome(saved: saved, deleted: deleted, saveErrors: saveErrors)
    }

    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? { nil }
}
