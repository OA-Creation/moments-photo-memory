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

    override func tearDown() async throws {
        for folder in tempFolders { try? FileManager.default.removeItem(at: folder) }
        tempFolders = []
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "moments.test.daily.\(UUID().uuidString)"
        return temporaryDefaults(suite)!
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

    /// A reply that was not sent waits for the next time; sent or emptied, it does not.
    func testAnUnsentReplyWaitsUntilItIsSent() throws {
        let store = try XCTUnwrap(temporaryDefaults("moments.test.replydraft.\(UUID().uuidString)"))
        let first = "synthetic-moment-1"
        let second = "synthetic-moment-2"
        DailyReplyDraftKeeper(store: store, momentID: first).keep("Synthetic half a rep")
        XCTAssertEqual(DailyReplyDraftKeeper.words(for: first, in: store), "Synthetic half a rep")
        XCTAssertEqual(DailyReplyDraftKeeper.words(for: second, in: store), "", "Each moment keeps its own words")

        // The field still reports the sent words while it closes.
        let sending = DailyReplyDraftKeeper(store: store, momentID: first)
        sending.finish(sent: "Synthetic reply")
        sending.keep("Synthetic reply")
        XCTAssertNil(store.object(forKey: DailyReplyDraftKeeper.key(momentID: first)))
        // The next reply in the same field is kept again, even the same words.
        sending.changed(to: "")
        sending.changed(to: "Synthetic reply")
        sending.keep("Synthetic reply")
        XCTAssertEqual(DailyReplyDraftKeeper.words(for: first, in: store), "Synthetic reply")
        sending.keep(" ")
        XCTAssertNil(store.object(forKey: DailyReplyDraftKeeper.key(momentID: first)), "A reply emptied by hand leaves nothing behind")

        // Two windows: one that changed nothing leaves the other's words alone.
        let untouched = DailyReplyDraftKeeper(store: store, momentID: second)
        DailyReplyDraftKeeper(store: store, momentID: second).keep("Synthetic words")
        untouched.keep("")
        untouched.finish(sent: "Synthetic short reply")
        XCTAssertEqual(DailyReplyDraftKeeper.words(for: second, in: store), "Synthetic words", "Sending in one window keeps the other's words")
    }

    /// "Only you can see this" is said only when every own post, also a
    /// withdrawn one and one whose circle was left, is traced to its photo.
    func testAPostThatCannotBeTracedLeavesTheSentPhotosUnknown() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let defaults = makeIsolatedDefaults()
        func sent() -> Set<String>? { DailySentPhotos(defaults: defaults).photoIDs(in: ModelContext(container)) }
        func post(_ id: String, from source: String?, own: Bool = true, deletedAt: Date? = nil) -> DailyMoment {
            DailyMoment(
                id: id, circleID: "circle-a", authorAccountID: own ? MomentsAccount.localID : "someone-else",
                photosLocalIdentifier: source, deletedAt: deletedAt
            )
        }
        context.insert(MediaItem(id: "library-photo"))
        context.insert(MediaItem(id: "from-recent", photosLocalIdentifier: "asset-1"))
        context.insert(MediaItem(id: "kept-copy", photosLocalIdentifier: "asset-2", dailySourceJSON: "{}"))
        context.insert(post("theirs", from: nil, own: false))
        try context.save()
        XCTAssertEqual(sent(), [], "someone else's post says nothing about this person's photos")

        context.insert(post("p1", from: "library-photo"))
        let withdrawn = post("p2", from: "asset-1", deletedAt: Date(timeIntervalSince1970: 1_700_000_000))
        context.insert(withdrawn)
        try context.save()
        XCTAssertEqual(sent(), ["library-photo", "from-recent"])

        context.delete(withdrawn)
        try context.save()
        XCTAssertEqual(sent(), ["library-photo", "from-recent"], "leaving a circle does not take the copy back")

        let copyOnly = post("p3", from: "asset-2")
        context.insert(copyOnly)
        try context.save()
        XCTAssertNil(sent(), "the copy made from a post does not say which photo was sent")
        defaults.removeObject(forKey: DailySentPhotos.seenPostsKey)
        context.delete(copyOnly)
        try context.save()
        XCTAssertEqual(sent(), ["library-photo"])

        let elsewhere = post("p4", from: nil)
        context.insert(elsewhere)
        try context.save()
        XCTAssertNil(sent(), "sent from another device")
        context.delete(elsewhere)
        try context.save()
        XCTAssertNil(sent(), "still not known once its row is gone")
    }

    /// A post that a circle brings while the photo is open takes the earlier
    /// answer back at once, before anything reads the posts again.
    func testAPostThatArrivesMakesTheEarlierAnswerUnknown() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let library = LibraryStore()
        library.start(context: container.mainContext)
        let daily = PhoneDailyStore(container: container, shelf: ChapterShelf(store: library), defaults: makeIsolatedDefaults())
        daily.dailyMomentRevision = { library.dailyMomentRevision }
        daily.refresh()
        XCTAssertEqual(daily.sentPhotoIDs, [])

        let engineContext = ModelContext(container)
        engineContext.insert(DailyMoment(id: "p1", circleID: "circle-a", authorAccountID: MomentsAccount.localID))
        try engineContext.save()
        XCTAssertNil(daily.sentPhotoIDs, "read before the post came")
        daily.refresh()
        XCTAssertNil(daily.sentPhotoIDs, "it cannot be traced")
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

        // Marking the friend circle read updates in-memory circles and SwiftData without refresh().
        session.daily.markFilterRead(.circle(id: "circle-friends"), now: t2)
        XCTAssertEqual(session.daily.preview.unreadCount, 0)
        XCTAssertFalse(try XCTUnwrap(session.daily.moment(id: "dm-friend")).isUnread)
        XCTAssertEqual(session.daily.circles.first(where: { $0.id == "circle-friends" })?.lastReadAt, t2)
        let savedCircle = try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == "circle-friends" }, in: ModelContext(session.container))
        XCTAssertEqual(savedCircle?.lastReadAt, t2)

        // Calling markFilterRead with an earlier timestamp never regresses lastReadAt backwards.
        session.daily.markFilterRead(.circle(id: "circle-friends"), now: t1)
        XCTAssertEqual(session.daily.circles.first(where: { $0.id == "circle-friends" })?.lastReadAt, t2)
        let afterEarlier = try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == "circle-friends" }, in: ModelContext(session.container))
        XCTAssertEqual(afterEarlier?.lastReadAt, t2)
    }

    func testRefreshAndPreviewMomentsDeduplicateDuplicateIDRows() throws {
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            dailyDefaults: makeIsolatedDefaults(),
            dailyCirclesEnabled: { true }
        )
        let context = session.container.mainContext
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_003_600)
        let t3 = Date(timeIntervalSince1970: 1_700_007_200)

        // Duplicate circle rows with same id; keep newest metadata and max lastReadAt.
        context.insert(DailyCircle(
            id: "circle-dup", zoneName: "moments-circle-dup", name: "Old Circle",
            kind: .group, ownerAccountID: MomentsAccount.localID, createdAt: t1, updatedAt: t1, lastReadAt: t2
        ))
        context.insert(DailyCircle(
            id: "circle-dup", zoneName: "moments-circle-dup", name: "Fresh Circle",
            kind: .group, ownerAccountID: MomentsAccount.localID, createdAt: t1, updatedAt: t3, lastReadAt: t1
        ))

        // Duplicate DailyMoment rows with same id (older and newer updatedAt).
        context.insert(DailyMoment(
            id: "dm-dup", circleID: "circle-dup", authorAccountID: "friend-ajie",
            authorDisplayName: "Ajie", captureDate: t3, createdAt: t3, updatedAt: t2,
            remarkText: "Stale text"
        ))
        context.insert(DailyMoment(
            id: "dm-dup", circleID: "circle-dup", authorAccountID: "friend-ajie",
            authorDisplayName: "Ajie", captureDate: t3, createdAt: t3, updatedAt: t3,
            remarkText: "Latest text"
        ))

        // Duplicate DailyReply rows with same id.
        context.insert(DailyReply(
            id: "reply-dup", dailyMomentID: "dm-dup", authorAccountID: "friend-ajie",
            authorDisplayName: "Ajie", text: "Old reply", createdAt: t2, updatedAt: t2
        ))
        context.insert(DailyReply(
            id: "reply-dup", dailyMomentID: "dm-dup", authorAccountID: "friend-ajie",
            authorDisplayName: "Ajie", text: "Updated reply", createdAt: t2, updatedAt: t3
        ))

        // Duplicate DailyReaction rows for local user (older liked, newer unliked) and partner (duplicate liked).
        context.insert(DailyReaction(
            id: DailyReaction.recordID(dailyMomentID: "dm-dup", accountID: MomentsAccount.localID),
            dailyMomentID: "dm-dup", accountID: MomentsAccount.localID, isLiked: true, changedAt: t2
        ))
        context.insert(DailyReaction(
            id: DailyReaction.recordID(dailyMomentID: "dm-dup", accountID: MomentsAccount.localID),
            dailyMomentID: "dm-dup", accountID: MomentsAccount.localID, isLiked: false, changedAt: t3
        ))
        context.insert(DailyReaction(
            id: DailyReaction.recordID(dailyMomentID: "dm-dup", accountID: DemoSeeder.demoPartnerAccountID),
            dailyMomentID: "dm-dup", accountID: DemoSeeder.demoPartnerAccountID, isLiked: true, changedAt: t2
        ))
        context.insert(DailyReaction(
            id: DailyReaction.recordID(dailyMomentID: "dm-dup", accountID: DemoSeeder.demoPartnerAccountID),
            dailyMomentID: "dm-dup", accountID: DemoSeeder.demoPartnerAccountID, isLiked: true, changedAt: t3
        ))
        try context.save()

        session.daily.refresh()

        let matchingMoments = session.daily.moments.filter { $0.id == "dm-dup" }
        XCTAssertEqual(matchingMoments.count, 1)
        let projected = try XCTUnwrap(matchingMoments.first)
        XCTAssertEqual(projected.remarkText, "Latest text")
        XCTAssertEqual(projected.circleName, "Fresh Circle")
        XCTAssertEqual(projected.replies.count, 1)
        XCTAssertEqual(projected.replies.first?.text, "Updated reply")
        XCTAssertEqual(projected.likeCount, 1)
        XCTAssertFalse(projected.isLikedByMe)
        XCTAssertEqual(session.daily.preview.unreadCount, 1)
        XCTAssertEqual(session.daily.previewMoments().first?.id, "dm-dup")
        XCTAssertEqual(session.daily.circles.filter { $0.id == "circle-dup" }.count, 1)
        XCTAssertEqual(session.daily.circles.first(where: { $0.id == "circle-dup" })?.lastReadAt, t2)
    }

    func testMarkFilterReadCoversCoupleAllAndHandlesSaveFailure() throws {
        defer { SaveProblems.guard.injectFailure = nil }
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            dailyDefaults: makeIsolatedDefaults(),
            dailyCirclesEnabled: { true }
        )
        let context = session.container.mainContext
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_003_600)
        let t3 = Date(timeIntervalSince1970: 1_700_007_200)

        context.insert(DailyCircle(
            id: SyncModelCoding.coupleCircleID, zoneName: SyncSpace.shared.defaultZoneName, name: "Us",
            kind: .direct, ownerAccountID: MomentsAccount.localID, createdAt: t1, updatedAt: t1
        ))
        context.insert(DailyCircle(
            id: "circle-family", zoneName: "moments-circle-family", name: "Family",
            kind: .group, ownerAccountID: MomentsAccount.localID, createdAt: t1, updatedAt: t1
        ))
        context.insert(DailyMoment(
            id: "dm-couple-1", circleID: SyncModelCoding.coupleCircleID, authorAccountID: DemoSeeder.demoPartnerAccountID,
            authorDisplayName: "Lina", captureDate: t1, createdAt: t1, updatedAt: t1, remarkText: "Morning tea"
        ))
        context.insert(DailyMoment(
            id: "dm-family-1", circleID: "circle-family", authorAccountID: "member-mom",
            authorDisplayName: "Mom", captureDate: t1, createdAt: t1, updatedAt: t1, remarkText: "Garden blooms"
        ))
        try context.save()
        session.daily.refresh()

        // 1. Save failure must not mutate in-memory circles, SwiftData, unread flags, or revision.
        let revisionBeforeFailure = session.daily.revision
        SaveProblems.guard.injectFailure = { _ in NSError(domain: "PhoneDailyStoreFeedTests", code: 42) }
        session.daily.markFilterRead(.couple, now: t2)
        SaveProblems.guard.injectFailure = nil

        XCTAssertNil(session.daily.circles.first(where: { $0.isCouple })?.lastReadAt)
        XCTAssertTrue(try XCTUnwrap(session.daily.moment(id: "dm-couple-1")).isUnread)
        XCTAssertEqual(session.daily.revision, revisionBeforeFailure)
        let coupleID = SyncModelCoding.coupleCircleID
        let persistedAfterFailure = try SyncModelCoding.find(
            DailyCircle.self,
            #Predicate { $0.id == coupleID },
            in: ModelContext(session.container)
        )
        XCTAssertNil(persistedAfterFailure?.lastReadAt)

        // 2. Marking .couple read advances couple circle only, immediately in memory and in SwiftData.
        session.daily.markFilterRead(.couple, now: t2)
        XCTAssertEqual(session.daily.circles.first(where: { $0.isCouple })?.lastReadAt, t2)
        XCTAssertNil(session.daily.circles.first(where: { $0.id == "circle-family" })?.lastReadAt)
        XCTAssertFalse(try XCTUnwrap(session.daily.moment(id: "dm-couple-1")).isUnread)
        XCTAssertTrue(try XCTUnwrap(session.daily.moment(id: "dm-family-1")).isUnread)

        // Historical couple moment arriving later via sync (createdAt <= t2) is already read.
        context.insert(DailyMoment(
            id: "dm-couple-historical", circleID: SyncModelCoding.coupleCircleID, authorAccountID: DemoSeeder.demoPartnerAccountID,
            authorDisplayName: "Lina", captureDate: t1, createdAt: t1, updatedAt: t1, remarkText: "Backfilled note"
        ))
        try context.save()
        session.daily.refresh()
        XCTAssertFalse(try XCTUnwrap(session.daily.moment(id: "dm-couple-historical")).isUnread)

        // 3. Marking .all read advances every circle monotonically to t3.
        session.daily.markFilterRead(.all, now: t3)
        XCTAssertEqual(session.daily.circles.first(where: { $0.isCouple })?.lastReadAt, t3)
        XCTAssertEqual(session.daily.circles.first(where: { $0.id == "circle-family" })?.lastReadAt, t3)
        XCTAssertEqual(session.daily.preview.unreadCount, 0)
    }

    func testPreviewMomentsAndFilteredMomentsShareCreatedAtDescendingOrder() throws {
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            dailyDefaults: makeIsolatedDefaults(),
            dailyCirclesEnabled: { true }
        )
        let context = session.container.mainContext
        let t1 = Date(timeIntervalSince1970: 1_800_000_000)
        let t2 = Date(timeIntervalSince1970: 1_800_003_600)
        let t3 = Date(timeIntervalSince1970: 1_800_007_200)

        // Shared earlier (t2) with a newer capture date (t2).
        context.insert(DailyMoment(
            id: "dm-older-share", circleID: SyncModelCoding.coupleCircleID, authorAccountID: DemoSeeder.demoPartnerAccountID,
            authorDisplayName: "Lina", captureDate: t2, createdAt: t2, updatedAt: t2, remarkText: "Earlier share"
        ))
        // Shared most recently (t3) with an older capture date (t1).
        context.insert(DailyMoment(
            id: "dm-newer-share-old-photo", circleID: SyncModelCoding.coupleCircleID, authorAccountID: DemoSeeder.demoPartnerAccountID,
            authorDisplayName: "Lina", captureDate: t1, createdAt: t3, updatedAt: t3, remarkText: "Throwback shared now"
        ))
        try context.save()
        session.daily.refresh()

        XCTAssertEqual(session.daily.preview.itemIDs, ["dm-newer-share-old-photo", "dm-older-share"])
        XCTAssertEqual(session.daily.previewMoments().map(\.id), ["dm-newer-share-old-photo", "dm-older-share"])
        XCTAssertEqual(
            Array(session.daily.filteredMoments(for: .all).prefix(2).map(\.id)),
            ["dm-newer-share-old-photo", "dm-older-share"]
        )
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

    func testToggleLikeFetchErrorDoesNotInsertDuplicateReaction() throws {
        var savedKeys: [SyncRecordKey] = []
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            onLocalSave: { saved, _ in savedKeys.append(contentsOf: saved) },
            dailyDefaults: makeIsolatedDefaults(),
            dailyCirclesEnabled: { true }
        )
        let likedTarget = DemoSeeder.demoOwnDailyMomentID
        let unlikedTarget = DemoSeeder.demoOwnThirdTripDailyMomentID

        XCTAssertTrue(session.daily.toggleLike(momentID: likedTarget))
        let savesAfterFirstLike = savedKeys.count
        XCTAssertEqual(try ModelContext(session.container).fetch(FetchDescriptor<DailyReaction>()).count, 1)

        // When lookup throws, toggleLike must bail out instead of inserting a duplicate reaction.
        session.daily.reactionLookup = { _, _, _ in
            throw NSError(domain: "PhoneDailyStoreFeedTests", code: 99)
        }
        XCTAssertFalse(session.daily.toggleLike(momentID: likedTarget))
        XCTAssertFalse(session.daily.toggleLike(momentID: unlikedTarget))

        XCTAssertEqual(savedKeys.count, savesAfterFirstLike)
        let reactions = try ModelContext(session.container).fetch(FetchDescriptor<DailyReaction>())
        XCTAssertEqual(reactions.count, 1)
        XCTAssertEqual(session.daily.moment(id: likedTarget)?.likeCount, 1)
        XCTAssertEqual(session.daily.moment(id: likedTarget)?.isLikedByMe, true)
        XCTAssertEqual(session.daily.moment(id: unlikedTarget)?.likeCount, 0)
    }

    func testAddReplyValidatesAndTrimsParentReplyID() throws {
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            dailyDefaults: makeIsolatedDefaults(),
            dailyCirclesEnabled: { true }
        )
        let targetID = DemoSeeder.demoOwnDailyMomentID
        let otherMomentID = DemoSeeder.demoOwnThirdTripDailyMomentID

        let validParent = try XCTUnwrap(session.daily.addReply(momentID: targetID, text: "First note", authorDisplayName: "Me"))
        let otherMomentReply = try XCTUnwrap(session.daily.addReply(momentID: otherMomentID, text: "Other moment note", authorDisplayName: "Me"))
        let replyCountBeforeInvalid = try ModelContext(session.container).fetch(FetchDescriptor<DailyReply>()).count

        // Whitespace / empty, non-existent, and cross-moment parentReplyID must all be rejected.
        XCTAssertNil(session.daily.addReply(momentID: targetID, text: "Empty parent", parentReplyID: ""))
        XCTAssertNil(session.daily.addReply(momentID: targetID, text: "Whitespace parent", parentReplyID: "   \n  "))
        XCTAssertNil(session.daily.addReply(momentID: targetID, text: "Missing parent", parentReplyID: "reply-does-not-exist"))
        XCTAssertNil(session.daily.addReply(momentID: targetID, text: "Cross-moment parent", parentReplyID: otherMomentReply.id))
        XCTAssertEqual(try ModelContext(session.container).fetch(FetchDescriptor<DailyReply>()).count, replyCountBeforeInvalid)

        // Valid same-moment parentReplyID with surrounding whitespace is trimmed and persisted cleanly.
        let threaded = try XCTUnwrap(session.daily.addReply(
            momentID: targetID,
            text: "Threaded reply",
            parentReplyID: "  \(validParent.id)  ",
            authorDisplayName: "Me"
        ))
        XCTAssertEqual(threaded.parentReplyID, validParent.id)
        let threadedID = threaded.id
        let persisted = try SyncModelCoding.find(
            DailyReply.self,
            #Predicate { $0.id == threadedID },
            in: ModelContext(session.container)
        )
        XCTAssertEqual(persisted?.parentReplyID, validParent.id)
    }

    func testAddReplyAndOpenOwnUseIsolatedUserDefaults() async throws {
        // 1. In-memory PhoneDailyStore.addReply reads AuthorNames from its isolated defaults.
        let inMemoryDefaults = makeIsolatedDefaults()
        inMemoryDefaults.set("Isolated-Maple", forKey: AuthorNames.myNameKey)
        let inMemorySession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            dailyDefaults: inMemoryDefaults,
            dailyCirclesEnabled: { true }
        )
        let inMemoryReply = try XCTUnwrap(
            inMemorySession.daily.addReply(momentID: DemoSeeder.demoOwnDailyMomentID, text: "From isolated defaults")
        )
        XCTAssertEqual(inMemoryReply.authorDisplayName, "Isolated-Maple")

        // 2. PhoneSession.openOwn threads its isolated defaults into daily store (never touching UserDefaults.standard).
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "PhoneDailyStoreFeedTests-Own-\(UUID().uuidString)", directoryHint: .isDirectory)
        tempFolders.append(folder)
        let ownDefaults = makeIsolatedDefaults()
        ownDefaults.set("Own-Isolated-Author", forKey: AuthorNames.myNameKey)
        let standardReadIDsBefore = UserDefaults.standard.stringArray(forKey: PhoneDailyStore.readMomentIDsKey)

        let ownSession = try await PhoneSession.openOwn(
            library: PhoneLibrary(folder: folder),
            defaults: ownDefaults,
            lookUp: { .noICloudInThisBuild },
            dailyCirclesEnabled: { true }
        )
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        ownSession.container.mainContext.insert(DailyMoment(
            id: "dm-own-isolated", circleID: SyncModelCoding.coupleCircleID,
            authorAccountID: DemoSeeder.demoPartnerAccountID, authorDisplayName: "Lina",
            captureDate: t1, createdAt: t1, updatedAt: t1, remarkText: "Isolated own test"
        ))
        try ownSession.container.mainContext.save()
        ownSession.daily.refresh()

        ownSession.daily.markMomentRead("dm-own-isolated")
        let ownReply = try XCTUnwrap(ownSession.daily.addReply(momentID: "dm-own-isolated", text: "Isolated reply"))

        XCTAssertEqual(ownDefaults.stringArray(forKey: PhoneDailyStore.readMomentIDsKey), ["dm-own-isolated"])
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: PhoneDailyStore.readMomentIDsKey), standardReadIDsBefore)
        XCTAssertEqual(ownReply.authorDisplayName, "Own-Isolated-Author")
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
        XCTAssertTrue(session.daily.previewMoments().isEmpty)
        XCTAssertTrue(session.daily.filterChips.isEmpty)
    }

    func testPreviewImageMemoryCacheSkipsRedecodeAcrossRevisionBumps() async throws {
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

        final class DecodeCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.lock(); count += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let counter = DecodeCounter()
        session.daily.previewDecoder = { url, maxPixelSize in
            counter.increment()
            return ImageDecoding.thumbnail(at: url, maxPixelSize: maxPixelSize)
        }

        XCTAssertNil(session.daily.cachedPreviewImage(for: id, maxPixelSize: 200))
        let first = await session.daily.loadPreviewImage(for: id, maxPixelSize: 200)
        XCTAssertNotNil(first)
        XCTAssertNotNil(session.daily.cachedPreviewImage(for: id, maxPixelSize: 200))
        XCTAssertNotNil(session.daily.bestCachedPreviewImage(for: id))
        XCTAssertEqual(counter.value, 1)

        let revBefore = session.daily.revision
        XCTAssertTrue(session.daily.toggleLike(momentID: id))
        let revAfter = session.daily.revision
        XCTAssertGreaterThan(revAfter, revBefore)

        // Cached preview task key stays invariant across revision bumps; uncached key tracks revision.
        XCTAssertEqual(
            DailyFeedStateRules.previewTaskKey(momentID: id, maxPixelSize: 200, hasCachedImage: true, revision: revBefore),
            DailyFeedStateRules.previewTaskKey(momentID: id, maxPixelSize: 200, hasCachedImage: true, revision: revAfter)
        )
        XCTAssertNotEqual(
            DailyFeedStateRules.previewTaskKey(momentID: id, maxPixelSize: 200, hasCachedImage: false, revision: revBefore),
            DailyFeedStateRules.previewTaskKey(momentID: id, maxPixelSize: 200, hasCachedImage: false, revision: revAfter)
        )

        let second = await session.daily.loadPreviewImage(for: id, maxPixelSize: 200)
        XCTAssertNotNil(second)
        XCTAssertEqual(counter.value, 1, "cached preview must not re-decode from disk after revision bump")

        enabled = false
        session.daily.refresh()
        XCTAssertNil(session.daily.cachedPreviewImage(for: id, maxPixelSize: 200))
    }

    func testDailyFeedStateRulesUnreadSelectionDeepLinkPagingAndPhoneGuidance() throws {
        // 1. Selecting .all never blanket-marks all circles read; specific circle filters do.
        XCTAssertFalse(DailyFeedStateRules.shouldMarkFilterReadOnSelect(.all))
        XCTAssertTrue(DailyFeedStateRules.shouldMarkFilterReadOnSelect(.couple))
        XCTAssertTrue(DailyFeedStateRules.shouldMarkFilterReadOnSelect(.circle(id: "friends")))

        // 2. Deep-link scroll stays unlatched until target actually appears in displayedIDs.
        XCTAssertNil(DailyFeedStateRules.scrollTargetReady(initialMomentID: "dm-25", hasScrolled: false, displayedIDs: []))
        XCTAssertNil(DailyFeedStateRules.scrollTargetReady(initialMomentID: "dm-25", hasScrolled: false, displayedIDs: ["dm-1", "dm-2"]))
        XCTAssertEqual(DailyFeedStateRules.scrollTargetReady(initialMomentID: "dm-25", hasScrolled: false, displayedIDs: ["dm-1", "dm-25"]), "dm-25")
        XCTAssertNil(DailyFeedStateRules.scrollTargetReady(initialMomentID: "dm-25", hasScrolled: true, displayedIDs: ["dm-1", "dm-25"]))

        // 3. Paging expands to cover deep-link targets beyond page 1 and grows near the tail.
        let ordered = (0..<30).map { "dm-\($0)" }
        XCTAssertEqual(DailyFeedStateRules.resolvedPageLimit(currentLimit: 15, totalCount: 30, targetID: nil, orderedIDs: ordered), 15)
        XCTAssertEqual(DailyFeedStateRules.resolvedPageLimit(currentLimit: 15, totalCount: 30, targetID: "dm-22", orderedIDs: ordered), 23)
        XCTAssertEqual(DailyFeedStateRules.expandedPageLimitIfNearTail(appearedID: "dm-2", displayedIDs: Array(ordered.prefix(15)), totalCount: 30, currentLimit: 15), 15)
        XCTAssertEqual(DailyFeedStateRules.expandedPageLimitIfNearTail(appearedID: "dm-13", displayedIDs: Array(ordered.prefix(15)), totalCount: 30, currentLimit: 15), 30)

        // 4. iPhone translation guidance uses iPhone Settings wording (never Mac "AI & Films"), and header hides duplicate AI place.
        XCTAssertEqual(DailyFeedDisplay.aiNotConfiguredMessage, PhoneTranslationGuidance.aiNotConfiguredMessage)
        XCTAssertEqual(DailyFeedDisplay.aiNotConfiguredActionTitle, PhoneTranslationGuidance.aiNotConfiguredActionTitle)
        XCTAssertFalse(DailyFeedDisplay.aiNotConfiguredActionTitle.contains("AI & Films"))
        XCTAssertEqual(DailyFeedDisplay.headerSubtitle(timestamp: "12m ago", placeName: "Harbor overlook", aiPlaceName: "Harbor overlook"), "12m ago")
        XCTAssertEqual(DailyFeedDisplay.headerSubtitle(timestamp: "12m ago", placeName: "Harbor walk", aiPlaceName: "Harbor overlook"), "12m ago · Harbor walk")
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
        router.showMomentsPeopleFilter()
        router.tab = .chapters
        router.isShowingSettings = true

        let link = try XCTUnwrap(PageLink(notification: [PageLink.notificationDailyMomentKey: "dm-deep-1"]))

        // Flag off: rejects .daily link without switching tabs or pushing DailyFeedPage, and clears pending.
        router.hold(link)
        XCTAssertFalse(router.open(link, in: session.shelf, dailyCirclesEnabled: false))
        XCTAssertEqual(router.tab, .chapters)
        XCTAssertTrue(router.recentPath.isEmpty)
        XCTAssertTrue(router.isShowingSettings)
        XCTAssertNil(router.pending)

        // Flag on: clears settings, filter request, and pending, then opens DailyFeedPage on Recent.
        XCTAssertTrue(router.open(link, in: session.shelf, dailyCirclesEnabled: true))
        XCTAssertEqual(router.tab, .recent)
        XCTAssertEqual(router.recentPath, [.dailyFeed(momentID: "dm-deep-1")])
        XCTAssertFalse(router.isShowingSettings)
        XCTAssertNil(router.pendingMomentsFilterRequest)
        XCTAssertNil(router.pending)
    }
}
