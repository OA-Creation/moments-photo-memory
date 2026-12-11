import AVFoundation
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class MacChaptersEditorialAndLivePhotoP6Tests: XCTestCase {
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private var suiteName = ""

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    override func setUp() {
        super.setUp()
        suiteName = "MacChaptersEditorialP6Tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        container = nil
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    // MARK: - A-01 (1A): Featured Editorial Layout & Inline Replies

    func testEditorialLayoutPromotesAuthoredMemoryPhotosAndGroupsUnwrittenGallery() {
        let p1 = TimelineItemSnapshot(id: "p1")
        let p2 = TimelineItemSnapshot(
            id: "p2",
            memories: [TimelineMemorySnippet(id: "p2-m0", text: "Sunset on the pier", authorRaw: "me", isOwn: true, memoryID: "mem-1")]
        )
        let p3 = TimelineItemSnapshot(id: "p3")
        let p4 = TimelineItemSnapshot(
            id: "p4",
            memories: [TimelineMemorySnippet(id: "p4-m0", text: "   ", authorRaw: "me", isOwn: true, memoryID: "mem-blank")]
        )
        let p5 = TimelineItemSnapshot(
            id: "p5",
            memories: [TimelineMemorySnippet(id: "p5-m0", text: "Best ramen of the trip", authorRaw: "partner", isOwn: false, memoryID: "mem-2")]
        )

        let blocks = ChapterEditorialLayout.blocks(
            shownItems: [(p1, 1), (p2, 1), (p3, 1), (p4, 1), (p5, 1)],
            allPlaceItems: [p1, p2, p3, p4, p5]
        )

        XCTAssertEqual(blocks.count, 4)
        guard case let .gallery(g1) = blocks[0] else { return XCTFail("Expected leading gallery") }
        XCTAssertEqual(g1.map(\.id), ["p1"])
        guard case let .featured(f1) = blocks[1] else { return XCTFail("Expected featured block for p2") }
        XCTAssertEqual(f1.id, "p2")
        XCTAssertEqual(f1.memories.map(\.text), ["Sunset on the pier"])
        guard case let .gallery(g2) = blocks[2] else { return XCTFail("Expected middle gallery for p3 & blank-memory p4") }
        XCTAssertEqual(g2.map(\.id), ["p3", "p4"])
        guard case let .featured(f2) = blocks[3] else { return XCTFail("Expected partner featured block for p5") }
        XCTAssertEqual(f2.id, "p5")
        XCTAssertEqual(f2.memories.first?.isOwn, false)
    }

    func testEditorialLayoutRetainsMemoryOnNonCoverStackMember() {
        let cover = TimelineItemSnapshot(id: "stack-cover")
        let member = TimelineItemSnapshot(
            id: "stack-shot-2",
            memories: [TimelineMemorySnippet(id: "s2-m0", text: "Caught mid-laugh", authorRaw: "partner", isOwn: false, memoryID: "mem-stack")]
        )
        let blocks = ChapterEditorialLayout.blocks(
            shownItems: [(cover, 2)],
            allPlaceItems: [cover, member],
            stackMembers: { _ in ["stack-cover", "stack-shot-2"] }
        )

        XCTAssertEqual(blocks.count, 1)
        guard case let .featured(featured) = blocks[0] else { return XCTFail("Expected stack with member memory to promote to featured") }
        XCTAssertEqual(featured.stackCount, 2)
        XCTAssertEqual(featured.memories.map(\.text), ["Caught mid-laugh"])
    }

    func testChapterCommentThreadsAndBackgroundFetch() async throws {
        let context = try makeContext()
        let base = Date(timeIntervalSince1970: 1_767_225_600)
        let root = Comment(id: "c1", memoryID: "mem-1", text: "I remember that breeze!", authorAccountID: "partner-acc", createdAt: base)
        let reply = Comment(id: "c2", memoryID: "mem-1", parentCommentID: "c1", text: "Same, still my favorite night", authorAccountID: MomentsAccount.localID, createdAt: base.addingTimeInterval(60))
        let other = Comment(id: "c3", memoryID: "mem-other", text: "Other chapter", authorAccountID: "partner-acc", createdAt: base)
        context.insert(root)
        context.insert(reply)
        context.insert(other)
        try context.save()

        let grouped = await ChapterCommentSnapshot.fetchGrouped(for: ["mem-1"], container: context.container)
        XCTAssertEqual(grouped.keys.sorted(), ["mem-1"])
        let threads = ChapterCommentThread.threads(grouped["mem-1"] ?? [])
        XCTAssertEqual(threads.count, 1)
        XCTAssertEqual(threads[0].root.id, "c1")
        XCTAssertFalse(threads[0].root.isOwn)
        XCTAssertEqual(threads[0].replies.map(\.id), ["c2"])
        XCTAssertTrue(threads[0].replies[0].isOwn)
    }

    // MARK: - C-10: Manual Starred Epigraph Pull-Quote (Never Auto-Extracted)

    func testEpigraphNeverAutoExtractsAndPersistsManualSelection() {
        let tripID = "trip-kyoto"
        let photo = TimelineItemSnapshot(
            id: "photo-1",
            memories: [TimelineMemorySnippet(id: "p1-m0", text: "Lanterns along the canal", authorRaw: "partner", isOwn: false, memoryID: "pm-1")]
        )
        let place = TimelinePlace(id: "pl-1", date: .now, name: "Pontocho", cityName: "Kyoto", items: [photo])
        let day = TimelineDay(id: "d-1", date: .now, events: [.place(place)], memoryKey: "2026-10-03")
        let trip = TimelineTrip(id: tripID, name: "Kyoto", days: [day], startDate: .now)
        let tripMemory = CollectionMemory(id: "cm-1", scope: .trip, scopeKey: tripID, text: "Five slow autumn days together", authorAccountID: MomentsAccount.localID)

        // Never auto-extracts when nothing is pinned.
        XCTAssertNil(ChapterEpigraphStore.epigraphRef(for: tripID, defaults: defaults))
        XCTAssertNil(ChapterEpigraphStore.resolve(ref: nil, trip: trip, collectionMemories: [tripMemory]))

        // Pin a photo memory.
        let photoRef = ChapterEpigraphStore.photoRef("pm-1")
        XCTAssertTrue(ChapterEpigraphStore.toggleEpigraph(photoRef, for: tripID, defaults: defaults))
        XCTAssertEqual(ChapterEpigraphStore.epigraphRef(for: tripID, defaults: defaults), photoRef)
        let resolvedPhoto = ChapterEpigraphStore.resolve(
            ref: ChapterEpigraphStore.epigraphRef(for: tripID, defaults: defaults),
            trip: trip,
            collectionMemories: [tripMemory]
        )
        XCTAssertEqual(resolvedPhoto?.text, "Lanterns along the canal")
        XCTAssertEqual(resolvedPhoto?.isOwn, false)
        XCTAssertEqual(resolvedPhoto?.photoID, "photo-1")

        // Switch pin to a collection memory.
        let colRef = ChapterEpigraphStore.collectionRef("cm-1")
        XCTAssertTrue(ChapterEpigraphStore.toggleEpigraph(colRef, for: tripID, defaults: defaults))
        let resolvedCollection = ChapterEpigraphStore.resolve(
            ref: ChapterEpigraphStore.epigraphRef(for: tripID, defaults: defaults),
            trip: trip,
            collectionMemories: [tripMemory]
        )
        XCTAssertEqual(resolvedCollection?.text, "Five slow autumn days together")
        XCTAssertEqual(resolvedCollection?.isOwn, true)
        XCTAssertNil(resolvedCollection?.photoID)

        // Toggling the same ref unpins cleanly.
        XCTAssertFalse(ChapterEpigraphStore.toggleEpigraph(colRef, for: tripID, defaults: defaults))
        XCTAssertNil(ChapterEpigraphStore.epigraphRef(for: tripID, defaults: defaults))
    }

    // MARK: - A-06: Smart Event Naming, Weekend Outing Recall & Fresh-Chapter Prompt

    func testSmartEventNamingPrefersNonHomeLandmarkAndHandlesPartialGPS() {
        // 10 photos at West Lake, 2 at home, 8 indoor unlocated (total 20):
        // West Lake is 10/12 (83%) of located photos and non-home.
        let places = Array(repeating: "West Lake", count: 10) + Array(repeating: "Hangzhou", count: 2)
        let dominant = EventSuggestions.dominantPlaceName(
            from: places,
            totalPhotos: 20,
            excluding: ["hangzhou"]
        )
        XCTAssertEqual(dominant, "West Lake")

        let oct3 = Date(timeIntervalSince1970: 1_790_985_600) // 2026-10-03 UTC
        let named = EventSuggestions.name(start: oct3, calendar: utc, placeName: dominant)
        XCTAssertTrue(named.hasPrefix("West Lake · "))
        XCTAssertFalse(named.hasPrefix("Event "))

        let fallback = EventSuggestions.name(start: oct3, calendar: utc, placeName: nil)
        XCTAssertTrue(fallback.contains("2026"))
    }

    func testBigDayFinderRecalls12MomentNearHomeWeekendOuting() {
        let home = GeoPoint(latitude: 33.5731, longitude: -7.5898)
        // ~35 km away from home
        let beach = GeoPoint(latitude: 33.8200, longitude: -7.3500)
        // 2026-01-03 is a Saturday (2026-01-01 was Thursday)
        let origin = Date(timeIntervalSince1970: 1_767_225_600)
        var photos: [BigDayFinder.Photo] = []
        for day in 0..<20 where day != 9 {
            // Baseline daily life: 3 moments/day at home
            for idx in 0..<3 {
                let d = origin.addingTimeInterval(Double(day) * 86_400 + 10 * 3_600 + Double(idx) * 300)
                let key = String(format: "2026-01-%02d", day + 1)
                photos.append(BigDayFinder.Photo(dayKey: key, date: d, coordinate: home))
            }
        }
        // Day 9 -> 2026-01-10 (Saturday), 12 moments at 35 km beach
        for idx in 0..<12 {
            let d = origin.addingTimeInterval(9.0 * 86_400 + 11 * 3_600 + Double(idx) * 300)
            photos.append(BigDayFinder.Photo(dayKey: "2026-01-10", date: d, coordinate: beach))
        }

        var finder = BigDayFinder()
        finder.home = home
        XCTAssertEqual(finder.bigDays(photos), [["2026-01-10"]])
    }

    func testFreshChapterPromptEligibilityAndPerChapterDismissal() {
        let now = Date(timeIntervalSince1970: 1_796_980_000)
        let recentDate = now.addingTimeInterval(-3 * 86_400)
        let oldDate = now.addingTimeInterval(-120 * 86_400)
        let emptyPhoto = TimelineItemSnapshot(id: "p1", date: recentDate)
        let day = TimelineDay(id: "d1", date: recentDate, events: [.place(TimelinePlace(id: "pl1", date: recentDate, name: nil, cityName: nil, items: [emptyPhoto]))], memoryKey: "2026-12-08")
        let freshTrip = TimelineTrip(id: "trip-fresh", name: "Weekend", days: [day], startDate: recentDate, plannedEndDate: recentDate)

        // Fresh chapter with 0 memories shows prompt.
        XCTAssertTrue(ChapterFreshPrompt.shouldShow(
            trip: freshTrip,
            collectionMemories: [],
            freshnessDate: recentDate,
            isDismissed: false,
            now: now
        ))

        // Dismiss persists per chapter.
        ChapterFreshPrompt.dismiss(for: freshTrip.id, defaults: defaults)
        XCTAssertTrue(ChapterFreshPrompt.isDismissed(for: freshTrip.id, defaults: defaults))
        XCTAssertFalse(ChapterFreshPrompt.isDismissed(for: "trip-other", defaults: defaults))

        // Chapter with a written memory hides prompt.
        let written = CollectionMemory(scope: .trip, scopeKey: freshTrip.id, text: "Great hike")
        XCTAssertFalse(ChapterFreshPrompt.shouldShow(
            trip: freshTrip,
            collectionMemories: [written],
            freshnessDate: recentDate,
            isDismissed: false,
            now: now
        ))

        // Old untouched chapter hides prompt.
        let oldTrip = TimelineTrip(id: "trip-old", name: "Old", days: [], startDate: oldDate, plannedEndDate: oldDate)
        XCTAssertFalse(ChapterFreshPrompt.shouldShow(
            trip: oldTrip,
            collectionMemories: [],
            freshnessDate: oldDate,
            isDismissed: false,
            now: now
        ))
    }

    // MARK: - B-06: Single-Slot Chapter Banner Queue

    func testBannerQueueEnforcesSingleSlotPriorityAcrossShelfCardAndDetail() {
        XCTAssertEqual(
            ChapterBannerQueue.shelfBanner(hasNewPlace: true, isJudgeRunning: true, hasJudgeMisses: true, hasChapterQuestions: true),
            .newPlace
        )
        XCTAssertEqual(
            ChapterBannerQueue.shelfBanner(hasNewPlace: false, isJudgeRunning: true, hasJudgeMisses: true, hasChapterQuestions: true),
            .judgeProgress
        )
        XCTAssertEqual(
            ChapterBannerQueue.shelfBanner(hasNewPlace: false, isJudgeRunning: false, hasJudgeMisses: true, hasChapterQuestions: true),
            .judgeMiss
        )
        XCTAssertEqual(
            ChapterBannerQueue.shelfBanner(hasNewPlace: false, isJudgeRunning: false, hasJudgeMisses: false, hasChapterQuestions: true),
            .chapterQuestions
        )
        XCTAssertNil(
            ChapterBannerQueue.shelfBanner(hasNewPlace: false, isJudgeRunning: false, hasJudgeMisses: false, hasChapterQuestions: false)
        )

        XCTAssertEqual(
            ChapterBannerQueue.detailBanner(hasFilmBanner: true, showsKindCheck: true, showsFreshPrompt: true),
            .filmProgress
        )
        XCTAssertEqual(
            ChapterBannerQueue.detailBanner(hasFilmBanner: false, showsKindCheck: true, showsFreshPrompt: true),
            .kindCheck
        )
        XCTAssertEqual(
            ChapterBannerQueue.detailBanner(hasFilmBanner: false, showsKindCheck: false, showsFreshPrompt: true),
            .freshPrompt
        )
        XCTAssertNil(
            ChapterBannerQueue.detailBanner(hasFilmBanner: false, showsKindCheck: false, showsFreshPrompt: false)
        )

        XCTAssertEqual(ChapterBannerQueue.cardOffer(hasJoinOffer: true, hasNewPhotoOffer: true), .joinOffer)
        XCTAssertEqual(ChapterBannerQueue.cardOffer(hasJoinOffer: false, hasNewPhotoOffer: true), .newPhotoOffer)
        XCTAssertNil(ChapterBannerQueue.cardOffer(hasJoinOffer: false, hasNewPhotoOffer: false))
    }

    // MARK: - C-01: On This Day Quiet Anniversary Card

    func testOnThisDaySelectsOnlyPastYearMemoriesOrFavoritesAndRespectsDismissal() {
        let candidates: [OnThisDayEngine.Candidate] = [
            // Current year -> excluded
            .init(photoID: "today-2026", dayKey: "2026-12-11", year: 2026, title: "Home", memoryText: "Today", isOwnMemory: true, isFavorite: true, tripID: nil),
            // Different date -> excluded
            .init(photoID: "other-day", dayKey: "2024-12-12", year: 2024, title: "Rome", memoryText: "Pasta", isOwnMemory: true, isFavorite: true, tripID: nil),
            // Past year, neither memory nor favorite -> excluded
            .init(photoID: "plain-2025", dayKey: "2025-12-11", year: 2025, title: "Street", memoryText: "   ", isOwnMemory: true, isFavorite: false, tripID: nil),
            // Past year 2025, favorite-only -> included
            .init(photoID: "fav-2025", dayKey: "2025-12-11", year: 2025, title: "Lisbon", memoryText: nil, isOwnMemory: true, isFavorite: true, tripID: "t-lisbon"),
            // Past year 2023: favorite-only vs memory+favorite -> memory+favorite wins for 2023
            .init(photoID: "fav-2023", dayKey: "2023-12-11", year: 2023, title: "Osaka", memoryText: nil, isOwnMemory: true, isFavorite: true, tripID: "t-osaka"),
            .init(photoID: "mem-2023", dayKey: "2023-12-11", year: 2023, title: "Osaka", memoryText: "Midnight takoyaki", isOwnMemory: false, isFavorite: true, tripID: "t-osaka")
        ]

        let entries = OnThisDayEngine.select(candidates: candidates, currentYear: 2026, month: 12, day: 11)
        XCTAssertEqual(entries.map(\.year), [2025, 2023])
        XCTAssertEqual(entries[0].photoID, "fav-2025")
        XCTAssertEqual(entries[0].yearsAgo, 1)
        XCTAssertNil(entries[0].snippet)
        XCTAssertEqual(entries[1].photoID, "mem-2023")
        XCTAssertEqual(entries[1].yearsAgo, 3)
        XCTAssertEqual(entries[1].snippet, "Midnight takoyaki")

        let dec11 = Date(timeIntervalSince1970: 1_796_980_000) // 2026-12-11 UTC
        let dec12 = dec11.addingTimeInterval(86_400)
        XCTAssertFalse(OnThisDayEngine.isDismissedToday(now: dec11, calendar: utc, defaults: defaults))
        OnThisDayEngine.dismissToday(now: dec11, calendar: utc, defaults: defaults)
        XCTAssertTrue(OnThisDayEngine.isDismissedToday(now: dec11, calendar: utc, defaults: defaults))
        XCTAssertFalse(OnThisDayEngine.isDismissedToday(now: dec12, calendar: utc, defaults: defaults))
    }

    // MARK: - A-13: Mac PhotoViewer Live Photo Detection & Spacebar Actions

    func testPhotoViewerLivePhotoSourceDetectionAndSpacebarActions() {
        let pairedData = Data([0x01, 0x02, 0x03])
        let folderLive = MediaItem(
            id: "live-folder",
            kind: .live,
            title: "IMG_0001.HEIC",
            pairedVideoBookmarkData: pairedData
        )
        XCTAssertEqual(PhotoViewer.livePhotoSource(for: folderLive), .pairedBookmark(pairedData))

        let photosLive = MediaItem(
            id: "live-photos",
            kind: .live,
            title: "IMG_0002.HEIC",
            photosLocalIdentifier: "REAL-PHASSET-UUID-123"
        )
        XCTAssertEqual(PhotoViewer.livePhotoSource(for: photosLive), .photosAsset("REAL-PHASSET-UUID-123"))

        let still = MediaItem(id: "still-1", kind: .photo, title: "IMG_0003.JPG")
        XCTAssertNil(PhotoViewer.livePhotoSource(for: still))

        let video = MediaItem(id: "vid-1", kind: .video, title: "MOV_0001.MOV", pairedVideoBookmarkData: pairedData)
        XCTAssertNil(PhotoViewer.livePhotoSource(for: video))

        // Spacebar preserves video playback & still close while adding Live Photo playback.
        XCTAssertEqual(PhotoViewer.spaceAction(isVideo: true, player: AVPlayer()), .togglePlayback)
        XCTAssertEqual(PhotoViewer.spaceAction(isVideo: true, player: nil), .ignore)
        XCTAssertEqual(PhotoViewer.spaceAction(isVideo: false, player: nil), .close)
        XCTAssertEqual(PhotoViewer.spaceAction(isVideo: false, isLivePhoto: true, player: nil), .toggleLivePhoto)
        XCTAssertEqual(PhotoViewer.spaceAction(isVideo: false, isLivePhoto: true, player: nil, modifiers: .option), .toggleLivePhoto)
    }

    // MARK: - A-15: Partner Unread Activity Feed & Real Partner Avatar

    func testPartnerActivityFeedFiltersPartnerOnlyOrdersNewestFirstAndPersistsReadState() async throws {
        let context = try makeContext()
        let base = Date(timeIntervalSince1970: 1_796_000_000)

        let photo1 = MediaItem(id: "photo-a", captureDate: base, title: "A", tripID: "trip-1")
        let deletedPhoto = MediaItem(id: "photo-del", captureDate: base, title: "Del")
        deletedPhoto.deletedAt = base
        context.insert(photo1)
        context.insert(deletedPhoto)

        let ownMem = Memory(id: "m-own", text: "My own note", author: .me, authorAccountID: MomentsAccount.localID, createdAt: base, updatedAt: base, mediaItem: photo1)
        let partnerMem = Memory(id: "m-partner", text: "Love this photo", author: .partner, authorAccountID: "partner-acc", createdAt: base.addingTimeInterval(100), updatedAt: base.addingTimeInterval(100), mediaItem: photo1)
        let deletedPhotoMem = Memory(id: "m-del", text: "Should be skipped", author: .partner, authorAccountID: "partner-acc", createdAt: base.addingTimeInterval(150), updatedAt: base.addingTimeInterval(150), mediaItem: deletedPhoto)
        let partnerReply = Comment(id: "c-partner", memoryID: "m-own", text: "Hahaha yes!", authorAccountID: "partner-acc", createdAt: base.addingTimeInterval(300))
        let ownReply = Comment(id: "c-own", memoryID: "m-partner", text: "Thanks!", authorAccountID: MomentsAccount.localID, createdAt: base.addingTimeInterval(400))
        let partnerChapterMem = CollectionMemory(id: "cm-partner", scope: .trip, scopeKey: "trip-1", text: "Unforgettable week", authorAccountID: "partner-acc", createdAt: base.addingTimeInterval(200))
        context.insert(ownMem)
        context.insert(partnerMem)
        context.insert(deletedPhotoMem)
        context.insert(partnerReply)
        context.insert(ownReply)
        context.insert(partnerChapterMem)
        try context.save()

        let items = await PartnerActivityFeed.fetchFromStore(container: context.container, readIDs: [])
        XCTAssertEqual(items.map(\.id), ["comment:c-partner", "collection:cm-partner", "memory:m-partner"])
        XCTAssertTrue(items.allSatisfy(\.isUnread))
        XCTAssertEqual(items[0].mediaID, "photo-a")
        XCTAssertEqual(items[1].tripID, "trip-1")
        XCTAssertEqual(items[2].mediaID, "photo-a")

        // Marking single item read persists.
        PartnerActivityFeed.markRead("comment:c-partner", defaults: defaults)
        let afterOneRead = await PartnerActivityFeed.fetchFromStore(
            container: context.container,
            readIDs: PartnerActivityFeed.readIDs(defaults: defaults)
        )
        XCTAssertEqual(afterOneRead.first(where: { $0.id == "comment:c-partner" })?.isUnread, false)
        XCTAssertEqual(afterOneRead.filter(\.isUnread).count, 2)

        // Mark all read clears remaining unread items.
        PartnerActivityFeed.markAllRead(afterOneRead.map(\.id), defaults: defaults)
        let afterAllRead = await PartnerActivityFeed.fetchFromStore(
            container: context.container,
            readIDs: PartnerActivityFeed.readIDs(defaults: defaults)
        )
        XCTAssertEqual(afterAllRead.filter(\.isUnread).count, 0)
    }

    func testPartnerAvatarResolverReturnsPartnerKeyFaceObservation() async throws {
        let context = try makeContext()
        let photo = MediaItem(id: "p-face", captureDate: .now, title: "Portrait")
        let partner = Person(id: "person-partner", name: "Alex")
        let face1 = FaceObservation(
            id: "face-1",
            mediaID: "p-face",
            rect: (x: 0.2, y: 0.2, w: 0.3, h: 0.3),
            embedding: Data([0x01]),
            cropData: Data([0x02]),
            quality: 0.8,
            personID: "person-partner"
        )
        let face2 = FaceObservation(
            id: "face-2",
            mediaID: "p-face",
            rect: (x: 0.4, y: 0.2, w: 0.3, h: 0.3),
            embedding: Data([0x03]),
            cropData: Data([0x04]),
            quality: 0.9,
            personID: "person-partner"
        )
        context.insert(photo)
        context.insert(partner)
        context.insert(face1)
        context.insert(face2)
        try context.save()

        let store = LibraryStore()
        store.start(context: context)

        PeopleRelationStore.set(.kind(.partner), for: "person-partner", defaults: defaults)
        PeopleStoreActions.setKeyFace("face-2", for: "person-partner", defaults: defaults)

        let resolved = await PartnerAvatarResolver.resolve(store: store, decisions: defaults)
        XCTAssertEqual(resolved?.id, "face-2")
    }
}
