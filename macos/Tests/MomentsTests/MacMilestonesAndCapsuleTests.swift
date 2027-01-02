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
        let defaults = temporaryDefaults(suiteName)!
        return defaults
    }

    /// Closed before it was sealed, a letter is there again; sealed, it is not.
    func testAnUnsealedLetterWaitsUntilItIsSealed() {
        let store = makeSuite()
        let words = TimeCapsuleDraft(title: "Synthetic title", text: "Synthetic letter", tripID: "synthetic-chapter")
        TimeCapsuleDraftKeeper(store: store, isNew: true).keep(words)
        XCTAssertEqual(TimeCapsuleDraft.load(from: store), words)

        // Changing a sealed letter leaves the waiting one alone.
        let changing = TimeCapsuleDraftKeeper(store: store, isNew: false)
        changing.keep(TimeCapsuleDraft(title: "", text: "Synthetic sealed letter"))
        changing.finish()
        XCTAssertEqual(TimeCapsuleDraft.load(from: store), words)

        let sealing = TimeCapsuleDraftKeeper(store: store, isNew: true)
        sealing.finish()
        // The sheet still reports its words while it closes.
        sealing.keep(words)
        XCTAssertNil(store.object(forKey: TimeCapsuleDraft.key))

        TimeCapsuleDraftKeeper(store: store, isNew: true).keep(words)
        TimeCapsuleDraftKeeper(store: store, isNew: true).keep(TimeCapsuleDraft(title: " ", text: "\n"))
        XCTAssertNil(store.object(forKey: TimeCapsuleDraft.key), "A letter emptied by hand leaves nothing behind")

        // Two windows: one that changed nothing neither clears the other's
        // letter nor brings back one the other sealed.
        let untouched = TimeCapsuleDraftKeeper(store: store, isNew: true)
        TimeCapsuleDraftKeeper(store: store, isNew: true).keep(words)
        untouched.keep(TimeCapsuleDraft())
        XCTAssertEqual(TimeCapsuleDraft.load(from: store), words)
        let sameLetter = TimeCapsuleDraftKeeper(store: store, isNew: true)
        TimeCapsuleDraftKeeper(store: store, isNew: true).finish()
        sameLetter.keep(words)
        XCTAssertNil(store.object(forKey: TimeCapsuleDraft.key))
    }

    /// A letter that could not be saved is not sealed: its sheet and draft keep the words.
    func testALetterThatCannotBeSavedIsNotSealed() throws {
        let context = try makeInMemoryContext()
        SaveProblems.guard.injectFailure = { _ in CocoaError(.fileWriteUnknown) }
        defer { SaveProblems.guard.injectFailure = nil }
        let day = CalendarDay(date: .now, in: .autoupdatingCurrent).addingDays(30)
        XCTAssertNil(MacCoupleRitualsStore.sealCapsule(editing: nil, title: nil, text: "Synthetic letter", tripID: nil, unlockDay: day, in: context))
        SaveProblems.guard.injectFailure = nil
        XCTAssertTrue(context.saveOrReport())
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<TimeCapsule>()), 0)
    }

    /// The same for a letter taken back and sealed again: it stays as it was.
    func testAChangedLetterThatCannotBeSavedStaysAsItWas() throws {
        let context = try makeInMemoryContext()
        let day = CalendarDay(date: .now, in: .autoupdatingCurrent).addingDays(30)
        let letter = try XCTUnwrap(MacCoupleRitualsStore.sealCapsule(editing: nil, title: "Synthetic title", text: "Synthetic letter", tripID: "synthetic-chapter", unlockDay: day, in: context))
        let sealedAt = letter.sealedAt
        SaveProblems.guard.injectFailure = { _ in CocoaError(.fileWriteUnknown) }
        defer { SaveProblems.guard.injectFailure = nil }
        XCTAssertNil(MacCoupleRitualsStore.sealCapsule(editing: letter, title: nil, text: "Synthetic change", tripID: nil, unlockDay: day.addingDays(1), in: context))
        SaveProblems.guard.injectFailure = nil
        XCTAssertTrue(context.saveOrReport())
        XCTAssertEqual(letter.text, "Synthetic letter")
        XCTAssertEqual(letter.title, "Synthetic title")
        XCTAssertEqual(letter.tripID, "synthetic-chapter")
        XCTAssertEqual(letter.unlockDayKey, MacCoupleRitualsStore.formatDayKey(day))
        XCTAssertEqual(letter.sealedAt, sealedAt)
    }

    /// Cancel keeps the letter its fields showed. Their bindings, which may
    /// hold only its first letters, still report while the sheet goes.
    func testAClosedLetterIsNotShortenedAfterwards() {
        let store = makeSuite()
        let keeper = TimeCapsuleDraftKeeper(store: store, isNew: true)
        keeper.keep(TimeCapsuleDraft(text: "KEEP n"))
        keeper.close(with: TimeCapsuleDraft(text: "KEEP ni hao"))
        keeper.keep(TimeCapsuleDraft(text: "KEEP n"))
        XCTAssertEqual(TimeCapsuleDraft.load(from: store).text, "KEEP ni hao")

        // A sealed letter being changed still keeps no draft.
        TimeCapsuleDraftKeeper(store: store, isNew: false).close(with: TimeCapsuleDraft(text: "Synthetic change"))
        XCTAssertEqual(TimeCapsuleDraft.load(from: store).text, "KEEP ni hao")
    }

    private func isoDate(_ iso: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return try XCTUnwrap(formatter.date(from: iso))
    }

    func testCoupleRitualsFlagDefaultsOnAndSupportsOverride() {
        let defaults = makeSuite()
        XCTAssertTrue(CoupleRitualsFlag.defaultEnabled)
        XCTAssertTrue(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(true, in: defaults)
        XCTAssertTrue(CoupleRitualsFlag.isEnabled(in: defaults))

        defaults.set("NO", forKey: CoupleRitualsFlag.defaultsKey)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))
        defaults.set("YES", forKey: CoupleRitualsFlag.defaultsKey)
        XCTAssertTrue(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(nil, in: defaults)
        XCTAssertTrue(CoupleRitualsFlag.isEnabled(in: defaults))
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

    /// Two rows with one id must not trap, and the second one's date must not
    /// stand beside the first one's title.
    func testTwoMilestoneRowsWithOneIDKeepOnlyTheFirst() throws {
        let context = try makeInMemoryContext()
        let now = try isoDate("2026-12-17T12:00:00Z")
        func row(_ title: String, _ dayKey: String) -> MilestoneDate {
            let model = MilestoneDate(id: "same", title: title, kind: .birthday, dayKey: dayKey, repeatsYearly: true, createdAt: now, updatedAt: now)
            context.insert(model)
            return model
        }
        let later = row("Later", "1995-01-01")
        let today = row("Today", "1995-12-17")
        let broken = row("Broken", "not a day")

        XCTAssertNil(MacCoupleRitualsStore.anniversaryToday(in: [later, today], now: now, calendar: utcCalendar))
        XCTAssertEqual(MacCoupleRitualsStore.anniversaryToday(in: [today, later], now: now, calendar: utcCalendar)?.title, "Today")

        let days = MacCoupleRitualsStore.importantDays(in: [later, today], now: now, calendar: utcCalendar)
        XCTAssertEqual(days.count, 1)
        XCTAssertTrue(days.first?.model === later)
        XCTAssertEqual(days.first?.countdown.isToday, false)
        XCTAssertTrue(MacCoupleRitualsStore.importantDays(in: [broken, today], now: now, calendar: utcCalendar).isEmpty)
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
                editing: nil, title: "Too Soon", text: "Hello", tripID: nil, unlockDay: today,
                in: context, now: now, calendar: utcCalendar
            )
        )
        XCTAssertNil(
            MacCoupleRitualsStore.sealCapsule(
                editing: nil, title: "Empty", text: "   ", tripID: nil, unlockDay: futureDay,
                in: context, now: now, calendar: utcCalendar
            )
        )

        // Seal a future capsule.
        let capsule = try XCTUnwrap(
            MacCoupleRitualsStore.sealCapsule(
                editing: nil, title: "  Next Winter  ", text: "See you in a year", tripID: nil, unlockDay: futureDay,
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
                editing: capsule, title: "Updated Winter", text: "See you in a year, updated", tripID: nil,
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

    // MARK: - PR #717 Review Round A Regression Tests

    private final class SpyDecisionStore: DecisionStore {
        private(set) var readKeys: [String] = []
        private var values: [String: Any] = [:]

        func object(forKey defaultName: String) -> Any? {
            readKeys.append(defaultName)
            return values[defaultName]
        }

        func set(_ value: Any?, forKey defaultName: String) {
            values[defaultName] = value
        }

        func removeObject(forKey defaultName: String) {
            values.removeValue(forKey: defaultName)
        }
    }

    func testFlagOffMacRecentViewHasNoRitualQueriesOrDecisionReads() {
        let activity = PartnerActivityModel()
        let flagOffView = MacRecentView(partnerActivity: activity, onOpenChapter: { _ in }, ritualsEnabled: false)

        // MacRecentView itself must not own MilestoneDate/TimeCapsule @Query properties or ritual state.
        let childTypes = Mirror(reflecting: flagOffView).children.map { String(describing: type(of: $0.value)) }
        XCTAssertFalse(childTypes.contains { $0.contains("MilestoneDate") }, "Flag-off MacRecentView must not hold MilestoneDate @Query: \(childTypes)")
        XCTAssertFalse(childTypes.contains { $0.contains("TimeCapsule") }, "Flag-off MacRecentView must not hold TimeCapsule @Query: \(childTypes)")
        XCTAssertFalse(childTypes.contains { $0.contains("Query") }, "Flag-off MacRecentView shell must not hold any @Query: \(childTypes)")

        // Only MacRecentRitualsHost (mounted solely when flag is ON) reads ritual keys from DecisionStore.
        let spy = SpyDecisionStore()
        _ = MacRecentRitualsHost(partnerActivity: activity, onOpenChapter: { _ in }, decisionStore: spy)
        XCTAssertTrue(spy.readKeys.contains(MacCoupleRitualsStore.openedCapsulesKey))
        XCTAssertTrue(spy.readKeys.contains(TodayCardPolicy.storageKey(for: .dueCapsule)))
        XCTAssertTrue(spy.readKeys.contains(TodayCardPolicy.storageKey(for: .anniversaryToday)))

        // Evaluating flag-off MacRecentView.body must not instantiate MacRecentRitualsHost.
        let bodyType = String(describing: type(of: flagOffView.body))
        XCTAssertTrue(bodyType.contains("MacRecentContentView"))
        let bodyMirrorDesc = String(reflecting: flagOffView.body)
        XCTAssertFalse(bodyMirrorDesc.contains("MacRecentRitualsHost("), "Flag-off body must not instantiate MacRecentRitualsHost")
    }

    func testPostMutationFetchMilestonesReflectsUpsertAddAndDelete() throws {
        let context = try makeInMemoryContext()
        let now = try isoDate("2026-12-17T12:00:00Z")

        XCTAssertTrue(MacCoupleRitualsStore.fetchMilestones(in: context).isEmpty)

        MacCoupleRitualsStore.upsertTogetherStart(CalendarDay(year: 2024, month: 6, day: 1), existing: nil, in: context, now: now)
        let afterUpsert = MacCoupleRitualsStore.fetchMilestones(in: context)
        XCTAssertEqual(afterUpsert.map(\.id), [MilestoneDate.togetherStartID])

        let added = try XCTUnwrap(
            MacCoupleRitualsStore.addMilestone(
                title: "First Snow", kind: .custom, day: CalendarDay(year: 2025, month: 1, day: 20),
                repeatsYearly: true, note: nil, in: context, now: now
            )
        )
        let afterAdd = MacCoupleRitualsStore.fetchMilestones(in: context)
        XCTAssertTrue(afterAdd.contains(where: { $0.id == added.id }), "Post-mutation fetch must include newly added milestone")

        MacCoupleRitualsStore.deleteMilestone(added, in: context)
        let afterDelete = MacCoupleRitualsStore.fetchMilestones(in: context)
        XCTAssertFalse(afterDelete.contains(where: { $0.id == added.id }), "Post-mutation fetch must exclude deleted milestone")
        XCTAssertEqual(afterDelete.map(\.id), [MilestoneDate.togetherStartID])
    }

    func testUnlockedLettersToOpenExcludesSealedGroupSiblingsAndDirectSealedCapsules() throws {
        let defaults = makeSuite()
        let now = try isoDate("2026-12-17T12:00:00Z")
        let todayKey = "2026-12-17"
        let futureKey = "2027-12-17"

        let dueLetter = TimeCapsule(
            id: "cap-due", groupID: "shared-grp", authorAccountID: "partner-1",
            title: "Due", text: "Unlocked text", unlockDayKey: todayKey,
            sealedAt: now.addingTimeInterval(-365 * 86_400)
        )
        let sealedSibling = TimeCapsule(
            id: "cap-sealed", groupID: "shared-grp", authorAccountID: MomentsAccount.localID,
            title: "Future", text: "Must stay sealed", unlockDayKey: futureKey,
            sealedAt: now.addingTimeInterval(-3_600)
        )
        let malformed = TimeCapsule(
            id: "cap-bad", groupID: "shared-grp", authorAccountID: MomentsAccount.localID,
            title: "Bad", text: "Invalid date", unlockDayKey: "invalid-date",
            sealedAt: now
        )
        let all = [dueLetter, sealedSibling, malformed]

        // Opening the due letter must only return dueLetter, never the sealed sibling or malformed row.
        let unlocked = MacCoupleRitualsStore.unlockedLettersToOpen(
            for: dueLetter, in: all, openedIDs: [], now: now, calendar: utcCalendar
        )
        XCTAssertEqual(unlocked.map(\.id), ["cap-due"])

        let opened = MacCoupleRitualsStore.markCapsulesOpened(unlocked.map(\.id), store: defaults)
        XCTAssertFalse(opened.contains("cap-sealed"), "Sealed sibling must never be marked opened")
        XCTAssertFalse(
            MacCoupleRitualsStore.capsuleState(for: sealedSibling, openedIDs: opened, now: now, calendar: utcCalendar).isBodyVisible,
            "Sealed sibling body must stay hidden"
        )

        // Attempting to open a sealed capsule or malformed capsule directly must return empty.
        XCTAssertTrue(
            MacCoupleRitualsStore.unlockedLettersToOpen(
                for: sealedSibling, in: all, openedIDs: opened, now: now, calendar: utcCalendar
            ).isEmpty
        )
        XCTAssertTrue(
            MacCoupleRitualsStore.unlockedLettersToOpen(
                for: malformed, in: all, openedIDs: opened, now: now, calendar: utcCalendar
            ).isEmpty
        )
    }

    func testSealCapsuleEditingAndDeleteEnforce24HourWindowAndAuthorGuard() throws {
        let context = try makeInMemoryContext()
        let sealTime = try isoDate("2026-12-17T10:00:00Z")
        let unlockDay = CalendarDay(year: 2027, month: 12, day: 17)

        let own = try XCTUnwrap(
            MacCoupleRitualsStore.sealCapsule(
                editing: nil, title: "Original", text: "Original body", tripID: "sea", unlockDay: unlockDay,
                in: context, now: sealTime, calendar: utcCalendar
            )
        )
        let partner = TimeCapsule(
            id: "partner-cap", authorAccountID: "partner-1", title: "Partner",
            text: "Partner body", unlockDayKey: "2027-12-17", sealedAt: sealTime,
            createdAt: sealTime, updatedAt: sealTime
        )
        context.insert(partner)
        context.saveOrReport()

        // After 24 hours: editing and deleting must be rejected without mutating the capsule.
        let afterWindow = sealTime.addingTimeInterval(24 * 3_600 + 60)
        XCTAssertNil(
            MacCoupleRitualsStore.sealCapsule(
                editing: own, title: "Bypassed", text: "Bypassed body", tripID: nil, unlockDay: unlockDay,
                in: context, now: afterWindow, calendar: utcCalendar
            )
        )
        XCTAssertEqual(own.title, "Original")
        XCTAssertEqual(own.text, "Original body")
        XCTAssertEqual(own.tripID, "sea")
        XCTAssertEqual(own.sealedAt, sealTime)
        XCTAssertFalse(
            MacCoupleRitualsStore.deleteRetractableCapsule(own, in: context, now: afterWindow, calendar: utcCalendar)
        )

        // Partner capsule even 1 hour after sealing: editing and deleting must be rejected.
        let withinWindow = sealTime.addingTimeInterval(3_600)
        XCTAssertNil(
            MacCoupleRitualsStore.sealCapsule(
                editing: partner, title: "Hijacked", text: "Hijacked body", tripID: nil, unlockDay: unlockDay,
                in: context, now: withinWindow, calendar: utcCalendar
            )
        )
        XCTAssertEqual(partner.text, "Partner body")
        XCTAssertFalse(
            MacCoupleRitualsStore.deleteRetractableCapsule(partner, in: context, now: withinWindow, calendar: utcCalendar)
        )

        // The chapter can be chosen, kept in the store and taken back within the same window.
        for tripID in ["snow", nil] as [String?] {
            let edited = MacCoupleRitualsStore.sealCapsule(
                editing: own, title: "Original", text: "Original body", tripID: tripID, unlockDay: unlockDay,
                in: context, now: sealTime, calendar: utcCalendar
            )
            XCTAssertEqual(edited?.tripID, tripID)
        }

        // Own capsule within 24 hours: editing and deleting succeed.
        XCTAssertNotNil(
            MacCoupleRitualsStore.sealCapsule(
                editing: own, title: "Edited", text: "Edited body", tripID: nil, unlockDay: unlockDay,
                in: context, now: withinWindow, calendar: utcCalendar
            )
        )
        XCTAssertEqual(own.title, "Edited")
        XCTAssertTrue(
            MacCoupleRitualsStore.deleteRetractableCapsule(own, in: context, now: withinWindow, calendar: utcCalendar)
        )
    }

    func testPrivateChaptersAreOfferedOnlyWhenKnownNotToShare() {
        let chapters = [
            CapsuleChapterOption(id: "private", name: "Private", isShared: false),
            CapsuleChapterOption(id: "shared", name: "Shared", isShared: true),
        ]
        func offered(_ phase: SharingController.Phase?) -> Set<String> {
            Set(CapsuleChapterPicker(chapters: chapters, sharing: CapsuleChapterPicker.sharing(phase)).options.map(\.id))
        }
        XCTAssertEqual(offered(.signedOut), [], "Signed out does not mean not shared")
        XCTAssertEqual(offered(.checking), [])
        XCTAssertEqual(offered(nil), [])
        for phase in [SharingController.Phase.invited, .shared(isOwner: true), .shared(isOwner: false)] {
            XCTAssertEqual(offered(phase), ["shared"])
        }
        for phase in [SharingController.Phase.notShared, .unavailable] {
            XCTAssertEqual(offered(phase), ["private", "shared"])
        }
    }

    // MARK: - PR #717 Review Round B Regression Tests

    private actor MockMilestoneScheduler: MilestoneNotificationScheduling {
        let granted: Bool
        private(set) var authRequests = 0
        private(set) var clearCount = 0
        private(set) var scheduled: [PlannedMilestoneReminder] = []

        init(granted: Bool) {
            self.granted = granted
        }

        func requestAuthorization() async -> Bool {
            authRequests += 1
            return granted
        }

        func clearMilestoneReminders(prefix: String) async {
            clearCount += 1
            scheduled = []
        }

        func scheduleMilestoneReminders(_ reminders: [PlannedMilestoneReminder], prefix: String, body: String) async {
            scheduled = reminders
        }
    }

    func testAnniversaryStatusTextShowsYearTodayInsteadOfZeroDays() throws {
        let now = try isoDate("2026-12-28T10:00:00Z")
        let start = CalendarDay(year: 2023, month: 12, day: 28)
        let snapshot = try XCTUnwrap(
            DaysTogetherCounter.snapshot(startDay: start, now: now, calendar: utcCalendar)
        )
        XCTAssertTrue(snapshot.isAnniversaryToday)
        XCTAssertEqual(snapshot.daysUntilNextAnniversary, 0)
        XCTAssertEqual(snapshot.nextAnniversaryNumber, 3)

        let label = MacCoupleRitualsStore.anniversaryStatusText(for: snapshot)
        XCTAssertFalse(label.contains("0"), "Anniversary today label must not show 0 days remaining: \(label)")
        XCTAssertTrue(label.contains("3"), "Anniversary today label must show the anniversary year number: \(label)")
    }

    func testPlannedRemindersNeverScheduleYesterdayAndAdvanceTodayMilestonesToNextYear() throws {
        let now = try isoDate("2026-12-17T10:00:00Z")

        // 1. Together-start set to TODAY (2026-12-17) -> must schedule first anniversary in 2027 (2027-12-16 09:00), never yesterday.
        let startToday = MilestoneDate(id: MilestoneDate.togetherStartID, title: "", kind: .togetherStart, dayKey: "2026-12-17", repeatsYearly: true)
        // 2. Repeating birthday occurring TODAY (1995-12-17) -> day-before was yesterday, must advance to 2027-12-16 09:00.
        let birthdayToday = MilestoneDate(id: "bday-today", title: "Birthday", kind: .birthday, dayKey: "1995-12-17", repeatsYearly: true)
        // 3. One-time milestone occurring TODAY -> day-before is in the past, must be skipped (not scheduled for yesterday).
        let oneTimeToday = MilestoneDate(id: "onetime-today", title: "Today Event", kind: .custom, dayKey: "2026-12-17", repeatsYearly: false)
        // 4. Repeating milestone occurring TOMORROW (2026-12-18) when now is already 10:00 (> 09:00 today) -> must advance to 2027-12-17 09:00.
        let tomorrowPastNine = MilestoneDate(id: "tomorrow-past9", title: "Tomorrow", kind: .custom, dayKey: "2024-12-18", repeatsYearly: true)
        // 5. Future milestone 5 days ahead (2026-12-22) -> schedules 2026-12-21 09:00.
        let futureMilestone = MilestoneDate(id: "future-5d", title: "Winter Trip", kind: .custom, dayKey: "2026-12-22", repeatsYearly: false)

        let planned = MacCoupleRitualsStore.plannedReminders(
            for: [startToday, birthdayToday, oneTimeToday, tomorrowPastNine, futureMilestone],
            now: now,
            calendar: utcCalendar
        )
        let byID = Dictionary(uniqueKeysWithValues: planned.map { ($0.id, $0) })

        for item in planned {
            XCTAssertLessThan(now, item.triggerDate, "Every planned reminder must trigger strictly in the future: \(item)")
        }

        XCTAssertEqual(byID[MilestoneDate.togetherStartID]?.occurrenceDay, CalendarDay(year: 2027, month: 12, day: 17))
        XCTAssertEqual(byID[MilestoneDate.togetherStartID]?.triggerDay, CalendarDay(year: 2027, month: 12, day: 16))
        XCTAssertEqual(byID["bday-today"]?.occurrenceDay, CalendarDay(year: 2027, month: 12, day: 17))
        XCTAssertEqual(byID["bday-today"]?.triggerDay, CalendarDay(year: 2027, month: 12, day: 16))
        XCTAssertNil(byID["onetime-today"], "One-time milestone occurring today must not schedule a yesterday reminder")
        XCTAssertEqual(byID["tomorrow-past9"]?.occurrenceDay, CalendarDay(year: 2027, month: 12, day: 18))
        XCTAssertEqual(byID["future-5d"]?.triggerDay, CalendarDay(year: 2026, month: 12, day: 21))
    }

    func testRemindersToggleRevertsToOffWhenNotificationPermissionIsDenied() async throws {
        let context = try makeInMemoryContext()
        let defaults = makeSuite()
        let now = try isoDate("2026-12-17T10:00:00Z")

        MacCoupleRitualsStore.addMilestone(
            title: "Anniversary Dinner", kind: .anniversary,
            day: CalendarDay(year: 2026, month: 12, day: 25),
            repeatsYearly: true, note: nil, in: context, now: now
        )

        // Denied permission -> toggle must revert to false, persist false, and schedule nothing.
        let deniedScheduler = MockMilestoneScheduler(granted: false)
        let effectiveDenied = await MacCoupleRitualsStore.applyRemindersToggle(
            true, in: context, defaults: defaults, scheduler: deniedScheduler, now: now, calendar: utcCalendar
        )
        XCTAssertFalse(effectiveDenied, "Toggle must turn back off when permission is denied")
        XCTAssertFalse(MacCoupleRitualsStore.remindersEnabled(defaults: defaults), "UserDefaults must revert to false on denial")
        let deniedAuthCount = await deniedScheduler.authRequests
        let deniedScheduled = await deniedScheduler.scheduled
        XCTAssertEqual(deniedAuthCount, 1)
        XCTAssertTrue(deniedScheduled.isEmpty)

        // Granted permission -> toggle stays true and schedules the post-mutation milestone.
        let grantedScheduler = MockMilestoneScheduler(granted: true)
        let effectiveGranted = await MacCoupleRitualsStore.applyRemindersToggle(
            true, in: context, defaults: defaults, scheduler: grantedScheduler, now: now, calendar: utcCalendar
        )
        XCTAssertTrue(effectiveGranted)
        XCTAssertTrue(MacCoupleRitualsStore.remindersEnabled(defaults: defaults))
        let grantedScheduled = await grantedScheduler.scheduled
        XCTAssertEqual(grantedScheduled.count, 1)
        XCTAssertEqual(grantedScheduled[0].triggerDay, CalendarDay(year: 2026, month: 12, day: 24))
    }
}
