import CoreGraphics
import Darwin.Mach
import Foundation
import MomentsCore
import Photos
import QuartzCore
import SwiftData
import XCTest
@testable import Moments

/// Verifies K2 (clearing `PhotoKitAssetSource`'s asset cache after every import
/// outcome) and K3 (predicate-scoped `Tag.lookup`, `Favorite.lookup`, and
/// chunked `PhotosLibraryStore` / `PhotosImporter` lookups).
@MainActor
final class ImportCacheAndPredicateLookupTests: XCTestCase {
    private var container: ModelContainer?

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    // MARK: - K2: PhotoKitAssetSource assetCache lifecycle

    func testPhotoKitAssetSourceClearAssetCacheEmptiesCachedHandles() {
        let source = PhotoKitAssetSource()
        XCTAssertEqual(source.cachedAssetCount, 0)

        let entries: [String: PHAsset] = Dictionary(
            uniqueKeysWithValues: (0..<8).map { ("synthetic-handle-\($0)", PHAsset()) }
        )
        source.storeCachedAssetsForTesting(entries)
        XCTAssertEqual(source.cachedAssetCount, 8)

        source.clearAssetCache()
        XCTAssertEqual(source.cachedAssetCount, 0)
    }

    func testPhotosImporterClearsAssetCacheAfterSuccessfulImport() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let source = CachingSyntheticPhotosSource(assets: [
            makeAsset("synthetic-k2-success-1", offset: 0),
            makeAsset("synthetic-k2-success-2", offset: 60)
        ])
        let importer = makeImporter(source: source)

        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 2)
        XCTAssertEqual(source.peakCachedCountDuringThumbnails, 2, "cache should remain populated while import hashes thumbnails")
        XCTAssertEqual(source.cachedAssetCount, 0, "cache must be empty after import succeeds")
        XCTAssertEqual(source.clearAssetCacheCalls, 1)
    }

    func testPhotosImporterClearsAssetCacheAfterAlreadyUpToDateEarlyReturn() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let source = CachingSyntheticPhotosSource(assets: [
            makeAsset("synthetic-k2-existing", offset: 0)
        ])
        let importer = makeImporter(source: source)

        _ = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(source.cachedAssetCount, 0)
        XCTAssertEqual(source.clearAssetCacheCalls, 1)

        // Second import hits the `freshAssets.isEmpty` early-return path.
        let second = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(second.importedCount, 0)
        XCTAssertEqual(second.skippedCount, 1)
        XCTAssertEqual(source.cachedAssetCount, 0)
        XCTAssertEqual(source.clearAssetCacheCalls, 2)
    }

    func testPhotosImporterClearsAssetCacheAfterFailure() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let previous = ScreenshotImportChoice.includesScreenshots()
        ScreenshotImportChoice.set(false)
        defer { ScreenshotImportChoice.set(previous) }

        // Only a skipped screenshot: `fetchAssets` caches it, then `importPhotos` throws `.noAssets`.
        let screenshot = PhotosAssetDescriptor(
            localIdentifier: "synthetic-k2-screenshot-only",
            creationDate: Date(timeIntervalSince1970: 1_700_000_000),
            mediaType: .image,
            mediaSubtypes: [.screenshot],
            pixelWidth: 1200,
            pixelHeight: 800
        )
        let source = CachingSyntheticPhotosSource(assets: [screenshot])
        let importer = makeImporter(source: source)

        do {
            _ = try await importer.importPhotos(selection: .all, container: container)
            XCTFail("Expected PhotosImportError.noAssets")
        } catch let error as PhotosImportError {
            XCTAssertEqual(error, .noAssets)
        }
        XCTAssertEqual(source.cachedAssetCount, 0, "cache must be empty after import fails")
        XCTAssertEqual(source.clearAssetCacheCalls, 1)
    }

    func testPhotosImporterClearsAssetCacheAfterCancellation() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let source = CachingSyntheticPhotosSource(assets: [
            makeAsset("synthetic-k2-cancel-1", offset: 0),
            makeAsset("synthetic-k2-cancel-2", offset: 60)
        ])
        source.delayThumbnailsNanoseconds = 500_000_000
        let importer = makeImporter(source: source)

        let task = Task {
            try await importer.importPhotos(selection: .all, container: container)
        }
        for _ in 0..<200 where !source.didStartThumbnails {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(source.didStartThumbnails)
        XCTAssertEqual(source.cachedAssetCount, 2, "cache holds fetched assets while import is running")

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(source.cachedAssetCount, 0, "cache must be empty after import is cancelled")
        XCTAssertEqual(source.clearAssetCacheCalls, 1)
    }

    // MARK: - K3: Predicate Tag.lookup & Favorite.lookup

    func testTagLookupHitsOnlyTargetRowAmongManyRows() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext

        for index in 0..<250 {
            context.insert(Tag(id: "tag-\(index)", displayName: "Topic-\(index)"))
        }
        try context.save()

        let hit = try Tag.lookup(normalizedName: "  topic-137  ", in: context)
        XCTAssertEqual(hit?.id, "tag-137")
        XCTAssertEqual(hit?.displayName, "Topic-137")
        XCTAssertNil(try Tag.lookup(normalizedName: "topic-1370", in: context))
        XCTAssertNil(try Tag.lookup(normalizedName: "topic-999", in: context))

        // Pending (unsaved) insertion must still be found by the predicate lookup.
        let pending = try Tag.lookupOrCreate(displayName: "PendingTag", in: context)
        let again = try Tag.lookup(normalizedName: " pendingtag ", in: context)
        XCTAssertTrue(pending === again)
    }

    func testFavoriteLookupHitsOnlyTargetRowAmongManyRows() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext

        for index in 0..<250 {
            let mediaID = "media-\(index)"
            context.insert(Favorite(mediaID: mediaID, accountID: MomentsAccount.localID, isFavorite: index % 2 == 0))
            context.insert(Favorite(mediaID: mediaID, accountID: "partner-account", isFavorite: index % 2 == 1))
        }
        try context.save()

        let localHit = try Favorite.lookup(mediaID: "media-142", accountID: MomentsAccount.localID, in: context)
        XCTAssertEqual(localHit?.id, Favorite.recordID(mediaID: "media-142", accountID: MomentsAccount.localID))
        XCTAssertEqual(localHit?.isFavorite, true)

        let partnerHit = try Favorite.lookup(mediaID: "media-142", accountID: "partner-account", in: context)
        XCTAssertEqual(partnerHit?.id, Favorite.recordID(mediaID: "media-142", accountID: "partner-account"))
        XCTAssertEqual(partnerHit?.isFavorite, false)

        XCTAssertNil(try Favorite.lookup(mediaID: "media-142", accountID: "other-account", in: context))
        XCTAssertNil(try Favorite.lookup(mediaID: "media-999", accountID: MomentsAccount.localID, in: context))

        // Pending (unsaved) insertion must still be found by the predicate lookup.
        let pending = Favorite(mediaID: "media-pending", accountID: MomentsAccount.localID, isFavorite: true)
        context.insert(pending)
        let pendingHit = try Favorite.lookup(mediaID: "media-pending", accountID: MomentsAccount.localID, in: context)
        XCTAssertTrue(pending === pendingHit)
    }

    // MARK: - K3: Chunked PhotosLibraryStore & PhotosImporter lookups

    func testPhotosItemsChunkedFetchHitsOnlyMatchingPhotosRowsAcrossChunks() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext

        for index in 0..<520 {
            context.insert(MediaItem(
                id: "photos-\(index)",
                source: .photos,
                photosLocalIdentifier: "local-\(index)"
            ))
        }
        // Rows that must never match: nil localIdentifier or non-photos source with colliding identifier.
        for index in 0..<20 {
            context.insert(MediaItem(id: "photos-nil-\(index)", source: .photos, photosLocalIdentifier: nil))
            context.insert(MediaItem(id: "file-collide-\(index)", source: .file, photosLocalIdentifier: "local-\(index)"))
        }
        try context.save()

        // Crosses the 400-id chunk boundary, includes a duplicate and an unknown id.
        let wanted = (0..<450).map { "local-\($0)" } + ["local-7", "local-missing"]
        let found = try ChunkedFetch.photosItemsOrThrow(
            withLocalIdentifiers: wanted,
            propertiesToFetch: [\MediaItem.id, \MediaItem.photosLocalIdentifier],
            context: context
        )
        XCTAssertEqual(found.count, 450)
        XCTAssertEqual(Set(found.map(\.id)), Set((0..<450).map { "photos-\($0)" }))
    }

    func testPhotosLibraryStoreApplyMarkMissingFollowDeletionsAndRestoresHitOnlyTargetRows() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let prefix = "synthetic-k3-\(UUID().uuidString)"
        let followedKey = "\(prefix)-del-0"
        defer { PhotosDeletedWithPhotos.remove([followedKey, "\(prefix)-del-1"]) }

        for index in 0..<520 {
            context.insert(MediaItem(
                id: "item-\(index)",
                source: .photos,
                photosLocalIdentifier: "\(prefix)-\(index)",
                photosAssetMissing: index == 3 ? true : false
            ))
        }
        // Non-photos row with a colliding id/localIdentifier, and a partner's photo.
        context.insert(MediaItem(
            id: "file-item",
            source: .file,
            photosLocalIdentifier: "\(prefix)-10",
            photosAssetMissing: false
        ))
        let partnerItem = MediaItem(
            id: "partner-item",
            source: .photos,
            photosLocalIdentifier: "\(prefix)-partner",
            photosAssetMissing: false
        )
        partnerItem.ownerAccountID = "partner-account"
        context.insert(partnerItem)
        // Photos row with a memory that should be marked missing, not trashed, on followDeletions.
        let withWords = MediaItem(
            id: "words-item",
            source: .photos,
            photosLocalIdentifier: "\(prefix)-words",
            photosAssetMissing: false
        )
        context.insert(withWords)
        context.insert(Memory(text: "Keep me", mediaItem: withWords))
        try context.save()

        // 1. PhotosLibraryStore.apply: relink item-1, mark item-2 missing, clear item-3, ignore file-item.
        let plan = PhotosLibraryReconciliation.Plan(
            relinked: ["item-1": "\(prefix)-1-relinked", "file-item": "should-not-change"],
            newlyMissing: ["item-2"],
            foundAgain: ["item-3"]
        )
        XCTAssertTrue(try PhotosLibraryStore.apply(plan, in: container))

        let afterApply = Dictionary(
            uniqueKeysWithValues: try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).map { ($0.id, $0) }
        )
        XCTAssertEqual(afterApply["item-1"]?.photosLocalIdentifier, "\(prefix)-1-relinked")
        XCTAssertEqual(afterApply["item-1"]?.photosAssetMissing, false)
        XCTAssertEqual(afterApply["item-2"]?.photosAssetMissing, true)
        XCTAssertEqual(afterApply["item-3"]?.photosAssetMissing, false)
        XCTAssertEqual(afterApply["item-4"]?.photosAssetMissing, false)
        XCTAssertEqual(afterApply["file-item"]?.photosLocalIdentifier, "\(prefix)-10")

        // 2. PhotosLibraryStore.markMissing across > chunkSize (420 targets, including already-missing item-2).
        let markTargets = (2..<422).map { "\(prefix)-\($0)" } + ["\(prefix)-unknown"]
        let newlyMarked = try PhotosLibraryStore.markMissing(localIdentifiers: markTargets, in: container)
        // item-2 was already marked missing above, so 419 newly marked.
        XCTAssertEqual(newlyMarked, 419)

        let afterMark = Dictionary(
            uniqueKeysWithValues: try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).map { ($0.id, $0) }
        )
        XCTAssertEqual(afterMark["item-10"]?.photosAssetMissing, true)
        XCTAssertEqual(afterMark["item-421"]?.photosAssetMissing, true)
        XCTAssertEqual(afterMark["item-422"]?.photosAssetMissing, false)
        XCTAssertEqual(afterMark["file-item"]?.photosAssetMissing, false)

        // 3. PhotosImporter.markMissing targets only named photos rows.
        let importer = makeImporter(source: CachingSyntheticPhotosSource(assets: []))
        let importerMarked = try importer.markMissing(localIdentifiers: ["\(prefix)-430", "\(prefix)-431"], in: container)
        XCTAssertEqual(importerMarked, 2)
        let afterImporterMark = Dictionary(
            uniqueKeysWithValues: try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).map { ($0.id, $0) }
        )
        XCTAssertEqual(afterImporterMark["item-430"]?.photosAssetMissing, true)
        XCTAssertEqual(afterImporterMark["item-431"]?.photosAssetMissing, true)
        XCTAssertEqual(afterImporterMark["item-432"]?.photosAssetMissing, false)

        // 4. PhotosLibraryStore.followDeletions + followRestores hit only target local-owner rows.
        let delItem = MediaItem(id: "del-0", source: .photos, photosLocalIdentifier: followedKey, photosAssetMissing: false)
        let stayItem = MediaItem(id: "del-stay", source: .photos, photosLocalIdentifier: "\(prefix)-del-1", photosAssetMissing: false)
        context.insert(delItem)
        context.insert(stayItem)
        try context.save()

        let trashed = try PhotosLibraryStore.followDeletions(
            localIdentifiers: [followedKey, "\(prefix)-partner", "\(prefix)-words"],
            in: container
        )
        XCTAssertEqual(trashed, [followedKey])

        let afterDelete = Dictionary(
            uniqueKeysWithValues: try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).map { ($0.id, $0) }
        )
        XCTAssertNotNil(afterDelete["del-0"]?.deletedAt)
        XCTAssertNil(afterDelete["del-stay"]?.deletedAt)
        XCTAssertNil(afterDelete["partner-item"]?.deletedAt)
        XCTAssertEqual(afterDelete["partner-item"]?.photosAssetMissing, false)
        XCTAssertNil(afterDelete["words-item"]?.deletedAt)
        XCTAssertEqual(afterDelete["words-item"]?.photosAssetMissing, true)

        let restored = try PhotosLibraryStore.followRestores(
            localIdentifiers: [followedKey, "\(prefix)-del-1"],
            in: container
        )
        XCTAssertEqual(restored, [followedKey])
        let afterRestore = Dictionary(
            uniqueKeysWithValues: try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).map { ($0.id, $0) }
        )
        XCTAssertNil(afterRestore["del-0"]?.deletedAt)
        XCTAssertEqual(afterRestore["del-0"]?.photosAssetMissing, false)
        XCTAssertNil(afterRestore["del-stay"]?.deletedAt)
    }

    /// What only this Mac knows about a photo (its Photos identifier, whether
    /// Photos still has it) is not synced, so it must not make the photo look
    /// changed later than an edit on another device. Going to Recently
    /// Deleted and coming back are synced, and do count as changes.
    func testOnlySyncedChangesFromPhotosCountAsAChangeOfThePhoto() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let before = Date(timeIntervalSince1970: 1_700_000_000)
        let later = Date(timeIntervalSince1970: 1_700_000_500)
        let prefix = "synthetic-stamp-\(UUID().uuidString)"
        defer { PhotosDeletedWithPhotos.remove(["\(prefix)-trashed"]) }

        let names: [String] = ["relinked", "missing", "found", "marked", "cleared", "imported", "rebound", "words", "trashed"]
        for name in names {
            let item = MediaItem(
                id: name,
                source: .photos,
                photosLocalIdentifier: name == "rebound" ? nil : "\(prefix)-\(name)",
                photosAssetMissing: name == "found" || name == "cleared"
            )
            item.updatedAt = before
            context.insert(item)
            if name == "words" { context.insert(Memory(text: "Keep me", mediaItem: item)) }
        }
        try context.save()

        func photo(_ id: String) throws -> MediaItem {
            let items: [MediaItem] = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
            return try XCTUnwrap(items.first { (item: MediaItem) -> Bool in item.id == id })
        }

        let plan = PhotosLibraryReconciliation.Plan(
            relinked: ["relinked": "\(prefix)-new"], newlyMissing: ["missing"], foundAgain: ["found"]
        )
        XCTAssertTrue(try PhotosLibraryStore.apply(plan, in: container))
        XCTAssertEqual(try PhotosLibraryStore.markMissing(localIdentifiers: ["\(prefix)-marked"], in: container), 1)
        XCTAssertEqual(try PhotosLibraryStore.clearMissing(localIdentifiers: ["\(prefix)-cleared"], in: container), ["\(prefix)-cleared"])
        let importer = makeImporter(source: CachingSyntheticPhotosSource(assets: []))
        XCTAssertEqual(try importer.markMissing(localIdentifiers: ["\(prefix)-imported"], in: container), 1)
        XCTAssertEqual(try PhotosLibraryStore.rebindSyncedPhotos(["rebound": "\(prefix)-rebound"], in: container), ["rebound"])
        let trashed = try PhotosLibraryStore.followDeletions(
            localIdentifiers: ["\(prefix)-words", "\(prefix)-trashed"], in: container, now: later
        )
        XCTAssertEqual(trashed, ["\(prefix)-trashed"])

        XCTAssertEqual(try photo("relinked").photosLocalIdentifier, "\(prefix)-new")
        XCTAssertEqual(try photo("rebound").photosLocalIdentifier, "\(prefix)-rebound")
        for name in ["missing", "marked", "imported", "words"] {
            XCTAssertEqual(try photo(name).photosAssetMissing, true, name)
        }
        for name in ["found", "cleared"] {
            XCTAssertEqual(try photo(name).photosAssetMissing, false, name)
        }
        for name in names where name != "trashed" {
            XCTAssertEqual(try photo(name).updatedAt, before, name)
        }
        XCTAssertEqual(try photo("trashed").updatedAt, later)

        let latest = later.addingTimeInterval(500)
        XCTAssertEqual(
            try PhotosLibraryStore.followRestores(localIdentifiers: ["\(prefix)-trashed"], in: container, now: latest),
            ["\(prefix)-trashed"]
        )
        XCTAssertNil(try photo("trashed").deletedAt)
        XCTAssertEqual(try photo("trashed").updatedAt, latest)
    }

    // MARK: - Opt-in Before vs After Benchmark (K2 & K3)

    /// Measures K2 (cached PHAsset handles & resident footprint) and K3 (old
    /// whole-table fetches vs new predicate/chunked fetches) on an on-disk
    /// synthetic store of `MOMENTS_K2K3_BENCH_COUNT` photos (e.g. 20,000).
    /// Skipped during routine CI unless `MOMENTS_K2K3_BENCH_COUNT` is set.
    func testK2K3BeforeAndAfterMeasurements() throws {
        guard let count = Int(ProcessInfo.processInfo.environment["MOMENTS_K2K3_BENCH_COUNT"] ?? ""), count > 0 else {
            throw XCTSkip("Set MOMENTS_K2K3_BENCH_COUNT to run the K2/K3 before/after benchmark")
        }
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "moments-k2k3-bench-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storeURL = folder.appending(path: "Moments.store")

        let tagCount = 500
        let favoriteCount = min(count, 5_000)
        do {
            let setupContainer = try MomentsPersistence.makeContainer(url: storeURL)
            let context = setupContainer.mainContext
            context.autosaveEnabled = false
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            for index in 0..<count {
                context.insert(MediaItem(
                    id: "bench-item-\(index)",
                    captureDate: base.addingTimeInterval(Double(index * 60)),
                    source: .photos,
                    title: "IMG_\(index).JPG",
                    photosLocalIdentifier: "bench-local-\(index)",
                    photosAssetMissing: false
                ))
                if index < favoriteCount {
                    context.insert(Favorite(
                        mediaID: "bench-item-\(index)",
                        accountID: MomentsAccount.localID,
                        isFavorite: true
                    ))
                }
                if index < tagCount {
                    context.insert(Tag(id: "bench-tag-\(index)", displayName: "BenchTag-\(index)"))
                }
                if (index + 1) % 2_000 == 0 {
                    try context.save()
                }
            }
            try context.save()
        }

        let benchContainer = try MomentsPersistence.makeContainer(url: storeURL)
        self.container = benchContainer
        var reportLines = ["K2K3-BENCH-BEGIN (photos=\(count), favorites=\(favoriteCount), tags=\(tagCount); median of 5, ms)"]

        // 1. Tag.lookup
        let targetTagName = "  benchtag-\(tagCount - 1)  "
        let normalizedTag = Tag.normalize(targetTagName)
        var oldTagRows = 0
        let oldTagMS = medianMS {
            let ctx = ModelContext(benchContainer)
            let all = (try? ctx.fetch(FetchDescriptor<Tag>())) ?? []
            oldTagRows = all.count
            _ = all.first(where: { $0.normalizedName == normalizedTag })
        }
        var newTagHitID: String?
        let newTagMS = medianMS {
            let ctx = ModelContext(benchContainer)
            newTagHitID = (try? Tag.lookup(normalizedName: targetTagName, in: ctx))?.id
        }
        XCTAssertEqual(newTagHitID, "bench-tag-\(tagCount - 1)")
        reportLines.append(String(format: "K3 Tag.lookup (1 of %d) | old: %.3f ms (%d rows) | new: %.3f ms (1 row)", tagCount, oldTagMS, oldTagRows, newTagMS))

        // 2. Favorite.lookup
        let targetFavMedia = "bench-item-\(favoriteCount - 1)"
        let targetFavID = Favorite.recordID(mediaID: targetFavMedia, accountID: MomentsAccount.localID)
        var oldFavRows = 0
        let oldFavMS = medianMS {
            let ctx = ModelContext(benchContainer)
            let all = (try? ctx.fetch(FetchDescriptor<Favorite>())) ?? []
            oldFavRows = all.count
            _ = all.first(where: { $0.id == targetFavID })
        }
        var newFavHitID: String?
        let newFavMS = medianMS {
            let ctx = ModelContext(benchContainer)
            newFavHitID = (try? Favorite.lookup(mediaID: targetFavMedia, accountID: MomentsAccount.localID, in: ctx))?.id
        }
        XCTAssertEqual(newFavHitID, targetFavID)
        reportLines.append(String(format: "K3 Favorite.lookup (1 of %d) | old: %.3f ms (%d rows) | new: %.3f ms (1 row)", favoriteCount, oldFavMS, oldFavRows, newFavMS))

        // 3. PhotosLibraryStore.apply (10 target IDs out of count)
        let applyIDs = (0..<10).map { "bench-item-\(count - 1 - $0)" }
        let applySet = Set(applyIDs)
        let photosRaw = MediaSource.photos.rawValue
        var oldApplyRows = 0
        let oldApplyMS = medianMS {
            let ctx = ModelContext(benchContainer)
            let all = (try? ctx.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.sourceRaw == photosRaw }))) ?? []
            oldApplyRows = all.count
            _ = all.filter { applySet.contains($0.id) }.count
        }
        var newApplyRows = 0
        let newApplyMS = medianMS {
            let ctx = ModelContext(benchContainer)
            let found = (try? ChunkedFetch.itemsOrThrow(
                withIDs: applyIDs,
                propertiesToFetch: [\MediaItem.id, \MediaItem.sourceRaw, \MediaItem.photosLocalIdentifier, \MediaItem.photosAssetMissing],
                context: ctx
            )) ?? []
            newApplyRows = found.count
        }
        XCTAssertEqual(newApplyRows, 10)
        reportLines.append(String(format: "K3 PhotosLibraryStore.apply (10 of %d) | old: %.3f ms (%d rows) | new: %.3f ms (%d rows)", count, oldApplyMS, oldApplyRows, newApplyMS, newApplyRows))

        // 4. PhotosImporter.markMissing (5 local IDs out of count; old fetched all MediaItem with no predicate/propertiesToFetch)
        let localTargets = (0..<5).map { "bench-local-\(count - 1 - $0)" }
        let localSet = Set(localTargets)
        var oldImporterMarkRows = 0
        let oldImporterMarkMS = medianMS {
            let ctx = ModelContext(benchContainer)
            let all = (try? ctx.fetch(FetchDescriptor<MediaItem>())) ?? []
            oldImporterMarkRows = all.count
            _ = all.filter { $0.source == .photos && $0.photosLocalIdentifier.map(localSet.contains) == true }.count
        }
        var newChunkedLocalRows = 0
        let newChunkedLocalMS = medianMS {
            let ctx = ModelContext(benchContainer)
            let found = (try? ChunkedFetch.photosItemsOrThrow(
                withLocalIdentifiers: localTargets,
                propertiesToFetch: [\MediaItem.id, \MediaItem.photosLocalIdentifier, \MediaItem.photosAssetMissing],
                context: ctx
            )) ?? []
            newChunkedLocalRows = found.count
        }
        XCTAssertEqual(newChunkedLocalRows, 5)
        reportLines.append(String(format: "K3 PhotosImporter.markMissing (5 of %d) | old: %.3f ms (%d rows) | new: %.3f ms (%d rows)", count, oldImporterMarkMS, oldImporterMarkRows, newChunkedLocalMS, newChunkedLocalRows))

        // 5. PhotosLibraryStore.markMissing / followDeletions (old fetched all photos with propertiesToFetch)
        var oldStoreMarkRows = 0
        let oldStoreMarkMS = medianMS {
            let ctx = ModelContext(benchContainer)
            var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.sourceRaw == photosRaw })
            descriptor.propertiesToFetch = [\.id, \.photosLocalIdentifier, \.photosAssetMissing]
            let all = (try? ctx.fetch(descriptor)) ?? []
            oldStoreMarkRows = all.count
            _ = all.filter { $0.photosLocalIdentifier.map(localSet.contains) == true }.count
        }
        reportLines.append(String(format: "K3 PhotosLibraryStore.markMissing/followDeletions (5 of %d) | old: %.3f ms (%d rows) | new: %.3f ms (%d rows)", count, oldStoreMarkMS, oldStoreMarkRows, newChunkedLocalMS, newChunkedLocalRows))

        // 6. PhotosLibraryStore.followRestores (old fetched all photos without propertiesToFetch)
        var oldRestoreRows = 0
        let oldRestoreMS = medianMS {
            let ctx = ModelContext(benchContainer)
            let all = (try? ctx.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.sourceRaw == photosRaw }))) ?? []
            oldRestoreRows = all.count
            _ = all.filter { $0.photosLocalIdentifier.map(localSet.contains) == true }.count
        }
        var newRestoreRows = 0
        let newRestoreMS = medianMS {
            let ctx = ModelContext(benchContainer)
            let found = (try? ChunkedFetch.photosItemsOrThrow(
                withLocalIdentifiers: localTargets,
                propertiesToFetch: [\MediaItem.id, \MediaItem.photosLocalIdentifier, \MediaItem.photosAssetMissing, \MediaItem.ownerAccountID, \MediaItem.deletedAt],
                context: ctx
            )) ?? []
            newRestoreRows = found.count
        }
        XCTAssertEqual(newRestoreRows, 5)
        reportLines.append(String(format: "K3 PhotosLibraryStore.followRestores (5 of %d) | old: %.3f ms (%d rows) | new: %.3f ms (%d rows)", count, oldRestoreMS, oldRestoreRows, newRestoreMS, newRestoreRows))

        // 7. K2: PhotoKitAssetSource assetCache resident memory & entry count (count entries)
        let photoSource = PhotoKitAssetSource()
        let beforeFootprint = Self.physFootprintBytes()
        autoreleasepool {
            var dict: [String: PHAsset] = [:]
            dict.reserveCapacity(count)
            for index in 0..<count {
                dict["bench-local-\(index)"] = PHAsset()
            }
            photoSource.storeCachedAssetsForTesting(dict)
        }
        let cachedCount = photoSource.cachedAssetCount
        let heldFootprint = Self.physFootprintBytes()
        autoreleasepool {
            photoSource.clearAssetCache()
        }
        let clearedCount = photoSource.cachedAssetCount
        let afterFootprint = Self.physFootprintBytes()
        XCTAssertEqual(cachedCount, count)
        XCTAssertEqual(clearedCount, 0)
        let heldDeltaKB = Double(Int64(heldFootprint) - Int64(beforeFootprint)) / 1_024.0
        let releasedKB = Double(Int64(heldFootprint) - Int64(afterFootprint)) / 1_024.0
        reportLines.append(String(
            format: "K2 PhotoKitAssetSource.assetCache (%d synthetic PHAsset) | held: %d entries (+%.1f KB phys_footprint) | after clearAssetCache: %d entries (released %.1f KB)",
            count, cachedCount, heldDeltaKB, clearedCount, releasedKB
        ))

        reportLines.append("K2K3-BENCH-END")
        let report = reportLines.joined(separator: "\n")
        print(report)
        let attachment = XCTAttachment(string: report)
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - Helpers

    private func makeImporter(source: any PhotosAssetSource) -> PhotosImporter {
        PhotosImporter(
            source: source,
            geocoder: SyntheticGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil)
        )
    }

    private func makeAsset(_ id: String, offset: TimeInterval) -> PhotosAssetDescriptor {
        PhotosAssetDescriptor(
            localIdentifier: id,
            creationDate: Date(timeIntervalSince1970: 1_700_000_000 + offset),
            mediaType: .image,
            pixelWidth: 1600,
            pixelHeight: 1200
        )
    }

    private func medianMS(_ work: () -> Void) -> Double {
        work()
        var samples: [Double] = []
        for _ in 0..<5 {
            let start = CACurrentMediaTime()
            work()
            samples.append((CACurrentMediaTime() - start) * 1_000)
        }
        return samples.sorted()[samples.count / 2]
    }

    private static func physFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }
}

private final class CachingSyntheticPhotosSource: PhotosAssetSource, @unchecked Sendable {
    var assets: [PhotosAssetDescriptor]
    var delayThumbnailsNanoseconds: UInt64 = 0
    private let lock = NSLock()
    private var cache: [String: PhotosAssetDescriptor] = [:]
    private var _clearAssetCacheCalls = 0
    private var _peakCachedCountDuringThumbnails = 0
    private var _didStartThumbnails = false

    init(assets: [PhotosAssetDescriptor]) {
        self.assets = assets
    }

    var cachedAssetCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }

    var clearAssetCacheCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _clearAssetCacheCalls
    }

    var peakCachedCountDuringThumbnails: Int {
        lock.lock()
        defer { lock.unlock() }
        return _peakCachedCountDuringThumbnails
    }

    var didStartThumbnails: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _didStartThumbnails
    }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }

    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }

    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        lock.lock()
        cache = Dictionary(uniqueKeysWithValues: assets.map { ($0.localIdentifier, $0) })
        lock.unlock()
        return assets
    }

    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        K2K3Observation()
    }

    func thumbnailData(
        forLocalIdentifier localIdentifier: String,
        targetSize: CGSize,
        networkAccessAllowed: Bool
    ) async throws -> Data? {
        nil
    }

    func thumbnailImage(
        forLocalIdentifier localIdentifier: String,
        targetSize: CGSize,
        networkAccessAllowed: Bool
    ) async -> CGImage? {
        lock.lock()
        _didStartThumbnails = true
        _peakCachedCountDuringThumbnails = max(_peakCachedCountDuringThumbnails, cache.count)
        lock.unlock()
        if delayThumbnailsNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayThumbnailsNanoseconds)
        }
        return nil
    }

    func clearAssetCache() {
        lock.lock()
        cache.removeAll(keepingCapacity: false)
        _clearAssetCacheCalls += 1
        lock.unlock()
    }
}

private final class K2K3Observation: PhotosChangeObservation {
    func invalidate() {}
}
