import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// What Moments finds out about Apple Photos when it opens: photos added or
/// deleted while it was closed, and a library restored on another Mac. All
/// data is synthetic; the Photos library is a fake source.
@MainActor
final class PhotosLaunchCatchUpTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_767_225_600)

    func testLaunchOffersPhotosAddedWhileClosedInsideTheLastScope() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [asset("synthetic-launch-old", album: "synthetic-album-a")])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .albums(["synthetic-album-a"]))
        try await wait(first) { $0.state == .finished }
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t1"))

        // Moments is closed; two photos arrive, one outside the imported album.
        source.assets += [
            asset("synthetic-launch-in-scope", album: "synthetic-album-a", offset: 60),
            asset("synthetic-launch-out-of-scope", album: "synthetic-album-b", offset: 60)
        ]
        source.token = token("t2")
        source.historyResult = PhotosHistory(
            batches: [PhotosChangeBatch(inserted: ["synthetic-launch-in-scope", "synthetic-launch-out-of-scope"])],
            token: token("t2")
        )

        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()
        XCTAssertEqual(source.historyTokens, [token("t1")])
        XCTAssertEqual(relaunched.pendingNewAssetIdentifiers, ["synthetic-launch-in-scope"])
        // Nothing waiting may be skipped next time: the token stays put.
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t1"))

        relaunched.importPendingChanges()
        try await wait(relaunched) { $0.state == .finished }
        XCTAssertTrue(relaunched.pendingNewAssetIdentifiers.isEmpty)
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t2"))
        XCTAssertEqual(relaunched.summary?.importedCount, 1)
    }

    /// A screenshot taken while Moments was closed is never imported, so it
    /// is not offered and does not hold the change token back.
    func testLaunchDoesNotOfferAScreenshotAddedWhileClosed() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [asset("synthetic-launch-photo", album: nil)])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }

        source.assets.append(PhotosAssetDescriptor(
            localIdentifier: "synthetic-launch-shot",
            creationDate: date.addingTimeInterval(60),
            mediaType: .image,
            mediaSubtypes: [.screenshot],
            pixelWidth: 1_170,
            pixelHeight: 2_532
        ))
        source.token = token("t2")
        source.historyResult = PhotosHistory(batches: [PhotosChangeBatch(inserted: ["synthetic-launch-shot"])], token: token("t2"))

        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()
        XCTAssertTrue(relaunched.pendingNewAssetIdentifiers.isEmpty)
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t2"))
    }

    func testFirstLaunchWithoutATokenOffersNothingAndSavesOne() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [asset("synthetic-baseline", album: nil)])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }
        // A version of Moments from before change tokens: none was saved.
        defaults.removeObject(forKey: Self.tokenKey)
        source.token = token("t-baseline")

        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()
        XCTAssertTrue(source.historyTokens.isEmpty)
        XCTAssertTrue(relaunched.pendingNewAssetIdentifiers.isEmpty)
        XCTAssertEqual(relaunched.missingAssetCount, 0)
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t-baseline"))
    }

    func testLaunchNeverAsksForAccess() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [asset("synthetic-never", album: nil)])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }
        let requestsAfterImport = source.authorizationRequests

        // Photos access was taken back while Moments was closed.
        source.status = .denied
        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()
        XCTAssertEqual(source.authorizationRequests, requestsAfterImport)
        XCTAssertTrue(source.historyTokens.isEmpty)
    }

    func testLaunchDoesNothingBeforeAnyImport() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [asset("synthetic-never", album: nil)])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        await controller.catchUpAtLaunch()
        XCTAssertEqual(source.authorizationRequests, 0)
        XCTAssertTrue(source.historyTokens.isEmpty)
        XCTAssertNil(defaults.data(forKey: Self.tokenKey))
    }

    func testPhotosDeletedWhileClosedAreMarkedAndTheNoticeCanBeClosed() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [
            asset("synthetic-keep", album: nil),
            asset("synthetic-gone-a", album: nil, offset: 60),
            asset("synthetic-gone-b", album: nil, offset: 120)
        ])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }
        XCTAssertFalse(first.showsMissingNotice)

        source.assets.removeAll { $0.localIdentifier.hasPrefix("synthetic-gone") }
        source.historyResult = PhotosHistory(
            batches: [PhotosChangeBatch(deleted: ["synthetic-gone-a"]), PhotosChangeBatch(deleted: ["synthetic-gone-b"])],
            token: token("t2")
        )
        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()

        XCTAssertEqual(relaunched.missingAssetCount, 2)
        XCTAssertTrue(relaunched.showsMissingNotice)
        XCTAssertTrue(source.cloudLookups.isEmpty, "two deletions are not another Mac")
        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, 3, "a photo deleted in Photos stays in the library")
        XCTAssertEqual(Set(items.filter { $0.photosAssetMissing == true }.compactMap(\.photosLocalIdentifier)), ["synthetic-gone-a", "synthetic-gone-b"])
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t2"))

        relaunched.dismissMissingNotice()
        XCTAssertFalse(relaunched.showsMissingNotice)
        // Closed stays closed after the next launch, until another photo goes.
        let again = makeController(source, defaults: defaults, container: container)
        source.historyResult = PhotosHistory(batches: [], token: token("t2"))
        await again.catchUpAtLaunch()
        XCTAssertEqual(again.missingAssetCount, 2)
        XCTAssertFalse(again.showsMissingNotice)
        XCTAssertTrue(source.cloudLookups.isEmpty, "photos already marked are not another Mac")

        source.assets.removeAll()
        source.emit(PhotosChangeEvent(deletedLocalIdentifiers: ["synthetic-keep"]))
        try await wait(again) { $0.missingAssetCount == 3 }
        XCTAssertTrue(again.showsMissingNotice)
    }

    func testALibraryRestoredOnAnotherMacIsRelinkedThroughTheCloudIdentifier() async throws {
        let defaults = try makeDefaults()
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        // The library as the old Mac imported it.
        let oldMac = LaunchPhotosSource(assets: [
            asset("old-mac/a", album: nil, cloud: "cloud-a"),
            asset("old-mac/b", album: nil, offset: 60, cloud: "cloud-b"),
            asset("old-mac/c", album: nil, offset: 120, cloud: "cloud-c")
        ])
        oldMac.token = token("old-mac")
        let onOldMac = makeController(oldMac, defaults: defaults, container: container)
        onOldMac.start(selection: .all)
        try await wait(onOldMac) { $0.state == .finished }
        XCTAssertEqual(onOldMac.summary?.importedCount, 3)

        // This Mac's Photos has a and b under new identifiers; c is not here.
        let source = LaunchPhotosSource(assets: [
            asset("new-mac/a", album: nil, cloud: "cloud-a"),
            asset("new-mac/b", album: nil, offset: 60, cloud: "cloud-b"),
            asset("new-mac/new", album: nil, offset: 180, cloud: "cloud-new")
        ])
        source.token = token("new-mac")
        source.cloudMap = ["cloud-a": "new-mac/a", "cloud-b": "new-mac/b", "cloud-new": "new-mac/new"]
        // The old Mac's token means nothing here.
        source.historyResult = nil

        let controller = makeController(source, defaults: defaults, container: container)
        await controller.catchUpAtLaunch()

        XCTAssertEqual(source.historyTokens, [token("old-mac")])
        XCTAssertEqual(source.cloudLookups, [["cloud-a", "cloud-b", "cloud-c"]])
        XCTAssertEqual(controller.relinkedCount, 2)
        let items = try Dictionary(uniqueKeysWithValues: ModelContext(container).fetch(FetchDescriptor<MediaItem>()).compactMap { item in
            item.photosCloudIdentifier.map { ($0, item) }
        })
        XCTAssertEqual(items["cloud-a"]?.photosLocalIdentifier, "new-mac/a")
        XCTAssertEqual(items["cloud-b"]?.photosLocalIdentifier, "new-mac/b")
        XCTAssertNotEqual(items["cloud-a"]?.photosAssetMissing, true)
        XCTAssertEqual(items["cloud-c"]?.photosAssetMissing, true)
        XCTAssertEqual(controller.missingAssetCount, 1)
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("new-mac"))

        // Importing everything again finds the relinked photos already there.
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        XCTAssertEqual(controller.summary?.importedCount, 1)
        XCTAssertEqual(controller.summary?.skippedCount, 2)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<MediaItem>()), 4)

        controller.dismissRelinked()
        XCTAssertEqual(controller.relinkedCount, 0)
    }

    func testAFewDeletionsDoNotStartAFullComparison() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: (0..<10).map { asset("synthetic-many-\($0)", album: nil, offset: Double($0) * 60) })
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }

        source.assets.removeAll { $0.localIdentifier == "synthetic-many-3" }
        source.historyResult = PhotosHistory(batches: [PhotosChangeBatch(deleted: ["synthetic-many-3"])], token: token("t2"))
        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()

        XCTAssertTrue(source.cloudLookups.isEmpty)
        XCTAssertEqual(relaunched.relinkedCount, 0)
        XCTAssertEqual(relaunched.missingAssetCount, 1)
    }

    func testAFailedImportStaysInTheStatusBarAndTryAgainRunsItAgain() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [asset("synthetic-retry", album: nil)])
        source.failFetch = true
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { if case .failed = $0.state { return true }; return false }
        XCTAssertTrue(controller.showsResult)
        XCTAssertTrue(PhotosImportStatusRows.hasContent(controller))

        source.failFetch = false
        controller.retry()
        try await wait(controller) { $0.state == .finished }
        XCTAssertTrue(controller.showsResult)
        XCTAssertEqual(controller.summary?.importedCount, 1)

        controller.dismissResult()
        XCTAssertFalse(controller.showsResult)
        XCTAssertFalse(PhotosImportStatusRows.hasContent(controller))
    }

    /// Photos' history expired while Moments was closed: the photos taken
    /// since Moments caught up are found by comparing, and the token stays
    /// put until they are imported. Older unknown photos (removed from
    /// Moments before it kept a list of them) and screenshots stay out.
    func testPhotosAddedWhileTheHistoryExpiredAreFoundByComparing() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [
            asset("synthetic-expired-kept", album: nil),
            asset("synthetic-expired-removed-long-ago", album: nil, offset: 60)
        ])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }
        // Removed from the library by an older Moments, which kept no list.
        let context = ModelContext(container)
        for item in try context.fetch(FetchDescriptor<MediaItem>()) where item.photosLocalIdentifier == "synthetic-expired-removed-long-ago" {
            context.delete(item)
        }
        try context.save()
        defaults.set(date.addingTimeInterval(86_400 * 2), forKey: Self.tokenDateKey)

        source.assets += [
            asset("synthetic-expired-new", album: nil, offset: 86_400 * 3),
            PhotosAssetDescriptor(
                localIdentifier: "synthetic-expired-shot",
                creationDate: date.addingTimeInterval(86_400 * 3),
                mediaType: .image,
                mediaSubtypes: [.screenshot],
                pixelWidth: 1_170,
                pixelHeight: 2_532
            )
        ]
        source.token = token("t2")
        source.historyResult = nil

        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()
        XCTAssertEqual(source.historyTokens, [token("t1")])
        XCTAssertEqual(relaunched.pendingNewAssetIdentifiers, ["synthetic-expired-new"])
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t1"))

        relaunched.importPendingChanges()
        try await wait(relaunched) { $0.state == .finished }
        XCTAssertEqual(relaunched.summary?.importedCount, 1)
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t2"))
    }

    /// A version that kept no catch-up date: the newest photo in the library
    /// stands in for it.
    func testWithoutACaughtUpDateTheNewestPhotoBoundsTheComparison() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [asset("synthetic-bound-a", album: nil), asset("synthetic-bound-b", album: nil, offset: 86_400 * 10)])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }
        defaults.removeObject(forKey: Self.tokenDateKey)

        source.assets += [
            asset("synthetic-bound-new", album: nil, offset: 86_400 * 12),
            asset("synthetic-bound-old", album: nil, offset: 86_400 * 2)
        ]
        source.historyResult = nil
        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()
        XCTAssertEqual(relaunched.pendingNewAssetIdentifiers, ["synthetic-bound-new"])
    }

    /// A photo removed from Moments for good never comes back as new, even
    /// when it was taken after Moments caught up.
    func testAPhotoRemovedForGoodIsNotOfferedAgainWhenComparing() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [
            asset("synthetic-purge-kept", album: nil),
            asset("synthetic-purge-gone", album: nil, offset: 60)
        ])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }
        let context = ModelContext(container)
        let gone = try context.fetch(FetchDescriptor<MediaItem>()).filter { $0.photosLocalIdentifier == "synthetic-purge-gone" }
        XCTAssertEqual(RecentlyDeleted.moveToTrash(gone, context: context).count, 1)
        XCTAssertEqual(RecentlyDeleted.deletePermanently(gone, context: context), 1)
        XCTAssertTrue(PhotosRemovedInMoments.identifiers().contains("synthetic-purge-gone"))
        defaults.set(date, forKey: Self.tokenDateKey)

        source.assets.append(asset("synthetic-purge-new", album: nil, offset: 120))
        source.historyResult = nil
        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()
        XCTAssertEqual(relaunched.pendingNewAssetIdentifiers, ["synthetic-purge-new"])
    }

    /// Photos' history can still list a photo as added after it was removed
    /// from Moments for good: it is not offered again.
    func testAPhotoRemovedForGoodIsNotOfferedAgainFromTheHistory() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [
            asset("synthetic-purge-history-kept", album: nil),
            asset("synthetic-purge-history-gone", album: nil, offset: 60)
        ])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }
        let context = ModelContext(container)
        let gone = try context.fetch(FetchDescriptor<MediaItem>()).filter { $0.photosLocalIdentifier == "synthetic-purge-history-gone" }
        XCTAssertEqual(RecentlyDeleted.moveToTrash(gone, context: context).count, 1)
        XCTAssertEqual(RecentlyDeleted.deletePermanently(gone, context: context), 1)

        source.assets.append(asset("synthetic-purge-history-new", album: nil, offset: 120))
        source.token = token("t2")
        source.historyResult = PhotosHistory(
            batches: [PhotosChangeBatch(inserted: ["synthetic-purge-history-gone", "synthetic-purge-history-new"])],
            token: token("t2")
        )
        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()
        XCTAssertEqual(relaunched.pendingNewAssetIdentifiers, ["synthetic-purge-history-new"])
    }

    /// Photos added while Moments was closed come in by themselves once it
    /// opens, with nothing to click, and the token moves past them.
    func testPhotosAddedWhileClosedComeInByThemselvesAfterLaunch() async throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: PhotosImportController.automaticDefaultsKey)
        let source = LaunchPhotosSource(assets: [asset("synthetic-auto-launch-old", album: nil)])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container, timing: .immediate)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }

        source.assets.append(asset("synthetic-auto-launch-new", album: nil, offset: 60))
        source.token = token("t2")
        source.historyResult = PhotosHistory(batches: [PhotosChangeBatch(inserted: ["synthetic-auto-launch-new"])], token: token("t2"))

        let relaunched = makeController(source, defaults: defaults, container: container, timing: .immediate)
        await relaunched.catchUpAtLaunch()
        try await wait(relaunched) { $0.isAutomaticImport && $0.state == .finished }
        XCTAssertEqual(relaunched.summary?.importedCount, 1)
        XCTAssertEqual(relaunched.automaticImportCount, 1)
        XCTAssertTrue(relaunched.pendingNewAssetIdentifiers.isEmpty)
        XCTAssertTrue(relaunched.showsResult)
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t2"))
        // Access was given before: nothing asks for it again.
        XCTAssertEqual(source.authorizationRequests, 0)
    }

    /// With Moments following Photos, a photo deleted while Moments was
    /// closed goes to Recently Deleted at launch, and one restored while it
    /// was closed comes back.
    func testDeletionsAndRestoresWhileClosedAreFollowedAtLaunch() async throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: PhotosImportController.automaticDefaultsKey)
        let source = LaunchPhotosSource(assets: [
            asset("synthetic-launch-follow-gone", album: nil),
            asset("synthetic-launch-follow-back", album: nil, offset: 60)
        ])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }
        // Deleted in Photos earlier, while Moments was open.
        XCTAssertEqual(try PhotosLibraryStore.followDeletions(localIdentifiers: ["synthetic-launch-follow-back"], in: container), ["synthetic-launch-follow-back"])

        source.assets = [asset("synthetic-launch-follow-back", album: nil, offset: 60)]
        source.historyResult = PhotosHistory(
            batches: [PhotosChangeBatch(inserted: ["synthetic-launch-follow-back"], deleted: ["synthetic-launch-follow-gone"])],
            token: token("t2")
        )
        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()

        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        let gone = try XCTUnwrap(items.first { (item: MediaItem) -> Bool in item.photosLocalIdentifier == "synthetic-launch-follow-gone" })
        let back = try XCTUnwrap(items.first { (item: MediaItem) -> Bool in item.photosLocalIdentifier == "synthetic-launch-follow-back" })
        XCTAssertNotNil(gone.deletedAt)
        XCTAssertNil(back.deletedAt)
        XCTAssertEqual(back.photosAssetMissing, false)
        XCTAssertTrue(relaunched.pendingNewAssetIdentifiers.isEmpty, "a restored photo is not a new one")
        XCTAssertEqual(relaunched.missingAssetCount, 0)
    }

    /// A photo only marked as no longer in Photos, restored in Photos while
    /// Moments was closed, loses the mark at launch.
    func testAMarkedPhotoRestoredWhileClosedIsNoLongerMarkedAtLaunch() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [asset("synthetic-launch-mark-back", album: nil)])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t1"), "the history is read, not the whole library")
        XCTAssertEqual(try PhotosLibraryStore.markMissing(localIdentifiers: ["synthetic-launch-mark-back"], in: container), 1)

        source.historyResult = PhotosHistory(
            batches: [PhotosChangeBatch(inserted: ["synthetic-launch-mark-back"])],
            token: token("t2")
        )
        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.catchUpAtLaunch()
        XCTAssertEqual(source.historyTokens, [token("t1")])
        XCTAssertTrue(source.cloudLookups.isEmpty)

        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        let back = try XCTUnwrap(items.first { (item: MediaItem) -> Bool in item.photosLocalIdentifier == "synthetic-launch-mark-back" })
        XCTAssertEqual(back.photosAssetMissing, false)
        XCTAssertEqual(relaunched.missingAssetCount, 0)
        XCTAssertTrue(relaunched.pendingNewAssetIdentifiers.isEmpty, "a photo found again is not a new one")
    }

    /// Edited in Photos while Moments was closed: the new time comes in at
    /// launch, an edited photo's thumbnails saved before the edit are made
    /// again, and the token waits until the edits are followed.
    func testEditsWhileClosedAreFollowedAtLaunch() async throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: PhotosImportController.automaticDefaultsKey)
        let source = LaunchPhotosSource(assets: [
            asset("synthetic-launch-edit-time", album: nil),
            asset("synthetic-launch-edit-look", album: nil, offset: 60)
        ])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container, timing: .immediate)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }

        source.assets = [
            asset("synthetic-launch-edit-time", album: nil, offset: 3 * 86_400),
            asset("synthetic-launch-edit-look", album: nil, offset: 60)
        ]
        source.adjusted = ["synthetic-launch-edit-look"]
        source.token = token("t2")
        source.historyResult = PhotosHistory(
            batches: [PhotosChangeBatch(updated: ["synthetic-launch-edit-time", "synthetic-launch-edit-look"])],
            token: token("t2")
        )
        let relaunched = makeController(source, defaults: defaults, container: container, timing: .immediate)
        var remade: [String: Date] = [:]
        relaunched.photosLooksChanged = { _, ifSavedBefore in remade = ifSavedBefore }
        var copies: [SharedPreviewLooks.Edit] = []
        relaunched.sharedCopiesEdited = { edits in
            copies = edits
            return true
        }
        await relaunched.catchUpAtLaunch()
        try await wait(relaunched) { $0.editRounds == 1 }

        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        let timed = try XCTUnwrap(items.first { (item: MediaItem) -> Bool in item.photosLocalIdentifier == "synthetic-launch-edit-time" })
        let looked = try XCTUnwrap(items.first { (item: MediaItem) -> Bool in item.photosLocalIdentifier == "synthetic-launch-edit-look" })
        XCTAssertEqual(timed.captureDate, date.addingTimeInterval(3 * 86_400))
        XCTAssertEqual(remade, [looked.id: source.modifiedAt], "only the edited one; Photos also updates assets for its own work")
        let copy = try XCTUnwrap(copies.first { $0.mediaID == looked.id })
        XCTAssertTrue(copy.hasAdjustments)
        XCTAssertFalse(copy.isNewPicture, "Photos does not say what changed")
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t2"))
        XCTAssertTrue(relaunched.pendingNewAssetIdentifiers.isEmpty)
    }

    /// Turned off: edits made while Moments was closed are left alone and
    /// the token moves on.
    func testEditsWhileClosedAreNotFollowedWhenTurnedOff() async throws {
        let defaults = try makeDefaults()
        let source = LaunchPhotosSource(assets: [asset("synthetic-launch-edit-off", album: nil)])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }

        source.assets = [asset("synthetic-launch-edit-off", album: nil, offset: 3 * 86_400)]
        source.token = token("t2")
        source.historyResult = PhotosHistory(batches: [PhotosChangeBatch(updated: ["synthetic-launch-edit-off"])], token: token("t2"))
        let relaunched = makeController(source, defaults: defaults, container: container, timing: .immediate)
        await relaunched.catchUpAtLaunch()
        XCTAssertEqual(defaults.data(forKey: Self.tokenKey), token("t2"))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(relaunched.editRounds, 0)
        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.first?.captureDate, date)
    }

    // MARK: - A large part of the library gone at once

    /// As when iCloud Photos is turned off and its photos leave the Mac:
    /// marked, not sent to Recently Deleted, however Photos cuts it up, and
    /// also when Moments starts again in between.
    func testLosingALargePartOfTheLibraryOnlyMarksThePhotos() throws {
        forgetUnusualLoss()
        let container = try libraryOfPhotos(100)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // The first steps look like tidying up.
        XCTAssertEqual(try PhotosLibraryStore.followDeletions(localIdentifiers: photoIDs(0..<30), in: container, now: now).count, 30)
        // Each call opens the store afresh, as after a restart.
        XCTAssertEqual(try PhotosLibraryStore.followDeletions(localIdentifiers: photoIDs(30..<60), in: container, now: now.addingTimeInterval(3600)), [])
        // And the small last step, after the limits were reached.
        XCTAssertEqual(try PhotosLibraryStore.followDeletions(localIdentifiers: photoIDs(60..<62), in: container, now: now.addingTimeInterval(7200)), [])

        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, 100)
        XCTAssertTrue(items.allSatisfy { (item: MediaItem) -> Bool in item.deletedAt == nil })
        XCTAssertEqual(items.filter { (item: MediaItem) -> Bool in item.photosAssetMissing == true }.count, 62)
        XCTAssertTrue(PhotosDeletedWithPhotos.identifiers().isDisjoint(with: photoIDs(0..<62)))
    }

    /// A photo deleted now and then after a loss does not keep Moments from
    /// following deletions for good.
    func testFollowingStartsAgainADayAfterTheLoss() throws {
        forgetUnusualLoss()
        let container = try libraryOfPhotos(100)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(try PhotosLibraryStore.followDeletions(localIdentifiers: photoIDs(0..<60), in: container, now: now), [])
        XCTAssertEqual(try PhotosLibraryStore.followDeletions(localIdentifiers: photoIDs(60..<61), in: container, now: now.addingTimeInterval(20 * 3600)), [])
        XCTAssertEqual(
            try PhotosLibraryStore.followDeletions(localIdentifiers: photoIDs(61..<62), in: container, now: now.addingTimeInterval(25 * 3600)),
            photoIDs(61..<62)
        )
    }

    func testTidyingUpIsStillFollowed() throws {
        forgetUnusualLoss()
        let container = try libraryOfPhotos(100)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(try PhotosLibraryStore.followDeletions(localIdentifiers: photoIDs(0..<30), in: container, now: now).count, 30)
        // Two days later: a new count.
        XCTAssertEqual(try PhotosLibraryStore.followDeletions(localIdentifiers: photoIDs(30..<60), in: container, now: now.addingTimeInterval(48 * 3600)).count, 30)
    }

    /// Turned on again, iCloud Photos can bring the photos back under new
    /// local identifiers: the photo already here takes the new one.
    func testAPhotoThatReturnsUnderANewIdentifierIsTheOneAlreadyHere() async throws {
        forgetUnusualLoss()
        let defaults = try makeDefaults()
        defaults.set(true, forKey: PhotosImportController.automaticDefaultsKey)
        let source = LaunchPhotosSource(assets: [
            asset("old-marked", album: nil, cloud: "cloud-marked"),
            asset("old-followed", album: nil, offset: 60, cloud: "cloud-followed")
        ])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }
        let context = ModelContext(container)
        let before = try context.fetch(FetchDescriptor<MediaItem>())
        let marked = try XCTUnwrap(before.first { (item: MediaItem) -> Bool in item.photosLocalIdentifier == "old-marked" })
        let markedID = marked.id
        let tripID = marked.trip?.id
        context.insert(Memory(text: "Synthetic words", authorAccountID: MomentsAccount.localID, mediaItem: marked))
        try context.save()
        _ = try PhotosLibraryStore.followDeletions(localIdentifiers: ["old-marked", "old-followed"], in: container)

        source.assets = [
            asset("new-marked", album: nil, cloud: "cloud-marked"),
            asset("new-followed", album: nil, offset: 60, cloud: "cloud-followed")
        ]
        source.historyResult = PhotosHistory(batches: [PhotosChangeBatch(inserted: ["new-marked", "new-followed"])], token: token("t2"))
        let relaunched = makeController(source, defaults: defaults, container: container, timing: .immediate)
        await relaunched.catchUpAtLaunch()
        try await wait(relaunched) { $0.isAutomaticImport && $0.state == .finished }

        let after = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(after.count, 2, "No second copy of a photo that returned")
        XCTAssertEqual(Set(after.compactMap(\.photosLocalIdentifier)), ["new-marked", "new-followed"])
        XCTAssertTrue(after.allSatisfy { (item: MediaItem) -> Bool in item.deletedAt == nil && item.photosAssetMissing != true })
        let returned = try XCTUnwrap(after.first { (item: MediaItem) -> Bool in item.id == markedID })
        XCTAssertEqual(returned.photosLocalIdentifier, "new-marked")
        XCTAssertEqual(returned.memories.map(\.text), ["Synthetic words"])
        XCTAssertEqual(returned.trip?.id, tripID)
    }

    /// Without iCloud Photos an asset has no iCloud identifier to read:
    /// following an edit then keeps the one already known.
    func testFollowingAnEditKeepsTheKnownCloudIdentifier() async throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: PhotosImportController.automaticDefaultsKey)
        let source = LaunchPhotosSource(assets: [asset("synthetic-cloud-kept", album: nil, cloud: "cloud-kept")])
        source.token = token("t1")
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container, timing: .immediate)
        first.start(selection: .all)
        try await wait(first) { $0.state == .finished }

        source.assets = [asset("synthetic-cloud-kept", album: nil, offset: 3 * 86_400)]
        source.token = token("t2")
        source.historyResult = PhotosHistory(batches: [PhotosChangeBatch(updated: ["synthetic-cloud-kept"])], token: token("t2"))
        let relaunched = makeController(source, defaults: defaults, container: container, timing: .immediate)
        await relaunched.catchUpAtLaunch()
        try await wait(relaunched) { $0.editRounds == 1 }

        let item = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<MediaItem>()).first)
        XCTAssertEqual(item.captureDate, date.addingTimeInterval(3 * 86_400))
        XCTAssertEqual(item.photosCloudIdentifier, "cloud-kept")
    }

    private func photoIDs(_ range: Range<Int>) -> [String] { range.map { "synthetic-loss-\($0)" } }

    private func libraryOfPhotos(_ count: Int) throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = ModelContext(container)
        for id in photoIDs(0..<count) {
            context.insert(MediaItem(id: id, captureDate: date, kind: .photo, source: .photos, photosLocalIdentifier: id, photosAssetMissing: false))
        }
        try context.save()
        return container
    }

    /// The decisions are shared by the test process.
    private func forgetUnusualLoss() {
        let forget: @Sendable () -> Void = {
            LibraryDecisions.shared.removeObject(forKey: PhotosUnusualLoss.key)
            LibraryDecisions.shared.removeObject(forKey: PhotosDeletedWithPhotos.key)
        }
        forget()
        addTeardownBlock(forget)
    }

    // MARK: - Helpers

    private static let tokenKey = "Moments.photosImport.changeToken"
    private static let tokenDateKey = "Moments.photosImport.changeTokenSavedAt"

    private func makeDefaults() throws -> UserDefaults {
        let name = "Moments-PhotosLaunchCatchUpTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(temporaryDefaults(name))
        // What is offered at launch is checked with the automatic import
        // turned off; the test that turns it on says so.
        defaults.set(false, forKey: PhotosImportController.automaticDefaultsKey)
        return defaults
    }

    private func makeController(
        _ source: LaunchPhotosSource,
        defaults: UserDefaults,
        container: ModelContainer,
        timing: PhotosAutoImportTiming = PhotosAutoImportTiming()
    ) -> PhotosImportController {
        let importer = PhotosImporter(source: source, geocoder: LaunchSyntheticGeocoder(), geocodeCache: ImportGeocodeCache())
        let controller = PhotosImportController(importer: importer, userDefaults: defaults, automaticTiming: timing, secondsSinceInput: { nil })
        controller.configure(container: container)
        return controller
    }

    private func asset(_ id: String, album: String?, offset: TimeInterval = 0, cloud: String? = nil) -> PhotosAssetDescriptor {
        PhotosAssetDescriptor(
            localIdentifier: id,
            cloudIdentifier: cloud,
            creationDate: date.addingTimeInterval(offset),
            mediaType: .image,
            pixelWidth: 10,
            pixelHeight: 10,
            albumIdentifiers: album.map { [$0] } ?? []
        )
    }

    private func token(_ value: String) -> Data { Data("synthetic-token-\(value)".utf8) }

    private func wait(
        _ controller: PhotosImportController,
        _ predicate: @escaping (PhotosImportController) -> Bool
    ) async throws {
        for _ in 0..<300 {
            if predicate(controller) { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for the Photos import controller")
    }
}

/// A fake Photos library with a change history and cloud identifiers.
private final class LaunchPhotosSource: PhotosAssetSource {
    var assets: [PhotosAssetDescriptor]
    var status: PhotosAuthorizationStatus
    var token: Data?
    /// What `history(since:)` returns; `nil` throws, as for a token Photos
    /// no longer knows.
    var historyResult: PhotosHistory?
    var cloudMap: [String: String] = [:]
    var failFetch = false
    private(set) var historyTokens: [Data] = []
    private(set) var cloudLookups: [[String]] = []
    private(set) var authorizationRequests = 0
    private var changeHandler: (@Sendable (PhotosChangeEvent) -> Void)?

    init(assets: [PhotosAssetDescriptor], status: PhotosAuthorizationStatus = .authorized) {
        self.assets = assets
        self.status = status
    }

    var authorizationStatus: PhotosAuthorizationStatus { status }

    func requestAuthorization() async -> PhotosAuthorizationStatus {
        authorizationRequests += 1
        return status
    }

    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        if failFetch { throw LaunchSyntheticError.failed }
        switch selection {
        case .all: return assets
        case .identifiers(let ids):
            let wanted = Set(ids)
            return assets.filter { wanted.contains($0.localIdentifier) }
        case .albums(let ids): return assets.filter { !$0.albumIdentifiers.filter(ids.contains).isEmpty }
        case .dateRange(let start, let end): return assets.filter { asset in
            guard let date = asset.creationDate else { return false }
            return date >= start && date <= end
        }
        }
    }

    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        changeHandler = handler
        return LaunchSyntheticObservation()
    }

    func emit(_ event: PhotosChangeEvent) {
        changeHandler?(event)
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        nil
    }

    func currentChangeToken() -> Data? { token }

    /// Assets edited in Photos, and when Photos last updated any asset.
    var adjusted: Set<String> = []
    let modifiedAt = Date(timeIntervalSince1970: 1_768_089_600)

    func assetFacts(for identifiers: [String]) async throws -> [PhotosAssetFacts] {
        let wanted = Set(identifiers)
        return assets.filter { (asset: PhotosAssetDescriptor) -> Bool in wanted.contains(asset.localIdentifier) }.map { (asset: PhotosAssetDescriptor) -> PhotosAssetFacts in
            PhotosAssetFacts(
                localIdentifier: asset.localIdentifier,
                creationDate: asset.creationDate,
                location: asset.location,
                modificationDate: modifiedAt,
                hasAdjustments: adjusted.contains(asset.localIdentifier)
            )
        }
    }

    func history(since token: Data) async throws -> PhotosHistory {
        historyTokens.append(token)
        guard let historyResult else { throw PhotosHistoryError.unavailable }
        return historyResult
    }

    func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String] {
        cloudLookups.append(identifiers)
        return cloudMap.filter { identifiers.contains($0.key) }
    }
}

private enum LaunchSyntheticError: Error {
    case failed
}

private final class LaunchSyntheticObservation: PhotosChangeObservation {
    func invalidate() {}
}

private struct LaunchSyntheticGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", timeZoneIdentifier: "UTC")
    }
}
