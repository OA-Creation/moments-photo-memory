import MomentsCore
import SwiftData
import SwiftUI
import XCTest
@testable import MomentsPhone

@MainActor
final class RecentMediaIndexTests: XCTestCase {
    func testSizingRecentOnColdCacheDoesNotFetchMediaInBody() throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let page = RecentPage(ritualsEnabled: false)
            .environment(session.shelf)
            .environment(session.status)
            .environment(session.actions)
            .environment(session.thumbnails)
            .environment(session.people)
            .environment(session.daily)
            .environment(PhoneRouter())
        // Size the real body without appearing or starting its lifecycle tasks.
        let host = UIHostingController(rootView: page)
        let size = host.sizeThatFits(in: CGSize(width: 390, height: 844))
        XCTAssertGreaterThan(size.height, 0)
        XCTAssertEqual(session.actions.mediaIndexFetchCount, 0)
        XCTAssertNil(session.actions.cachedRecentMediaIndex(for: session.actions.mediaIndexVersion))
    }

    func testSaveBeforeHandoffDiscardsOldRevision() async throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let actions = session.actions
        let old = actions.mediaIndexVersion
        let pending = try XCTUnwrap(actions.prepareRecentMediaIndex(for: old))
        // No suspension until the save. Even a completed fetch cannot publish
        // on the main actor until after the revision changes.
        let context = session.container.mainContext
        context.insert(MediaItem(id: "next", kind: .live, source: .photos))
        try context.save()
        let current = actions.mediaIndexVersion
        XCTAssertNotEqual(old, current)
        await pending.value
        XCTAssertNil(actions.cachedRecentMediaIndexKey)
        XCTAssertNil(actions.cachedRecentMediaIndex(for: current))
        XCTAssertNil(actions.prepareRecentMediaIndex(for: old))
        await actions.prepareRecentMediaIndex(for: current)?.value
        XCTAssertTrue(actions.cachedRecentMediaIndex(for: current)?.badgesByMediaID["next"]?.isLivePhoto == true)
        XCTAssertEqual(actions.mediaIndexFetchCount, 2)
    }

    func testConcurrentLoadsShareFetchAndMatchSynchronousLinksAndBadges() async throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let context = session.container.mainContext
        let video = MediaItem(id: "clip", kind: .video, source: .photos, duration: 42.5)
        video.photosLocalIdentifier = "local"
        video.photosCloudIdentifier = "cloud"
        let live = MediaItem(id: "motion", kind: .live, source: .photos)
        live.photosLocalIdentifier = ""
        live.photosCloudIdentifier = "cloud-live"
        let deleted = MediaItem(id: "deleted", kind: .photo, source: .photos)
        deleted.photosLocalIdentifier = "removed"
        deleted.deletedAt = Date()
        for item in [video, live, deleted] { context.insert(item) }
        try context.save()
        let reference = PhoneActions(store: session.store, context: context, notes: session.notes).recentMediaIndex()
        let actions = session.actions
        let key = actions.mediaIndexVersion
        let first = try XCTUnwrap(actions.prepareRecentMediaIndex(for: key))
        let second = try XCTUnwrap(actions.prepareRecentMediaIndex(for: key))
        await first.value
        await second.value
        let index = try XCTUnwrap(actions.cachedRecentMediaIndex(for: key))
        XCTAssertEqual(index, reference)
        XCTAssertEqual(index.mediaIDByLocalID, ["local": "clip"])
        XCTAssertEqual(index.mediaIDByCloudID, ["cloud": "clip", "cloud-live": "motion"])
        XCTAssertEqual(index.badgesByMediaID, [
            "clip": PhoneMediaBadge(kind: .video, duration: 42.5),
            "motion": PhoneMediaBadge(kind: .live, duration: nil)
        ])
        XCTAssertEqual(actions.mediaBadgesByPhotoID(), index.badgesByMediaID)
        XCTAssertNil(actions.prepareRecentMediaIndex(for: key))
        XCTAssertEqual(actions.mediaIndexFetchCount, 1)
    }
}

extension RecentMediaIndexTests {
    private func projection(
        _ session: PhoneSession, assets: [RecentSystemAsset], cache: RecentRenderCache,
        filter: String? = nil, memories: RecentDayMemoryStore? = nil, denied: Bool = false
    ) -> RecentProjection {
        RecentProjection(
            actions: session.actions, shelf: session.shelf, people: session.people,
            dayMemoryStore: memories ?? RecentDayMemoryStore(), assets: assets, isActive: true,
            authorization: denied ? .denied : .limited, selectedPersonID: filter, calendar: .current, cache: cache
        )
    }

    private func index(_ id: String? = nil) -> PhoneRecentMediaIndex {
        PhoneRecentMediaIndex(
            mediaIDByLocalID: id.map { ["local": $0] } ?? [:], mediaIDByCloudID: [:],
            badgesByMediaID: id.map { [$0: PhoneMediaBadge(kind: .video, duration: 15)] } ?? [:]
        )
    }

    /// Hold publication until the test has changed the store or left the tab.
    private func suspend(_ actions: PhoneActions, returning value: PhoneRecentMediaIndex) throws
        -> (task: Task<Void, Never>, resume: () -> Void) {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let task = try XCTUnwrap(actions.prepareRecentMediaIndex(for: actions.mediaIndexVersion) {
            for await _ in stream { break }
            return value
        })
        return (task, { continuation.finish() })
    }

    func testTapDuringSuspendedRefreshUsesDeletionAndRelinkBeforeOpening() async throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let context = session.container.mainContext
        let item = MediaItem(id: "old", kind: .live, source: .photos)
        item.photosLocalIdentifier = "local"
        context.insert(item)
        try context.save()
        let actions = session.actions
        _ = actions.recentMediaIndex()
        let asset = RecentSystemAsset(localIdentifier: "local", creationDate: .now)
        let page = projection(session, assets: [asset], cache: RecentRenderCache())
        XCTAssertTrue(page.displayedDays().livePhotoIDs.contains("local"))
        item.deletedAt = .now
        try context.save()
        for id: String? in [nil, "new"] {
            if let id {
                let replacement = MediaItem(id: id, kind: .video, source: .photos, duration: 15)
                replacement.photosLocalIdentifier = "local"
                context.insert(replacement)
                try context.save()
            }
            let pending = try suspend(actions, returning: index(id))
            let displayed = page.displayedDays().groups.first?.photos.first
            XCTAssertEqual(displayed?.libraryPhotoID, id == nil ? "old" : nil)
            var opened: RecentDayGroupsSnapshot?
            let tap = try XCTUnwrap(RecentProjection.navigate(actions: actions, projection: { page }) { opened = $0 })
            await Task.yield()
            XCTAssertNil(opened)
            pending.resume()
            await tap.value
            let days = try XCTUnwrap(opened)
            let selected = try XCTUnwrap(days.groups.first?.photos.first)
            XCTAssertEqual(selected.id, asset.id)
            XCTAssertEqual(selected.libraryPhotoID, id)
            XCTAssertTrue(days.livePhotoIDs.isEmpty)
            XCTAssertEqual(days.videoDurationsByPhotoID[asset.id], id == nil ? nil : 15)
        }
    }

    func testRefreshRegroupsChangedSelectionAndFilterWithoutShowingRevokedAssets() async throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let actions = session.actions
        let cache = RecentRenderCache()
        _ = actions.recentMediaIndex()
        let revoked = RecentSystemAsset(localIdentifier: "revoked", creationDate: .now, personIDs: ["a"])
        let kept = RecentSystemAsset(localIdentifier: "kept", creationDate: .now, personIDs: ["a"])
        let added = RecentSystemAsset(localIdentifier: "local", creationDate: .now, personIDs: ["b"])
        let initial = projection(session, assets: [revoked, kept], cache: cache)
        XCTAssertEqual(initial.displayedDays().groups.first?.photos.count, 2)
        let context = session.container.mainContext
        context.insert(MediaItem(id: "next", kind: .photo, source: .photos))
        try context.save()
        let pending = try suspend(actions, returning: index("next"))
        let assets = [kept, added]
        for person in ["a", "b"] {
            let page = projection(session, assets: assets, cache: cache, filter: person)
            XCTAssertEqual(page.displayedDays().groups.flatMap(\.photos).map(\.id), [person == "a" ? "kept" : "local"])
        }
        XCTAssertTrue(projection(session, assets: assets, cache: cache, denied: true).displayedDays().groups.isEmpty)
        let page = projection(session, assets: assets, cache: cache)
        XCTAssertEqual(Set(page.displayedDays().groups.flatMap(\.photos).map(\.id)), ["kept", "local"])
        XCTAssertNil(actions.cachedRecentMediaIndex(for: actions.mediaIndexVersion))
        pending.resume()
        await pending.task.value
        XCTAssertTrue(page.displayedDays().videoPhotoIDs.contains("local"))
    }

    func testLeavingRecentBeforeHandoffStillGraduatesAndClearsMatchedCopy() async throws {
        let saved = expectation(description: "memory reported before handoff")
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false, onLocalSave: { keys, _ in
            if keys.contains(where: { $0.type == .memory }) { saved.fulfill() }
        })
        let actions = session.actions
        XCTAssertEqual(actions.saveRecentLocalPhotoDraft("words", localIdentifier: "local", cloudIdentifier: "cloud"),
                       .savedSyncedDraft(cloudID: "cloud"))
        let item = MediaItem(id: "promoted", kind: .photo, source: .photos)
        item.photosLocalIdentifier = "local"
        let context = session.container.mainContext
        context.insert(item)
        try context.save()
        let memories = RecentDayMemoryStore()
        memories.saveLocalPhotoMemory("words", for: "local")
        let asset = RecentSystemAsset(localIdentifier: "local", cloudIdentifier: "cloud", creationDate: .now)
        let page = projection(session, assets: [asset], cache: RecentRenderCache(), memories: memories)
        let pending = try suspend(actions, returning: index("promoted"))
        let visit = Task { await page.reconcileDrafts(localToCloudID: ["local": "cloud"]) }
        await fulfillment(of: [saved], timeout: 5)
        XCTAssertEqual(item.ownMemory?.text, "words")
        XCTAssertEqual(actions.recentLocalPhotoDraft(forCloudIdentifier: "cloud"), "")
        XCTAssertEqual(memories.localPhotoMemory(for: "local"), "words")
        visit.cancel()
        pending.resume()
        await visit.value
        XCTAssertEqual(memories.localPhotoMemory(for: "local"), "")
    }

    func testSynchronousWinnerIsNotOverwritten() async throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let actions = session.actions
        let pending = try suspend(actions, returning: index("late"))
        let winner = actions.recentMediaIndex()
        pending.resume()
        await pending.task.value
        XCTAssertEqual(actions.cachedRecentMediaIndex(for: actions.mediaIndexVersion), winner)
    }

    func testOlderTaskFinishingAfterReplacementCannotOverwriteIt() async throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let actions = session.actions
        let older = try suspend(actions, returning: index("old"))
        let context = session.container.mainContext
        context.insert(MediaItem(id: "new", kind: .photo, source: .photos))
        try context.save()
        let newer = try suspend(actions, returning: index("new"))
        newer.resume()
        await newer.task.value
        older.resume()
        await older.task.value
        XCTAssertEqual(actions.cachedRecentMediaIndex(for: actions.mediaIndexVersion), index("new"))
    }
}
