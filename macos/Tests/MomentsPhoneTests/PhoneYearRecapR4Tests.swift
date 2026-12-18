import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

final class PhoneYearRecapR4Tests: XCTestCase {
    private var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return cal
    }

    private func makeDate(_ y: Int, _ m: Int, _ d: Int) -> Date {
        utcCalendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    func testChaptersModeOrderAndLocalizedLabels() {
        XCTAssertEqual(PhoneChaptersMode.allCases, [.shelf, .recap])
        XCTAssertFalse(PhoneChaptersMode.shelf.label.isEmpty)
        XCTAssertFalse(PhoneChaptersMode.recap.label.isEmpty)
        XCTAssertNotEqual(PhoneChaptersMode.shelf.label, PhoneChaptersMode.recap.label)
    }

    func testDecJanHintShowsOnShelfOnlyAndRespectsDismissalPerYear() {
        let suiteName = "test.phone.recap.hint.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suiteName)!
        defer { store.removePersistentDomain(forName: suiteName) }

        let available: Set<Int> = [2025, 2026]

        // Dec 2026 -> 2026 recap on chaptersShelf
        let decHint = PhoneYearRecapHintStore.activeHint(
            availableYears: available, surface: .chaptersShelf,
            date: makeDate(2026, 12, 18), calendar: utcCalendar, store: store
        )
        XCTAssertEqual(decHint?.year, 2026)

        // Jan 2027 -> previous year (2026) recap
        let janHint = PhoneYearRecapHintStore.activeHint(
            availableYears: available, surface: .chaptersShelf,
            date: makeDate(2027, 1, 10), calendar: utcCalendar, store: store
        )
        XCTAssertEqual(janHint?.year, 2026)

        // Feb–Nov -> hidden
        for month in 2...11 {
            XCTAssertNil(PhoneYearRecapHintStore.activeHint(
                availableYears: available, surface: .chaptersShelf,
                date: makeDate(2026, month, 15), calendar: utcCalendar, store: store
            ))
        }

        // Never duplicates on Recent's Today card
        XCTAssertNil(PhoneYearRecapHintStore.activeHint(
            availableYears: available, surface: .recentTodayCard,
            date: makeDate(2026, 12, 20), calendar: utcCalendar, store: store
        ))

        // Dismissing 2026 hides 2026 without affecting 2025
        PhoneYearRecapHintStore.dismiss(year: 2026, in: store)
        XCTAssertEqual(PhoneYearRecapHintStore.dismissedYears(from: store), [2026])
        XCTAssertNil(PhoneYearRecapHintStore.activeHint(
            availableYears: available, surface: .chaptersShelf,
            date: makeDate(2026, 12, 20), calendar: utcCalendar, store: store
        ))
        let priorYearHint = PhoneYearRecapHintStore.activeHint(
            availableYears: available, surface: .chaptersShelf,
            date: makeDate(2025, 12, 20), calendar: utcCalendar, store: store
        )
        XCTAssertEqual(priorYearHint?.year, 2025)
    }

    func testReferenceDateParsesValidTestDateArgumentAndIgnoresInvalidDates() {
        let valid = PhoneYearRecapHintStore.referenceDate(
            arguments: ["MomentsPhone", PhoneYearRecapHintStore.testDateArgument, "2026-12-24"],
            calendar: utcCalendar
        )
        let comps = utcCalendar.dateComponents([.year, .month, .day], from: valid)
        XCTAssertEqual(comps.year, 2026)
        XCTAssertEqual(comps.month, 12)
        XCTAssertEqual(comps.day, 24)

        let invalid = PhoneYearRecapHintStore.referenceDate(
            arguments: ["MomentsPhone", PhoneYearRecapHintStore.testDateArgument, "2026-02-30"],
            calendar: utcCalendar
        )
        XCTAssertLessThan(abs(invalid.timeIntervalSinceNow), 60)
    }

    func testBuildProducesYearRecapAndAllThreeSmartCollectionsReusingMomentsCore() async throws {
        let couple = RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner")
        let moments: [RecapMomentInput] = [
            RecapMomentInput(
                id: "p-kyoto-1", captureDate: makeDate(2026, 10, 12), localDayKey: "2026-10-12",
                isOwnFavorite: true, isPartnerFavorite: true,
                hasOwnMemory: true, hasPartnerMemory: true, ownReplyCount: 1, partnerReplyCount: 2,
                featuredMemoryText: "Evening walk along the Kamo River.",
                countryKey: "JP", cityName: "Kyoto", chapterID: "ch-kyoto",
                personIDs: ["me", "partner"], isChapterCover: true
            ),
            RecapMomentInput(
                id: "p-lisbon-1", captureDate: makeDate(2026, 4, 8), localDayKey: "2026-04-08",
                isOwnFavorite: true, isPartnerFavorite: false,
                hasOwnMemory: true, hasPartnerMemory: false, partnerReplyCount: 1,
                featuredMemoryText: "Tram 28 up the hill.",
                countryKey: "PT", cityName: "Lisbon", chapterID: "ch-lisbon",
                personIDs: ["me", "partner"]
            ),
            RecapMomentInput(
                id: "p-paris-2025", captureDate: makeDate(2025, 6, 3), localDayKey: "2025-06-03",
                isOwnFavorite: true, isPartnerFavorite: true,
                hasOwnMemory: false, hasPartnerMemory: false,
                countryKey: "FR", cityName: "Paris", chapterID: "ch-paris",
                personIDs: ["me"]
            ),
            // Screenshots and deleted items must be excluded by MomentsCore.
            RecapMomentInput(
                id: "p-shot", captureDate: makeDate(2026, 5, 1), localDayKey: "2026-05-01",
                isScreenshot: true, isOwnFavorite: true, isPartnerFavorite: true,
                personIDs: ["me", "partner"]
            ),
            RecapMomentInput(
                id: "p-deleted", captureDate: makeDate(2026, 5, 2), localDayKey: "2026-05-02",
                isDeleted: true, isOwnFavorite: true, isPartnerFavorite: true,
                personIDs: ["me", "partner"]
            ),
        ]

        let input = PhoneRecapBuildInput(moments: moments, couple: couple, calendar: utcCalendar)
        let built2026 = await PhoneRecapBuilder.buildAsync(input: input, requestedYear: nil)
        let snap2026 = try XCTUnwrap(built2026)

        XCTAssertEqual(snap2026.availableYears, [2026, 2025])
        XCTAssertEqual(snap2026.selectedYear, 2026)
        XCTAssertEqual(snap2026.recap?.summary.year, 2026)
        XCTAssertEqual(snap2026.recap?.summary.countryCount, 2)
        XCTAssertEqual(snap2026.recap?.summary.cityCount, 2)
        XCTAssertEqual(snap2026.recap?.summary.memoryCount, 3)
        XCTAssertEqual(snap2026.recap?.months.map(\.month), [4, 10])

        let byKind = Dictionary(uniqueKeysWithValues: snap2026.collections.map { ($0.kind, $0) })
        XCTAssertEqual(byKind[.bothOfUsInFrame]?.photoIDs, ["p-kyoto-1", "p-lisbon-1"])
        XCTAssertEqual(byKind[.bothFavorited]?.photoIDs, ["p-kyoto-1", "p-paris-2025"])
        XCTAssertEqual(byKind[.fullOfStories]?.photoIDs, ["p-kyoto-1", "p-lisbon-1"])

        // Requesting 2025 switches the year recap while keeping all-years smart collections intact.
        let snap2025 = PhoneRecapBuilder.build(input: input, requestedYear: 2025)
        XCTAssertEqual(snap2025.selectedYear, 2025)
        XCTAssertEqual(snap2025.recap?.summary.cityCount, 1)
        XCTAssertEqual(snap2025.recap?.summary.cities, ["Paris"])

        // Requesting an unavailable year falls back to the newest year.
        let fallback = PhoneRecapBuilder.build(input: input, requestedYear: 1999)
        XCTAssertEqual(fallback.selectedYear, 2026)
    }

    func testCoupleRelationsNotSetEmptyReasonAndEmptyLibraryBehavior() {
        let empty = PhoneRecapBuilder.build(input: PhoneRecapBuildInput(moments: [], calendar: utcCalendar), requestedYear: nil)
        XCTAssertTrue(empty.availableYears.isEmpty)
        XCTAssertNil(empty.selectedYear)
        XCTAssertNil(empty.recap)
        XCTAssertEqual(empty.collections.count, 3)

        let twoOfUs = empty.collections.first { $0.kind == .bothOfUsInFrame }
        XCTAssertEqual(twoOfUs?.emptyReason, .coupleRelationsNotSet)
        XCTAssertEqual(twoOfUs?.emptyMessageKey, SmartCollectionsPolicy.default.copy(for: .bothOfUsInFrame).setupRequiredMessageKey)

        let bothFav = empty.collections.first { $0.kind == .bothFavorited }
        XCTAssertEqual(bothFav?.emptyReason, .noMatchingMoments)
    }

    func testSummarySentenceAndFormattingHelpers() throws {
        let multiRecap = try XCTUnwrap(YearRecapBuilder.build(
            year: 2026,
            from: [
                RecapMomentInput(id: "m1", captureDate: makeDate(2026, 2, 10), localDayKey: "2026-02-10", hasOwnMemory: true, cityName: "Lisbon"),
                RecapMomentInput(id: "m2", captureDate: makeDate(2026, 10, 12), localDayKey: "2026-10-12", hasPartnerMemory: true, cityName: "Kyoto"),
            ],
            calendar: utcCalendar
        ))
        let zh = Locale(identifier: "zh-Hans")
        let en = Locale(identifier: "en")
        let sentenceEn = PhoneRecapBuilder.summarySentence(multiRecap.summary, locale: en)
        let sentenceZh = PhoneRecapBuilder.summarySentence(multiRecap.summary, locale: zh)
        XCTAssertTrue(sentenceEn.contains("Lisbon") && sentenceEn.contains("Kyoto") && sentenceEn.contains("2"))
        XCTAssertTrue(sentenceZh.contains("Lisbon") && sentenceZh.contains("Kyoto") && sentenceZh.contains("2"))

        let noCityRecap = try XCTUnwrap(YearRecapBuilder.build(
            year: 2026,
            from: [
                RecapMomentInput(id: "n1", captureDate: makeDate(2026, 5, 1), localDayKey: "2026-05-01"),
                RecapMomentInput(id: "n2", captureDate: makeDate(2026, 5, 2), localDayKey: "2026-05-02"),
            ],
            calendar: utcCalendar
        ))
        XCTAssertTrue(PhoneRecapBuilder.summarySentence(noCityRecap.summary, locale: en).contains("2"))
        XCTAssertFalse(PhoneRecapBuilder.momentCountText(3, locale: zh).isEmpty)
        XCTAssertFalse(PhoneRecapBuilder.monthLabel(10, locale: zh).isEmpty)
    }

    func testWritersMappingSectionHeadingAndTaskKey() {
        let both = RecapMomentInput(id: "1", hasOwnMemory: true, hasPartnerMemory: true)
        let me = RecapMomentInput(id: "2", hasOwnMemory: true, hasPartnerMemory: false)
        let partner = RecapMomentInput(id: "3", hasOwnMemory: false, hasPartnerMemory: true)
        let none = RecapMomentInput(id: "4", hasOwnMemory: false, hasPartnerMemory: false)

        XCTAssertEqual(PhoneSmartCollectionsView.writers(for: both), .both)
        XCTAssertEqual(PhoneSmartCollectionsView.writers(for: me), .me)
        XCTAssertEqual(PhoneSmartCollectionsView.writers(for: partner), .partner)
        XCTAssertNil(PhoneSmartCollectionsView.writers(for: none))
        XCTAssertNil(PhoneSmartCollectionsView.writers(for: nil))

        let datedHeading = PhoneSmartCollectionsView.sectionHeading(year: 2026, countText: "3 moments")
        XCTAssertTrue(datedHeading.contains("2026") && datedHeading.contains("3 moments"))
        let undatedHeading = PhoneSmartCollectionsView.sectionHeading(year: nil, countText: "2 moments")
        XCTAssertTrue(undatedHeading.contains("2 moments"))

        let baseKey = PhoneRecapBuilder.dataTaskKey(shelfRev: 1, decisionRev: 1, favRev: 1, commentsRev: 1, peopleRev: 1, ritualsEnabled: true)
        XCTAssertNotEqual(baseKey, PhoneRecapBuilder.dataTaskKey(shelfRev: 2, decisionRev: 1, favRev: 1, commentsRev: 1, peopleRev: 1, ritualsEnabled: true))
        XCTAssertNotEqual(baseKey, PhoneRecapBuilder.dataTaskKey(shelfRev: 1, decisionRev: 1, favRev: 2, commentsRev: 1, peopleRev: 1, ritualsEnabled: true))
        XCTAssertNotEqual(baseKey, PhoneRecapBuilder.dataTaskKey(shelfRev: 1, decisionRev: 1, favRev: 1, commentsRev: 1, peopleRev: 1, ritualsEnabled: false))
    }

    func testSealedBlindBoxPartnerMemoryAndRepliesAreMaskedUntilOwnMemoryWritten() throws {
        let secret = "Secret surprise birthday dinner by the harbor"
        let partnerMem = TimelineMemorySnippet(
            id: "p1-m0", text: secret, authorRaw: "partner", isOwn: false,
            memoryID: "mem-partner-sealed", isSealedUntilBothWritten: true
        )
        let reply = PhoneComment(
            id: "c1", memoryID: "mem-partner-sealed", parentCommentID: nil,
            text: "Reply text", isOwn: true, createdAt: makeDate(2026, 10, 12), updatedAt: makeDate(2026, 10, 12)
        )
        func makeChapter(memories: [TimelineMemorySnippet]) -> PhoneRecapRawInput.ChapterEntry {
            let date = makeDate(2026, 10, 12)
            let item = TimelineItemSnapshot(id: "p1", date: date, memories: memories, dayKey: "2026-10-12")
            let place = TimelinePlace(id: "pl1", date: date, name: "Kyoto", cityName: "Kyoto", items: [item])
            let day = TimelineDay(id: "d1", date: date, events: [.place(place)])
            let trip = TimelineTrip(id: "ch1", name: "Kyoto", days: [day], startDate: date)
            return .init(id: "ch1", coverIDs: ["p1"], chapter: trip)
        }

        // Before own memory is written: sealed partner text and replies must stay hidden.
        let sealedRaw = PhoneRecapRawInput(
            chapters: [makeChapter(memories: [partnerMem])],
            commentsByMemory: ["mem-partner-sealed": [reply]],
            calendar: utcCalendar, ritualsEnabled: true
        )
        let sealedInput = try XCTUnwrap(PhoneRecapBuilder.assembleInput(from: sealedRaw))
        let sealedSnap = PhoneRecapBuilder.build(input: sealedInput, requestedYear: 2026)
        XCTAssertNil(sealedSnap.momentByID["p1"]?.featuredMemoryText, "Sealed partner text must never leak into recap snippet")
        XCTAssertEqual(sealedSnap.momentByID["p1"]?.ownReplyCount, 0, "Replies under sealed partner memory must be withheld")
        XCTAssertNil(sealedSnap.recap?.months.first?.highlightSnippet, "Sealed partner text must not leak into month card highlight")
        let sealedStories = sealedSnap.collections.first { $0.kind == .fullOfStories }
        XCTAssertEqual(sealedStories?.photoIDs, [], "Replies under sealed partner memory must not qualify photo for Full of Stories")

        // Once own memory is written: blind box opens, text and replies become visible.
        let ownMem = TimelineMemorySnippet(id: "p1-m1", text: "My own memory", authorRaw: "me", isOwn: true, memoryID: "mem-own")
        let revealedRaw = PhoneRecapRawInput(
            chapters: [makeChapter(memories: [partnerMem, ownMem])],
            commentsByMemory: ["mem-partner-sealed": [reply]],
            calendar: utcCalendar, ritualsEnabled: true
        )
        let revealedInput = try XCTUnwrap(PhoneRecapBuilder.assembleInput(from: revealedRaw))
        let revealedSnap = PhoneRecapBuilder.build(input: revealedInput, requestedYear: 2026)
        XCTAssertEqual(revealedSnap.momentByID["p1"]?.featuredMemoryText, secret)
        XCTAssertEqual(revealedSnap.momentByID["p1"]?.ownReplyCount, 1)
        let revealedStories = revealedSnap.collections.first { $0.kind == .fullOfStories }
        XCTAssertEqual(revealedStories?.photoIDs, ["p1"])
    }

    func testBuildRawAsyncHonorsCancellationAndYearSwitchReusesCachedBase() async throws {
        let d26 = makeDate(2026, 6, 1)
        let d25 = makeDate(2025, 6, 1)
        let item2026 = TimelineItemSnapshot(id: "p26", date: d26, dayKey: "2026-06-01")
        let item2025 = TimelineItemSnapshot(id: "p25", date: d25, dayKey: "2025-06-01")
        let trip = TimelineTrip(id: "ch", name: "Trips", days: [
            TimelineDay(id: "d26", date: d26, events: [.place(TimelinePlace(id: "pl26", date: d26, name: "Kyoto", cityName: "Kyoto", items: [item2026]))]),
            TimelineDay(id: "d25", date: d25, events: [.place(TimelinePlace(id: "pl25", date: d25, name: "Paris", cityName: "Paris", items: [item2025]))]),
        ], startDate: d25)
        let raw = PhoneRecapRawInput(chapters: [.init(id: "ch", coverIDs: [], chapter: trip)], calendar: utcCalendar)

        // Pre-cancelled caller propagates cancellation into detached task and returns nil.
        let cancelledTask = Task<PhoneRecapSnapshot?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return await PhoneRecapBuilder.buildRawAsync(raw: raw, requestedYear: nil)
        }
        let cancelledResult = await cancelledTask.value
        XCTAssertNil(cancelledResult)

        // Normal build + year switch reuses cached base without re-scanning library.
        let built2026 = await PhoneRecapBuilder.buildRawAsync(raw: raw, requestedYear: nil)
        let snap2026 = try XCTUnwrap(built2026)
        XCTAssertEqual(snap2026.selectedYear, 2026)
        let built2025 = await PhoneRecapBuilder.buildYearAsync(year: 2025, from: snap2026.base)
        let recap2025 = try XCTUnwrap(built2025)
        XCTAssertEqual(recap2025.summary.year, 2025)
        XCTAssertEqual(recap2025.summary.cities, ["Paris"])
    }

    @MainActor
    func testPartnerFavoriteCacheInvalidationAndImmediateUnfavoriteFreshness() async throws {
        let wasEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasEnabled }

        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await session.shelf.refresh() && session.shelf.isBuilt && !session.shelf.cards.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let firstPhotoID = try XCTUnwrap(session.shelf.cards.first?.coverPhotoIDs.first)

        // Mark favorited by both local user and partner, then rebuild shelf so shelf.isMergedFavorite caches true.
        let revBeforeFav = session.actions.syncedFavoritesRevision
        XCTAssertTrue(session.actions.setFavorite(true, for: firstPhotoID))
        XCTAssertNotEqual(session.actions.syncedFavoritesRevision, revBeforeFav)
        let item = try XCTUnwrap(session.store.liveItem(id: firstPhotoID))
        session.container.mainContext.insert(Favorite(mediaID: firstPhotoID, accountID: "partner-account-r4-test", isFavorite: true, mediaItem: item))
        try session.container.mainContext.save()
        _ = await session.shelf.refresh()

        let partnerIDs = session.actions.partnerFavoritePhotoIDs()
        XCTAssertTrue(partnerIDs.contains(firstPhotoID))

        let rawFav = PhoneRecapBuilder.captureRawInput(shelf: session.shelf, actions: session.actions, people: session.people, calendar: utcCalendar)
        let builtFav = await PhoneRecapBuilder.buildRawAsync(raw: rawFav, requestedYear: nil)
        let snapFav = try XCTUnwrap(builtFav)
        XCTAssertEqual(snapFav.collections.first { $0.kind == .bothFavorited }?.photoIDs, [firstPhotoID])

        // Local unfavorite WITHOUT refreshing ChapterShelf must drop the photo from Both Favorited immediately.
        XCTAssertTrue(session.actions.setFavorite(false, for: firstPhotoID))
        let rawUnfav = PhoneRecapBuilder.captureRawInput(shelf: session.shelf, actions: session.actions, people: session.people, calendar: utcCalendar)
        let builtUnfav = await PhoneRecapBuilder.buildRawAsync(raw: rawUnfav, requestedYear: nil)
        let snapUnfav = try XCTUnwrap(builtUnfav)
        XCTAssertEqual(snapUnfav.collections.first { $0.kind == .bothFavorited }?.photoIDs, [], "Stale shelf.isMergedFavorite must not keep unfavorited photo in Both Favorited")

        // Changing localAccountID must invalidate partnerFavoritePhotoIDs cache (fails if cache key hardcodes "partner").
        XCTAssertFalse(
            session.actions.partnerFavoritePhotoIDs(localAccountID: "partner-account-r4-test").contains(firstPhotoID),
            "partnerFavoritePhotoIDs cache key must invalidate when local account ID changes"
        )
        // Re-querying with default localID must re-populate partner favorite cleanly.
        XCTAssertTrue(session.actions.partnerFavoritePhotoIDs().contains(firstPhotoID))
    }
}
