import Foundation
import XCTest
@testable import MomentsCore

final class CoupleRitualRulesTests: XCTestCase {
    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func utcDate(_ iso: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return try XCTUnwrap(formatter.date(from: iso), "Invalid ISO date: \(iso)")
    }

    private func utcDay(_ year: Int, _ month: Int, _ day: Int) throws -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.timeZone = TimeZone(secondsFromGMT: 0)
        return try XCTUnwrap(utcCalendar.date(from: components))
    }

    // MARK: - Policy Defaults

    func testDefaultPolicyMatchesApprovedDecisions() {
        let policy = CoupleRitualPolicy.default

        XCTAssertEqual(policy.enabledStamps.count, 5)
        XCTAssertEqual(policy.enabledStamps, [.love, .laughed, .hug, .iRememberToo, .wantToGoAgain])
        XCTAssertEqual(policy.maxStampsPerAuthorPerMemory, 1)
        XCTAssertFalse(policy.stampsSendPushNotification)
        XCTAssertFalse(policy.blindBoxEnabledByDefault)
        XCTAssertTrue(policy.hideSealedPartnerTextInPreviews)
        XCTAssertEqual(policy.blindBoxMaskedPreviewSurfaces, Set(MemoryDisplaySurface.allCases))
        XCTAssertTrue(policy.daysTogetherStartsAtOne)
        XCTAssertEqual(policy.anniversaryApproachingDays, 7)
        XCTAssertFalse(policy.milestoneRemindersEnabledByDefault)
        XCTAssertEqual(policy.roundDayMilestoneStep, 100)
        XCTAssertEqual(policy.timeCapsuleUndoWindow, 86_400)
        XCTAssertFalse(policy.timeCapsuleAuthorCanPeekWhileSealed)
        XCTAssertFalse(policy.timeCapsulePartnerCanPeekWhileSealed)
        XCTAssertFalse(policy.copyKeys.sealedPartnerPreview.isEmpty)
    }

    // MARK: - 5 Heart Stamps

    func testStampCatalogHasFiveStableCodableKindsAndNoPush() throws {
        XCTAssertEqual(MemoryStampKind.allCases.count, 5)
        XCTAssertFalse(MemoryStampRules.shouldSendPushNotification())

        let rawValues = Set(MemoryStampKind.allCases.map(\.rawValue))
        XCTAssertEqual(rawValues.count, 5)
        for kind in MemoryStampKind.allCases {
            XCTAssertFalse(kind.defaultSymbolName.isEmpty)
            XCTAssertFalse(kind.copyKey.isEmpty)
            let data = try JSONEncoder().encode(kind)
            let decoded = try JSONDecoder().decode(MemoryStampKind.self, from: data)
            XCTAssertEqual(decoded, kind)
        }
    }

    func testStampToggleAddsReplacesRemovesAndPreservesPartnerStamp() throws {
        let t1 = try utcDate("2026-12-16T10:00:00Z")
        let t2 = try utcDate("2026-12-16T10:05:00Z")
        let t3 = try utcDate("2026-12-16T10:10:00Z")

        let partnerExisting = [MemoryStampEntry(author: .partner, kind: .love, stampedAt: t1)]

        // Me adds .iRememberToo beside partner's .love.
        let added = MemoryStampRules.toggle(.iRememberToo, by: .me, in: partnerExisting, at: t2)
        XCTAssertEqual(added.count, 2)
        XCTAssertEqual(added.map(\.kind), [.love, .iRememberToo])

        // Me picks .wantToGoAgain -> replaces my previous single stamp; partner's stays untouched.
        let replaced = MemoryStampRules.toggle(.wantToGoAgain, by: .me, in: added, at: t3)
        XCTAssertEqual(replaced.count, 2)
        XCTAssertTrue(replaced.contains(where: { $0.author == .partner && $0.kind == .love }))
        XCTAssertTrue(replaced.contains(where: { $0.author == .me && $0.kind == .wantToGoAgain }))

        // Me taps .wantToGoAgain again -> removes my stamp, leaving only partner's.
        let removed = MemoryStampRules.toggle(.wantToGoAgain, by: .me, in: replaced, at: t3)
        XCTAssertEqual(removed, partnerExisting)
    }

    func testStampPolicyCanRestrictEnabledKindsWhileAllowingRemoval() throws {
        let t1 = try utcDate("2026-12-16T10:00:00Z")
        let fourStampPolicy = CoupleRitualPolicy(
            enabledStamps: [.love, .laughed, .hug, .iRememberToo]
        )

        XCTAssertEqual(MemoryStampRules.availableKinds(policy: fourStampPolicy).count, 4)

        // Adding a disabled kind is ignored.
        let unchanged = MemoryStampRules.toggle(.wantToGoAgain, by: .me, in: [], at: t1, policy: fourStampPolicy)
        XCTAssertTrue(unchanged.isEmpty)

        // Removing a previously synced disabled kind still works.
        let existing = [MemoryStampEntry(author: .me, kind: .wantToGoAgain, stampedAt: t1)]
        let cleared = MemoryStampRules.toggle(.wantToGoAgain, by: .me, in: existing, at: t1, policy: fourStampPolicy)
        XCTAssertTrue(cleared.isEmpty)
    }

    func testStampNormalizeDeduplicatesAndOrdersDeterministically() throws {
        let t1 = try utcDate("2026-12-16T09:00:00Z")
        let t2 = try utcDate("2026-12-16T09:30:00Z")
        let t3 = try utcDate("2026-12-16T10:00:00Z")

        let raw = [
            MemoryStampEntry(author: .partner, kind: .hug, stampedAt: t1),
            MemoryStampEntry(author: .me, kind: .hug, stampedAt: t1),
            MemoryStampEntry(author: .me, kind: .hug, stampedAt: t2),
            MemoryStampEntry(author: .me, kind: .love, stampedAt: t3),
        ]

        // Default limit = 1 per author keeps me's newest (.love at t3) and partner's (.hug at t1).
        let singleLimit = MemoryStampRules.normalize(raw)
        XCTAssertEqual(singleLimit.count, 2)
        XCTAssertEqual(singleLimit[0], MemoryStampEntry(author: .me, kind: .love, stampedAt: t3))
        XCTAssertEqual(singleLimit[1], MemoryStampEntry(author: .partner, kind: .hug, stampedAt: t1))

        // Higher limit = 2 keeps both of me's deduplicated stamps and sorts .me before .partner for .hug.
        let multiPolicy = CoupleRitualPolicy(maxStampsPerAuthorPerMemory: 2)
        let multiLimit = MemoryStampRules.normalize(raw, policy: multiPolicy)
        XCTAssertEqual(multiLimit.count, 3)
        XCTAssertEqual(multiLimit[0], MemoryStampEntry(author: .me, kind: .love, stampedAt: t3))
        XCTAssertEqual(multiLimit[1], MemoryStampEntry(author: .me, kind: .hug, stampedAt: t2))
        XCTAssertEqual(multiLimit[2], MemoryStampEntry(author: .partner, kind: .hug, stampedAt: t1))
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
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .detail),
            .empty
        )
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

    func testBlindBoxWaitingForPartnerWhenOnlyMeWroteSealed() {
        let input = BlindBoxInput(
            ownText: "Kept a surprise note.",
            partnerText: nil,
            ownSealed: true,
            partnerSealed: false
        )
        let state = BlindBoxRules.evaluate(input)
        XCTAssertEqual(state, .waitingForPartner)
        XCTAssertFalse(BlindBoxRules.showsOpenedTogetherBadge(for: state))
        XCTAssertEqual(BlindBoxRules.partnerDisplayText(for: input, surface: .recentFeed), .empty)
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

        // Section 5 item 3: hidden everywhere (detail, grid preview, Recent feed, chapter read).
        let expectedPlaceholder = CoupleRitualPolicy.default.copyKeys.sealedPartnerPreview
        for surface in MemoryDisplaySurface.allCases {
            XCTAssertTrue(BlindBoxRules.shouldMaskPartnerText(state: state, surface: surface))
            XCTAssertEqual(
                BlindBoxRules.partnerDisplayText(for: waitingInput, surface: surface),
                .masked(copyKey: expectedPlaceholder)
            )
        }

        // Once I save my own memory, both open together everywhere.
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
        customPolicy.hideSealedPartnerTextInPreviews = false
        customPolicy.copyKeys.sealedPartnerPreview = "Custom gentle line"

        // Detail remains masked with the customized copy key; secondary previews immediately unmasked.
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .detail, policy: customPolicy),
            .masked(copyKey: "Custom gentle line")
        )
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .gridPreview, policy: customPolicy),
            .visible(secret)
        )
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .recentFeed, policy: customPolicy),
            .visible(secret)
        )

        // Selective surface masking (e.g. mask Recent feed only, not grid preview).
        var recentOnlyPolicy = CoupleRitualPolicy.default
        recentOnlyPolicy.blindBoxMaskedPreviewSurfaces = [.detail, .recentFeed]
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .recentFeed, policy: recentOnlyPolicy),
            .masked(copyKey: recentOnlyPolicy.copyKeys.sealedPartnerPreview)
        )
        XCTAssertEqual(
            BlindBoxRules.partnerDisplayText(for: input, surface: .gridPreview, policy: recentOnlyPolicy),
            .visible(secret)
        )
    }

    // MARK: - Days-Together Counter & Milestones

    func testDaysTogetherReturnsNilForFutureStartDate() throws {
        let start = try utcDay(2027, 1, 1)
        let now = try utcDay(2026, 12, 16)
        XCTAssertNil(DaysTogetherCounter.snapshot(startDate: start, now: now, calendar: utcCalendar))
    }

    func testDaysTogetherOnStartDayCountsDayOneAndFirstAnniversaryNextYear() throws {
        let start = try utcDate("2026-12-16T08:00:00Z")
        let laterSameDay = try utcDate("2026-12-16T22:30:00Z")
        let snapshot = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDate: start, now: laterSameDay, calendar: utcCalendar)
        )

        XCTAssertEqual(snapshot.daysTogether, 1)
        XCTAssertEqual(snapshot.nextAnniversaryNumber, 1)
        XCTAssertEqual(snapshot.nextAnniversaryDate, try utcDay(2027, 12, 16))
        XCTAssertEqual(snapshot.daysUntilNextAnniversary, 365)
        XCTAssertFalse(snapshot.isAnniversaryToday)
        XCTAssertFalse(snapshot.isAnniversaryApproaching)
        XCTAssertEqual(snapshot.nextRoundDayMilestone?.targetDay, 100)
        XCTAssertEqual(snapshot.nextRoundDayMilestone?.daysRemaining, 99)
    }

    func testDaysTogetherApproachingSevenDayHighlightAndAnniversaryRollover() throws {
        let start = try utcDay(2023, 12, 28)

        // 12 days before 3rd anniversary (2026-12-16): not yet in 7-day highlight window.
        let dec16 = try utcDay(2026, 12, 16)
        let snap12 = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDate: start, now: dec16, calendar: utcCalendar)
        )
        XCTAssertEqual(snap12.daysTogether, 1085)
        XCTAssertEqual(snap12.nextAnniversaryNumber, 3)
        XCTAssertEqual(snap12.daysUntilNextAnniversary, 12)
        XCTAssertFalse(snap12.isAnniversaryToday)
        XCTAssertFalse(snap12.isAnniversaryApproaching)

        // Zero-based policy variant matches 1,084 elapsed days & Jan 1 -> 1,100.
        let elapsedPolicy = CoupleRitualPolicy(daysTogetherStartsAtOne: false)
        let snapElapsed = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDate: start, now: dec16, calendar: utcCalendar, policy: elapsedPolicy)
        )
        XCTAssertEqual(snapElapsed.daysTogether, 1084)
        XCTAssertEqual(snapElapsed.nextRoundDayMilestone?.targetDay, 1100)
        XCTAssertEqual(snapElapsed.nextRoundDayMilestone?.daysRemaining, 16)
        XCTAssertEqual(snapElapsed.nextRoundDayMilestone?.date, try utcDay(2027, 1, 1))

        // 8 days before -> still false; 7 days before -> approaching true.
        let dec20 = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDate: start, now: try utcDay(2026, 12, 20), calendar: utcCalendar)
        )
        XCTAssertEqual(dec20.daysUntilNextAnniversary, 8)
        XCTAssertFalse(dec20.isAnniversaryApproaching)

        let dec21 = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDate: start, now: try utcDay(2026, 12, 21), calendar: utcCalendar)
        )
        XCTAssertEqual(dec21.daysUntilNextAnniversary, 7)
        XCTAssertTrue(dec21.isAnniversaryApproaching)

        // Exact 3rd anniversary day.
        let dec28 = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDate: start, now: try utcDay(2026, 12, 28), calendar: utcCalendar)
        )
        XCTAssertEqual(dec28.nextAnniversaryNumber, 3)
        XCTAssertEqual(dec28.daysUntilNextAnniversary, 0)
        XCTAssertTrue(dec28.isAnniversaryToday)
        XCTAssertTrue(dec28.isAnniversaryApproaching)

        // Day after 3rd anniversary rolls to 4th anniversary.
        let dec29 = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDate: start, now: try utcDay(2026, 12, 29), calendar: utcCalendar)
        )
        XCTAssertEqual(dec29.nextAnniversaryNumber, 4)
        XCTAssertEqual(dec29.nextAnniversaryDate, try utcDay(2027, 12, 28))
        XCTAssertEqual(dec29.daysUntilNextAnniversary, 364)
        XCTAssertFalse(dec29.isAnniversaryToday)
        XCTAssertFalse(dec29.isAnniversaryApproaching)
    }

    func testDaysTogetherHandlesLeapDayAnniversary() throws {
        let leapStart = try utcDay(2024, 2, 29)

        // In non-leap 2025, Feb 29 clamps to Feb 28.
        let feb28NonLeap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDate: leapStart, now: try utcDay(2025, 2, 28), calendar: utcCalendar)
        )
        XCTAssertEqual(feb28NonLeap.nextAnniversaryNumber, 1)
        XCTAssertEqual(feb28NonLeap.nextAnniversaryDate, try utcDay(2025, 2, 28))
        XCTAssertTrue(feb28NonLeap.isAnniversaryToday)

        // In leap 2028, Feb 29 is preserved.
        let feb28Leap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDate: leapStart, now: try utcDay(2028, 2, 28), calendar: utcCalendar)
        )
        XCTAssertEqual(feb28Leap.nextAnniversaryNumber, 4)
        XCTAssertEqual(feb28Leap.nextAnniversaryDate, try utcDay(2028, 2, 29))
        XCTAssertEqual(feb28Leap.daysUntilNextAnniversary, 1)
        XCTAssertFalse(feb28Leap.isAnniversaryToday)
        XCTAssertTrue(feb28Leap.isAnniversaryApproaching)
    }

    func testRoundDayMilestoneCelebratesExactMultiple() throws {
        let start = try utcDay(2026, 1, 1)
        let day100 = try XCTUnwrap(utcCalendar.date(byAdding: .day, value: 99, to: start))
        let snap = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDate: start, now: day100, calendar: utcCalendar)
        )
        XCTAssertEqual(snap.daysTogether, 100)
        XCTAssertEqual(snap.nextRoundDayMilestone?.targetDay, 100)
        XCTAssertEqual(snap.nextRoundDayMilestone?.daysRemaining, 0)
        XCTAssertEqual(snap.nextRoundDayMilestone?.date, day100)
    }

    func testSortedMilestoneCountdownsOrderSoonestFirstAndPastOneTimeLast() throws {
        let now = try utcDay(2026, 12, 16)
        let items = [
            MilestoneItem(id: "lin-birthday", date: try utcDay(1996, 8, 6), repeatsYearly: true),
            MilestoneItem(id: "past-trip", date: try utcDay(2025, 5, 1), repeatsYearly: false),
            MilestoneItem(id: "anniversary", date: try utcDay(2023, 12, 28), repeatsYearly: true),
            MilestoneItem(id: "su-birthday", date: try utcDay(1997, 3, 19), repeatsYearly: true),
            MilestoneItem(id: "today-event", date: try utcDay(2026, 12, 16), repeatsYearly: false),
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

    func testTimeCapsuleUnlockDateMustBeStrictlyFutureDay() throws {
        let sealedAt = try utcDate("2026-12-16T09:00:00Z")
        let yesterday = try utcDate("2026-12-15T23:59:59Z")
        let laterToday = try utcDate("2026-12-16T23:59:59Z")
        let tomorrowEarly = try utcDate("2026-12-17T00:01:00Z")

        XCTAssertEqual(
            TimeCapsuleRules.validateUnlockDate(yesterday, sealedAt: sealedAt, calendar: utcCalendar),
            .mustBeInFuture
        )
        XCTAssertEqual(
            TimeCapsuleRules.validateUnlockDate(laterToday, sealedAt: sealedAt, calendar: utcCalendar),
            .mustBeInFuture
        )
        XCTAssertEqual(
            TimeCapsuleRules.validateUnlockDate(tomorrowEarly, sealedAt: sealedAt, calendar: utcCalendar),
            .valid(unlockDay: try utcDay(2026, 12, 17))
        )
    }

    func testTimeCapsulePresetsSuggestNextYearAndFutureAnniversary() throws {
        let dec16 = try utcDate("2026-12-16T14:00:00Z")
        let start = try utcDay(2023, 12, 28)
        let presets = TimeCapsuleRules.presets(from: dec16, coupleStartDate: start, calendar: utcCalendar)

        XCTAssertEqual(presets.oneYearFromToday, try utcDay(2027, 12, 16))
        XCTAssertEqual(presets.nextAnniversary, try utcDay(2026, 12, 28))

        // On anniversary day itself, preset skips to next year's anniversary (strictly future).
        let onAnniversary = try utcDate("2026-12-28T10:00:00Z")
        let presetsOnDay = TimeCapsuleRules.presets(from: onAnniversary, coupleStartDate: start, calendar: utcCalendar)
        XCTAssertEqual(presetsOnDay.nextAnniversary, try utcDay(2027, 12, 28))
    }

    func testTimeCapsule24HourUndoWindowForAuthorOnlyAndNoPeeking() throws {
        let sealedAt = try utcDate("2026-12-16T12:00:00Z")
        let unlockDate = try utcDay(2027, 12, 16)
        let expectedDeadline = try utcDate("2026-12-17T12:00:00Z")

        // Author 1 hour after sealing: cannot peek, CAN undo.
        let plus1h = try utcDate("2026-12-16T13:00:00Z")
        let authorWithin = TimeCapsuleRules.evaluate(
            unlockDate: unlockDate,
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
            TimeCapsuleRules.undoRemainingSeconds(sealedAt: sealedAt, now: plus1h, author: .me, viewer: .me),
            23 * 3600
        )

        // Exact 24-hour boundary: still undoable (0 s remaining).
        let exact24h = try utcDate("2026-12-17T12:00:00Z")
        let authorAtBoundary = TimeCapsuleRules.evaluate(
            unlockDate: unlockDate,
            sealedAt: sealedAt,
            isOpened: false,
            author: .me,
            viewer: .me,
            now: exact24h,
            calendar: utcCalendar
        )
        XCTAssertTrue(authorAtBoundary.canUndoSeal)
        XCTAssertEqual(
            TimeCapsuleRules.undoRemainingSeconds(sealedAt: sealedAt, now: exact24h, author: .me, viewer: .me),
            0
        )

        // 1 second past 24 hours: undo expired.
        let past24h = try utcDate("2026-12-17T12:00:01Z")
        let authorAfter = TimeCapsuleRules.evaluate(
            unlockDate: unlockDate,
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
            TimeCapsuleRules.undoRemainingSeconds(sealedAt: sealedAt, now: past24h, author: .me, viewer: .me)
        )

        // Partner within 24 hours: NEVER allowed to undo or peek.
        let partnerWithin = TimeCapsuleRules.evaluate(
            unlockDate: unlockDate,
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

        // Clock before sealedAt never allows undo.
        let beforeSeal = try utcDate("2026-12-16T11:59:59Z")
        XCTAssertNil(
            TimeCapsuleRules.undoRemainingSeconds(sealedAt: sealedAt, now: beforeSeal, author: .me, viewer: .me)
        )

        // Missing sealedAt timestamp (legacy/synced record) stays safely sealed without undo.
        let missingSealTimestamp = TimeCapsuleRules.evaluate(
            unlockDate: unlockDate,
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
        let sealedAt = try utcDate("2026-12-16T12:00:00Z")
        let unlockDate = try utcDay(2027, 12, 16)
        let now = try utcDate("2026-12-16T12:05:00Z")

        let noUndoPolicy = CoupleRitualPolicy(timeCapsuleUndoWindow: 0)
        let stateNoUndo = TimeCapsuleRules.evaluate(
            unlockDate: unlockDate,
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
            unlockDate: unlockDate,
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
            unlockDate: unlockDate,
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
        let sealedAt = try utcDate("2026-12-16T23:00:00Z")
        let unlockDay = try utcDay(2026, 12, 17)
        let unlockMoment = try utcDate("2026-12-17T00:00:00Z")

        // Even though only 1 hour passed since sealing, unlock day arrived -> readyToOpen (no undo).
        let ready = TimeCapsuleRules.evaluate(
            unlockDate: unlockDay,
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

        // Once opened (even if local clock lags behind a partner in an earlier timezone), stays opened.
        let earlierLocalClock = try utcDate("2026-12-16T23:30:00Z")
        let opened = TimeCapsuleRules.evaluate(
            unlockDate: unlockDay,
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
        let unlockDay = try utcDay(2027, 12, 16)
        let sealedAt = try utcDate("2026-12-16T12:00:00Z")
        let now = try utcDate("2026-12-16T15:00:00Z")
        let policy = CoupleRitualPolicy.default

        let bothWrote = BlindBoxInput(
            ownText: "My note",
            partnerText: "Partner future letter",
            ownSealed: true,
            partnerSealed: true
        )

        // Sealed capsule hides text even though both wrote.
        let sealedCapsule = TimeCapsuleRules.evaluate(
            unlockDate: unlockDay,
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
            .masked(copyKey: policy.copyKeys.timeCapsuleSealedHint)
        )

        // Ready-to-open capsule shows open action until tapped.
        let readyCapsule = TimeCapsuleState.readyToOpen(unlockDay: unlockDay)
        XCTAssertEqual(
            CoupleRitualMemoryDisplay.resolvePartnerText(
                blindBox: bothWrote,
                capsuleState: readyCapsule,
                surface: .recentFeed
            ),
            .masked(copyKey: policy.copyKeys.timeCapsuleOpenAction)
        )

        // Opened capsule still respects blind-box if viewer hasn't written yet.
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
            .masked(copyKey: policy.copyKeys.sealedPartnerPreview)
        )

        // Opened capsule + both wrote -> visible!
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
