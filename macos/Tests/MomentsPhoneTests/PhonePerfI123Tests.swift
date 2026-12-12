import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

/// Focused unit tests and before/after verification probes for Item 126 I1/I2/I3:
/// - I1: `MomentsGridSectionsCache` avoids recomputing `MomentsGridProjection.sections(...)`
///   across repeated SwiftUI body evaluations.
/// - I2: Unified `recentMediaIndex()` / `mediaBadgesByPhotoID()` ignores unrelated
///   memory/comment/favorite/draft saves while refreshing immediately on imported,
///   edited, or deleted `MediaItem` rows; `RecentPageDerivedCache` avoids rebuilding
///   derived inputs/feed/dayGroups on unchanged revisions.
/// - I3: Bounded concurrent `PhoneThumbnails.prefetch` (2...4), +/-2 visible-row
///   window via `MomentsGridPrefetchController`, offscreen cancellation, and
///   9-column fast-scroll warm-hit measurement on iPhone simulator.
@MainActor
final class PhonePerfI123Tests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs = []
        super.tearDown()
    }

    private func makeTempDir(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-perf-i123-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirs.append(url)
        return url
    }

    private func makeSyntheticJPEG(seed: Int, width: Int = 1200, height: Int = 900) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let img = renderer.image { ctx in
            let r = CGFloat((seed * 53) % 255) / 255.0
            let g = CGFloat((seed * 97) % 255) / 255.0
            let b = CGFloat((seed * 193) % 255) / 255.0
            UIColor(red: r, green: g, blue: b, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            UIColor.white.withAlphaComponent(0.35).setFill()
            for k in 0..<8 {
                let x = CGFloat(((seed + k * 37) * 113) % max(1, width - 80))
                let y = CGFloat(((seed + k * 61) * 79) % max(1, height - 80))
                ctx.cgContext.fillEllipse(in: CGRect(x: x, y: y, width: 80, height: 80))
            }
        }
        return try XCTUnwrap(img.jpegData(compressionQuality: 0.82))
    }

    // MARK: - I1: MomentsGridProjection Sections Cache + 10k Photo Benchmark

    func testMomentsGridSectionsCacheReusesProjectionAndMeasuresSpeedup() {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let sectionCount = 40
        let photosPerSection = 250
        var inputs: [MomentsSectionInput] = []
        inputs.reserveCapacity(sectionCount)
        for s in 0..<sectionCount {
            var photos: [MomentsPhotoEntry] = []
            photos.reserveCapacity(photosPerSection)
            for p in 0..<photosPerSection {
                let idx = s * photosPerSection + p
                photos.append(MomentsPhotoEntry(
                    id: "p-\(idx)",
                    chapterID: "ch-\(s)",
                    chapterName: "Chapter \(s)",
                    title: "Photo \(idx)",
                    date: baseDate.addingTimeInterval(Double(idx) * 60),
                    isVideo: idx % 15 == 0,
                    isFavorite: idx % 7 == 0,
                    writers: idx % 3 == 0 ? .me : nil,
                    placeNames: ["Place \(s % 10)", "City \(s % 5)"],
                    memoryTexts: idx % 3 == 0 ? ["Memory text for photo \(idx) at sunset"] : [],
                    commentTexts: idx % 9 == 0 ? ["Nice shot \(idx)"] : []
                ))
            }
            inputs.append(MomentsSectionInput(
                id: "ch-\(s)",
                chapterID: "ch-\(s)",
                title: "Chapter \(s)",
                startDate: baseDate.addingTimeInterval(Double(s * photosPerSection) * 60),
                endDate: baseDate.addingTimeInterval(Double((s + 1) * photosPerSection) * 60),
                isShared: true,
                photos: photos
            ))
        }

        let calendar = Calendar(identifier: .gregorian)
        let cache = MomentsGridSectionsCache<MomentsGridSectionsSnapshot>()
        let iterations = 60

        let unfilteredStart = CFAbsoluteTimeGetCurrent()
        var lastUnfilteredCount = 0
        for _ in 0..<iterations {
            let key = MomentsGridSectionsCacheKey(
                inputVersion: 1,
                filter: .none,
                searchQuery: "",
                calendar: calendar
            )
            let snap = cache.value(for: key) {
                let built = MomentsGridProjection.sections(
                    from: inputs,
                    filter: .none,
                    searchQuery: "",
                    calendar: calendar
                )
                return MomentsGridSectionsSnapshot(
                    sections: built,
                    displayedCount: built.reduce(0) { $0 + $1.totalCount }
                )
            }
            lastUnfilteredCount = snap.sections.count
        }
        let unfilteredCachedMs = (CFAbsoluteTimeGetCurrent() - unfilteredStart) * 1000.0

        XCTAssertEqual(lastUnfilteredCount, sectionCount)
        XCTAssertEqual(cache.computeCount, 1)
        XCTAssertEqual(cache.hitCount, iterations - 1)

        let searchStart = CFAbsoluteTimeGetCurrent()
        var lastSearchMatched = 0
        for _ in 0..<iterations {
            let key = MomentsGridSectionsCacheKey(
                inputVersion: 1,
                filter: .none,
                searchQuery: "  SUNSET ",
                calendar: calendar
            )
            let snap = cache.value(for: key) {
                let built = MomentsGridProjection.sections(
                    from: inputs,
                    filter: .none,
                    searchQuery: "  SUNSET ",
                    calendar: calendar
                )
                return MomentsGridSectionsSnapshot(
                    sections: built,
                    displayedCount: built.reduce(0) { $0 + $1.totalCount }
                )
            }
            lastSearchMatched = snap.displayedCount
        }
        let searchCachedMs = (CFAbsoluteTimeGetCurrent() - searchStart) * 1000.0

        XCTAssertEqual(lastSearchMatched, 3334)
        XCTAssertEqual(cache.computeCount, 2)
        XCTAssertEqual(cache.hitCount, (iterations - 1) * 2)

        // Verify filter change invalidates and produces exact filtered result.
        let favKey = MomentsGridSectionsCacheKey(
            inputVersion: 1,
            filter: ChapterFilter(favoritesOnly: true),
            searchQuery: "",
            calendar: calendar
        )
        let favSnap = cache.value(for: favKey) {
            let built = MomentsGridProjection.sections(
                from: inputs,
                filter: ChapterFilter(favoritesOnly: true),
                searchQuery: "",
                calendar: calendar
            )
            return MomentsGridSectionsSnapshot(
                sections: built,
                displayedCount: built.reduce(0) { $0 + $1.totalCount }
            )
        }
        XCTAssertEqual(cache.computeCount, 3)
        XCTAssertEqual(
            favSnap.sections,
            MomentsGridProjection.sections(from: inputs, filter: ChapterFilter(favoritesOnly: true), searchQuery: "", calendar: calendar)
        )

        print("MEASURED_I1_AFTER: photos=10000 iters=\(iterations) unfiltered_cached_total_ms=\(String(format: "%.2f", unfilteredCachedMs)) search_cached_total_ms=\(String(format: "%.2f", searchCachedMs)) computes=\(cache.computeCount) hits=\(cache.hitCount)")
    }

    // MARK: - I2: Unified Media Index Ignores Unrelated Saves & Refreshes On Media Changes

    func testUnifiedMediaIndexSharesSingleFetchIgnoresNonMediaSavesAndRefreshesOnImportAndDelete() async throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: true)
        let context = session.container.mainContext

        for i in 0..<200 {
            let kind: MediaKind = (i % 10 == 0) ? .video : (i % 10 == 1 ? .live : .photo)
            let item = MediaItem(
                id: "media-\(i)",
                kind: kind,
                source: .photos,
                duration: kind == .video ? Double(10 + i % 30) : nil
            )
            item.photosLocalIdentifier = "local-\(i)"
            item.photosCloudIdentifier = "cloud-\(i)"
            context.insert(item)
        }
        try context.save()
        session.store.refreshNow()

        let actions = session.actions
        XCTAssertEqual(actions.mediaIndexFetchCount, 0)

        // Calling both recentMediaIndex() and mediaBadgesByPhotoID() / duration / isLivePhoto does ONE fetch.
        let index1 = actions.recentMediaIndex()
        let badges1 = actions.mediaBadgesByPhotoID()
        XCTAssertEqual(actions.mediaIndexFetchCount, 1)
        XCTAssertEqual(index1.badgesByMediaID, badges1)
        XCTAssertEqual(actions.mediaDuration(for: "media-0"), 10)
        XCTAssertTrue(actions.isLivePhoto(for: "media-1"))
        XCTAssertFalse(actions.isLivePhoto(for: "media-2"))
        XCTAssertEqual(actions.mediaIndexFetchCount, 1)

        // Writing a new memory, 10 autosave edits, finishing, adding/deleting a comment,
        // toggling favorite, saving a day memory, saving a pre-import draft, and marking
        // activity read MUST NOT invalidate the unified media index.
        actions.updateDraft("Initial memory text", for: "media-0")
        XCTAssertTrue(actions.saveDraft(for: "media-0"))
        for edit in 1...10 {
            actions.updateDraft("Autosave draft revision \(edit)", for: "media-0")
            XCTAssertTrue(actions.saveDraft(for: "media-0"))
            _ = actions.recentMediaIndex()
            _ = actions.mediaDuration(for: "media-0")
        }
        XCTAssertTrue(actions.finishWriting(for: "media-0"))

        let memID = try XCTUnwrap(session.store.liveItem(id: "media-0")?.ownMemory?.id)
        let addedComment = try XCTUnwrap(actions.addComment("Nice memory!", to: memID))
        XCTAssertTrue(actions.deleteComment(id: addedComment.id))
        XCTAssertTrue(actions.setFavorite(true, for: "media-0"))
        XCTAssertTrue(actions.saveRecentDayMemory("Sunny afternoon", for: "2026-12-12"))
        _ = actions.saveRecentLocalPhotoDraft("Pending draft", localIdentifier: "unmatched-loc", cloudIdentifier: "unmatched-cloud")
        XCTAssertTrue(actions.markRecentActivitiesRead(["act-1"]))

        // Allow LibraryStore's own-context settle tick to run too, then verify still zero refetches!
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(30))
        _ = actions.recentMediaIndex()
        _ = actions.mediaBadgesByPhotoID()
        XCTAssertEqual(
            actions.mediaIndexFetchCount,
            1,
            "Unrelated memory/comment/favorite/day-memory/draft/read saves must not invalidate unified media index"
        )

        // 1. Importing a new video + Live Photo immediately refreshes badges and local/cloud lookups.
        let importedVideo = MediaItem(id: "imported-vid", kind: .video, source: .photos, duration: 42.5)
        importedVideo.photosLocalIdentifier = "loc-imported-vid"
        importedVideo.photosCloudIdentifier = "cloud-imported-vid"
        let importedLive = MediaItem(id: "imported-live", kind: .live, source: .photos)
        context.insert(importedVideo)
        context.insert(importedLive)
        try context.save()

        XCTAssertEqual(actions.mediaDuration(for: "imported-vid") ?? 0, 42.5, accuracy: 0.01)
        XCTAssertTrue(actions.isLivePhoto(for: "imported-live"))
        XCTAssertEqual(actions.recentMediaIndex().mediaIDByLocalID["loc-imported-vid"], "imported-vid")
        XCTAssertEqual(actions.recentMediaIndex().mediaIDByCloudID["cloud-imported-vid"], "imported-vid")
        XCTAssertEqual(actions.mediaIndexFetchCount, 2)

        // 2. Soft-deleting a photo immediately removes its badge and lookup entry.
        importedVideo.deletedAt = Date()
        try context.save()

        XCTAssertNil(actions.mediaDuration(for: "imported-vid"))
        XCTAssertNil(actions.recentMediaIndex().mediaIDByLocalID["loc-imported-vid"])
        XCTAssertEqual(actions.mediaIndexFetchCount, 3)

        // 3. Hard-deleting a photo immediately removes its badge.
        context.delete(importedLive)
        try context.save()

        XCTAssertFalse(actions.isLivePhoto(for: "imported-live"))
        XCTAssertNil(actions.mediaBadgesByPhotoID()["imported-live"])
        XCTAssertEqual(actions.mediaIndexFetchCount, 4)

        print("MEASURED_I2_AFTER: media_rows=200 non_media_writes=16 unified_media_fetches_during_writes=1 total_fetches_after_import_and_2_deletes=\(actions.mediaIndexFetchCount)")
    }

    // MARK: - I3: Bounded Concurrent Prefetch, Offscreen Cancellation & 9-Col Fast Scroll

    func testPrefetchUsesBoundedConcurrencyAndCancelsOffscreenWorkPromptly() async throws {
        let previewDir = makeTempDir("i3-concurrency-previews")
        let cacheDir = makeTempDir("i3-concurrency-cache")
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: true)
        let context = session.container.mainContext
        let jpeg = try makeSyntheticJPEG(seed: 7, width: 320, height: 240)

        let ids = (0..<12).map { "c-\($0)" }
        for id in ids {
            let item = MediaItem(id: id, source: .file)
            item.ownerAccountID = MomentsAccount.localID
            item.sourceRaw = SyncModelCoding.sharedSourceRaw
            context.insert(item)
        }
        try context.save()
        session.store.refreshNow()

        actor ConcurrencyTracker {
            var inFlight = 0
            var peak = 0
            var startedCount = 0
            func enter() {
                inFlight += 1
                startedCount += 1
                if inFlight > peak { peak = inFlight }
            }
            func leave() {
                inFlight -= 1
            }
        }
        let tracker = ConcurrencyTracker()
        let cache = ThumbnailCache(directory: cacheDir, photos: nil)
        let thumbnails = PhoneThumbnails(
            store: session.store,
            context: context,
            cache: cache,
            fetchOwnPreview: { mediaID in
                await tracker.enter()
                defer { Task { await tracker.leave() } }
                try? await Task.sleep(for: .milliseconds(35))
                guard !Task.isCancelled else { return nil }
                let url = previewDir.appendingPathComponent("\(mediaID).jpg")
                try? jpeg.write(to: url)
                return url
            }
        )

        // Bounded concurrency = 3: peak must be > 1 and <= 3.
        await thumbnails.prefetch(photoIDs: ids, pixelSize: (width: 132, height: 132), maxConcurrency: 3)
        let peak = await tracker.peak
        let started = await tracker.startedCount
        XCTAssertGreaterThan(peak, 1, "prefetch should run concurrently instead of serially")
        XCTAssertLessThanOrEqual(peak, 3, "prefetch concurrency must stay bounded at <= 3")
        XCTAssertEqual(started, ids.count)

        // Cancellation stops offscreen work promptly without launching remaining queued IDs.
        let cancelTracker = ConcurrencyTracker()
        let cancelIDs = (0..<30).map { "cancel-\($0)" }
        for id in cancelIDs {
            let item = MediaItem(id: id, source: .file)
            item.ownerAccountID = MomentsAccount.localID
            item.sourceRaw = SyncModelCoding.sharedSourceRaw
            context.insert(item)
        }
        try context.save()
        session.store.refreshNow()

        let cancelThumbnails = PhoneThumbnails(
            store: session.store,
            context: context,
            cache: ThumbnailCache(directory: makeTempDir("i3-cancel-cache"), photos: nil),
            fetchOwnPreview: { _ in
                await cancelTracker.enter()
                defer { Task { await cancelTracker.leave() } }
                try? await Task.sleep(for: .milliseconds(60))
                return nil
            }
        )

        let task = Task { @MainActor in
            await cancelThumbnails.prefetch(photoIDs: cancelIDs, pixelSize: (width: 132, height: 132), maxConcurrency: 3)
        }
        try? await Task.sleep(for: .milliseconds(25))
        task.cancel()
        await task.value
        let startedBeforeCancel = await cancelTracker.startedCount
        XCTAssertLessThan(startedBeforeCancel, cancelIDs.count, "cancelling prefetch must stop before starting remaining offscreen photos")
    }

    func testNineColumnFastScrollWithBoundedWindowPrefetchOnSimulator() async throws {
        let previewDir = makeTempDir("i3-after-previews")
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: true)
        let context = session.container.mainContext

        // Exact same 540-photo (60 rows x 9 columns) dataset as the baseline probe.
        let totalPhotos = 540
        let jpegVariants: [Data] = try (0..<12).map { try makeSyntheticJPEG(seed: $0) }
        var photoIDs: [String] = []
        photoIDs.reserveCapacity(totalPhotos)

        for i in 0..<totalPhotos {
            let id = String(format: "p-%04d", i)
            photoIDs.append(id)
            let fileURL = previewDir.appendingPathComponent("\(id).jpg")
            try jpegVariants[i % jpegVariants.count].write(to: fileURL)
            let item = MediaItem(id: id, source: .file)
            item.originalBookmarkData = try fileURL.bookmarkData()
            context.insert(item)
        }
        try context.save()
        session.store.refreshNow()

        let pixelSize = PhoneThumbnails.pixelSize(
            for: CGSize(
                width: MomentsGridZoomTier.nineColumns.thumbnailTargetSidePoints,
                height: MomentsGridZoomTier.nineColumns.thumbnailTargetSidePoints
            ),
            scale: 3
        )

        // Part A: Bounded concurrent (3) prefetch of 36 cold 9-column tiles (4 rows = +/-2 rows).
        let cacheA = ThumbnailCache(directory: makeTempDir("i3-after-cache-a"), photos: nil)
        let thumbsA = PhoneThumbnails(store: session.store, context: context, cache: cacheA)
        let window36 = Array(photoIDs[0..<36])
        let concurrentStart = CFAbsoluteTimeGetCurrent()
        await thumbsA.prefetch(photoIDs: window36, pixelSize: pixelSize, maxConcurrency: 3)
        let concurrent36Ms = (CFAbsoluteTimeGetCurrent() - concurrentStart) * 1000.0
        for id in window36 {
            XCTAssertNotNil(thumbsA.cachedImage(for: id, width: pixelSize.width, height: pixelSize.height))
        }

        // Part B: 9-column fast scroll with +/-2-row bounded prefetch controller active.
        // Viewport shows 16 rows (144 tiles). Scroll advances 2 rows (18 tiles) per step for 20 steps.
        let cacheB = ThumbnailCache(directory: makeTempDir("i3-after-cache-b"), photos: nil)
        let thumbsB = PhoneThumbnails(store: session.store, context: context, cache: cacheB)
        let section = MomentsGridSection(
            id: "ch-scroll",
            chapterID: "ch-scroll",
            title: "Scroll Benchmark",
            startDate: nil,
            endDate: nil,
            isShared: true,
            photos: photoIDs.map { id in
                MomentsPhotoEntry(
                    id: id,
                    chapterID: "ch-scroll",
                    chapterName: "Scroll Benchmark",
                    title: "",
                    date: nil,
                    isVideo: false,
                    isFavorite: false,
                    writers: nil,
                    placeNames: [],
                    memoryTexts: [],
                    commentTexts: []
                )
            }
        )
        let visibleTracker = MomentsVisiblePhotoTracker()
        let controller = MomentsGridPrefetchController()

        // Seed initial visible rows 0..<16 and warm its +/-2 row window (rows 16..17).
        for idx in 0..<(16 * 9) {
            visibleTracker.markVisible(photoIDs[idx])
        }
        controller.schedule(
            sections: [section],
            sectionsVersion: 1,
            visibleTracker: visibleTracker,
            tier: .nineColumns,
            scale: 3,
            thumbnails: thumbsB
        )
        // Wait for initial viewport's +2 row prefetch window (18 tiles) to warm before scroll starts.
        try? await Task.sleep(for: .milliseconds(250))

        var enteringTotal = 0
        var enteringWarmHits = 0
        let scrollStart = CFAbsoluteTimeGetCurrent()
        for step in 0..<20 {
            let leavingRowStart = step * 2
            let enteringRowStart = 16 + step * 2
            let startIdx = enteringRowStart * 9
            let endIdx = min(totalPhotos, startIdx + 18)
            let enteringIDs = Array(photoIDs[startIdx..<endIdx])

            for id in enteringIDs {
                enteringTotal += 1
                if thumbsB.cachedImage(for: id, width: pixelSize.width, height: pixelSize.height) != nil {
                    enteringWarmHits += 1
                }
            }

            // Update visibility window (2 rows leave top, 2 rows enter bottom) and schedule +/-2 prefetch.
            for idx in (leavingRowStart * 9)..<((leavingRowStart + 2) * 9) {
                visibleTracker.markHidden(photoIDs[idx])
            }
            for id in enteringIDs {
                visibleTracker.markVisible(id)
            }
            controller.schedule(
                sections: [section],
                sectionsVersion: 1,
                visibleTracker: visibleTracker,
                tier: .nineColumns,
                scale: 3,
                thumbnails: thumbsB
            )

            // Decode any cold entering tiles (warm hits return immediately) + simulate ~120ms scroll cadence.
            await withTaskGroup(of: Void.self) { group in
                for id in enteringIDs {
                    if thumbsB.cachedImage(for: id, width: pixelSize.width, height: pixelSize.height) == nil {
                        group.addTask { @MainActor in
                            _ = await thumbsB.image(for: id, width: pixelSize.width, height: pixelSize.height)
                        }
                    }
                }
            }
            // Give background +/-2 prefetch a realistic inter-step window (~120ms = ~16 rows/sec flick).
            try? await Task.sleep(for: .milliseconds(120))
        }
        let scrollElapsedMs = (CFAbsoluteTimeGetCurrent() - scrollStart) * 1000.0
        controller.cancel()

        XCTAssertEqual(enteringTotal, 360)
        XCTAssertGreaterThan(enteringWarmHits, 0, "+/-2 row bounded prefetch should warm entering 9-column tiles before appear")
        XCTAssertGreaterThan(controller.scheduledRunCount, 0)

        print("MEASURED_I3_AFTER: pixelSize=\(pixelSize.width)x\(pixelSize.height) concurrent3_36_ms=\(String(format: "%.2f", concurrent36Ms)) scroll_entering=\(enteringTotal) warm_hits=\(enteringWarmHits) cold_misses=\(enteringTotal - enteringWarmHits) scroll_total_ms=\(String(format: "%.2f", scrollElapsedMs)) scheduled=\(controller.scheduledRunCount) cancelled=\(controller.cancelledRunCount)")
    }
}
