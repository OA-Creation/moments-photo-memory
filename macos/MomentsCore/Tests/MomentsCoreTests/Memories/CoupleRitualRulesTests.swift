import Foundation
import XCTest
@testable import MomentsCore

final class CoupleRitualRulesTests: XCTestCase {
    private var utcCalendar: Calendar {
        CalendarDay.utcGregorianCalendar
    }

    private func calendar(identifier: Calendar.Identifier = .gregorian, timeZoneID: String) throws -> Calendar {
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: timeZoneID), "Invalid time zone: \(timeZoneID)")
        return calendar
    }

    private func isoDate(_ iso: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return try XCTUnwrap(formatter.date(from: iso), "Invalid ISO date: \(iso)")
    }

    // MARK: - Policy Defaults

    func testDefaultPolicyMatchesApprovedDecisions() {
        let policy = CoupleRitualPolicy.default

        XCTAssertEqual(policy.enabledStamps.count, 5)
        XCTAssertEqual(policy.enabledStamps, [.love, .laughed, .hug, .iRememberToo, .wantToGoAgain])
        XCTAssertEqual(policy.maxStampsPerAuthorPerMemory, 1)
        XCTAssertFalse(policy.stampsSendPushNotification)
        XCTAssertFalse(policy.blindBoxEnabledByDefault)
        XCTAssertEqual(
            policy.blindBoxMaskedPreviewSurfaces,
            [.gridPreview, .recentFeed, .chapterRead]
        )
        XCTAssertFalse(policy.blindBoxMaskedPreviewSurfaces.contains(.detail))
        XCTAssertTrue(policy.daysTogetherStartsAtOne)
        XCTAssertEqual(policy.anniversaryApproachingDays, 7)
        XCTAssertFalse(policy.milestoneRemindersEnabledByDefault)
        XCTAssertEqual(policy.roundDayMilestoneStep, 100)
        XCTAssertEqual(policy.timeCapsuleUndoWindow, 86_400)
        XCTAssertFalse(policy.timeCapsuleAuthorCanPeekWhileSealed)
        XCTAssertFalse(policy.timeCapsulePartnerCanPeekWhileSealed)

        // Approved English copy keys verbatim from P-Couple-A trilingual table.
        XCTAssertEqual(
            policy.copyKeys.sealedPartnerPreview,
            "Already written — yours and theirs open together"
        )
        XCTAssertEqual(
            policy.copyKeys.timeCapsuleSealedPreview,
            "Sealed in a time capsule until it’s ready"
        )
        XCTAssertEqual(
            policy.copyKeys.timeCapsuleReadyToOpenPreview,
            "Ready to open today"
        )
        XCTAssertEqual(
            MemoryStampKind.allCases.map { $0.labelKey(in: policy) },
            ["Loved", "Made me smile", "Warm hug", "I remember too", "Let’s go back"]
        )
    }

    // MARK: - 5 Heart Stamps

    func testStampCatalogHasFiveStableCodableKindsAndNoPush() throws {
        XCTAssertEqual(MemoryStampKind.allCases.count, 5)
        XCTAssertFalse(MemoryStampRules.shouldSendPushNotification())

        var customPolicy = CoupleRitualPolicy.default
        customPolicy.copyKeys.stampLove = "Adored"
        XCTAssertEqual(MemoryStampKind.love.labelKey(in: customPolicy), "Adored")

        let rawValues = Set(MemoryStampKind.allCases.map(\.rawValue))
        XCTAssertEqual(rawValues.count, 5)
        for kind in MemoryStampKind.allCases {
            XCTAssertFalse(kind.defaultSymbolName.isEmpty)
            XCTAssertFalse(kind.labelKey().isEmpty)
            let data = try JSONEncoder().encode(kind)
            let decoded = try JSONDecoder().decode(MemoryStampKind.self, from: data)
            XCTAssertEqual(decoded, kind)
        }
    }

    func testStampToggleAddsReplacesRemovesAndPreservesPartnerStamp() throws {
        let t1 = try isoDate("2026-12-16T10:00:00Z")
        let t2 = try isoDate("2026-12-16T10:05:00Z")
        let t3 = try isoDate("2026-12-16T10:10:00Z")

        let partnerExisting = [MemoryStampEntry(author: .partner, kind: .love, stampedAt: t1)]

        let added = MemoryStampRules.toggle(.iRememberToo, by: .me, in: partnerExisting, at: t2)
        XCTAssertEqual(added.count, 2)
        XCTAssertEqual(added.map(\.kind), [.love, .iRememberToo])

        let replaced = MemoryStampRules.toggle(.wantToGoAgain, by: .me, in: added, at: t3)
        XCTAssertEqual(replaced.count, 2)
        XCTAssertTrue(replaced.contains(where: { $0.author == .partner && $0.kind == .love }))
        XCTAssertTrue(replaced.contains(where: { $0.author == .me && $0.kind == .wantToGoAgain }))

        let removed = MemoryStampRules.toggle(.wantToGoAgain, by: .me, in: replaced, at: t3)
        XCTAssertEqual(removed, partnerExisting)
    }

    func testStampPolicyCanRestrictEnabledKindsWhileAllowingRemoval() throws {
        let t1 = try isoDate("2026-12-16T10:00:00Z")
        let fourStampPolicy = CoupleRitualPolicy(
            enabledStamps: [.love, .laughed, .hug, .iRememberToo]
        )

        XCTAssertEqual(MemoryStampRules.availableKinds(policy: fourStampPolicy).count, 4)

        let unchanged = MemoryStampRules.toggle(.wantToGoAgain, by: .me, in: [], at: t1, policy: fourStampPolicy)
        XCTAssertTrue(unchanged.isEmpty)

        let existing = [MemoryStampEntry(author: .me, kind: .wantToGoAgain, stampedAt: t1)]
        let cleared = MemoryStampRules.toggle(.wantToGoAgain, by: .me, in: existing, at: t1, policy: fourStampPolicy)
        XCTAssertTrue(cleared.isEmpty)
    }

    func testStampNormalizeDeduplicatesAndOrdersDeterministically() throws {
        let t1 = try isoDate("2026-12-16T09:00:00Z")
        let t2 = try isoDate("2026-12-16T09:30:00Z")
        let t3 = try isoDate("2026-12-16T10:00:00Z")

        let raw = [
            MemoryStampEntry(author: .partner, kind: .hug, stampedAt: t1),
            MemoryStampEntry(author: .me, kind: .hug, stampedAt: t1),
            MemoryStampEntry(author: .me, kind: .hug, stampedAt: t2),
            MemoryStampEntry(author: .me, kind: .love, stampedAt: t3),
        ]

        let singleLimit = MemoryStampRules.normalize(raw)
        XCTAssertEqual(singleLimit.count, 2)
        XCTAssertEqual(singleLimit[0], MemoryStampEntry(author: .me, kind: .love, stampedAt: t3))
        XCTAssertEqual(singleLimit[1], MemoryStampEntry(author: .partner, kind: .hug, stampedAt: t1))

        let multiPolicy = CoupleRitualPolicy(maxStampsPerAuthorPerMemory: 2)
        let multiLimit = MemoryStampRules.normalize(raw, policy: multiPolicy)
        XCTAssertEqual(multiLimit.count, 3)
        XCTAssertEqual(multiLimit[0], MemoryStampEntry(author: .me, kind: .love, stampedAt: t3))
        XCTAssertEqual(multiLimit[1], MemoryStampEntry(author: .me, kind: .hug, stampedAt: t2))
        XCTAssertEqual(multiLimit[2], MemoryStampEntry(author: .partner, kind: .hug, stampedAt: t1))

        // Equal-timestamp tie eviction when limit > 1 evicts lowest-priority kind (.hug) first, keeping .love.
        let tied = [
            MemoryStampEntry(author: .me, kind: .love, stampedAt: t1),
            MemoryStampEntry(author: .me, kind: .hug, stampedAt: t1),
        ]
        let afterTieAdd = MemoryStampRules.toggle(.laughed, by: .me, in: tied, at: t2, policy: multiPolicy)
        XCTAssertEqual(afterTieAdd.map(\.kind), [.love, .laughed])
    }

    // MARK: - Blind-Box Mask State Machine

    func testBlindBoxEmptyAndWhitespaceEvaluateAsEmpty() {
        let input = BlindBoxInput(
            ownText: "   \n\t ",
            partnerText: "",
            ownSealed: true,
            partnerSealed: true
        )
        XCTAssertEqual(BlindBoxRules.evaluate(input), .empty)
        XCTAssertEqual(BlindBoxRules.partnerDisplayText(for: input, surface: .detail), .empty)
    }

    func testBlindBoxUnsealedShowsPartnerTextEverywhere() {
        let input = BlindBoxInput(
            ownText: nil,
            partnerText: "  Sunset by the sea.  ",
            ownSealed: false,
            partnerSealed: false
        )
        XCTAssertEqual(BlindBoxRules.evaluate(input), .unsealed)
        for surface in MemoryDisplaySurface.allCases {
            XCTAssertFalse(BlindBoxRules.shouldMaskPartnerText(state: .unsealed, surface: surface))
            XCTAssertEqual(
                BlindBoxRules.partnerDisplayText(for: input, surface: surface),
                .visible("Sunset by the sea.")
            )
        }
    }

    func testBlindBoxWaitingForPartnerAndSymmetricOpenedTogether() {
        let waiting = BlindBoxInput(
            ownText: "Kept a surprise note.",
            partnerText: nil,
            ownSealed: true,
            partnerSealed: false
        )
        let state = BlindBoxRules.evaluate(waiting)
        XCTAssertEqual(state, .waitingForPartner)
        XCTAssertFalse(BlindBoxRules.showsOpenedTogetherBadge(for: state))
        XCTAssertEqual(BlindBoxRules.partnerDisplayText(for: waiting, surface: .recentFeed), .empty)

        // Symmetric reveal: only I sealed, partner then wrote -> .openedTogether.
        let symmetricReveal = BlindBoxInput(
            ownText: "Kept a surprise note.",
            partnerText: "You smiled when the train arrived.",
            ownSealed: true,
            partnerSealed: false
        )
        let revealed = BlindBoxRules.evaluate(symmetricReveal)
        XCTAssertEqual(revealed, .openedTogether)
        XCTAssertTrue(BlindBoxRules.showsOpenedTogetherBadge(for: revealed))
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: symmetricReveal, surface: .gridPreview),
            .visible("You smiled when the train arrived.")
        )
    }

    func testBlindBoxMasksPartnerTextAcrossAllSurfacesUntilViewerWrites() {
        let secret = "I hid a small postcard in your coat pocket."
        let waitingInput = BlindBoxInput(
            ownText: "   ",
            partnerText: secret,
            ownSealed: false,
            partnerSealed: true
        )

        let state = BlindBoxRules.evaluate(waitingInput)
        XCTAssertEqual(state, .maskedWaitingForMe)
        XCTAssertFalse(BlindBoxRules.showsOpenedTogetherBadge(for: state))

        let expectedPlaceholder = CoupleRitualPolicy.default.copyKeys.sealedPartnerPreview
        for surface in MemoryDisplaySurface.allCases {
            XCTAssertTrue(BlindBoxRules.shouldMaskPartnerText(state: state, surface: surface))
            XCTAssertEqual(
                BlindBoxRules.partnerDisplayText(for: waitingInput, surface: surface),
                .masked(reason: .blindBoxWaitingForViewer, copyKey: expectedPlaceholder)
            )
        }

        let openedInput = BlindBoxInput(
            ownText: "The sea breeze was cold but you smiled.",
            partnerText: secret,
            ownSealed: false,
            partnerSealed: true
        )
        let openedState = BlindBoxRules.evaluate(openedInput)
        XCTAssertEqual(openedState, .openedTogether)
        XCTAssertTrue(BlindBoxRules.showsOpenedTogetherBadge(for: openedState))

        for surface in MemoryDisplaySurface.allCases {
            XCTAssertFalse(BlindBoxRules.shouldMaskPartnerText(state: openedState, surface: surface))
            XCTAssertEqual(
                BlindBoxRules.partnerDisplayText(for: openedInput, surface: surface),
                .visible(secret)
            )
        }
    }

    func testBlindBoxPolicyCanCheaplyFlipPreviewMaskingAndCopyKey() {
        let secret = "Secret note"
        let input = BlindBoxInput(
            ownText: nil,
            partnerText: secret,
            ownSealed: false,
            partnerSealed: true
        )

        var customPolicy = CoupleRitualPolicy.default
        customPolicy.blindBoxMaskedPreviewSurfaces = []
        customPolicy.copyKeys.sealedPartnerPreview = "Custom gentle line"

        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .detail, policy: customPolicy),
            .masked(reason: .blindBoxWaitingForViewer, copyKey: "Custom gentle line")
        )
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .gridPreview, policy: customPolicy),
            .visible(secret)
        )
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .recentFeed, policy: customPolicy),
            .visible(secret)
        )

        var recentOnlyPolicy = CoupleRitualPolicy.default
        recentOnlyPolicy.blindBoxMaskedPreviewSurfaces = [.recentFeed]
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .recentFeed, policy: recentOnlyPolicy),
            .masked(reason: .blindBoxWaitingForViewer, copyKey: recentOnlyPolicy.copyKeys.sealedPartnerPreview)
        )
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .gridPreview, policy: recentOnlyPolicy),
            .visible(secret)
        )
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .detail, policy: recentOnlyPolicy),
            .masked(reason: .blindBoxWaitingForViewer, copyKey: recentOnlyPolicy.copyKeys.sealedPartnerPreview)
        )
    }

    // MARK: - Days-Together Counter & Milestones (Gregorian, Time Zones, DST, Leap Day)

    func testDaysTogetherReturnsNilForFutureStartDay() throws {
        let start = CalendarDay(year: 2027, month: 1, day: 1)
        let now = try isoDate("2026-12-16T12:00:00Z")
        XCTAssertNil(DaysTogetherCounter.snapshot(startDay: start, now: now, calendar: utcCalendar))
    }

    func testDaysTogetherOnStartDayCountsDayOneAndFirstAnniversaryNextYear() throws {
        let start = CalendarDay(year: 2026, month: 12, day: 16)
        let laterSameDay = try isoDate("2026-12-16T22:30:00Z")
        let snapshot = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: start, now: laterSameDay, calendar: utcCalendar)
        )

        XCTAssertEqual(snapshot.daysTogether, 1)
        XCTAssertEqual(snapshot.nextAnniversaryNumber, 1)
        XCTAssertEqual(snapshot.nextAnniversaryDay, CalendarDay(year: 2027, month: 12, day: 16))
        XCTAssertEqual(snapshot.daysUntilNextAnniversary, 365)
        XCTAssertFalse(snapshot.isAnniversaryToday)
        XCTAssertFalse(snapshot.isAnniversaryApproaching)
        XCTAssertEqual(snapshot.nextRoundDayMilestone?.targetDay, 100)
        XCTAssertEqual(snapshot.nextRoundDayMilestone?.daysRemaining, 99)
    }

    func testDaysTogetherApproachingSevenDayHighlightAndAnniversaryRollover() throws {
        let start = CalendarDay(year: 2023, month: 12, day: 28)
        let dec16 = try isoDate("2026-12-16T12:00:00Z")

        let snap12 = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: start, now: dec16, calendar: utcCalendar)
        )
        XCTAssertEqual(snap12.daysTogether, 1085)
        XCTAssertEqual(snap12.nextAnniversaryNumber, 3)
        XCTAssertEqual(snap12.daysUntilNextAnniversary, 12)
        XCTAssertFalse(snap12.isAnniversaryToday)
        XCTAssertFalse(snap12.isAnniversaryApproaching)

        let elapsedPolicy = CoupleRitualPolicy(daysTogetherStartsAtOne: false)
        let snapElapsed = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: start, now: dec16, calendar: utcCalendar, policy: elapsedPolicy)
        )
        XCTAssertEqual(snapElapsed.daysTogether, 1084)
        XCTAssertEqual(snapElapsed.nextRoundDayMilestone?.targetDay, 1100)
        XCTAssertEqual(snapElapsed.nextRoundDayMilestone?.daysRemaining, 16)
        XCTAssertEqual(snapElapsed.nextRoundDayMilestone?.day, CalendarDay(year: 2027, month: 1, day: 1))

        let dec20 = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: start, now: try isoDate("2026-12-20T09:00:00Z"), calendar: utcCalendar)
        )
        XCTAssertEqual(dec20.daysUntilNextAnniversary, 8)
        XCTAssertFalse(dec20.isAnniversaryApproaching)

        let dec21 = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: start, now: try isoDate("2026-12-21T09:00:00Z"), calendar: utcCalendar)
        )
        XCTAssertEqual(dec21.daysUntilNextAnniversary, 7)
        XCTAssertTrue(dec21.isAnniversaryApproaching)

        let dec28 = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: start, now: try isoDate("2026-12-28T09:00:00Z"), calendar: utcCalendar)
        )
        XCTAssertEqual(dec28.nextAnniversaryNumber, 3)
        XCTAssertEqual(dec28.daysUntilNextAnniversary, 0)
        XCTAssertTrue(dec28.isAnniversaryToday)
        XCTAssertTrue(dec28.isAnniversaryApproaching)

        let dec29 = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: start, now: try isoDate("2026-12-29T09:00:00Z"), calendar: utcCalendar)
        )
        XCTAssertEqual(dec29.nextAnniversaryNumber, 4)
        XCTAssertEqual(dec29.nextAnniversaryDay, CalendarDay(year: 2027, month: 12, day: 28))
        XCTAssertEqual(dec29.daysUntilNextAnniversary, 364)
        XCTAssertFalse(dec29.isAnniversaryToday)
        XCTAssertFalse(dec29.isAnniversaryApproaching)
    }

    func testDaysTogetherHandlesLeapDayAnniversaryAndRollovers() throws {
        let leapStart = CalendarDay(year: 2024, month: 2, day: 29)

        // In non-leap 2025, Feb 29 clamps to Feb 28.
        let feb28NonLeap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: leapStart, now: try isoDate("2025-02-28T10:00:00Z"), calendar: utcCalendar)
        )
        XCTAssertEqual(feb28NonLeap.nextAnniversaryNumber, 1)
        XCTAssertEqual(feb28NonLeap.nextAnniversaryDay, CalendarDay(year: 2025, month: 2, day: 28))
        XCTAssertTrue(feb28NonLeap.isAnniversaryToday)

        // Day after clamped anniversary (2025-03-01) rolls cleanly to 2nd anniversary (2026-02-28).
        let mar1NonLeap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: leapStart, now: try isoDate("2025-03-01T10:00:00Z"), calendar: utcCalendar)
        )
        XCTAssertEqual(mar1NonLeap.nextAnniversaryNumber, 2)
        XCTAssertEqual(mar1NonLeap.nextAnniversaryDay, CalendarDay(year: 2026, month: 2, day: 28))
        XCTAssertEqual(mar1NonLeap.daysUntilNextAnniversary, 364)
        XCTAssertFalse(mar1NonLeap.isAnniversaryToday)

        // In leap 2028, Feb 28 is 1 day before Feb 29; Feb 29 itself is anniversary day.
        let feb28Leap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: leapStart, now: try isoDate("2028-02-28T10:00:00Z"), calendar: utcCalendar)
        )
        XCTAssertEqual(feb28Leap.nextAnniversaryNumber, 4)
        XCTAssertEqual(feb28Leap.nextAnniversaryDay, CalendarDay(year: 2028, month: 2, day: 29))
        XCTAssertEqual(feb28Leap.daysUntilNextAnniversary, 1)
        XCTAssertFalse(feb28Leap.isAnniversaryToday)
        XCTAssertTrue(feb28Leap.isAnniversaryApproaching)

        let feb29Leap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: leapStart, now: try isoDate("2028-02-29T10:00:00Z"), calendar: utcCalendar)
        )
        XCTAssertEqual(feb29Leap.nextAnniversaryNumber, 4)
        XCTAssertEqual(feb29Leap.daysUntilNextAnniversary, 0)
        XCTAssertTrue(feb29Leap.isAnniversaryToday)
    }

    func testCalendarDayNormalizesJapaneseCalendarAndPreventsCrossTimeZoneDrift() throws {
        // Non-Gregorian calendar (.japanese): Heisei 30 (2018-12-28) -> Reiwa 8 (2026-12-16).
        let japaneseTokyo = try calendar(identifier: .japanese, timeZoneID: "Asia/Tokyo")
        let pickedInJapan = try isoDate("2018-12-28T00:00:00+09:00")
        let startDay = CalendarDay(date: pickedInJapan, in: japaneseTokyo)
        XCTAssertEqual(startDay, CalendarDay(year: 2018, month: 12, day: 28))

        let nowTokyo = try isoDate("2026-12-16T10:00:00+09:00")
        let japanSnap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: startDay, now: nowTokyo, calendar: japaneseTokyo)
        )
        XCTAssertEqual(japanSnap.referenceDay, CalendarDay(year: 2026, month: 12, day: 16))
        XCTAssertEqual(japanSnap.nextAnniversaryNumber, 8)
        XCTAssertEqual(japanSnap.nextAnniversaryDay, CalendarDay(year: 2026, month: 12, day: 28))
        XCTAssertEqual(japanSnap.daysUntilNextAnniversary, 12)

        // Cross-time-zone persistence: Berlin local midnight -> CalendarDay -> utcMidnight -> London & New York.
        let berlin = try calendar(timeZoneID: "Europe/Berlin")
        let london = try calendar(timeZoneID: "Europe/London")
        let newYork = try calendar(timeZoneID: "America/New_York")

        let berlinLocalMidnight = try isoDate("2023-12-28T00:00:00+01:00")
        let syncedStart = CalendarDay(date: berlinLocalMidnight, in: berlin)
        let persistedUTC = syncedStart.utcMidnight
        XCTAssertEqual(CalendarDay(utcDate: persistedUTC), CalendarDay(year: 2023, month: 12, day: 28))

        // At local noon on 2026-12-28 in Berlin, London, and New York, all three see 3rd anniversary today.
        let berlinSnap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: CalendarDay(utcDate: persistedUTC), now: try isoDate("2026-12-28T12:00:00+01:00"), calendar: berlin)
        )
        let londonSnap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: CalendarDay(utcDate: persistedUTC), now: try isoDate("2026-12-28T12:00:00Z"), calendar: london)
        )
        let nySnap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: CalendarDay(utcDate: persistedUTC), now: try isoDate("2026-12-28T12:00:00-05:00"), calendar: newYork)
        )
        XCTAssertTrue(berlinSnap.isAnniversaryToday)
        XCTAssertTrue(londonSnap.isAnniversaryToday)
        XCTAssertTrue(nySnap.isAnniversaryToday)
        XCTAssertEqual(berlinSnap.daysTogether, londonSnap.daysTogether)
        XCTAssertEqual(londonSnap.daysTogether, nySnap.daysTogether)

        // Same instant (2026-12-27T18:00:00Z) in Tokyo (Dec 28 03:00) vs New York (Dec 27 13:00).
        let tokyo = try calendar(timeZoneID: "Asia/Tokyo")
        let sharedInstant = try isoDate("2026-12-27T18:00:00Z")
        let tokyoAtInstant = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: syncedStart, now: sharedInstant, calendar: tokyo)
        )
        let nyAtInstant = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: syncedStart, now: sharedInstant, calendar: newYork)
        )
        XCTAssertTrue(tokyoAtInstant.isAnniversaryToday)
        XCTAssertEqual(nyAtInstant.daysUntilNextAnniversary, 1)
        XCTAssertEqual(tokyoAtInstant.daysTogether - nyAtInstant.daysTogether, 1)
    }

    func testDaysTogetherAndCapsulesSurviveDSTSpringForwardAndFallBack() throws {
        let newYork = try calendar(timeZoneID: "America/New_York")
        let berlin = try calendar(timeZoneID: "Europe/Berlin")
        let start = CalendarDay(year: 2026, month: 3, day: 7)

        // America/New_York spring-forward: 2026-03-08 has 23 hours.
        let beforeSpring = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: start, now: try isoDate("2026-03-08T01:30:00-05:00"), calendar: newYork)
        )
        let afterSpring = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: start, now: try isoDate("2026-03-09T01:30:00-04:00"), calendar: newYork)
        )
        XCTAssertEqual(beforeSpring.daysTogether, 2)
        XCTAssertEqual(afterSpring.daysTogether, 3)

        // Europe/Berlin fall-back: 2026-10-25 has 25 hours.
        let fallStart = CalendarDay(year: 2026, month: 10, day: 24)
        let onFallBack = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: fallStart, now: try isoDate("2026-10-25T23:30:00+01:00"), calendar: berlin)
        )
        let afterFallBack = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: fallStart, now: try isoDate("2026-10-26T00:30:00+01:00"), calendar: berlin)
        )
        XCTAssertEqual(onFallBack.daysTogether, 2)
        XCTAssertEqual(afterFallBack.daysTogether, 3)

        // DST spring-forward undo clamp: sealed at 2026-03-07 23:30 EST, unlockDay = 2026-03-09.
        // Because 2026-03-08 is 23 hours, sealedAt + 24 h = 2026-03-09 00:30 EDT > unlockDay midnight (00:00 EDT).
        let sealedAt = try isoDate("2026-03-07T23:30:00-05:00")
        let unlockDay = CalendarDay(year: 2026, month: 3, day: 9)
        let expectedUnlockMidnight = try isoDate("2026-03-09T00:00:00-04:00")
        let checkTime = try isoDate("2026-03-08T23:00:00-04:00")

        let state = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .me,
            now: checkTime,
            calendar: newYork
        )
        XCTAssertEqual(
            state,
            .sealed(daysUntilUnlock: 1, canUndo: true, undoDeadline: expectedUnlockMidnight, canPeekBody: false)
        )
        XCTAssertEqual(
            TimeCapsuleRules.undoRemainingSeconds(
                sealedAt: sealedAt,
                unlockDay: unlockDay,
                now: checkTime,
                author: .me,
                viewer: .me,
                calendar: newYork
            ),
            3_600
        )
    }

    func testRoundDayMilestoneCelebratesExactMultiple() throws {
        let start = CalendarDay(year: 2026, month: 1, day: 1)
        let day100 = start.addingDays(99)
        let snap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: start, now: day100.utcMidnight, calendar: utcCalendar)
        )
        XCTAssertEqual(snap.daysTogether, 100)
        XCTAssertEqual(snap.nextRoundDayMilestone?.targetDay, 100)
        XCTAssertEqual(snap.nextRoundDayMilestone?.daysRemaining, 0)
        XCTAssertEqual(snap.nextRoundDayMilestone?.day, day100)
    }

    func testSortedMilestoneCountdownsOrderSoonestFirstAndPastOneTimeLast() throws {
        let now = try isoDate("2026-12-16T12:00:00Z")
        let items = [
            MilestoneItem(id: "lin-birthday", day: CalendarDay(year: 1996, month: 8, day: 6), repeatsYearly: true),
            MilestoneItem(id: "past-trip", day: CalendarDay(year: 2025, month: 5, day: 1), repeatsYearly: false),
            MilestoneItem(id: "anniversary", day: CalendarDay(year: 2023, month: 12, day: 28), repeatsYearly: true),
            MilestoneItem(id: "su-birthday", day: CalendarDay(year: 1997, month: 3, day: 19), repeatsYearly: true),
            MilestoneItem(id: "today-event", day: CalendarDay(year: 2026, month: 12, day: 16), repeatsYearly: false),
        ]

        let sorted = DaysTogetherCounter.sortedCountdowns(items, now: now, calendar: utcCalendar)
        XCTAssertEqual(sorted.map(\.id), ["today-event", "anniversary", "su-birthday", "lin-birthday", "past-trip"])
        XCTAssertEqual(sorted[0].daysUntil, 0)
        XCTAssertTrue(sorted[0].isToday)
        XCTAssertTrue(sorted[0].isApproaching)
        XCTAssertEqual(sorted[1].daysUntil, 12)
        XCTAssertEqual(sorted[1].upcomingYearCount, 3)
        XCTAssertEqual(sorted[2].daysUntil, 93)
        XCTAssertEqual(sorted[3].daysUntil, 233)
        XCTAssertNil(sorted[4].daysUntil)
        XCTAssertNil(sorted[4].nextOccurrence)
    }

    // MARK: - Time Capsule & 24-Hour Undo Rule

    func testTimeCapsuleUnlockDayMustBeStrictlyFutureDay() throws {
        let sealedAt = try isoDate("2026-12-16T09:00:00Z")
        let yesterday = CalendarDay(year: 2026, month: 12, day: 15)
        let today = CalendarDay(year: 2026, month: 12, day: 16)
        let tomorrow = CalendarDay(year: 2026, month: 12, day: 17)

        XCTAssertEqual(
            TimeCapsuleRules.validateUnlockDay(yesterday, sealedAt: sealedAt, calendar: utcCalendar),
            .mustBeInFuture
        )
        XCTAssertEqual(
            TimeCapsuleRules.validateUnlockDay(today, sealedAt: sealedAt, calendar: utcCalendar),
            .mustBeInFuture
        )
        XCTAssertEqual(
            TimeCapsuleRules.validateUnlockDay(tomorrow, sealedAt: sealedAt, calendar: utcCalendar),
            .valid(unlockDay: tomorrow)
        )
    }

    func testTimeCapsulePresetsHandleNormalFutureStartAndLeapDayNow() throws {
        let dec16 = try isoDate("2026-12-16T14:00:00Z")
        let start = CalendarDay(year: 2023, month: 12, day: 28)
        let presets = TimeCapsuleRules.presets(from: dec16, coupleStartDay: start, calendar: utcCalendar)
        XCTAssertEqual(presets.oneYearFromToday, CalendarDay(year: 2027, month: 12, day: 16))
        XCTAssertEqual(presets.nextAnniversary, CalendarDay(year: 2026, month: 12, day: 28))

        // On anniversary day itself, skips to next year's anniversary (strictly future).
        let onAnniversary = try isoDate("2026-12-28T10:00:00Z")
        let presetsOnDay = TimeCapsuleRules.presets(from: onAnniversary, coupleStartDay: start, calendar: utcCalendar)
        XCTAssertEqual(presetsOnDay.nextAnniversary, CalendarDay(year: 2027, month: 12, day: 28))

        // Future coupleStartDay returns nil for nextAnniversary (never before start day or start day itself).
        let futureFar = CalendarDay(year: 2028, month: 1, day: 10)
        let futureNear = CalendarDay(year: 2027, month: 1, day: 10)
        XCTAssertNil(TimeCapsuleRules.presets(from: dec16, coupleStartDay: futureFar, calendar: utcCalendar).nextAnniversary)
        XCTAssertNil(TimeCapsuleRules.presets(from: dec16, coupleStartDay: futureNear, calendar: utcCalendar).nextAnniversary)

        // Leap-day now (2024-02-29) clamps oneYearFromToday and 1st anniversary cleanly to 2025-02-28.
        let leapNow = try isoDate("2024-02-29T15:00:00Z")
        let leapStart = CalendarDay(year: 2024, month: 2, day: 29)
        let leapPresets = TimeCapsuleRules.presets(from: leapNow, coupleStartDay: leapStart, calendar: utcCalendar)
        XCTAssertEqual(leapPresets.oneYearFromToday, CalendarDay(year: 2025, month: 2, day: 28))
        XCTAssertEqual(leapPresets.nextAnniversary, CalendarDay(year: 2025, month: 2, day: 28))
    }

    func testTimeCapsuleUndoDeadlineClampedToUnlockDayAndConsistentWithEvaluate() throws {
        let sealedAt = try isoDate("2026-12-16T22:00:00Z")
        let unlockDay = CalendarDay(year: 2026, month: 12, day: 17)
        let unlockMidnight = try isoDate("2026-12-17T00:00:00Z")

        // 30 min after sealing: raw 24 h deadline (22:00 tomorrow) exceeds unlockDay midnight -> clamped to 00:00Z.
        let at2230 = try isoDate("2026-12-16T22:30:00Z")
        let stateBeforeUnlock = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .me,
            now: at2230,
            calendar: utcCalendar
        )
        XCTAssertEqual(
            stateBeforeUnlock,
            .sealed(daysUntilUnlock: 1, canUndo: true, undoDeadline: unlockMidnight, canPeekBody: false)
        )
        XCTAssertEqual(
            TimeCapsuleRules.undoRemainingSeconds(
                sealedAt: sealedAt,
                unlockDay: unlockDay,
                now: at2230,
                author: .me,
                viewer: .me,
                calendar: utcCalendar
            ),
            5_400
        )

        // After unlockDay arrives (00:30Z): evaluate is .readyToOpen and undoRemainingSeconds is nil.
        let at0030 = try isoDate("2026-12-17T00:30:00Z")
        let stateAfterUnlock = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .me,
            now: at0030,
            calendar: utcCalendar
        )
        XCTAssertEqual(stateAfterUnlock, .readyToOpen(unlockDay: unlockDay))
        XCTAssertFalse(stateAfterUnlock.canUndoSeal)
        XCTAssertNil(
            TimeCapsuleRules.undoRemainingSeconds(
                sealedAt: sealedAt,
                unlockDay: unlockDay,
                now: at0030,
                author: .me,
                viewer: .me,
                calendar: utcCalendar
            )
        )
    }

    func testTimeCapsule24HourUndoWindowForAuthorOnlyAndNoPeeking() throws {
        let sealedAt = try isoDate("2026-12-16T12:00:00Z")
        let unlockDay = CalendarDay(year: 2027, month: 12, day: 16)
        let expectedDeadline = try isoDate("2026-12-17T12:00:00Z")

        let plus1h = try isoDate("2026-12-16T13:00:00Z")
        let authorWithin = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .me,
            now: plus1h,
            calendar: utcCalendar
        )
        XCTAssertEqual(
            authorWithin,
            .sealed(daysUntilUnlock: 365, canUndo: true, undoDeadline: expectedDeadline, canPeekBody: false)
        )
        XCTAssertFalse(authorWithin.isBodyVisible)
        XCTAssertTrue(authorWithin.canUndoSeal)
        XCTAssertEqual(
            TimeCapsuleRules.undoRemainingSeconds(
                sealedAt: sealedAt, unlockDay: unlockDay, now: plus1h,
                author: .me, viewer: .me, calendar: utcCalendar
            ),
            23 * 3_600
        )

        let exact24h = try isoDate("2026-12-17T12:00:00Z")
        let authorAtBoundary = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .me,
            now: exact24h,
            calendar: utcCalendar
        )
        XCTAssertTrue(authorAtBoundary.canUndoSeal)
        XCTAssertEqual(
            TimeCapsuleRules.undoRemainingSeconds(
                sealedAt: sealedAt, unlockDay: unlockDay, now: exact24h,
                author: .me, viewer: .me, calendar: utcCalendar
            ),
            0
        )

        let past24h = try isoDate("2026-12-17T12:00:01Z")
        let authorAfter = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .me,
            now: past24h,
            calendar: utcCalendar
        )
        XCTAssertEqual(
            authorAfter,
            .sealed(daysUntilUnlock: 364, canUndo: false, undoDeadline: nil, canPeekBody: false)
        )
        XCTAssertFalse(authorAfter.canUndoSeal)
        XCTAssertNil(
            TimeCapsuleRules.undoRemainingSeconds(
                sealedAt: sealedAt, unlockDay: unlockDay, now: past24h,
                author: .me, viewer: .me, calendar: utcCalendar
            )
        )

        let partnerWithin = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .partner,
            now: plus1h,
            calendar: utcCalendar
        )
        XCTAssertEqual(
            partnerWithin,
            .sealed(daysUntilUnlock: 365, canUndo: false, undoDeadline: nil, canPeekBody: false)
        )
        XCTAssertFalse(partnerWithin.canUndoSeal)
        XCTAssertFalse(partnerWithin.isBodyVisible)

        let beforeSeal = try isoDate("2026-12-16T11:59:59Z")
        XCTAssertNil(
            TimeCapsuleRules.undoRemainingSeconds(
                sealedAt: sealedAt, unlockDay: unlockDay, now: beforeSeal,
                author: .me, viewer: .me, calendar: utcCalendar
            )
        )

        let missingSealTimestamp = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: nil,
            isOpened: false,
            author: .me,
            viewer: .me,
            now: plus1h,
            calendar: utcCalendar
        )
        XCTAssertEqual(
            missingSealTimestamp,
            .sealed(daysUntilUnlock: 365, canUndo: false, undoDeadline: nil, canPeekBody: false)
        )
    }

    func testTimeCapsulePolicyCanDisableUndoOrAllowAuthorPeek() throws {
        let sealedAt = try isoDate("2026-12-16T12:00:00Z")
        let unlockDay = CalendarDay(year: 2027, month: 12, day: 16)
        let now = try isoDate("2026-12-16T12:05:00Z")

        let noUndoPolicy = CoupleRitualPolicy(timeCapsuleUndoWindow: 0)
        let stateNoUndo = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .me,
            now: now,
            calendar: utcCalendar,
            policy: noUndoPolicy
        )
        XCTAssertFalse(stateNoUndo.canUndoSeal)

        let authorPeekPolicy = CoupleRitualPolicy(timeCapsuleAuthorCanPeekWhileSealed: true)
        let stateAuthorPeek = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .me,
            now: now,
            calendar: utcCalendar,
            policy: authorPeekPolicy
        )
        XCTAssertTrue(stateAuthorPeek.isBodyVisible)
        XCTAssertEqual(
            TimeCapsuleRules.displayText("Future letter", state: stateAuthorPeek, policy: authorPeekPolicy),
            .visible("Future letter")
        )

        let statePartnerNoPeek = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .partner,
            now: now,
            calendar: utcCalendar,
            policy: authorPeekPolicy
        )
        XCTAssertFalse(statePartnerNoPeek.isBodyVisible)
    }

    func testTimeCapsuleReadyToOpenAndOpenedTransitions() throws {
        let sealedAt = try isoDate("2026-12-16T23:00:00Z")
        let unlockDay = CalendarDay(year: 2026, month: 12, day: 17)
        let unlockMoment = try isoDate("2026-12-17T00:00:00Z")

        let ready = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .me,
            now: unlockMoment,
            calendar: utcCalendar
        )
        XCTAssertEqual(ready, .readyToOpen(unlockDay: unlockDay))
        XCTAssertFalse(ready.isBodyVisible)
        XCTAssertFalse(ready.canUndoSeal)

        // Same instant (2026-12-16T18:00:00Z): Tokyo is Dec 17 (.readyToOpen), New York is Dec 16 (.sealed).
        let tokyo = try calendar(timeZoneID: "Asia/Tokyo")
        let newYork = try calendar(timeZoneID: "America/New_York")
        let crossZoneNow = try isoDate("2026-12-16T18:00:00Z")
        XCTAssertEqual(
            TimeCapsuleRules.evaluate(
                unlockDay: unlockDay, sealedAt: try isoDate("2026-12-15T10:00:00Z"), isOpened: false,
                author: .partner, viewer: .me, now: crossZoneNow, calendar: tokyo
            ),
            .readyToOpen(unlockDay: unlockDay)
        )
        XCTAssertEqual(
            TimeCapsuleRules.evaluate(
                unlockDay: unlockDay, sealedAt: try isoDate("2026-12-15T10:00:00Z"), isOpened: false,
                author: .partner, viewer: .me, now: crossZoneNow, calendar: newYork
            ),
            .sealed(daysUntilUnlock: 1, canUndo: false, undoDeadline: nil, canPeekBody: false)
        )

        // Once opened by either partner, stays opened even if the other viewer's local clock lags.
        let earlierLocalClock = try isoDate("2026-12-16T23:30:00Z")
        let opened = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: true,
            author: .me,
            viewer: .partner,
            now: earlierLocalClock,
            calendar: utcCalendar
        )
        XCTAssertEqual(opened, .opened(unlockDay: unlockDay))
        XCTAssertTrue(opened.isBodyVisible)
    }

    // MARK: - Unified Partner Memory Visibility

    func testUnifiedDisplayKeepsCapsuleMaskedOverBlindBoxUntilOpened() throws {
        let unlockDay = CalendarDay(year: 2027, month: 12, day: 16)
        let sealedAt = try isoDate("2026-12-16T12:00:00Z")
        let now = try isoDate("2026-12-16T15:00:00Z")
        let policy = CoupleRitualPolicy.default

        let bothWrote = BlindBoxInput(
            ownText: "My note",
            partnerText: "Partner future letter",
            ownSealed: true,
            partnerSealed: true
        )

        let sealedCapsule = TimeCapsuleRules.evaluate(
            unlockDay: unlockDay,
            sealedAt: sealedAt,
            isOpened: false,
            author: .partner,
            viewer: .me,
            now: now,
            calendar: utcCalendar
        )
        XCTAssertEqual(
            CoupleRitualMemoryDisplay.resolvePartnerText(
                blindBox: bothWrote,
                capsuleState: sealedCapsule,
                surface: .gridPreview
            ),
            .masked(reason: .timeCapsuleSealed, copyKey: policy.copyKeys.timeCapsuleSealedPreview)
        )

        let readyCapsule = TimeCapsuleState.readyToOpen(unlockDay: unlockDay)
        XCTAssertEqual(
            CoupleRitualMemoryDisplay.resolvePartnerText(
                blindBox: bothWrote,
                capsuleState: readyCapsule,
                surface: .recentFeed
            ),
            .masked(reason: .timeCapsuleReadyToOpen, copyKey: policy.copyKeys.timeCapsuleReadyToOpenPreview)
        )

        let openedCapsule = TimeCapsuleState.opened(unlockDay: unlockDay)
        let waitingForMe = BlindBoxInput(
            ownText: nil,
            partnerText: "Partner future letter",
            ownSealed: false,
            partnerSealed: true
        )
        XCTAssertEqual(
            CoupleRitualMemoryDisplay.resolvePartnerText(
                blindBox: waitingForMe,
                capsuleState: openedCapsule,
                surface: .recentFeed
            ),
            .masked(reason: .blindBoxWaitingForViewer, copyKey: policy.copyKeys.sealedPartnerPreview)
        )

        XCTAssertEqual(
            CoupleRitualMemoryDisplay.resolvePartnerText(
                blindBox: bothWrote,
                capsuleState: openedCapsule,
                surface: .recentFeed
            ),
            .visible("Partner future letter")
        )
    }
}
