import Foundation
import XCTest
@testable import MomentsCore

final class SmartCollectionsBuilderTests: XCTestCase {
    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }

    func testBuildAllReturnsThreeCollectionsInDefaultOrderWithWarmCopy() {
        let couple = RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner")
        let moments: [RecapMomentInput] = [
            // Both in frame + both favorited + both wrote memories (2026)
            RecapMomentInput(
                id: "m1", localDayKey: "2026-10-14",
                isOwnFavorite: true, isPartnerFavorite: true,
                hasOwnMemory: true, hasPartnerMemory: true,
                personIDs: ["me", "partner"]
            ),
            // Both in frame (2025), only own favorite, own memory + partner reply
            RecapMomentInput(
                id: "m2", localDayKey: "2025-12-22",
                isOwnFavorite: true, isPartnerFavorite: false,
                hasOwnMemory: true, hasPartnerMemory: false, partnerReplyCount: 1,
                personIDs: ["me", "partner", "friend"]
            ),
            // Partner memory + own reply (2026), both favorited, only partner in frame
            RecapMomentInput(
                id: "m3", localDayKey: "2026-07-02",
                isOwnFavorite: true, isPartnerFavorite: true,
                hasOwnMemory: false, hasPartnerMemory: true, ownReplyCount: 1,
                personIDs: ["partner"]
            ),
            // Single-author memory with self-reply only -> excluded from Full of Stories by default
            RecapMomentInput(
                id: "m4", localDayKey: "2026-05-10",
                hasOwnMemory: true, ownReplyCount: 2,
                personIDs: ["me"]
            ),
            // Deleted & screenshot must never appear
            RecapMomentInput(
                id: "del", localDayKey: "2026-10-15", isDeleted: true,
                isOwnFavorite: true, isPartnerFavorite: true,
                hasOwnMemory: true, hasPartnerMemory: true,
                personIDs: ["me", "partner"]
            ),
            RecapMomentInput(
                id: "shot", localDayKey: "2026-10-15", isScreenshot: true,
                isOwnFavorite: true, isPartnerFavorite: true,
                hasOwnMemory: true, hasPartnerMemory: true,
                personIDs: ["me", "partner"]
            ),
        ]

        let results = SmartCollectionsBuilder.buildAll(from: moments, couple: couple, calendar: utcCalendar)
        XCTAssertEqual(results.map(\.kind), [.bothOfUsInFrame, .bothFavorited, .fullOfStories])

        // The Two of Us: m1 (2026), m2 (2025)
        let together = results[0]
        XCTAssertEqual(together.copy.titleKey, "The Two of Us")
        XCTAssertEqual(together.copy.stringTable, "Review")
        XCTAssertEqual(together.photoIDs, ["m1", "m2"])
        XCTAssertEqual(together.yearSections.map(\.year), [2026, 2025])
        XCTAssertEqual(together.coverPhotoID, "m1")
        XCTAssertEqual(together.emptyReason, .none)

        // Both Favorited: m1, m3
        let favorited = results[1]
        XCTAssertEqual(favorited.copy.titleKey, "Both Favorited")
        XCTAssertEqual(favorited.photoIDs, ["m1", "m3"])

        // Full of Stories: m1, m3, m2 (newest first)
        let stories = results[2]
        XCTAssertEqual(stories.copy.titleKey, "Full of Stories")
        XCTAssertEqual(stories.photoIDs, ["m1", "m3", "m2"])
    }

    func testYearScopeFiltersCollectionsToSingleYear() {
        let couple = RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner")
        let moments: [RecapMomentInput] = [
            RecapMomentInput(id: "y26", localDayKey: "2026-03-01", personIDs: ["me", "partner"]),
            RecapMomentInput(id: "y25", localDayKey: "2025-03-01", personIDs: ["me", "partner"]),
            RecapMomentInput(id: "undated", personIDs: ["me", "partner"]),
        ]

        let scoped = SmartCollectionsBuilder.build(
            .bothOfUsInFrame, from: moments, couple: couple, year: 2026, calendar: utcCalendar
        )
        XCTAssertEqual(scoped.photoIDs, ["y26"])
        XCTAssertEqual(scoped.yearSections.map(\.year), [2026])

        let allYears = SmartCollectionsBuilder.build(
            .bothOfUsInFrame, from: moments, couple: couple, year: nil, calendar: utcCalendar
        )
        XCTAssertEqual(allYears.photoIDs, ["y26", "y25", "undated"])
        XCTAssertEqual(allYears.yearSections.map(\.year), [2026, 2025])
    }

    func testMissingOrIdenticalCoupleRelationsReportsCoupleNotSet() {
        let moments = [RecapMomentInput(id: "p1", localDayKey: "2026-06-01", personIDs: ["me"])]

        let missingPartner = SmartCollectionsBuilder.build(
            .bothOfUsInFrame, from: moments, couple: RecapCouplePeople(mePersonID: "me"), calendar: utcCalendar
        )
        XCTAssertTrue(missingPartner.isEmpty)
        XCTAssertEqual(missingPartner.emptyReason, .coupleRelationsNotSet)

        let samePerson = SmartCollectionsBuilder.build(
            .bothOfUsInFrame, from: moments,
            couple: RecapCouplePeople(mePersonID: "me", partnerPersonID: "me"), calendar: utcCalendar
        )
        XCTAssertTrue(samePerson.isEmpty)
        XCTAssertEqual(samePerson.emptyReason, .coupleRelationsNotSet)
    }

    func testSingleAuthorMultiReplyPolicyToggle() {
        let couple = RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner")
        let moments = [
            RecapMomentInput(id: "solo-story", localDayKey: "2026-08-01", hasOwnMemory: true, ownReplyCount: 2)
        ]

        XCTAssertTrue(SmartCollectionsBuilder.build(
            .fullOfStories, from: moments, couple: couple, calendar: utcCalendar
        ).isEmpty)

        var relaxed = SmartCollectionsPolicy.default
        relaxed.requireTwoPersonStory = false
        relaxed.minimumRepliesForSingleAuthorStory = 2
        let built = SmartCollectionsBuilder.build(
            .fullOfStories, from: moments, couple: couple, calendar: utcCalendar, policy: relaxed
        )
        XCTAssertEqual(built.photoIDs, ["solo-story"])
    }
}
