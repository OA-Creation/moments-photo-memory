import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

final class SmartCollectionsAndShareBannerTests: XCTestCase {
    private var fixedCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }

    private func fixedDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        fixedCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "moments.test.smartRecap.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    @MainActor
    func testYearRecapLoaderBuildsAllThreeSmartCollectionsOffMainWithExpectedRules() async throws {
        let container = try ModelContainer(
            for: MediaItem.self, Memory.self, Comment.self, Favorite.self, Place.self, Trip.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let city = Place(id: "city-kyoto", name: "Kyoto", kind: .city, latitude: 35.01, longitude: 135.76)

        // p1: both in frame, both favorited, own memory + partner reply (2026)
        let p1 = MediaItem(
            id: "sc-p1", captureDate: fixedDate(2026, 10, 14),
            latitude: 35.01, longitude: 135.76, kind: .photo, width: 1200, height: 900,
            title: "Kyoto Walk", place: city, localDayKey: "2026-10-14"
        )

        // p2: both in frame, own fav only, own memory only (no partner reply) (2025)
        let p2 = MediaItem(
            id: "sc-p2", captureDate: fixedDate(2025, 5, 2),
            kind: .photo, width: 1200, height: 900, title: "Spring", localDayKey: "2025-05-02"
        )

        // p3: screenshot (must be excluded from all smart collections)
        let p3 = MediaItem(
            id: "sc-p3-shot", captureDate: fixedDate(2026, 10, 15),
            kind: .photo, width: 1200, height: 900, isScreenshot: true, title: "Shot", localDayKey: "2026-10-15"
        )

        let m1Own = Memory(id: "m1-own", text: "Golden gingko leaves.", author: .me, createdAt: fixedDate(2026, 10, 14, hour: 18), mediaItem: p1)
        let c1Partner = Comment(id: "c1-partner", memoryID: m1Own.id, text: "Best walk of the trip.", authorAccountID: "partner-1")
        let m2Own = Memory(id: "m2-own", text: "Solo note.", author: .me, createdAt: fixedDate(2025, 5, 2, hour: 18), mediaItem: p2)
        let f1Own = Favorite(mediaID: p1.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: p1)
        let f1Partner = Favorite(mediaID: p1.id, accountID: "partner-1", isFavorite: true, mediaItem: p1)
        let f2Own = Favorite(mediaID: p2.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: p2)
        let f3Own = Favorite(mediaID: p3.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: p3)
        let f3Partner = Favorite(mediaID: p3.id, accountID: "partner-1", isFavorite: true, mediaItem: p3)

        context.insert(city)
        for item in [p1, p2, p3] { context.insert(item) }
        context.insert(m1Own)
        context.insert(c1Partner)
        context.insert(m2Own)
        for fav in [f1Own, f1Partner, f2Own, f3Own, f3Partner] { context.insert(fav) }
        try context.save()

        let loaded = await YearRecapLoader.loadPageFromContainer(
            container: container,
            requestedYear: 2026,
            couple: RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner"),
            myPhotoIDs: [p1.id, p2.id, p3.id],
            partnerPhotoIDs: [p1.id, p2.id, p3.id],
            calendar: fixedCalendar
        )

        let byKind = Dictionary(uniqueKeysWithValues: loaded.smartCollections.map { ($0.kind, $0) })
        let together = try XCTUnwrap(byKind[.bothOfUsInFrame])
        XCTAssertEqual(together.photoIDs, [p1.id, p2.id])
        XCTAssertEqual(together.yearSections.map(\.year), [2026, 2025])
        XCTAssertEqual(together.coverPhotoID, p1.id)

        let bothFav = try XCTUnwrap(byKind[.bothFavorited])
        XCTAssertEqual(bothFav.photoIDs, [p1.id])

        let stories = try XCTUnwrap(byKind[.fullOfStories])
        XCTAssertEqual(stories.photoIDs, [p1.id])

        XCTAssertEqual(loaded.momentByID[p1.id]?.featuredMemoryText, "Golden gingko leaves.")
        XCTAssertEqual(loaded.momentByID[p1.id]?.cityName, "Kyoto")

        // Without couple relations set, bothOfUsInFrame explains setup instead of matching.
        let noCouple = await YearRecapLoader.loadPageFromContainer(
            container: container,
            requestedYear: 2026,
            couple: RecapCouplePeople(),
            calendar: fixedCalendar
        )
        let unconfigured = try XCTUnwrap(noCouple.smartCollections.first { $0.kind == .bothOfUsInFrame })
        XCTAssertEqual(unconfigured.emptyReason, .coupleRelationsNotSet)
        XCTAssertEqual(unconfigured.emptyMessageKey, SmartCollectionsPolicy.defaultCopy(for: .bothOfUsInFrame).setupRequiredMessageKey)
    }

    func testShareSuggestionBannerRuleAndLocalDecisionDismissalPersistence() throws {
        let store = makeDefaults()
        let couple = RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner")

        let sharedTrip = SmartShareSuggestionLoader.ChapterCandidate(
            id: "trip-shared", title: "Kamakura", isShared: true,
            startDate: fixedDate(2026, 11, 1), endDate: fixedDate(2026, 11, 3),
            photoIDs: ["s1", "s2"]
        )
        let kyotoTrip = SmartShareSuggestionLoader.ChapterCandidate(
            id: "trip-kyoto", title: "Kyoto", isShared: false,
            startDate: fixedDate(2026, 10, 10), endDate: fixedDate(2026, 10, 14),
            photoIDs: ["k1", "k2", "k3", "k4"]
        )
        let sapporoTrip = SmartShareSuggestionLoader.ChapterCandidate(
            id: "trip-sapporo", title: "Sapporo", isShared: false,
            startDate: fixedDate(2026, 1, 10), endDate: fixedDate(2026, 1, 12),
            photoIDs: ["w1", "w2"]
        )
        let candidates = [sharedTrip, sapporoTrip, kyotoTrip]

        // Unavailable sharing hides the banner completely.
        XCTAssertNil(SmartShareSuggestionLoader.select(
            candidates: candidates, couple: couple,
            myPhotoIDs: ["s1", "s2", "k1", "k2", "w1", "w2"],
            partnerPhotoIDs: ["s1", "s2", "k1", "k2", "w1", "w2"],
            dismissedChapterIDs: [], isSharingAvailable: false
        ))

        // Picks newest eligible unshared trip (Kyoto over Sapporo; skips already-shared Kamakura).
        let first = try XCTUnwrap(SmartShareSuggestionLoader.select(
            candidates: candidates, couple: couple,
            myPhotoIDs: ["s1", "s2", "k1", "k2", "w1", "w2"],
            partnerPhotoIDs: ["s1", "s2", "k1", "k2", "w1", "w2"],
            dismissedChapterIDs: SmartShareSuggestionStore.dismissedChapterIDs(from: store),
            isSharingAvailable: true
        ))
        XCTAssertEqual(first.chapterID, "trip-kyoto")
        XCTAssertTrue(first.requiresUserConfirmation)

        // Dismissing persists under SmartShareSuggestionPolicy.dismissalDecisionKey and advances to Sapporo.
        let afterFirstDismiss = SmartShareSuggestionStore.dismiss(chapterID: "trip-kyoto", in: store)
        XCTAssertEqual(afterFirstDismiss, ["trip-kyoto"])
        XCTAssertEqual(SmartShareSuggestionStore.dismissedChapterIDs(from: store), ["trip-kyoto"])

        let second = try XCTUnwrap(SmartShareSuggestionLoader.select(
            candidates: candidates, couple: couple,
            myPhotoIDs: ["s1", "s2", "k1", "k2", "w1", "w2"],
            partnerPhotoIDs: ["s1", "s2", "k1", "k2", "w1", "w2"],
            dismissedChapterIDs: SmartShareSuggestionStore.dismissedChapterIDs(from: store),
            isSharingAvailable: true
        ))
        XCTAssertEqual(second.chapterID, "trip-sapporo")

        // Dismissing the last eligible trip hides the banner.
        _ = SmartShareSuggestionStore.dismiss(chapterID: "trip-sapporo", in: store)
        XCTAssertNil(SmartShareSuggestionLoader.select(
            candidates: candidates, couple: couple,
            myPhotoIDs: ["s1", "s2", "k1", "k2", "w1", "w2"],
            partnerPhotoIDs: ["s1", "s2", "k1", "k2", "w1", "w2"],
            dismissedChapterIDs: SmartShareSuggestionStore.dismissedChapterIDs(from: store),
            isSharingAvailable: true
        ))
    }

    @MainActor
    func testShareSuggestionDismissalPersistsThroughLocalDecisionModel() throws {
        let container = try ModelContainer(
            for: LocalDecision.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let decisions = LibraryDecisions()
        decisions.configure(container: container, importingFrom: nil)
        XCTAssertTrue(SmartShareSuggestionStore.dismissedChapterIDs(from: decisions).isEmpty)

        SmartShareSuggestionStore.dismiss(chapterID: "trip-kyoto", in: decisions)
        XCTAssertEqual(SmartShareSuggestionStore.dismissedChapterIDs(from: decisions), ["trip-kyoto"])
    }

    func testChapterBannerQueueEnforcesSingleSlotPriorityWithShareSuggestion() {
        XCTAssertEqual(
            ChapterBannerQueue.shelfBanner(
                hasNewPlace: false, isJudgeRunning: false, hasJudgeMisses: false,
                hasChapterQuestions: true, hasShareSuggestion: true
            ),
            .chapterQuestions
        )
        XCTAssertEqual(
            ChapterBannerQueue.shelfBanner(
                hasNewPlace: false, isJudgeRunning: false, hasJudgeMisses: false,
                hasChapterQuestions: false, hasShareSuggestion: true
            ),
            .shareSuggestion
        )
        XCTAssertNil(
            ChapterBannerQueue.shelfBanner(
                hasNewPlace: false, isJudgeRunning: false, hasJudgeMisses: false,
                hasChapterQuestions: false, hasShareSuggestion: false
            )
        )
    }

    func testLocalizedBannerAndSmartCollectionHeadingsFormatCleanly() throws {
        let couple = RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner")
        let chapter = ShareSuggestionChapterInput(
            id: "trip-kyoto", title: "Kyoto",
            photos: [
                ShareSuggestionPhotoInput(id: "p1", personIDs: ["me", "partner"]),
                ShareSuggestionPhotoInput(id: "p2", personIDs: ["me", "partner"])
            ]
        )
        let suggestion = try XCTUnwrap(SmartShareSuggestionEvaluator.evaluate(chapter, couple: couple))
        let copy = SmartShareSuggestionStore.bannerCopy(for: suggestion)
        XCTAssertTrue(copy.title.contains("Kyoto"))
        XCTAssertFalse(copy.title.contains("%@"))
        XCTAssertFalse(copy.detail.isEmpty)
        XCTAssertFalse(copy.confirm.isEmpty)
        XCTAssertFalse(copy.dismiss.isEmpty)

        let heading = SmartCollectionsDetailView.sectionHeading(year: 2026, countText: "3 moments")
        XCTAssertTrue(heading.contains("2026"))
        XCTAssertTrue(heading.contains("3 moments"))
        XCTAssertFalse(heading.contains("%"))

        let undated = SmartCollectionsDetailView.sectionHeading(year: nil, countText: "2 moments")
        XCTAssertTrue(undated.contains("2 moments"))
    }
}
