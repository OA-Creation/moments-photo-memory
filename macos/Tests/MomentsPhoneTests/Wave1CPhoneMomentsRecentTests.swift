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

    func testLiveRecentPhotosProviderRemovesMemoryWarningObserverFromInjectedCenterOnDeinit() async throws {
        let jpeg = try makeSyntheticJPEG(width: 80, height: 80)
        let cgImage = try XCTUnwrap(UIImage(data: jpeg)?.cgImage)
        let mockSource = MockRecentThumbSource(image: cgImage)
        let spyCenter = SpyNotificationCenter()
        weak var weakProvider: LiveRecentPhotosProvider?

        do {
            let provider = LiveRecentPhotosProvider(source: mockSource, notificationCenter: spyCenter)
            weakProvider = provider
            XCTAssertEqual(spyCenter.addedObservers.count, 1)
            XCTAssertTrue(spyCenter.removedObservers.isEmpty)

            let size = CGSize(width: 80, height: 80)
            _ = await provider.thumbnail(forLocalIdentifier: "loc-deinit", pixelSize: size)
            XCTAssertNotNil(provider.cachedThumbnail(forLocalIdentifier: "loc-deinit", pixelSize: size))
            spyCenter.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            await Task.yield()
            XCTAssertNil(provider.cachedThumbnail(forLocalIdentifier: "loc-deinit", pixelSize: size))
        }

        XCTAssertNil(weakProvider, "LiveRecentPhotosProvider must deallocate cleanly")
        XCTAssertEqual(
            spyCenter.removedObservers,
            spyCenter.addedObservers,
            "deinit must remove memoryWarningObserver from the injected notificationCenter"
        )
    }

    // MARK: - #12 (iOS-6.1 / P-08): calm breathing + failed retry state & 44pt hit target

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
        let previewDir = makeTempDir("tile-fail-preview")
        let jpeg = try makeSyntheticJPEG(width: 240, height: 240)

        actor RetryFetchGate {
            var shouldSucceed = false
            var attempts = 0
            func nextResult(previewDir: URL, jpeg: Data) -> URL? {
                attempts += 1
                guard shouldSucceed else { return nil }
                let url = previewDir.appendingPathComponent("fail-tile-1-retry.jpg")
                try? jpeg.write(to: url)
                return url
            }
            func allowSuccess() { shouldSucceed = true }
            func attemptCount() -> Int { attempts }
        }
        let gate = RetryFetchGate()

        let thumbnails = PhoneThumbnails(
            store: store,
            context: context,
            cache: cache,
            fetchOwnPreview: { _ in
                try? await Task.sleep(for: .milliseconds(20))
                return await gate.nextResult(previewDir: previewDir, jpeg: jpeg)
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
        XCTAssertFalse(tile.isShowingFailedState)

        // Wait until all tile retry attempts fail and the tile transitions to failed state.
        let failDeadline = Date().addingTimeInterval(10)
        while !tile.isShowingFailedState && Date() < failDeadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(tile.isShowingFailedState, "tile must show failed state after image load fails")
        XCTAssertNil(tile.breathingAnimation, "breathing animation must stop once tile enters failed state")
        tile.layoutIfNeeded()

        // Locate the Retry button and verify its 44×44 pt expanded hitTest target.
        func findRetryButton(in view: UIView) -> UIButton? {
            if let button = view as? UIButton, button.accessibilityIdentifier == "phone.tile.retry" {
                return button
            }
            for child in view.subviews {
                if let found = findRetryButton(in: child) { return found }
            }
            return nil
        }
        let retryButton = try XCTUnwrap(findRetryButton(in: tile), "failed 3-column tile must render retry button")
        XCTAssertFalse(retryButton.isHidden)
        let buttonRectInTile = retryButton.convert(retryButton.bounds, to: tile)
        XCTAssertGreaterThan(buttonRectInTile.width, 0)
        XCTAssertGreaterThan(buttonRectInTile.height, 0)

        let centerPoint = CGPoint(x: buttonRectInTile.midX, y: buttonRectInTile.midY)
        XCTAssertTrue(tile.hitTest(centerPoint, with: nil) === retryButton)

        // Expanded invisible 44×44 pt (`PhoneMetrics.control`) hit region around the compact pill.
        let halfTarget: CGFloat = (PhoneMetrics.control / 2) - 1
        let expandedPoints: [CGPoint] = [
            CGPoint(x: centerPoint.x, y: centerPoint.y - halfTarget),
            CGPoint(x: centerPoint.x, y: centerPoint.y + halfTarget),
            CGPoint(x: centerPoint.x - halfTarget, y: centerPoint.y),
            CGPoint(x: centerPoint.x + halfTarget, y: centerPoint.y),
        ]
        for pt in expandedPoints {
            XCTAssertTrue(
                tile.hitTest(pt, with: nil) === retryButton,
                "point \(pt) inside 44×44 pt hit target around \(buttonRectInTile) must hit retryButton"
            )
        }
        // Taps far away on the tile must pass through so opening the photo still works.
        XCTAssertNil(tile.hitTest(CGPoint(x: 2, y: 2), with: nil))

        // Tapping Retry clears failed state and reloads the photo once preview becomes available.
        let attemptsBeforeRetry = await gate.attemptCount()
        await gate.allowSuccess()
        retryButton.sendActions(for: .touchUpInside)
        XCTAssertFalse(tile.isShowingFailedState, "tapping Retry must exit failed state immediately")

        let reloadDeadline = Date().addingTimeInterval(3)
        while tile.shownImage == nil && Date() < reloadDeadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(tile.shownImage, "tapping Retry must reload and display the photo")
        XCTAssertFalse(tile.isShowingFailedState)
        let attemptsAfterRetry = await gate.attemptCount()
        XCTAssertGreaterThan(attemptsAfterRetry, attemptsBeforeRetry)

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
        XCTAssertLessThan(
            newMs,
            oldMs,
            "O(N) Set dedup in filterEntries must beat O(N * P) linear Array.contains (old=\(oldMs)ms, new=\(newMs)ms)"
        )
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
        let baseKey = MomentsInputsCacheKey(
            shelfRevision: session.shelf.revision,
            collectionMemoriesRevision: session.shelf.collectionMemoriesRevision,
            cardCount: session.shelf.cards.count,
            commentsRevision: session.actions.commentsRevision,
            favoritesRevision: session.actions.favoritesRevision,
            recentDayDraftVersion: session.actions.recentDayDraftVersion,
            mediaIndexVersion: session.actions.mediaIndexVersion,
            peopleRevision: session.people.revision,
            noSharedChapters: false,
            calendarKey: MomentsGridCalendarKey(cal)
        )
        await controller.rebuildInputsIfNeeded(
            key: baseKey,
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

        // Same key hits cache without rebuilding.
        let versionAfterFirstBuild = controller.inputsVersion
        await controller.rebuildInputsIfNeeded(
            key: baseKey,
            shelf: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            filter: .none,
            searchQuery: "",
            calendar: cal
        )
        XCTAssertEqual(controller.inputsVersion, versionAfterFirstBuild, "identical MomentsInputsCacheKey must stay cached")

        // B3: changing ANY ONE of collectionMemoriesRevision, recentDayDraftVersion,
        // mediaIndexVersion, or calendarKey must invalidate the cache and rebuild.
        let bumpedCollectionMemoriesKey = MomentsInputsCacheKey(
            shelfRevision: baseKey.shelfRevision,
            collectionMemoriesRevision: baseKey.collectionMemoriesRevision + 1,
            cardCount: baseKey.cardCount,
            commentsRevision: baseKey.commentsRevision,
            favoritesRevision: baseKey.favoritesRevision,
            recentDayDraftVersion: baseKey.recentDayDraftVersion,
            mediaIndexVersion: baseKey.mediaIndexVersion,
            peopleRevision: baseKey.peopleRevision,
            noSharedChapters: baseKey.noSharedChapters,
            calendarKey: baseKey.calendarKey
        )
        XCTAssertNotEqual(bumpedCollectionMemoriesKey, baseKey)
        await controller.rebuildInputsIfNeeded(
            key: bumpedCollectionMemoriesKey,
            shelf: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            filter: .none,
            searchQuery: "",
            calendar: cal
        )
        XCTAssertEqual(controller.inputsVersion, versionAfterFirstBuild + 1, "collectionMemoriesRevision change must invalidate cache")

        let bumpedDayDraftVersion = RecentActionsDayDraftVersion(
            writtenTextRevision: baseKey.recentDayDraftVersion.writtenTextRevision,
            chapterSourcesRevision: baseKey.recentDayDraftVersion.chapterSourcesRevision,
            recentSyncRevision: baseKey.recentDayDraftVersion.recentSyncRevision + 1,
            saveGeneration: baseKey.recentDayDraftVersion.saveGeneration
        )
        let bumpedDayDraftKey = MomentsInputsCacheKey(
            shelfRevision: baseKey.shelfRevision,
            collectionMemoriesRevision: bumpedCollectionMemoriesKey.collectionMemoriesRevision,
            cardCount: baseKey.cardCount,
            commentsRevision: baseKey.commentsRevision,
            favoritesRevision: baseKey.favoritesRevision,
            recentDayDraftVersion: bumpedDayDraftVersion,
            mediaIndexVersion: baseKey.mediaIndexVersion,
            peopleRevision: baseKey.peopleRevision,
            noSharedChapters: baseKey.noSharedChapters,
            calendarKey: baseKey.calendarKey
        )
        XCTAssertNotEqual(bumpedDayDraftKey, bumpedCollectionMemoriesKey)
        await controller.rebuildInputsIfNeeded(
            key: bumpedDayDraftKey,
            shelf: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            filter: .none,
            searchQuery: "",
            calendar: cal
        )
        XCTAssertEqual(controller.inputsVersion, versionAfterFirstBuild + 2, "recentDayDraftVersion change must invalidate cache")

        let bumpedMediaIndexVersion = RecentMediaIndexVersion(
            serial: baseKey.mediaIndexVersion.serial,
            photoPlaceRevision: baseKey.mediaIndexVersion.photoPlaceRevision,
            liveItemsGeneration: baseKey.mediaIndexVersion.liveItemsGeneration,
            mediaSaveGeneration: baseKey.mediaIndexVersion.mediaSaveGeneration + 1
        )
        let bumpedMediaIndexKey = MomentsInputsCacheKey(
            shelfRevision: baseKey.shelfRevision,
            collectionMemoriesRevision: bumpedDayDraftKey.collectionMemoriesRevision,
            cardCount: baseKey.cardCount,
            commentsRevision: baseKey.commentsRevision,
            favoritesRevision: baseKey.favoritesRevision,
            recentDayDraftVersion: bumpedDayDraftKey.recentDayDraftVersion,
            mediaIndexVersion: bumpedMediaIndexVersion,
            peopleRevision: baseKey.peopleRevision,
            noSharedChapters: baseKey.noSharedChapters,
            calendarKey: baseKey.calendarKey
        )
        XCTAssertNotEqual(bumpedMediaIndexKey, bumpedDayDraftKey)
        await controller.rebuildInputsIfNeeded(
            key: bumpedMediaIndexKey,
            shelf: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            filter: .none,
            searchQuery: "",
            calendar: cal
        )
        XCTAssertEqual(controller.inputsVersion, versionAfterFirstBuild + 3, "mediaIndexVersion change must invalidate cache")

        var tokyoCalendar = Calendar(identifier: .gregorian)
        tokyoCalendar.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        let bumpedCalendarKey = MomentsInputsCacheKey(
            shelfRevision: baseKey.shelfRevision,
            collectionMemoriesRevision: bumpedMediaIndexKey.collectionMemoriesRevision,
            cardCount: baseKey.cardCount,
            commentsRevision: baseKey.commentsRevision,
            favoritesRevision: baseKey.favoritesRevision,
            recentDayDraftVersion: bumpedMediaIndexKey.recentDayDraftVersion,
            mediaIndexVersion: bumpedMediaIndexKey.mediaIndexVersion,
            peopleRevision: baseKey.peopleRevision,
            noSharedChapters: baseKey.noSharedChapters,
            calendarKey: MomentsGridCalendarKey(tokyoCalendar)
        )
        XCTAssertNotEqual(bumpedCalendarKey, bumpedMediaIndexKey)
        await controller.rebuildInputsIfNeeded(
            key: bumpedCalendarKey,
            shelf: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            filter: .none,
            searchQuery: "",
            calendar: tokyoCalendar
        )
        XCTAssertEqual(controller.inputsVersion, versionAfterFirstBuild + 4, "calendarKey change must invalidate cache")
    }

    func testSearchDebounceResyncsOnAppearAfterDisappearCancelsPendingDebounce() async throws {
        let controller = MomentsAsyncProjectionController()
        XCTAssertEqual(controller.debouncedSearchText, "")

        // User types a query and navigates away inside the debounce window:
        // onDisappear cancels the pending debounce task before it fires.
        controller.updateSearchText("Kyoto", delay: .milliseconds(80))
        XCTAssertEqual(controller.debouncedSearchText, "", "debounced query should wait during the debounce window")

        controller.cancelPendingSearchDebounce()
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(controller.debouncedSearchText, "", "cancelled debounce task must not fire after onDisappear")

        // Returning to MomentsPage triggers onAppear: since searchText ("Kyoto") differs
        // from debouncedSearchText (""), syncSearchTextOnAppear reconciles immediately.
        controller.syncSearchTextOnAppear("Kyoto")
        XCTAssertEqual(controller.debouncedSearchText, "Kyoto", "onAppear must immediately resync mismatched searchText")

        // Whitespace-only text normalizes to empty on appear, and normal debouncing keeps working afterwards.
        controller.syncSearchTextOnAppear("   ")
        XCTAssertEqual(controller.debouncedSearchText, "")

        controller.updateSearchText("Berlin", delay: .milliseconds(25))
        let deadline = Date().addingTimeInterval(2)
        while controller.debouncedSearchText != "Berlin" && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.debouncedSearchText, "Berlin")
    }

    // MARK: - #24 (S-12): Bounded concurrency, batching, offscreen cancel & cloudID batching

    func testPhoneThumbnailsGatingBatchingCancellationAndCloudIDBatchIPC() async throws {
        let previewDir = makeTempDir("s12-previews")
        let jpeg = try makeSyntheticJPEG(width: 240, height: 240)
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: true)
        let context = session.container.mainContext

        // 1. Bounded single-fetch concurrency (<= 4) + offscreen cancellation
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
                try? await Task.sleep(for: .milliseconds(30))
                // Finish counting before the scheduler can start a replacement.
                guard !Task.isCancelled else {
                    await gateMetrics.endSingle()
                    return nil
                }
                let url = previewDir.appendingPathComponent("\(mediaID).jpg")
                try? jpeg.write(to: url)
                await gateMetrics.endSingle()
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

    func testOwnPreviewBatchCancelOneKeepsRemaining23AndCancelsOnlyWhenAllCancelled() async throws {
        actor BatchControl {
            var batches: [[String]] = []
            var cancelledBatches = 0
            private var startedContinuation: CheckedContinuation<Void, Never>?
            private var releaseContinuation: CheckedContinuation<Void, Never>?
            private var isReleased = false

            func resetForNextBatch() {
                startedContinuation = nil
                releaseContinuation = nil
                isReleased = false
            }

            func recordStart(_ ids: [String]) {
                batches.append(ids)
                startedContinuation?.resume()
                startedContinuation = nil
            }

            func waitForBatchStart(expectedCount: Int) async {
                if batches.count >= expectedCount { return }
                await withCheckedContinuation { continuation in
                    startedContinuation = continuation
                }
            }

            func waitUntilReleased() async {
                if isReleased { return }
                await withCheckedContinuation { continuation in
                    releaseContinuation = continuation
                }
            }

            func release() {
                isReleased = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }

            func recordCancelled() {
                cancelledBatches += 1
            }
        }

        // Part A: 24 photos share one batchTask; cancelling 1 photo must only drop
        // that waiter and keep the remaining 23 (plus a re-requested waiter for photo 0)
        // completing in the same batch without cancelling batchTask.
        let control = BatchControl()
        let scheduler = PhoneOwnPreviewFetchScheduler(
            singleFetcher: nil,
            batchFetcher: { ids in
                await control.recordStart(ids)
                await control.waitUntilReleased()
                if Task.isCancelled {
                    await control.recordCancelled()
                    return [:]
                }
                var out: [String: URL] = [:]
                for id in ids {
                    out[id] = URL(fileURLWithPath: "/tmp/\(id).jpg")
                }
                return out
            },
            maxConcurrency: 3,
            maxBatchSize: 24,
            batchWindow: .milliseconds(50)
        )

        let ids = (0..<24).map { "batch24-\($0)" }
        let tasks: [Task<URL?, Never>] = ids.map { id in
            Task { await scheduler.fetch(mediaID: id, priority: .visible) }
        }

        await control.waitForBatchStart(expectedCount: 1)
        let firstBatch = await control.batches
        XCTAssertEqual(firstBatch.count, 1)
        XCTAssertEqual(firstBatch[0].count, 24)

        // Cancel only the first photo in the 24-photo batch.
        tasks[0].cancel()
        let cancelledResult = await tasks[0].value
        XCTAssertNil(cancelledResult, "cancelled single waiter must resolve promptly to nil")

        // Re-requesting the same photo while the batch is still running re-attaches
        // to the live batch without starting a second RPC.
        let reRequestedTask = Task { await scheduler.fetch(mediaID: ids[0], priority: .visible) }
        await Task.yield()

        await control.release()

        var succeeded = 0
        for idx in 1..<24 {
            let url = await tasks[idx].value
            XCTAssertEqual(url?.lastPathComponent, "\(ids[idx]).jpg", "remaining photo \(idx) must not be cancelled")
            if url != nil { succeeded += 1 }
        }
        XCTAssertEqual(succeeded, 23)
        let reRequestedURL = await reRequestedTask.value
        XCTAssertEqual(reRequestedURL?.lastPathComponent, "\(ids[0]).jpg")
        let cancelledAfterSingle = await control.cancelledBatches
        let totalBatchesAfterPartA = await control.batches.count
        XCTAssertEqual(cancelledAfterSingle, 0, "cancelling 1 of 24 waiters must not cancel the shared batchTask")
        XCTAssertEqual(totalBatchesAfterPartA, 1, "re-attaching during an active batch must not issue a second RPC")

        // Part B: cancelling ALL 24 waiters in a batch must cancel the shared batchTask.
        let cancelAllControl = BatchControl()
        let cancelAllScheduler = PhoneOwnPreviewFetchScheduler(
            singleFetcher: nil,
            batchFetcher: { ids in
                await cancelAllControl.recordStart(ids)
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    await cancelAllControl.recordCancelled()
                    return [:]
                }
                return [:]
            },
            maxConcurrency: 3,
            maxBatchSize: 24,
            batchWindow: .milliseconds(50)
        )

        let cancelAllTasks: [Task<URL?, Never>] = (0..<24).map { idx in
            Task { await cancelAllScheduler.fetch(mediaID: "allcancel-\(idx)", priority: .visible) }
        }
        await cancelAllControl.waitForBatchStart(expectedCount: 1)
        for task in cancelAllTasks {
            task.cancel()
        }
        for task in cancelAllTasks {
            let result = await task.value
            XCTAssertNil(result)
        }
        let deadline = Date().addingTimeInterval(2)
        while await cancelAllControl.cancelledBatches == 0 && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let cancelledAllCount = await cancelAllControl.cancelledBatches
        XCTAssertEqual(cancelledAllCount, 1, "cancelling every waiter in a batch must cancel the shared batchTask")
    }

    func testBatchTimersCancelAndFireMutuallyExclusiveRace() async throws {
        actor Recorder {
            var batches: [[String]] = []
            func record(_ ids: [String]) { batches.append(ids) }
            func count() -> Int { batches.count }
            func snapshot() -> [[String]] { batches }
        }

        // 1. PhoneOwnPreviewFetchScheduler: immediate maxBatchSize flush cancels timer T1;
        //    even if T1 wakes up from sleep and calls flushBatchTimer(generation: staleGen)
        //    after T2 has started for the next batch, T1 must be rejected so the next batch
        //    still coalesces cleanly under T2.
        let previewRecorder = Recorder()
        let scheduler = PhoneOwnPreviewFetchScheduler(
            singleFetcher: nil,
            batchFetcher: { ids in
                await previewRecorder.record(ids)
                var out: [String: URL] = [:]
                for id in ids { out[id] = URL(fileURLWithPath: "/tmp/\(id).jpg") }
                return out
            },
            maxConcurrency: 3,
            maxBatchSize: 4,
            batchWindow: .milliseconds(160)
        )

        let a0 = Task { await scheduler.fetch(mediaID: "a0") }
        let a1 = Task { await scheduler.fetch(mediaID: "a1") }
        let waitDeadline1 = Date().addingTimeInterval(2)
        while await scheduler.currentBatchTimerGeneration == 0 && Date() < waitDeadline1 {
            try? await Task.sleep(for: .milliseconds(2))
        }
        let stalePreviewGen = await scheduler.currentBatchTimerGeneration
        XCTAssertGreaterThan(stalePreviewGen, 0)

        // Reaching maxBatchSize cancels T1 and flushes batch 1 immediately.
        let a2 = Task { await scheduler.fetch(mediaID: "a2") }
        let a3 = Task { await scheduler.fetch(mediaID: "a3") }
        let waitDeadline2 = Date().addingTimeInterval(2)
        while await previewRecorder.count() < 1 && Date() < waitDeadline2 {
            try? await Task.sleep(for: .milliseconds(2))
        }

        // Start batch 2 (starts timer T2), then simulate T1 arriving late from a
        // cancel-vs-fire race before b1/b2 arrive inside T2's window.
        let b0 = Task { await scheduler.fetch(mediaID: "b0") }
        let waitDeadline3 = Date().addingTimeInterval(2)
        while await scheduler.currentBatchTimerGeneration <= stalePreviewGen + 1 && Date() < waitDeadline3 {
            try? await Task.sleep(for: .milliseconds(2))
        }
        await scheduler.flushBatchTimer(generation: stalePreviewGen)
        try? await Task.sleep(for: .milliseconds(25))
        let countBeforeB1 = await previewRecorder.count()
        XCTAssertEqual(countBeforeB1, 1, "stale cancelled timer must not flush batch 2 prematurely or clobber T2")

        let b1 = Task { await scheduler.fetch(mediaID: "b1") }
        let b2 = Task { await scheduler.fetch(mediaID: "b2") }

        for task in [a0, a1, a2, a3, b0, b1, b2] {
            let url = await task.value
            XCTAssertNotNil(url)
        }
        let previewBatches = await previewRecorder.snapshot()
        XCTAssertEqual(previewBatches.count, 2, "batch 2 items must coalesce into 1 batch despite T1 cancel/fire race")
        XCTAssertEqual(Set(previewBatches[0]), Set(["a0", "a1", "a2", "a3"]))
        XCTAssertEqual(Set(previewBatches[1]), Set(["b0", "b1", "b2"]))

        // 2. PhoneCloudIdentifierBatcher: same cancel-vs-fire mutual exclusion when
        //    reaching chunkSize cancels timer T1 before T2 starts for the next batch.
        let cloudRecorder = Recorder()
        let batcher = PhoneCloudIdentifierBatcher(
            batchResolver: { ids in
                await cloudRecorder.record(ids)
                var out: [String: String] = [:]
                for id in ids { out[id] = "LID/\(id)" }
                return out
            },
            coalesceWindow: .milliseconds(160),
            chunkSize: 4
        )

        let c0 = Task { await batcher.resolve("c0") }
        let c1 = Task { await batcher.resolve("c1") }
        let waitDeadline4 = Date().addingTimeInterval(2)
        while await batcher.currentFlushGeneration == 0 && Date() < waitDeadline4 {
            try? await Task.sleep(for: .milliseconds(2))
        }
        let staleCloudGen = await batcher.currentFlushGeneration
        XCTAssertGreaterThan(staleCloudGen, 0)

        let c2 = Task { await batcher.resolve("c2") }
        let c3 = Task { await batcher.resolve("c3") }
        let waitDeadline5 = Date().addingTimeInterval(2)
        while await cloudRecorder.count() < 1 && Date() < waitDeadline5 {
            try? await Task.sleep(for: .milliseconds(2))
        }

        let d0 = Task { await batcher.resolve("d0") }
        let waitDeadline6 = Date().addingTimeInterval(2)
        while await batcher.currentFlushGeneration <= staleCloudGen + 1 && Date() < waitDeadline6 {
            try? await Task.sleep(for: .milliseconds(2))
        }
        await batcher.timerFired(generation: staleCloudGen)
        try? await Task.sleep(for: .milliseconds(25))
        let cloudCountBeforeD1 = await cloudRecorder.count()
        XCTAssertEqual(cloudCountBeforeD1, 1, "stale cancelled cloud batch timer must not flush batch 2 prematurely")

        let d1 = Task { await batcher.resolve("d1") }
        let d2 = Task { await batcher.resolve("d2") }

        for (task, id) in [(c0, "c0"), (c1, "c1"), (c2, "c2"), (c3, "c3"), (d0, "d0"), (d1, "d1"), (d2, "d2")] {
            let resolved = await task.value
            XCTAssertEqual(resolved, "LID/\(id)")
        }
        let cloudBatches = await cloudRecorder.snapshot()
        XCTAssertEqual(cloudBatches.count, 2, "cloud batch 2 items must coalesce into 1 IPC despite T1 cancel/fire race")
        XCTAssertEqual(Set(cloudBatches[0]), Set(["c0", "c1", "c2", "c3"]))
        XCTAssertEqual(Set(cloudBatches[1]), Set(["d0", "d1", "d2"]))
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

        // Mid-export cancellation (`isStillActive` turns false after the first photo)
        // must stop progress, return empty URLs (nothing shared), and remove staging folder.
        let cancelDir = makeTempDir("share-cancel").appendingPathComponent("stage", isDirectory: true)
        var isActive = true
        var cancelProgress: [Int] = []
        var loadedIDs: [String] = []
        let cancelledURLs = await MomentsShareExporter.exportFiles(
            photoIDs: ["p1", "p2", "p3", "p4", "p5"],
            directory: cancelDir,
            isStillActive: { isActive },
            onProgress: { completed, _ in cancelProgress.append(completed) },
            loadImage: { id in
                loadedIDs.append(id)
                if id == "p2" {
                    isActive = false
                }
                return image
            }
        )
        XCTAssertTrue(cancelledURLs.isEmpty, "mid-export cancellation must not return partial share files")
        XCTAssertEqual(cancelProgress, [0, 1], "progress must stop immediately once cancelled")
        XCTAssertEqual(loadedIDs, ["p1", "p2"], "export must stop loading remaining photos after cancellation")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: cancelDir.path),
            "mid-export cancellation must clean up the temporary staging folder"
        )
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

private final class SpyNotificationCenter: NotificationCenter, @unchecked Sendable {
    var addedObservers: [ObjectIdentifier] = []
    var removedObservers: [ObjectIdentifier] = []

    override func addObserver(
        forName name: NSNotification.Name?,
        object obj: Any?,
        queue: OperationQueue?,
        using block: @escaping @Sendable (Notification) -> Void
    ) -> any NSObjectProtocol {
        let token = super.addObserver(forName: name, object: obj, queue: queue, using: block)
        addedObservers.append(ObjectIdentifier(token as AnyObject))
        return token
    }

    override func removeObserver(_ observer: Any, name aName: NSNotification.Name?, object anObject: Any?) {
        removedObservers.append(ObjectIdentifier(observer as AnyObject))
        super.removeObserver(observer, name: aName, object: anObject)
    }
}
