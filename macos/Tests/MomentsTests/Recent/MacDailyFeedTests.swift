import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class MacDailyFeedTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(for: Schema(versionedSchema: SchemaV13.self), configurations: [config])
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

    /// A reply that could not be saved is not sent later by itself: its words
    /// stay in the field, and sending again sends them once.
    func testAReplyThatCannotBeSavedIsSentOnlyOnceWhenTriedAgain() throws {
        let container = try makeContainer()
        let context = container.mainContext
        context.insert(DailyMoment(id: "synthetic-moment", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID, authorDisplayName: "Synthetic"))
        try context.save()
        SaveProblems.guard.injectFailure = { _ in CocoaError(.fileWriteUnknown) }
        defer { SaveProblems.guard.injectFailure = nil }
        XCTAssertNil(MacDailyFeedActions.addReply(momentID: "synthetic-moment", text: "Synthetic reply", myName: "", in: context, dailyCirclesEnabled: true))
        SaveProblems.guard.injectFailure = nil
        XCTAssertTrue(context.saveOrReport())
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<DailyReply>()), 0)
        XCTAssertNotNil(MacDailyFeedActions.addReply(momentID: "synthetic-moment", text: "Synthetic reply", myName: "", in: context, dailyCirclesEnabled: true))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<DailyReply>()), 1)
    }

    func testDailyFeedPolicyRespectsFlagAndSinglePersonRules() {
        XCTAssertFalse(
            MacDailyFeedPolicy.showsDailyFeedSection(
                isDailyCirclesEnabled: false, hasMoments: true, hasCircles: true, isSharingActive: true
            ),
            "Daily feed stays hidden while DailyCirclesFlag is off"
        )
        XCTAssertTrue(
            MacDailyFeedPolicy.showsDailyFeedSection(
                isDailyCirclesEnabled: true, hasMoments: true, hasCircles: false, isSharingActive: false
            ),
            "Shows whenever flag is on and moments exist"
        )
        XCTAssertTrue(
            MacDailyFeedPolicy.showsDailyFeedSection(
                isDailyCirclesEnabled: true, hasMoments: false, hasCircles: true, isSharingActive: false
            ),
            "Shows when flag is on and circles exist so user can manage small groups"
        )
        XCTAssertFalse(
            MacDailyFeedPolicy.showsDailyFeedSection(
                isDailyCirclesEnabled: true, hasMoments: false, hasCircles: false, isSharingActive: false
            ),
            "Stays quiet when flag is on with zero moments, zero circles, and no sharing"
        )
    }

    func testSnapshotFiltersByCircleSortsNewestFirstAndResolvesMemberNames() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let base = Date(timeIntervalSince1970: 1_760_000_000)

        let membersJSON = CircleMemberMap.encodeMemberNames([
            "friend-alex": "Alex",
            SyncAccountMap.localAlias: "Robin"
        ])
        let crew = DailyCircle(
            id: "circle-berlin", zoneName: SyncStateStore.circleZoneName(for: "circle-berlin"),
            zoneOwnerName: "friend-alex", isSharedDatabase: true, name: "Berlin Crew",
            kind: .group, ownerAccountID: "friend-alex", memberNamesJSON: membersJSON,
            createdAt: base, updatedAt: base
        )
        let coupleOwn = DailyMoment(
            id: "m-own", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            captureDate: base.addingTimeInterval(60), createdAt: base.addingTimeInterval(60),
            placeName: "Harbor", remarkText: "Tea by the water"
        )
        let couplePartner = DailyMoment(
            id: "m-partner", circleID: SyncModelCoding.coupleCircleID, authorAccountID: "partner-1",
            authorDisplayName: "Lina", captureDate: base.addingTimeInterval(300), createdAt: base.addingTimeInterval(300),
            placeName: "München", remarkText: "Zimtschnecken"
        )
        let friendPost = DailyMoment(
            id: "m-friend", circleID: "circle-berlin", authorAccountID: "friend-alex",
            captureDate: base.addingTimeInterval(180), createdAt: base.addingTimeInterval(180),
            placeName: "Berlin", remarkText: "Canal walk"
        )
        let deletedPost = DailyMoment(
            id: "m-deleted", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            createdAt: base.addingTimeInterval(500), remarkText: "Gone", deletedAt: base.addingTimeInterval(520)
        )
        let reply = DailyReply(
            id: "r-1", dailyMomentID: "m-partner", authorAccountID: "partner-1",
            authorDisplayName: "Lina", text: "Warm in the oven", createdAt: base.addingTimeInterval(360)
        )
        let ownLike = DailyReaction(dailyMomentID: "m-partner", accountID: MomentsAccount.localID, isLiked: true)
        let partnerLike = DailyReaction(dailyMomentID: "m-partner", accountID: "partner-1", isLiked: true)

        [crew].forEach { context.insert($0) }
        [coupleOwn, couplePartner, friendPost, deletedPost].forEach { context.insert($0) }
        context.insert(reply)
        context.insert(ownLike)
        context.insert(partnerLike)
        try context.save()

        let snapshot = MacDailyFeedSnapshot.build(
            moments: [coupleOwn, couplePartner, friendPost, deletedPost],
            circles: [crew],
            replies: [reply],
            reactions: [ownLike, partnerLike],
            tripNamesByID: [:],
            myName: "Robin",
            partnerName: "Lina",
            justUsTitle: "Just us",
            allTitle: "All",
            memberFallbackTitle: "Member"
        )

        XCTAssertEqual(snapshot.filterPills.map(\.title), ["Just us", "Berlin Crew", "All"])
        XCTAssertEqual(snapshot.filteredCards(for: .all).map(\.id), ["m-partner", "m-friend", "m-own"])
        XCTAssertEqual(snapshot.filteredCards(for: .couple).map(\.id), ["m-partner", "m-own"])
        XCTAssertEqual(snapshot.filteredCards(for: .circle(id: "circle-berlin")).map(\.id), ["m-friend"])

        let partnerCard = try XCTUnwrap(snapshot.allCards.first { $0.id == "m-partner" })
        XCTAssertTrue(partnerCard.isLikedByMe)
        XCTAssertEqual(partnerCard.likeCount, 2)
        XCTAssertFalse(partnerCard.canPromote, "Only own moments are promotable in S4-1a")
        XCTAssertEqual(partnerCard.replies.map(\.text), ["Warm in the oven"])

        let friendCard = try XCTUnwrap(snapshot.allCards.first { $0.id == "m-friend" })
        XCTAssertEqual(friendCard.authorName, "Alex")
        XCTAssertEqual(friendCard.circleName, "Berlin Crew")

        let ownCard = try XCTUnwrap(snapshot.allCards.first { $0.id == "m-own" })
        XCTAssertTrue(ownCard.canPromote)
        XCTAssertEqual(ownCard.authorName, "Robin")
    }

    func testToggleLikeAddReplyAndQuickPromotePersistInSwiftData() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let day = Date(timeIntervalSince1970: 949_590_000)

        let trip = Trip(id: "trip-harbor", name: "Harbor Days", startDate: day, endDate: day)
        let ownMoment = DailyMoment(
            id: "own-1", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            captureDate: day, createdAt: day, placeName: "Harbor", remarkText: "Afternoon tea"
        )
        context.insert(trip)
        context.insert(ownMoment)
        try context.save()

        // Toggle like ON then OFF.
        XCTAssertTrue(MacDailyFeedActions.toggleLike(momentID: "own-1", in: context, dailyCirclesEnabled: true))
        XCTAssertEqual(try DailyReaction.lookup(dailyMomentID: "own-1", accountID: MomentsAccount.localID, in: context)?.isLiked, true)
        XCTAssertTrue(MacDailyFeedActions.toggleLike(momentID: "own-1", in: context, dailyCirclesEnabled: true))
        XCTAssertEqual(try DailyReaction.lookup(dailyMomentID: "own-1", accountID: MomentsAccount.localID, in: context)?.isLiked, false)

        // Blank reply is ignored; trimmed reply persists.
        XCTAssertNil(MacDailyFeedActions.addReply(momentID: "own-1", text: "   \n ", myName: "Robin", in: context, dailyCirclesEnabled: true))
        let savedReply = MacDailyFeedActions.addReply(momentID: "own-1", text: "  Loved this light! ", myName: "Robin", in: context, dailyCirclesEnabled: true)
        XCTAssertEqual(savedReply?.text, "Loved this light!")
        XCTAssertEqual(savedReply?.authorDisplayName, "Robin")

        // Quick promote picks the date-matching chapter and marks moment promoted.
        let tempPreviews = SharedPreviewFiles(folder: FileManager.default.temporaryDirectory.appendingPathComponent("MacDailyFeedTests-\(UUID().uuidString)", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: tempPreviews.folder) }

        let result = try MacDailyFeedActions.quickPromoteOwn(
            momentID: "own-1",
            sharingScope: .selectedTrips(["trip-harbor"]),
            in: context,
            previews: tempPreviews,
            dailyCirclesEnabled: true
        )
        XCTAssertEqual(result.tripID, "trip-harbor")
        XCTAssertFalse(result.createdNewChapter)
        XCTAssertFalse(result.alreadyPromoted)

        let refreshed = try XCTUnwrap(SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == "own-1" }, in: ModelContext(container)))
        XCTAssertEqual(refreshed.promotedTripID, "trip-harbor")
        XCTAssertNotNil(refreshed.promotedMediaID)
    }

    func testCirclesSheetWithoutGroupsOnlyMentionsMakingOneWhileItIsOffered() {
        let plain = MacDailyCirclesSheet.emptyText(offersNewCircle: false)
        let offering = MacDailyCirclesSheet.emptyText(offersNewCircle: true)
        XCTAssertTrue(["No circles yet", "Noch keine Gruppen", "还没有小群"].contains(plain), plain)
        XCTAssertNotEqual(plain, offering)
    }

    func testCirclesSheetStagesConfirmationBeforeRemovingMember() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let owner = MacDailyCircleMember(accountID: MomentsAccount.localID, displayName: "Robin", isOwner: true, isLocalUser: true)
        let friend = MacDailyCircleMember(accountID: "friend-alex", displayName: "Alex", isOwner: false, isLocalUser: false)
        let circle = MacDailyCircleSummary(
            id: "circle-berlin", name: "Berlin Crew", isOwner: true, isSharedDatabase: false,
            members: [owner, friend], momentCount: 2, latestActivityAt: now
        )

        let action = MacDailyCirclesSheet.PendingAction.removeMember(circle: circle, member: friend)
        XCTAssertEqual(action.id, "remove.circle-berlin.friend-alex")
        XCTAssertEqual(action.circleID, "circle-berlin")
        XCTAssertTrue(action.title.contains("Alex"), "Remove confirmation title should name the member")
        XCTAssertFalse(action.message.isEmpty, "Remove confirmation should explain the impact")
        XCTAssertFalse(action.destructiveButtonTitle.isEmpty, "Remove confirmation should provide a destructive action label")
        XCTAssertNotEqual(action, .dissolve(circle))
        XCTAssertNotEqual(action, .leave(circle))
    }

    func testToggleLikeAndAddReplyRespectFlagLiveMomentLookupErrorsAndNameFallback() throws {
        enum FakeLookupError: Error { case storeFailure }

        let container = try makeContainer()
        let context = container.mainContext
        let day = Date(timeIntervalSince1970: 949_590_000)

        let liveMoment = DailyMoment(
            id: "live-1", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            captureDate: day, createdAt: day, placeName: "Harbor", remarkText: "Live"
        )
        let deletedMoment = DailyMoment(
            id: "deleted-1", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            captureDate: day, createdAt: day, placeName: "Harbor", remarkText: "Gone", deletedAt: day.addingTimeInterval(60)
        )
        context.insert(liveMoment)
        context.insert(deletedMoment)
        try context.save()

        // Flag off refuses both writes without mutating SwiftData.
        XCTAssertFalse(MacDailyFeedActions.toggleLike(momentID: "live-1", in: context, dailyCirclesEnabled: false))
        XCTAssertNil(MacDailyFeedActions.addReply(momentID: "live-1", text: "Hello", myName: "Robin", in: context, dailyCirclesEnabled: false))
        XCTAssertEqual(try context.fetch(FetchDescriptor<DailyReaction>()).count, 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<DailyReply>()).count, 0)

        // Missing or soft-deleted moments refuse both writes.
        XCTAssertFalse(MacDailyFeedActions.toggleLike(momentID: "missing-id", in: context, dailyCirclesEnabled: true))
        XCTAssertFalse(MacDailyFeedActions.toggleLike(momentID: "deleted-1", in: context, dailyCirclesEnabled: true))
        XCTAssertNil(MacDailyFeedActions.addReply(momentID: "missing-id", text: "Hello", myName: "Robin", in: context, dailyCirclesEnabled: true))
        XCTAssertNil(MacDailyFeedActions.addReply(momentID: "deleted-1", text: "Hello", myName: "Robin", in: context, dailyCirclesEnabled: true))
        XCTAssertEqual(try context.fetch(FetchDescriptor<DailyReaction>()).count, 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<DailyReply>()).count, 0)

        // A failing DailyReaction lookup never falls through to insert a duplicate reaction.
        XCTAssertFalse(
            MacDailyFeedActions.toggleLike(
                momentID: "live-1",
                in: context,
                dailyCirclesEnabled: true,
                reactionLookup: { _, _, _ in throw FakeLookupError.storeFailure }
            )
        )
        XCTAssertEqual(try context.fetch(FetchDescriptor<DailyReaction>()).count, 0)

        // Blank myName falls back to AuthorNames.label(isOwn: true) rather than persisting "".
        let fallbackReply = try XCTUnwrap(
            MacDailyFeedActions.addReply(momentID: "live-1", text: "Warm tea", myName: "   ", in: context, dailyCirclesEnabled: true)
        )
        XCTAssertEqual(fallbackReply.authorDisplayName, AuthorNames.label(isOwn: true, myName: "", partnerName: ""))
        XCTAssertFalse(fallbackReply.authorDisplayName.isEmpty)
    }

    func testPrintSizesFollowTheFeedWidth() {
        // Full width of the page, and a 900-point window with the sidebar at its widest and usual width.
        XCTAssertEqual(MacDailyPhotoLayout.size(isNarrow: MacDailyPhotoLayout.isNarrow(feedWidth: 880)), CGSize(width: 340, height: 255))
        XCTAssertEqual(MacDailyPhotoLayout.size(isNarrow: MacDailyPhotoLayout.isNarrow(feedWidth: 592)), CGSize(width: 280, height: 210))
        XCTAssertEqual(MacDailyPhotoLayout.size(isNarrow: MacDailyPhotoLayout.isNarrow(feedWidth: 642)), CGSize(width: 280, height: 210))
        // A 3:4 portrait still fills the widest print at 2x.
        XCTAssertGreaterThanOrEqual(CGFloat(MacDailyPhotoLayout.maxPixelSize) * 3 / 4, 340 * 2)
    }

    func testDailyPreviewLoaderValidatesAndDecodesOffMainThread() async throws {
        let tempFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacDailyPreviewLoaderTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempFolder) }
        let previews = SharedPreviewFiles(folder: tempFolder)
        let presence = PreviewPresence()

        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.8, green: 0.7, blue: 0.6, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let rendered = try XCTUnwrap(SharedPreview.render(try XCTUnwrap(ctx.makeImage()), maxPixelSize: 64, stripMetadata: true))
        let momentID = "preview-offmain-1"
        _ = try previews.write(rendered.data, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: momentID))

        final class ThreadFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Bool?
            func record(_ isMain: Bool) { lock.lock(); value = isMain; lock.unlock() }
            var ranOnMain: Bool? { lock.lock(); defer { lock.unlock() }; return value }
        }
        let flag = ThreadFlag()
        let decoded = await MacDailyPreviewLoader.loadThumbnail(
            momentID: momentID,
            maxPixelSize: 64,
            files: previews,
            presence: presence,
            onBackgroundWorkStart: { flag.record(Thread.isMainThread) }
        )
        XCTAssertEqual(flag.ranOnMain, false, "Preview URL validation and decode must execute off the main thread")
        XCTAssertNotNil(decoded)

        let missing = await MacDailyPreviewLoader.loadThumbnail(
            momentID: "no-such-moment",
            maxPixelSize: 64,
            files: previews,
            presence: presence
        )
        XCTAssertNil(missing)
    }
}
