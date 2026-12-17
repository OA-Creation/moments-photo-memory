import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Unit tests for S5b `PhoneDailyStore` feed projections: circles, filter chips,
/// Recent preview slicing, unread persistence, like toggles, replies, sync save
/// notifications (`onLocalSave`), and off-main preview decoding.
@MainActor
final class PhoneDailyStoreFeedTests: XCTestCase {
    private var tempFolders: [URL] = []
    private var suites: [String] = []

    override func tearDown() async throws {
        for folder in tempFolders { try? FileManager.default.removeItem(at: folder) }
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        tempFolders = []
        suites = []
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "moments.test.daily.\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeTempPreviews() throws -> SharedPreviewFiles {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "PhoneDailyStoreFeedTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        tempFolders.append(folder)
        return SharedPreviewFiles(folder: folder)
    }

    private func makePreviewJPEG() throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 240, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.7, green: 0.5, blue: 0.4, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 180))
        let image = try XCTUnwrap(ctx.makeImage())
        return try XCTUnwrap(SharedPreview.render(image, maxPixelSize: 320, stripMetadata: true)).data
    }

    func testCirclesFilterChipsUnreadAndMarkRead() throws {
        let defaults = makeIsolatedDefaults()
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            dailyDefaults: defaults,
            dailyCirclesEnabled: { true }
        )
        let context = session.container.mainContext
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_003_600)

        context.insert(DailyCircle(
            id: "circle-friends", zoneName: "moments-circle-friends", name: "Good Friends",
            kind: .group, ownerAccountID: MomentsAccount.localID, createdAt: t1, updatedAt: t1
        ))
        context.insert(DailyMoment(
            id: "dm-partner", circleID: SyncModelCoding.coupleCircleID, authorAccountID: DemoSeeder.demoPartnerAccountID,
            authorDisplayName: "Lina", captureDate: t2, createdAt: t2, updatedAt: t2,
            placeName: "Harbor", remarkText: "Warm sunset by the harbor.", aiPlaceName: "Harbor overlook"
        ))
        context.insert(DailyMoment(
            id: "dm-friend", circleID: "circle-friends", authorAccountID: "friend-ajie",
            authorDisplayName: "Ajie", captureDate: t1, createdAt: t1, updatedAt: t1,
            placeName: "Flower shop", remarkText: "Orange cat in the sun."
        ))
        try context.save()
        session.daily.refresh()

        XCTAssertEqual(session.daily.preview.unreadCount, 2)
        XCTAssertEqual(session.daily.preview.itemIDs, ["dm-partner", "dm-friend"])
        XCTAssertEqual(session.daily.previewMoments().map(\.id), ["dm-partner", "dm-friend"])
        XCTAssertEqual(session.daily.filterChips.map(\.filter), [.all, .couple, .circle(id: "circle-friends")])
        XCTAssertEqual(session.daily.filteredMoments(for: .circle(id: "circle-friends")).map(\.id), ["dm-friend"])
        XCTAssertEqual(session.daily.moment(id: "dm-partner")?.aiPlaceName, "Harbor overlook")

        // Marking one moment read drops unread from 2 to 1 and persists in defaults.
        session.daily.markMomentRead("dm-partner")
        XCTAssertEqual(session.daily.preview.unreadCount, 1)
        XCTAssertFalse(try XCTUnwrap(session.daily.moment(id: "dm-partner")).isUnread)
        XCTAssertEqual(defaults.stringArray(forKey: PhoneDailyStore.readMomentIDsKey), ["dm-partner"])

        // Marking the friend circle read updates circle.lastReadAt and clears remaining unread.
        session.daily.markFilterRead(.circle(id: "circle-friends"), now: t2)
        XCTAssertEqual(session.daily.preview.unreadCount, 0)
        XCTAssertFalse(try XCTUnwrap(session.daily.moment(id: "dm-friend")).isUnread)
        let savedCircle = try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == "circle-friends" }, in: ModelContext(session.container))
        XCTAssertEqual(savedCircle?.lastReadAt, t2)
    }

    func testToggleLikeAndAddReplyPersistAndNotifySync() throws {
        var savedKeys: [SyncRecordKey] = []
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            onLocalSave: { saved, _ in savedKeys.append(contentsOf: saved) },
            dailyDefaults: makeIsolatedDefaults(),
            dailyCirclesEnabled: { true }
        )
        let targetID = DemoSeeder.demoOwnDailyMomentID

        // Toggle like ON
        XCTAssertTrue(session.daily.toggleLike(momentID: targetID))
        let liked = try XCTUnwrap(session.daily.moment(id: targetID))
        XCTAssertTrue(liked.isLikedByMe)
        XCTAssertEqual(liked.likeCount, 1)
        XCTAssertTrue(savedKeys.contains { $0.type == .dailyReaction })

        // Toggle like OFF
        XCTAssertFalse(session.daily.toggleLike(momentID: targetID))
        let unliked = try XCTUnwrap(session.daily.moment(id: targetID))
        XCTAssertFalse(unliked.isLikedByMe)
        XCTAssertEqual(unliked.likeCount, 0)

        // Blank reply is ignored
        XCTAssertNil(session.daily.addReply(momentID: targetID, text: "   \n  "))

        // Valid reply persists, refreshes replies, and reports SyncRecordKey(.dailyReply, id)
        let created = try XCTUnwrap(session.daily.addReply(momentID: targetID, text: "  See you tonight!  ", authorDisplayName: "Me"))
        XCTAssertEqual(created.text, "See you tonight!")
        XCTAssertTrue(created.isOwn)
        XCTAssertTrue(savedKeys.contains(SyncRecordKey(.dailyReply, created.id)))

        let updated = try XCTUnwrap(session.daily.moment(id: targetID))
        XCTAssertTrue(updated.replies.contains { $0.id == created.id && $0.text == "See you tonight!" })
    }

    func testLoadPreviewImageAndFlagOffGuards() async throws {
        let previews = try makeTempPreviews()
        let jpeg = try makePreviewJPEG()
        let id = DemoSeeder.demoOwnDailyMomentID
        _ = try previews.write(jpeg, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: id))

        var enabled = true
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            dailyPreviews: previews,
            dailyDefaults: makeIsolatedDefaults(),
            dailyCirclesEnabled: { enabled }
        )

        let decoded = await session.daily.loadPreviewImage(for: id, maxPixelSize: 200)
        XCTAssertNotNil(decoded)

        enabled = false
        let blockedImage = await session.daily.loadPreviewImage(for: id, maxPixelSize: 200)
        XCTAssertNil(blockedImage)
        XCTAssertFalse(session.daily.toggleLike(momentID: id))
        XCTAssertNil(session.daily.addReply(momentID: id, text: "Blocked"))
        XCTAssertTrue(session.daily.preview.isEmpty)
        XCTAssertTrue(session.daily.filterChips.isEmpty)
    }

    func testDailyNotificationDeepLinkRoutesDirectlyToRecentDailyFeed() throws {
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            dailyDefaults: makeIsolatedDefaults(),
            dailyCirclesEnabled: { true }
        )
        let router = PhoneRouter()
        router.tab = .chapters
        router.isShowingSettings = true

        let link = try XCTUnwrap(PageLink(notification: [PageLink.notificationDailyMomentKey: "dm-deep-1"]))
        XCTAssertTrue(router.open(link, in: session.shelf))
        XCTAssertEqual(router.tab, .recent)
        XCTAssertEqual(router.recentPath, [.dailyFeed(momentID: "dm-deep-1")])
        XCTAssertFalse(router.isShowingSettings)
        XCTAssertNil(router.pending)
    }
}
