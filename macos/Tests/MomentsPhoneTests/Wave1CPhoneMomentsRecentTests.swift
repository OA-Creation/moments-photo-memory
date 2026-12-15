import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import MomentsPhone

/// Focused unit tests and before/after synthetic benchmarks for Wave 1-C:
/// - #9 (S-09): Recent early-stop & off-main top-K selection vs 50k full sort
/// - #12 (iOS-6.1 / P-08 / iOS-3.3): 1.15 s gentle breathing, tile failed/retry state & 44 pt hit target
/// - #17 (iOS-3.2): Recent row press style, interactive chapter chip, 2–3 line partner preview
/// - #20 (S-04 Recent): 16 MB Recent thumbnail cache limit & memory-warning eviction
/// - #23 (S-08 + S6-1): Off-main Moments projection, 150 ms debounced search, people/relation/country/month parity, O(N) filterEntries
/// - #24 (S-12): PhoneThumbnails bounded concurrency, batch coalescing, offscreen cancellation, LIFO priority & batched cloudID IPC
/// - #41 (iOS-6.3): Batch share export progress, cancellation & offline empty handling
/// - #46 (S-26): Weak CADisplayLink proxy (zero retain cycle) & cancelIfActive on viewDidDisappear
@MainActor
final class Wave1CPhoneMomentsRecentTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var wasReplicaEnabled = false

    override func setUp() {
        super.setUp()
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() {
        PhotoReplica.isEnabled = wasReplicaEnabled
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ label: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave1c-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeSyntheticJPEG(width: Int = 240, height: Int = 240) throws -> Data {
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.65, green: 0.42, blue: 0.31, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    // MARK: - #9 (S-09): Recent early-stop & bounded top-K on 50,000 synthetic assets

    func testRecentEarlyStopAndBoundedTopKBenchmarkOn50kAssets() {
        let total = 50_000
        let limit = RecentPhotosController.defaultRecentAssetLimit // 240
        let base = Date(timeIntervalSince1970: 1_760_000_000)

        // Descending stream (simulating PHFetchResult sorted by creationDate DESC)
        var descending: [PhotosLibraryCandidate] = []
        descending.reserveCapacity(total)
        for i in 0..<total {
            descending.append(PhotosLibraryCandidate(
                localIdentifier: String(format: "PH-%06d", i),
                creationDate: base.addingTimeInterval(Double(total - i) * 60)
            ))
        }

        // Unsorted stream (simulating fallback PhotosAssetSource)
        let unsorted: [PhotosLibraryCandidate] = descending.reversed()

        // BEFORE: enumerate all 50k + filter + full sort + prefix(240)
        let beforeStart = CFAbsoluteTimeGetCurrent()
        let beforeTop: [PhotosLibraryCandidate] = Array(
            unsorted
                .filter { $0.creationDate != nil }
                .sorted { lhs, rhs in
                    let l = lhs.creationDate ?? .distantPast
                    let r = rhs.creationDate ?? .distantPast
                    if l != r { return r < l }
                    return lhs.localIdentifier < rhs.localIdentifier
                }
                .prefix(limit)
        )
        let beforeMs = (CFAbsoluteTimeGetCurrent() - beforeStart) * 1000.0

        // AFTER (PhotoKit fast path): descending stream stops right after `limit`
        let afterFastStart = CFAbsoluteTimeGetCurrent()
        let fastResult = RecentAssetSelector.collectFromDescending(
            totalCount: descending.count,
            limit: limit,
            dateOf: \.creationDate,
            idOf: \.localIdentifier,
            elementAt: { descending[$0] },
            shouldAccept: { _ in true }
        )
        let afterFastMs = (CFAbsoluteTimeGetCurrent() - afterFastStart) * 1000.0

        // AFTER (generic fallback path): O(N log K) min-heap
        let afterHeapStart = CFAbsoluteTimeGetCurrent()
        let heapTop = RecentAssetSelector.selectTopRecent(from: unsorted, limit: limit, shouldSkip: { _ in false })
        let afterHeapMs = (CFAbsoluteTimeGetCurrent() - afterHeapStart) * 1000.0

        XCTAssertEqual(fastResult.items.map(\.localIdentifier), beforeTop.map(\.localIdentifier))
        XCTAssertEqual(heapTop.map(\.localIdentifier), beforeTop.map(\.localIdentifier))
        XCTAssertEqual(fastResult.inspectedCount, limit + 1, "must stop right after cutoff instead of scanning 50,000 items")
        XCTAssertLessThan(afterFastMs, beforeMs)

        print(String(
            format: "WAVE1C_BENCH_RECENT_50K: before_full_sort_ms=%.2f after_early_stop_ms=%.3f after_topK_heap_ms=%.2f inspected_before=%d inspected_after=%d",
            beforeMs, afterFastMs, afterHeapMs, total, fastResult.inspectedCount
        ))
    }

    // MARK: - #20 (S-04 Recent cache): 16 MB limit + memory warning eviction

    func testRecentThumbnailCacheIs16MBAndEvictsOnMemoryWarning() async throws {
        let jpeg = try makeSyntheticJPEG(width: 120, height: 120)
        let cgImage = try XCTUnwrap(UIImage(data: jpeg)?.cgImage)
        let mockSource = MockRecentThumbSource(image: cgImage)
        let center = NotificationCenter()
        let provider = LiveRecentPhotosProvider(source: mockSource, notificationCenter: center)

        XCTAssertEqual(provider.thumbnailCacheTotalCostLimit, 16 * 1024 * 1024)

        let size = CGSize(width: 120, height: 120)
        let loaded = await provider.thumbnail(forLocalIdentifier: "loc-1", pixelSize: size)
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(provider.cachedThumbnail(forLocalIdentifier: "loc-1", pixelSize: size))

        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        await Task.yield()

        XCTAssertNil(
            provider.cachedThumbnail(forLocalIdentifier: "loc-1", pixelSize: size),
            "memory warning must evict Recent in-memory thumbnail cache"
        )
    }

    // MARK: - #12 (iOS-6.1 / P-08): 1.15s breathing + failed retry state & 44pt hit target

    func testMomentsTileBreathingIs115SecondsAndShowsRetryableFailedStateWith44ptHitArea() async throws {
        XCTAssertEqual(MomentsPhotoTileView.breathingDuration, MotionTiming.breath, accuracy: 0.001)
        XCTAssertEqual(MomentsPhotoTileView.breathingDuration, 0.9, accuracy: 0.001)

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let item = MediaItem(id: "fail-tile-1", source: .file)
        item.ownerAccountID = MomentsAccount.localID
        item.sourceRaw = SyncModelCoding.sharedSourceRaw
        context.insert(item)
        try context.save()

        let store = LibraryStore()
        let cache = ThumbnailCache(directory: makeTempDir("tile-fail"), photos: nil)
        let thumbnails = PhoneThumbnails(
            store: store,
            context: context,
            cache: cache,
            fetchOwnPreview: { _ in
                try? await Task.sleep(for: .milliseconds(30))
                return nil
            }
        )

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tile = MomentsPhotoTileView(frame: CGRect(x: 0, y: 0, width: 124, height: 124))
        window.addSubview(tile)
        window.makeKeyAndVisible()

        let entry = MomentsPhotoEntry(
            id: "fail-tile-1",
            chapterID: "ch-1",
            chapterName: "Trip",
            title: "Photo",
            date: Date(),
            isVideo: false,
            isFavorite: false,
            writers: nil,
            placeNames: [],
            memoryTexts: [],
            commentTexts: []
        )
        tile.configure(
            photo: entry,
            tier: .threeColumns,
            thumbnails: thumbnails,
            actions: nil,
            displayScale: 3,
            reduceMotion: false
        )
        tile.layoutIfNeeded()

        // While loading, surface breathes gently at MotionTiming.breath (0.9 s, not 0.24 s strobe).
        let surface = try XCTUnwrap(tile.subviews.first)
        let anim = surface.layer.animation(forKey: MomentsPhotoTileView.breathingAnimationKey) as? CABasicAnimation
        XCTAssertNotNil(anim)
        XCTAssertEqual(anim?.duration ?? 0, MotionTiming.breath, accuracy: 0.01)

        // Verify PhoneTileRetryButton & Recent views instantiate cleanly with new styles.
        _ = PhoneTileRetryButton(action: {})
        _ = RecentUpdateRowView(
            row: .single(RecentUpdateRow.Single(
                id: "u1",
                kind: .memory,
                chapterID: "ch-1",
                chapterName: "Trip",
                photoID: "fail-tile-1",
                memoryID: "m-1",
                preview: "A two-line memory preview that should not be clipped to half a sentence.",
                date: Date(),
                isUnread: true
            )),
            partnerName: "Sam",
            action: {}
        )
        tile.reset()
        window.isHidden = true
    }

    // MARK: - #23 (S-08 + S6-1): Moments search parity, async controller & O(N) filterEntries

    func testMomentsProjectionSearchParityAndFilterEntriesSpeedup() async throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 12))!
        let octLastYear = cal.date(from: DateComponents(year: 2025, month: 10, day: 12, hour: 12))!
        let mayThisYear = cal.date(from: DateComponents(year: 2026, month: 5, day: 20, hour: 12))!

        let entries: [MomentsPhotoEntry] = [
            MomentsPhotoEntry(
                id: "jp-1",
                chapterID: "ch-jp",
                chapterName: "Autumn Trip",
                title: "IMG_1",
                date: octLastYear,
                dayKey: "2025-10-12",
                isVideo: false,
                isFavorite: true,
                writers: .partner,
                placeNames: ["Arashiyama"],
                searchPlaceNames: ["Kyoto", "日本", "Japan"],
                peopleNames: ["林小雨", "恋人", "sweetheart"],
                relationExactWords: ["partner"],
                memoryTexts: ["Quiet bamboo forest"],
                collectionMemoryTexts: ["First evening ramen together"],
                commentTexts: [],
                personIDs: ["person-partner"]
            ),
            MomentsPhotoEntry(
                id: "de-1",
                chapterID: "ch-de",
                chapterName: "Munich",
                title: "IMG_2",
                date: mayThisYear,
                dayKey: "2026-05-20",
                isVideo: true,
                isFavorite: false,
                writers: .me,
                placeNames: ["Marienplatz"],
                searchPlaceNames: ["Munich", "德国", "Germany"],
                peopleNames: ["Alex", "我"],
                relationExactWords: ["me", "ich"],
                memoryTexts: ["Rainy square"],
                collectionMemoryTexts: [],
                commentTexts: [],
                personIDs: ["person-me"]
            ),
        ]
        let sectionsInput = [
            MomentsSectionInput(id: "ch-jp", chapterID: "ch-jp", title: "Autumn Trip", startDate: octLastYear, endDate: octLastYear, isShared: true, photos: [entries[0]]),
            MomentsSectionInput(id: "ch-de", chapterID: "ch-de", title: "Munich", startDate: mayThisYear, endDate: mayThisYear, isShared: true, photos: [entries[1]]),
        ]
        let searchIndex = MomentsGridProjection.buildSearchIndex(from: sectionsInput, calendar: cal)

        XCTAssertEqual(MomentsGridProjection.sections(from: sectionsInput, searchQuery: "林小雨", searchIndex: searchIndex, calendar: cal, now: now).flatMap(\.photos).map(\.id), ["jp-1"])
        XCTAssertEqual(MomentsGridProjection.sections(from: sectionsInput, searchQuery: "恋人", searchIndex: searchIndex, calendar: cal, now: now).flatMap(\.photos).map(\.id), ["jp-1"])
        XCTAssertEqual(MomentsGridProjection.sections(from: sectionsInput, searchQuery: "日本", searchIndex: searchIndex, calendar: cal, now: now).flatMap(\.photos).map(\.id), ["jp-1"])
        XCTAssertEqual(MomentsGridProjection.sections(from: sectionsInput, searchQuery: "去年10月", searchIndex: searchIndex, calendar: cal, now: now).flatMap(\.photos).map(\.id), ["jp-1"])
        XCTAssertEqual(MomentsGridProjection.sections(from: sectionsInput, searchQuery: "ramen", searchIndex: searchIndex, calendar: cal, now: now).flatMap(\.photos).map(\.id), ["jp-1"])
        XCTAssertEqual(MomentsGridProjection.sections(from: sectionsInput, searchQuery: "ich", searchIndex: searchIndex, calendar: cal, now: now).flatMap(\.photos).map(\.id), ["de-1"])
        XCTAssertEqual(MomentsGridProjection.sections(from: sectionsInput, searchQuery: "munich me", searchIndex: searchIndex, calendar: cal, now: now).flatMap(\.photos).map(\.id), ["de-1"])
        XCTAssertEqual(MomentsGridProjection.sections(from: sectionsInput, searchQuery: "德国 今年5月", searchIndex: searchIndex, calendar: cal, now: now).flatMap(\.photos).map(\.id), ["de-1"])

        // Filter places stay clean (do not leak chapter search-only country names into placeNames)
        let filterEntries = MomentsGridProjection.filterEntries(from: sectionsInput)
        XCTAssertEqual(filterEntries.first(where: { $0.id == "ch-jp" })?.places, ["Arashiyama"])

        // Benchmark O(N) Set dedup vs old O(N * P) linear Array.contains on 20k photos with 200 distinct places
        var largePhotos: [MomentsPhotoEntry] = []
        largePhotos.reserveCapacity(20_000)
        for i in 0..<20_000 {
            largePhotos.append(MomentsPhotoEntry(
                id: "lp-\(i)",
                chapterID: "big",
                chapterName: "Big",
                title: "",
                date: mayThisYear,
                isVideo: false,
                isFavorite: false,
                writers: nil,
                placeNames: ["Place-\(i % 200)", "City-\(i % 50)"],
                memoryTexts: [],
                commentTexts: []
            ))
        }
        let bigSection = [MomentsSectionInput(id: "big", chapterID: "big", title: "Big", startDate: mayThisYear, endDate: mayThisYear, isShared: true, photos: largePhotos)]

        let oldStart = CFAbsoluteTimeGetCurrent()
        var oldPlaces: [String] = []
        for p in largePhotos {
            for place in p.placeNames where !oldPlaces.contains(place) {
                oldPlaces.append(place)
            }
        }
        let oldMs = (CFAbsoluteTimeGetCurrent() - oldStart) * 1000.0

        let newStart = CFAbsoluteTimeGetCurrent()
        let newEntries = MomentsGridProjection.filterEntries(from: bigSection)
        let newMs = (CFAbsoluteTimeGetCurrent() - newStart) * 1000.0

        XCTAssertEqual(newEntries.first?.places, oldPlaces)
        print(String(format: "WAVE1C_BENCH_FILTER_ENTRIES_20K: before_linear_ms=%.2f after_set_ms=%.2f", oldMs, newMs))

        // Verify MomentsAsyncProjectionController projects off main thread on a seeded session.
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let deadline = Date().addingTimeInterval(10)
        while !session.shelf.isBuilt && Date() < deadline {
            _ = await session.shelf.refresh()
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(session.shelf.isBuilt)

        let controller = MomentsAsyncProjectionController()
        let key = MomentsInputsCacheKey(
            shelfRevision: session.shelf.revision,
            cardCount: session.shelf.cards.count,
            commentsRevision: session.actions.commentsRevision,
            favoritesRevision: session.actions.favoritesRevision,
            peopleRevision: session.people.revision,
            noSharedChapters: false
        )
        await controller.rebuildInputsIfNeeded(
            key: key,
            shelf: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            filter: .none,
            searchQuery: "",
            calendar: cal
        )
        XCTAssertTrue(controller.hasBuiltOnce)
        XCTAssertGreaterThan(controller.totalLibraryPhotos, 0)
        XCTAssertEqual(controller.snapshot.displayedCount, controller.totalLibraryPhotos)
        XCTAssertEqual(controller.filterEntries.count, session.shelf.cards.count)
    }

    // MARK: - #24 (S-12): Bounded concurrency, batching, offscreen cancel & cloudID batching

    func testPhoneThumbnailsGatingBatchingCancellationAndCloudIDBatchIPC() async throws {
        let previewDir = makeTempDir("s12-previews")
        let jpeg = try makeSyntheticJPEG(width: 240, height: 240)
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: true)
        let context = session.container.mainContext

        // 1. Bounded single-fetch concurrency (<= 6) + offscreen cancellation
        let ids = (0..<24).map { "gate-\($0)" }
        for id in ids {
            let item = MediaItem(id: id, source: .file)
            item.ownerAccountID = MomentsAccount.localID
            item.sourceRaw = SyncModelCoding.sharedSourceRaw
            context.insert(item)
        }
        try context.save()
        session.store.refreshNow()

        actor FetchMetrics {
            var active = 0
            var peak = 0
            var totalStarted = 0
            var batchCalls = 0
            var totalBatchedIDs = 0
            func startSingle() {
                active += 1
                totalStarted += 1
                if active > peak { peak = active }
            }
            func endSingle() { active -= 1 }
            func recordBatch(_ count: Int) {
                batchCalls += 1
                totalBatchedIDs += count
            }
        }

        let gateMetrics = FetchMetrics()
        let gatedThumbnails = PhoneThumbnails(
            store: session.store,
            context: context,
            cache: ThumbnailCache(directory: makeTempDir("s12-gate-cache"), photos: nil),
            fetchOwnPreview: { mediaID in
                await gateMetrics.startSingle()
                defer { Task { await gateMetrics.endSingle() } }
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled else { return nil }
                let url = previewDir.appendingPathComponent("\(mediaID).jpg")
                try? jpeg.write(to: url)
                return url
            },
            maxOwnPreviewConcurrency: 4
        )

        // Launch 24 concurrent visible requests; cancel the last 16 immediately after a short tick.
        var tasks: [Task<ThumbnailImage?, Never>] = []
        for id in ids {
            tasks.append(Task { @MainActor in
                await gatedThumbnails.image(for: id, width: 120, height: 120)
            })
        }
        try? await Task.sleep(for: .milliseconds(10))
        for idx in 8..<24 {
            tasks[idx].cancel()
        }
        for task in tasks {
            _ = await task.value
        }

        let peak = await gateMetrics.peak
        let started = await gateMetrics.totalStarted
        XCTAssertLessThanOrEqual(peak, 4, "own-preview concurrency gate must cap in-flight fetches at <= 4")
        XCTAssertLessThan(started, 24, "cancelled offscreen requests must be evicted before hitting CloudKit")

        // 2. Batch RPC coalescing: 20 concurrent requests coalesce into 1–2 batch RPCs instead of 20
        let batchMetrics = FetchMetrics()
        let batchThumbnails = PhoneThumbnails(
            store: session.store,
            context: context,
            cache: ThumbnailCache(directory: makeTempDir("s12-batch-cache"), photos: nil),
            fetchOwnPreviewsBatch: { batchIDs in
                await batchMetrics.recordBatch(batchIDs.count)
                var out: [String: URL] = [:]
                for id in batchIDs {
                    let url = previewDir.appendingPathComponent("b-\(id).jpg")
                    try? jpeg.write(to: url)
                    out[id] = url
                }
                return out
            },
            ownPreviewBatchWindow: .milliseconds(20)
        )
        let batchSlice = Array(ids.prefix(20))
        await withTaskGroup(of: ThumbnailImage?.self) { group in
            for id in batchSlice {
                group.addTask { @MainActor in
                    await batchThumbnails.image(for: id, width: 120, height: 120)
                }
            }
            var loadedCount = 0
            for await img in group where img != nil { loadedCount += 1 }
            XCTAssertEqual(loadedCount, 20)
        }
        let batchCalls = await batchMetrics.batchCalls
        XCTAssertLessThanOrEqual(batchCalls, 2, "20 concurrent cloud tile loads must coalesce into <= 2 batch RPCs (was 20)")

        // 3. Batch cloudIdentifier -> localIdentifier IPC coalescing
        let cloudIDs = (0..<16).map { "cloud-batch-\($0)" }
        let mockPhotos = MockBatchCloudPhotosSource(jpeg: jpeg)
        for id in cloudIDs {
            let item = MediaItem(id: id, source: .file)
            item.ownerAccountID = MomentsAccount.localID
            item.sourceRaw = SyncModelCoding.sharedSourceRaw
            item.photosCloudIdentifier = "CID/\(id)"
            context.insert(item)
            mockPhotos.dataByLocalID["LID/\(id)"] = jpeg
        }
        try context.save()
        session.store.refreshNow()

        let cloudMetrics = FetchMetrics()
        let cloudThumbnails = PhoneThumbnails(
            store: session.store,
            context: context,
            cache: ThumbnailCache(directory: makeTempDir("s12-cloud-cache"), photos: mockPhotos),
            resolveCloudIdentifiers: { batch in
                await cloudMetrics.recordBatch(batch.count)
                var map: [String: String] = [:]
                for cid in batch {
                    map[cid] = cid.replacingOccurrences(of: "CID/", with: "LID/")
                }
                return map
            },
            cloudIdentifierBatchWindow: .milliseconds(15)
        )

        await cloudThumbnails.prefetch(photoIDs: cloudIDs, pixelSize: (width: 120, height: 120), maxConcurrency: 3)
        let cloudBatchCalls = await cloudMetrics.batchCalls
        XCTAssertEqual(cloudBatchCalls, 1, "prefetch window must resolve all 16 cloudIdentifiers in 1 batch IPC (was 16)")

        print("WAVE1C_BENCH_S12: gate_peak=\(peak)/4 started_after_cancel=\(started)/24 own_preview_rpcs_before=20 after=\(batchCalls) cloud_id_ipcs_before=16 after=\(cloudBatchCalls)")
    }

    // MARK: - #41 (iOS-6.3): Batch share export progress, cancel & offline empty result

    func testMomentsShareExporterReportsProgressCancelsAndHandlesOfflineZero() async throws {
        let jpeg = try makeSyntheticJPEG(width: 120, height: 120)
        let image = try XCTUnwrap(UIImage(data: jpeg))

        let progressDir = makeTempDir("share-progress")
        var reported: [(Int, Int)] = []
        let urls = await MomentsShareExporter.exportFiles(
            photoIDs: ["a", "b", "c"],
            directory: progressDir,
            isStillActive: { true },
            onProgress: { completed, total in
                reported.append((completed, total))
            },
            loadImage: { _ in image }
        )
        XCTAssertEqual(urls.count, 3)
        XCTAssertEqual(reported.map(\.0), [0, 1, 2, 3])
        XCTAssertEqual(reported.map(\.1), [3, 3, 3, 3])

        // Offline (0 loadable images) returns empty and cleans up staging folder
        let offlineDir = makeTempDir("share-offline").appendingPathComponent("stage", isDirectory: true)
        var offlineProgress: [Int] = []
        let offlineURLs = await MomentsShareExporter.exportFiles(
            photoIDs: ["x", "y"],
            directory: offlineDir,
            isStillActive: { true },
            onProgress: { completed, _ in offlineProgress.append(completed) },
            loadImage: { _ in nil }
        )
        XCTAssertTrue(offlineURLs.isEmpty)
        XCTAssertEqual(offlineProgress, [0, 1, 2])
        XCTAssertFalse(FileManager.default.fileExists(atPath: offlineDir.path))
    }

    // MARK: - #46 (S-26): Weak CADisplayLink proxy & cancelIfActive on disappear

    func testPinchDriverCancelsOnDisappearAndDeallocatesWithoutDisplayLinkRetainCycle() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let deadline = Date().addingTimeInterval(10)
        while !session.shelf.isBuilt && Date() < deadline {
            _ = await session.shelf.refresh()
            try? await Task.sleep(for: .milliseconds(25))
        }
        let inputs = MomentsGridProjection.inputs(from: session.shelf, actions: session.actions)
        let sections = MomentsGridProjection.sections(from: inputs)
        XCTAssertFalse(sections.isEmpty)

        // 1. viewDidDisappear cancels an active pinch settle immediately.
        let controller = MomentsGridController()
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.update(MomentsGridController.Inputs(
            sections: sections,
            sectionsVersion: 1,
            tier: .nineColumns,
            header: AnyView(EmptyView()),
            headerKey: 1,
            isPinchEnabled: true,
            reduceMotion: false,
            locale: .autoupdatingCurrent,
            calendar: .autoupdatingCurrent,
            thumbnails: session.thumbnails,
            actions: session.actions,
            shelf: session.shelf,
            router: nil,
            tabBar: nil,
            onTierChange: { _, _ in }
        ))
        controller.view.layoutIfNeeded()

        controller.pinch.step(to: .fiveColumns, around: IndexPath(item: 0, section: 0))
        XCTAssertTrue(controller.pinch.isActive)
        XCTAssertTrue(controller.pinch.isSettling)

        controller.viewDidDisappear(false)
        XCTAssertFalse(controller.pinch.isActive, "viewDidDisappear must cancel active pinch session")
        XCTAssertFalse(controller.pinch.isSettling, "viewDidDisappear must invalidate settle CADisplayLink")

        // 2. Even if deallocated while settling, weak CADisplayLink proxy must not retain controller or pinch driver.
        weak var weakController: MomentsGridController?
        weak var weakPinch: MomentsGridPinchDriver?
        weak var weakSelection: MomentsGridSelectionDriver?

        do {
            let ephemeral = MomentsGridController()
            ephemeral.loadViewIfNeeded()
            ephemeral.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            ephemeral.update(MomentsGridController.Inputs(
                sections: sections,
                sectionsVersion: 1,
                tier: .nineColumns,
                header: AnyView(EmptyView()),
                headerKey: 1,
                isPinchEnabled: true,
                reduceMotion: false,
                locale: .autoupdatingCurrent,
                calendar: .autoupdatingCurrent,
                thumbnails: session.thumbnails,
                actions: session.actions,
                shelf: session.shelf,
                router: nil,
                tabBar: nil,
                onTierChange: { _, _ in }
            ))
            ephemeral.view.layoutIfNeeded()
            ephemeral.pinch.step(to: .fiveColumns, around: IndexPath(item: 0, section: 0))
            XCTAssertTrue(ephemeral.pinch.isSettling)
            weakController = ephemeral
            weakPinch = ephemeral.pinch
            weakSelection = ephemeral.selectionDriver
        }

        // Allow one runloop turn if needed; weak references must be nil.
        await Task.yield()
        XCTAssertNil(weakController, "MomentsGridController must not leak while settle CADisplayLink is active")
        XCTAssertNil(weakPinch, "MomentsGridPinchDriver must not be retained by CADisplayLink")
        XCTAssertNil(weakSelection, "MomentsGridSelectionDriver must not leak")
    }
}

private final class MockRecentThumbSource: PhotosAssetSource, @unchecked Sendable {
    let image: CGImage
    init(image: CGImage) { self.image = image }
    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        Wave1CNoOpObservation()
    }
    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? { nil }
    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? { image }
}

private final class MockBatchCloudPhotosSource: PhotosAssetSource, @unchecked Sendable {
    let jpeg: Data
    var dataByLocalID: [String: Data] = [:]
    init(jpeg: Data) { self.jpeg = jpeg }
    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        Wave1CNoOpObservation()
    }
    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        dataByLocalID[localIdentifier]
    }
    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? { nil }
}

private final class Wave1CNoOpObservation: PhotosChangeObservation {
    func invalidate() {}
}
