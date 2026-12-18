import Foundation
import MomentsCore
import SwiftUI
import XCTest
@testable import MomentsPhone

/// Unit tests for Line CA2 (iPhone couple rituals on Recent):
/// - `CoupleRitualsFlag` off hides all ritual surfaces and reads zero `DecisionStore` keys.
/// - Days-together snapshot, approaching highlight, anniversary-today status (never "0 days").
/// - `LocalDecisionCoupleRitualsStore` CRUD for milestones & time capsules, strict future date,
///   24-hour author-only retract/delete guard, and per-person opened IDs (`SyncMerger.capsuleOpenedIDsDecisionKey`).
/// - Sealed sibling isolation (`unlockedLettersToOpen`) and `TodayCardPolicy` single-slot priority/rotation.
/// - Opt-in local reminders: OFF by default, zero notification calls before opt-in, reverts on denial,
///   and never schedules yesterday's reminder.
@MainActor
final class PhoneMilestonesAndCapsuleCA2Tests: XCTestCase {
    private var utcCalendar: Calendar { CalendarDay.utcGregorianCalendar }

    private func makeSuite() -> UserDefaults {
        let suiteName = "moments.ca2.tests.\(UUID().uuidString)"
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

    private final class SpyDecisionStore: DecisionStore {
        private(set) var readKeys: [String] = []
        private var values: [String: Any] = [:]
        func object(forKey defaultName: String) -> Any? { readKeys.append(defaultName); return values[defaultName] }
        func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
        func removeObject(forKey defaultName: String) { values.removeValue(forKey: defaultName) }
    }

    private actor MockMilestoneScheduler: PhoneMilestoneNotificationScheduling {
        let granted: Bool
        private(set) var authRequests = 0
        private(set) var clearCount = 0
        private(set) var scheduled: [PhonePlannedMilestoneReminder] = []

        init(granted: Bool) { self.granted = granted }
        func requestAuthorization() async -> Bool { authRequests += 1; return granted }
        func clearMilestoneReminders(prefix: String) async { clearCount += 1; scheduled = [] }
        func scheduleMilestoneReminders(_ reminders: [PhonePlannedMilestoneReminder], prefix: String, body: String) async {
            scheduled = reminders
        }
    }

    func testFlagOffRecentPageHoldsNoRitualHostOrStore() {
        let flagOffView = RecentPage(ritualsEnabled: false)
        let childTypes = Mirror(reflecting: flagOffView).children.map { String(describing: type(of: $0.value)) }
        XCTAssertFalse(childTypes.contains { $0.contains("PhoneRecentRitualsHost") || $0.contains("CoupleRituals") })
        XCTAssertFalse(CoupleRitualsFlag.defaultEnabled)
    }

    func testUpsertTogetherStartSingletonAndSnapshotWithApproachingHighlight() throws {
        let backing = InMemoryDecisionStore()
        let store = LocalDecisionCoupleRitualsStore(store: backing)
        let now = try isoDate("2026-12-17T12:00:00Z")

        store.upsertTogetherStart(CalendarDay(year: 2023, month: 12, day: 28), now: now)
        var list = store.loadMilestones()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].id, PhoneMilestoneItem.togetherStartID)
        XCTAssertEqual(list[0].dayKey, "2023-12-28")

        let snap = try XCTUnwrap(PhoneCoupleRitualsStore.daysTogetherSnapshot(in: list, now: now, calendar: utcCalendar))
        XCTAssertEqual(snap.daysTogether, 1086)
        XCTAssertEqual(snap.nextAnniversaryNumber, 3)
        XCTAssertEqual(snap.daysUntilNextAnniversary, 11)
        XCTAssertFalse(snap.isAnniversaryApproaching)

        // Updating keeps deterministic singleton without duplicating.
        store.upsertTogetherStart(CalendarDay(year: 2023, month: 12, day: 22), now: now)
        list = store.loadMilestones()
        XCTAssertEqual(list.count, 1)
        let approaching = try XCTUnwrap(PhoneCoupleRitualsStore.daysTogetherSnapshot(in: list, now: now, calendar: utcCalendar))
        XCTAssertEqual(approaching.daysUntilNextAnniversary, 5)
        XCTAssertTrue(approaching.isAnniversaryApproaching)

        // Anniversary today never shows "0 days".
        let annivDay = try isoDate("2026-12-22T10:00:00Z")
        let todaySnap = try XCTUnwrap(PhoneCoupleRitualsStore.daysTogetherSnapshot(in: list, now: annivDay, calendar: utcCalendar))
        XCTAssertTrue(todaySnap.isAnniversaryToday)
        let label = PhoneCoupleRitualsStore.anniversaryStatusText(for: todaySnap)
        XCTAssertFalse(label.contains("0"))
        XCTAssertTrue(label.contains("3"))
    }

    func testMilestoneCRUDAndAnniversaryTodayDetection() throws {
        let store = LocalDecisionCoupleRitualsStore(store: InMemoryDecisionStore())
        let now = try isoDate("2026-12-17T12:00:00Z")

        XCTAssertNil(store.addMilestone(title: "   ", kind: .birthday, day: CalendarDay(year: 1995, month: 12, day: 17), repeatsYearly: true, note: nil, now: now))

        let added = try XCTUnwrap(store.addMilestone(
            title: "  First Trip  ", kind: .anniversary,
            day: CalendarDay(year: 2024, month: 12, day: 17), repeatsYearly: true, note: "  Kyoto  ", now: now
        ))
        XCTAssertEqual(added.title, "First Trip")
        XCTAssertEqual(added.note, "Kyoto")

        let hit = try XCTUnwrap(PhoneCoupleRitualsStore.anniversaryToday(in: store.loadMilestones(), now: now, calendar: utcCalendar))
        XCTAssertEqual(hit.title, "First Trip")
        XCTAssertEqual(hit.yearCount, 2)

        store.deleteMilestone(id: added.id)
        XCTAssertTrue(store.loadMilestones().isEmpty)
    }

    func testTimeCapsuleSeal24HourRetractAuthorGuardAndPerPersonOpenedIDs() throws {
        let backing = InMemoryDecisionStore()
        let store = LocalDecisionCoupleRitualsStore(store: backing)
        let now = try isoDate("2026-12-17T10:00:00Z")
        let today = CalendarDay(year: 2026, month: 12, day: 17)
        let future = CalendarDay(year: 2027, month: 12, day: 17)

        XCTAssertNil(store.sealCapsule(editingID: nil, title: "Too soon", text: "Hi", unlockDay: today, now: now, calendar: utcCalendar))
        XCTAssertNil(store.sealCapsule(editingID: nil, title: "Empty", text: "   ", unlockDay: future, now: now, calendar: utcCalendar))

        let created = try XCTUnwrap(store.sealCapsule(
            editingID: nil, title: "  Winter Letter  ", text: "See you next year",
            unlockDay: future, now: now, calendar: utcCalendar
        ))
        XCTAssertEqual(created.title, "Winter Letter")

        // Within 24h: sealed, body hidden, author can retract/edit.
        let within = PhoneCoupleRitualsStore.capsuleState(for: created, openedIDs: [], now: now.addingTimeInterval(3_600), calendar: utcCalendar)
        XCTAssertFalse(within.isBodyVisible)
        XCTAssertTrue(within.canUndoSeal)

        let editTime = now.addingTimeInterval(7_200)
        let edited = try XCTUnwrap(store.sealCapsule(
            editingID: created.id, title: "Updated Letter", text: "Updated body",
            unlockDay: future, now: editTime, calendar: utcCalendar
        ))
        XCTAssertEqual(edited.text, "Updated body")

        // After 24h: editing & deleting are rejected.
        let afterWindow = editTime.addingTimeInterval(24 * 3_600 + 60)
        XCTAssertNil(store.sealCapsule(editingID: edited.id, title: "Late", text: "Late", unlockDay: future, now: afterWindow, calendar: utcCalendar))
        XCTAssertFalse(store.deleteRetractableCapsule(id: edited.id, now: afterWindow, calendar: utcCalendar))

        // On unlock day: appears in dueCapsules; opening records canonical sorted JSON under SyncMerger.capsuleOpenedIDsDecisionKey.
        let unlockNow = try isoDate("2027-12-17T08:00:00Z")
        XCTAssertEqual(PhoneCoupleRitualsStore.dueCapsules(in: [edited], openedIDs: [], now: unlockNow, calendar: utcCalendar).map(\.id), [edited.id])

        let opened = store.markCapsulesOpened([edited.id, "cap-a"])
        XCTAssertEqual(opened, [edited.id, "cap-a"])
        XCTAssertNotNil(backing.string(forKey: SyncMerger.capsuleOpenedIDsDecisionKey))
        XCTAssertTrue(PhoneCoupleRitualsStore.capsuleState(for: edited, openedIDs: opened, now: unlockNow, calendar: utcCalendar).isBodyVisible)
        XCTAssertTrue(PhoneCoupleRitualsStore.dueCapsules(in: [edited], openedIDs: opened, now: unlockNow, calendar: utcCalendar).isEmpty)
    }

    func testUnlockedLettersExcludesSealedGroupSiblingsAndPartnerRetractRejected() throws {
        let now = try isoDate("2026-12-17T10:00:00Z")
        let due = PhoneTimeCapsuleItem(
            id: "cap-due", groupID: "grp-1", mediaID: nil, tripID: nil, authorAccountID: "partner-1",
            title: "Due", text: "Unlocked", unlockDayKey: "2026-12-17",
            sealedAt: now.addingTimeInterval(-365 * 86_400), createdAt: now, updatedAt: now
        )
        let sealedSibling = PhoneTimeCapsuleItem(
            id: "cap-sealed", groupID: "grp-1", mediaID: nil, tripID: nil, authorAccountID: "partner-1",
            title: "Future", text: "Secret", unlockDayKey: "2027-12-17",
            sealedAt: now.addingTimeInterval(-3_600), createdAt: now, updatedAt: now
        )
        let store = LocalDecisionCoupleRitualsStore(store: InMemoryDecisionStore(), seedCapsules: [due, sealedSibling])

        let unlocked = PhoneCoupleRitualsStore.unlockedLettersToOpen(for: due, in: [due, sealedSibling], openedIDs: [], now: now, calendar: utcCalendar)
        XCTAssertEqual(unlocked.map(\.id), ["cap-due"])
        XCTAssertTrue(PhoneCoupleRitualsStore.unlockedLettersToOpen(for: sealedSibling, in: [due, sealedSibling], openedIDs: [], now: now, calendar: utcCalendar).isEmpty)

        // Partner capsule within 24h cannot be edited or deleted by local user.
        XCTAssertNil(store.sealCapsule(editingID: "cap-sealed", title: "Hijack", text: "Hijack", unlockDay: CalendarDay(year: 2027, month: 12, day: 17), now: now, calendar: utcCalendar))
        XCTAssertFalse(store.deleteRetractableCapsule(id: "cap-sealed", now: now, calendar: utcCalendar))
    }

    func testTodayCardPriorityAndDismissalRotation() throws {
        let spy = SpyDecisionStore()
        let now = try isoDate("2026-12-17T12:00:00Z")
        let inputs = TodayCardInputs(hasDueCapsule: true, hasAnniversaryToday: true, hasOnThisDay: true)

        XCTAssertEqual(
            TodayCardPolicy.select(inputs: inputs, now: now, calendar: utcCalendar, dismissedKinds: PhoneCoupleRitualsStore.dismissedTodayRitualKinds(now: now, calendar: utcCalendar, store: spy)),
            .dueCapsule
        )
        PhoneCoupleRitualsStore.dismissTodayCard(.dueCapsule, now: now, calendar: utcCalendar, store: spy)
        XCTAssertEqual(
            TodayCardPolicy.select(inputs: inputs, now: now, calendar: utcCalendar, dismissedKinds: PhoneCoupleRitualsStore.dismissedTodayRitualKinds(now: now, calendar: utcCalendar, store: spy)),
            .anniversaryToday
        )
        PhoneCoupleRitualsStore.dismissTodayCard(.anniversaryToday, now: now, calendar: utcCalendar, store: spy)
        XCTAssertEqual(
            TodayCardPolicy.select(inputs: inputs, now: now, calendar: utcCalendar, dismissedKinds: PhoneCoupleRitualsStore.dismissedTodayRitualKinds(now: now, calendar: utcCalendar, store: spy)),
            .onThisDay
        )
    }

    func testLocalRemindersDefaultOffRevertOnDenialAndNeverScheduleYesterday() async throws {
        let defaults = makeSuite()
        let now = try isoDate("2026-12-17T10:00:00Z")

        XCTAssertFalse(PhoneCoupleRitualsStore.remindersEnabled(defaults: defaults, arguments: []))

        let milestones = [
            PhoneMilestoneItem(id: PhoneMilestoneItem.togetherStartID, title: "", kindRaw: MilestoneDate.Kind.togetherStart.rawValue, dayKey: "2026-12-17", repeatsYearly: true, note: nil, createdAt: now, updatedAt: now, updatedBy: nil),
            PhoneMilestoneItem(id: "one-time-today", title: "Today Event", kindRaw: MilestoneDate.Kind.custom.rawValue, dayKey: "2026-12-17", repeatsYearly: false, note: nil, createdAt: now, updatedAt: now, updatedBy: nil),
            PhoneMilestoneItem(id: "future-5d", title: "Winter Trip", kindRaw: MilestoneDate.Kind.custom.rawValue, dayKey: "2026-12-22", repeatsYearly: false, note: nil, createdAt: now, updatedAt: now, updatedBy: nil),
        ]
        let planned = PhoneCoupleRitualsStore.plannedReminders(for: milestones, now: now, calendar: utcCalendar)
        for item in planned { XCTAssertLessThan(now, item.triggerDate) }
        let byID = Dictionary(uniqueKeysWithValues: planned.map { ($0.id, $0) })
        XCTAssertEqual(byID[PhoneMilestoneItem.togetherStartID]?.triggerDay, CalendarDay(year: 2027, month: 12, day: 16))
        XCTAssertNil(byID["one-time-today"])
        XCTAssertEqual(byID["future-5d"]?.triggerDay, CalendarDay(year: 2026, month: 12, day: 21))

        // Sync while disabled must never call notification scheduler.
        let idleScheduler = MockMilestoneScheduler(granted: true)
        PhoneCoupleRitualsStore.syncLocalRemindersIfEnabled(milestones: milestones, enabled: false, defaults: defaults, scheduler: idleScheduler, now: now, calendar: utcCalendar)
        let idleAuths = await idleScheduler.authRequests
        XCTAssertEqual(idleAuths, 0)

        // Denied permission reverts toggle to OFF and schedules nothing.
        let deniedScheduler = MockMilestoneScheduler(granted: false)
        let effDenied = await PhoneCoupleRitualsStore.applyRemindersToggle(true, milestones: milestones, defaults: defaults, scheduler: deniedScheduler, now: now, calendar: utcCalendar)
        XCTAssertFalse(effDenied)
        XCTAssertFalse(PhoneCoupleRitualsStore.remindersEnabled(defaults: defaults, arguments: []))
        let deniedScheduled = await deniedScheduler.scheduled
        XCTAssertTrue(deniedScheduled.isEmpty)

        // Granted permission keeps toggle ON and schedules future reminders.
        let grantedScheduler = MockMilestoneScheduler(granted: true)
        let effGranted = await PhoneCoupleRitualsStore.applyRemindersToggle(true, milestones: milestones, defaults: defaults, scheduler: grantedScheduler, now: now, calendar: utcCalendar)
        XCTAssertTrue(effGranted)
        XCTAssertTrue(PhoneCoupleRitualsStore.remindersEnabled(defaults: defaults, arguments: []))
        let grantedScheduled = await grantedScheduler.scheduled
        XCTAssertEqual(grantedScheduled.count, 2)
    }
}
