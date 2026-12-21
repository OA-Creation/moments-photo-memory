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
