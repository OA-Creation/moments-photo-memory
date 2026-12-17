import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Unit tests for Line CA1b: `CoupleRitualsFlag` gating, `MacCoupleRitualsStore`
/// day-key validation, days-together & important dates (reminder default OFF),
/// per-person opened capsule `LocalDecision` storage, 24-hour retract/re-seal,
/// and `TodayCardPolicy` single-slot priority and rotation.
@MainActor
final class MacMilestonesAndCapsuleTests: XCTestCase {
    private var utcCalendar: Calendar { CalendarDay.utcGregorianCalendar }

    private func makeInMemoryContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Schema(versionedSchema: SchemaV13.self), configurations: config)
        return ModelContext(container)
    }

    private func makeSuite() -> UserDefaults {
        let suiteName = "moments.ca1b.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    private func isoDate(_ iso: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return try XCTUnwrap(formatter.date(from: iso))
    }

    func testCoupleRitualsFlagDefaultsOffAndSupportsOverride() {
        let defaults = makeSuite()
        XCTAssertFalse(CoupleRitualsFlag.defaultEnabled)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(true, in: defaults)
        XCTAssertTrue(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(nil, in: defaults)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))
    }

    func testDayKeyFormatAndStrictParseRejectInvalidCalendarDates() {
        let leapDay = CalendarDay(year: 2024, month: 2, day: 29)
        XCTAssertEqual(MacCoupleRitualsStore.formatDayKey(leapDay), "2024-02-29")
        XCTAssertEqual(MacCoupleRitualsStore.parseDayKey("2024-02-29"), leapDay)

        XCTAssertNil(MacCoupleRitualsStore.parseDayKey("2025-02-29"), "Non-leap Feb 29 must be rejected")
        XCTAssertNil(MacCoupleRitualsStore.parseDayKey("2026-13-01"))
        XCTAssertNil(MacCoupleRitualsStore.parseDayKey("2026-2-5"))
        XCTAssertNil(MacCoupleRitualsStore.parseDayKey("not-a-date"))
    }

    func testMilestoneRemindersDefaultOffAndPersistLocally() {
        let defaults = makeSuite()
        XCTAssertFalse(
            MacCoupleRitualsStore.remindersEnabled(defaults: defaults),
            "Important dates reminders must be off by default (P-Couple-A Q4)"
        )

        MacCoupleRitualsStore.setRemindersEnabled(true, defaults: defaults)
        XCTAssertTrue(MacCoupleRitualsStore.remindersEnabled(defaults: defaults))

        MacCoupleRitualsStore.setRemindersEnabled(false, defaults: defaults)
        XCTAssertFalse(MacCoupleRitualsStore.remindersEnabled(defaults: defaults))
    }

    func testOpenedCapsuleIDsUseMonotoneJSONUnionInDecisionStore() {
        let defaults = makeSuite()
        XCTAssertTrue(MacCoupleRitualsStore.openedCapsuleIDs(store: defaults).isEmpty)

        let first = MacCoupleRitualsStore.markCapsulesOpened(["cap-b", " cap-a ", ""], store: defaults)
        XCTAssertEqual(first, ["cap-a", "cap-b"])
        XCTAssertEqual(
            defaults.string(forKey: MacCoupleRitualsStore.openedCapsulesKey),
            "[\"cap-a\",\"cap-b\"]",
            "Opened IDs must persist as sorted JSON array string matching V13 CrossDeviceSyncKeys"
        )

        let merged = MacCoupleRitualsStore.markCapsulesOpened(["cap-c", "cap-a"], store: defaults)
        XCTAssertEqual(merged, ["cap-a", "cap-b", "cap-c"])
        XCTAssertEqual(MacCoupleRitualsStore.openedCapsuleIDs(store: defaults), ["cap-a", "cap-b", "cap-c"])

        // Legacy plain [String] array decoding still works safely.
        defaults.set(["legacy-1"], forKey: MacCoupleRitualsStore.openedCapsulesKey)
        XCTAssertEqual(MacCoupleRitualsStore.openedCapsuleIDs(store: defaults), ["legacy-1"])
    }

    func testUpsertTogetherStartUsesDeterministicSingletonAndComputesSnapshot() throws {
        let context = try makeInMemoryContext()
        let now = try isoDate("2026-12-17T12:00:00Z")
        let initialStart = CalendarDay(year: 2023, month: 12, day: 28)

        MacCoupleRitualsStore.upsertTogetherStart(initialStart, existing: nil, in: context, now: now)
        var fetched = try context.fetch(FetchDescriptor<MilestoneDate>())
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched[0].id, MilestoneDate.togetherStartID)
        XCTAssertEqual(fetched[0].dayKey, "2023-12-28")

        let snapshot = try XCTUnwrap(
            MacCoupleRitualsStore.daysTogetherSnapshot(in: fetched, now: now, calendar: utcCalendar)
        )
        XCTAssertEqual(snapshot.daysTogether, 1086)
        XCTAssertEqual(snapshot.nextAnniversaryNumber, 3)
        XCTAssertEqual(snapshot.daysUntilNextAnniversary, 11)
        XCTAssertFalse(snapshot.isAnniversaryApproaching)

        // Updating keeps singleton row without creating a duplicate.
        let updatedStart = CalendarDay(year: 2023, month: 12, day: 22)
        MacCoupleRitualsStore.upsertTogetherStart(updatedStart, existing: fetched[0], in: context, now: now)
        fetched = try context.fetch(FetchDescriptor<MilestoneDate>())
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched[0].dayKey, "2023-12-22")

        let approaching = try XCTUnwrap(
            MacCoupleRitualsStore.daysTogetherSnapshot(in: fetched, now: now, calendar: utcCalendar)
        )
        XCTAssertEqual(approaching.daysUntilNextAnniversary, 5)
        XCTAssertTrue(approaching.isAnniversaryApproaching)
    }

    func testAddMilestoneValidatesTitleAndDetectsAnniversaryToday() throws {
        let context = try makeInMemoryContext()
        let now = try isoDate("2026-12-17T12:00:00Z")

        XCTAssertNil(
            MacCoupleRitualsStore.addMilestone(
                title: "   ", kind: .birthday, day: CalendarDay(year: 1995, month: 12, day: 17),
                repeatsYearly: true, note: nil, in: context, now: now
            )
        )

        let added = try XCTUnwrap(
            MacCoupleRitualsStore.addMilestone(
                title: "  First Trip  ", kind: .anniversary, day: CalendarDay(year: 2024, month: 12, day: 17),
                repeatsYearly: true, note: "  Kyoto  ", in: context, now: now
            )
        )
        XCTAssertEqual(added.title, "First Trip")
        XCTAssertEqual(added.note, "Kyoto")

        let milestones = try context.fetch(FetchDescriptor<MilestoneDate>())
        let todayHit = try XCTUnwrap(
            MacCoupleRitualsStore.anniversaryToday(in: milestones, now: now, calendar: utcCalendar)
        )
        XCTAssertEqual(todayHit.title, "First Trip")
        XCTAssertEqual(todayHit.yearCount, 2)
    }

    func testTimeCapsuleSeal24HourUndoAndOpenLifecycle() throws {
        let context = try makeInMemoryContext()
        let defaults = makeSuite()
        let now = try isoDate("2026-12-17T10:00:00Z")
        let today = CalendarDay(year: 2026, month: 12, day: 17)
        let futureDay = CalendarDay(year: 2027, month: 12, day: 17)

        // Today or empty text must be rejected.
        XCTAssertNil(
            MacCoupleRitualsStore.sealCapsule(
                editing: nil, title: "Too Soon", text: "Hello", unlockDay: today,
                in: context, now: now, calendar: utcCalendar
            )
        )
        XCTAssertNil(
            MacCoupleRitualsStore.sealCapsule(
                editing: nil, title: "Empty", text: "   ", unlockDay: futureDay,
                in: context, now: now, calendar: utcCalendar
            )
        )

        // Seal a future capsule.
        let capsule = try XCTUnwrap(
            MacCoupleRitualsStore.sealCapsule(
                editing: nil, title: "  Next Winter  ", text: "See you in a year", unlockDay: futureDay,
                in: context, now: now, calendar: utcCalendar
            )
        )
        XCTAssertEqual(capsule.title, "Next Winter")

        // Immediately after sealing: sealed, body hidden, author CAN retract within 24 hours.
        let withinUndo = MacCoupleRitualsStore.capsuleState(
            for: capsule, openedIDs: [], now: now.addingTimeInterval(3_600), calendar: utcCalendar
        )
        XCTAssertFalse(withinUndo.isBodyVisible)
        XCTAssertTrue(withinUndo.canUndoSeal)

        // Retract and re-seal updates text and refreshes sealedAt.
        let editTime = now.addingTimeInterval(7_200)
        let edited = try XCTUnwrap(
            MacCoupleRitualsStore.sealCapsule(
                editing: capsule, title: "Updated Winter", text: "See you in a year, updated",
                unlockDay: futureDay, in: context, now: editTime, calendar: utcCalendar
            )
        )
        XCTAssertEqual(edited.id, capsule.id)
        XCTAssertEqual(edited.text, "See you in a year, updated")
        XCTAssertEqual(edited.sealedAt, editTime)

        // After 24 hours: still sealed, body hidden, CANNOT retract anymore.
        let afterUndo = MacCoupleRitualsStore.capsuleState(
            for: edited, openedIDs: [], now: editTime.addingTimeInterval(25 * 3_600), calendar: utcCalendar
        )
        XCTAssertFalse(afterUndo.isBodyVisible)
        XCTAssertFalse(afterUndo.canUndoSeal)

        // On unlock day: becomes readyToOpen and appears in dueCapsules.
        let unlockNow = try isoDate("2027-12-17T08:00:00Z")
        let due = MacCoupleRitualsStore.dueCapsules(in: [edited], openedIDs: [], now: unlockNow, calendar: utcCalendar)
        XCTAssertEqual(due.map(\.id), [edited.id])

        // Opening records per-person openedID and moves state to .opened (body visible).
        let openedIDs = MacCoupleRitualsStore.markCapsulesOpened([edited.id], store: defaults)
        let openedState = MacCoupleRitualsStore.capsuleState(
            for: edited, openedIDs: openedIDs, now: unlockNow, calendar: utcCalendar
        )
        XCTAssertTrue(openedState.isBodyVisible)
        XCTAssertTrue(MacCoupleRitualsStore.dueCapsules(in: [edited], openedIDs: openedIDs, now: unlockNow, calendar: utcCalendar).isEmpty)
    }

    func testTodayCardPriorityAndDismissalRotationWithRituals() throws {
        let defaults = makeSuite()
        let now = try isoDate("2026-12-17T12:00:00Z")
        let inputs = TodayCardInputs(hasDueCapsule: true, hasAnniversaryToday: true, hasOnThisDay: true)

        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: inputs, now: now, calendar: utcCalendar,
                dismissedKinds: MacCoupleRitualsStore.dismissedTodayRitualKinds(now: now, calendar: utcCalendar, store: defaults)
            ),
            .dueCapsule
        )

        MacCoupleRitualsStore.dismissTodayCard(.dueCapsule, now: now, calendar: utcCalendar, store: defaults)
        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: inputs, now: now, calendar: utcCalendar,
                dismissedKinds: MacCoupleRitualsStore.dismissedTodayRitualKinds(now: now, calendar: utcCalendar, store: defaults)
            ),
            .anniversaryToday
        )

        MacCoupleRitualsStore.dismissTodayCard(.anniversaryToday, now: now, calendar: utcCalendar, store: defaults)
        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: inputs, now: now, calendar: utcCalendar,
                dismissedKinds: MacCoupleRitualsStore.dismissedTodayRitualKinds(now: now, calendar: utcCalendar, store: defaults)
            ),
            .onThisDay
        )
    }
}
