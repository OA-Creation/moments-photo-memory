import Foundation
import MomentsCore
import SwiftData
import SwiftUI
import UserNotifications

struct PlannedMilestoneReminder: Equatable, Hashable, Sendable {
    let id: String
    let title: String
    let occurrenceDay: CalendarDay
    let triggerDay: CalendarDay
    let triggerDate: Date
}

protocol MilestoneNotificationScheduling: Sendable {
    func requestAuthorization() async -> Bool
    func clearMilestoneReminders(prefix: String) async
    func scheduleMilestoneReminders(_ reminders: [PlannedMilestoneReminder], prefix: String, body: String) async
}

struct SystemMilestoneNotificationScheduler: MilestoneNotificationScheduling {
    static let shared = SystemMilestoneNotificationScheduler()

    private var isTestEnvironment: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") || UnitTestHostDelegate.isUnitTestHost
        #else
        false
        #endif
    }

    func requestAuthorization() async -> Bool {
        if isTestEnvironment { return true }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func clearMilestoneReminders(prefix: String) async {
        if isTestEnvironment { return }
        let center = UNUserNotificationCenter.current()
        let old = (await center.pendingNotificationRequests()).map(\.identifier).filter { $0.hasPrefix(prefix) }
        if !old.isEmpty { center.removePendingNotificationRequests(withIdentifiers: old) }
    }

    func scheduleMilestoneReminders(_ reminders: [PlannedMilestoneReminder], prefix: String, body: String) async {
        if isTestEnvironment || reminders.isEmpty { return }
        let center = UNUserNotificationCenter.current()
        for item in reminders {
            let content = UNMutableNotificationContent()
            content.title = item.title
            content.body = body
            content.sound = .default
            let trigger = UNCalendarNotificationTrigger(
                dateMatching: DateComponents(year: item.triggerDay.year, month: item.triggerDay.month, day: item.triggerDay.day, hour: 9),
                repeats: false
            )
            try? await center.add(UNNotificationRequest(identifier: prefix + item.id, content: content, trigger: trigger))
        }
    }
}

enum MacRecentRitualSheet: Identifiable {
    case importantDays
    case capsuleList
    case sealCapsule(TimeCapsule?)
    case readCapsule([TimeCapsule])

    var id: String {
        switch self {
        case .importantDays: "importantDays"
        case .capsuleList: "capsuleList"
        case let .sealCapsule(c): "seal.\(c?.id ?? "new")"
        case let .readCapsule(list): "read.\(list.first?.id ?? "")"
        }
    }
}

/// Local persistence, evaluation, and reminder helpers for Mac Recent couple rituals
/// (`#21` days together & important dates; `#42` time capsule seal / 24 h undo / open).
enum MacCoupleRitualsStore {
    static let openedCapsulesKey = "moments.capsule.openedIDs"
    static let milestoneRemindersKey = "moments.milestones.remindersEnabled"
    static let reminderPrefix = "moments.milestone."

    static func formatDayKey(_ day: CalendarDay) -> String {
        String(format: "%04d-%02d-%02d", day.year, day.month, day.day)
    }

    static func parseDayKey(_ key: String) -> CalendarDay? {
        let p = key.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        guard p.count == 3, p[0].count == 4, p[1].count == 2, p[2].count == 2,
              let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]),
              (1...9999).contains(y), (1...12).contains(m), (1...31).contains(d) else { return nil }
        let c = CalendarDay.clamped(year: y, month: m, day: d)
        return (c.year == y && c.month == m && c.day == d) ? c : nil
    }

    static func displayDate(_ day: CalendarDay, locale: Locale, includeYear: Bool = true, wideMonth: Bool = false) -> String {
        let date = day.startOfDay(in: .autoupdatingCurrent)
        let month: Date.FormatStyle.Symbol.Month = wideMonth ? .wide : .abbreviated
        return includeYear
            ? date.formatted(.dateTime.year().month(month).day().locale(locale))
            : date.formatted(.dateTime.month(month).day().locale(locale))
    }

    static func openedCapsuleIDs(store: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        let raw = store.object(forKey: openedCapsulesKey)
        let list: [String]? = (raw as? String).flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? (raw as? [String])
        return Set((list ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    @discardableResult
    static func markCapsulesOpened(_ ids: some Sequence<String>, store: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        var current = openedCapsuleIDs(store: store)
        let incoming = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !incoming.isSubset(of: current) else { return current }
        current.formUnion(incoming)
        if let data = try? JSONEncoder().encode(Array(current).sorted()) {
            store.set(String(decoding: data, as: UTF8.self), forKey: openedCapsulesKey)
        }
        return current
    }

    static func dismissedTodayRitualKinds(now: Date = .now, calendar: Calendar = .autoupdatingCurrent, store: any DecisionStore = LibraryDecisions.shared) -> Set<TodayCardKind> {
        let today = TodayCardPolicy.dayKey(for: now, calendar: calendar)
        return Set([TodayCardKind.dueCapsule, .anniversaryToday].filter { store.string(forKey: TodayCardPolicy.storageKey(for: $0)) == today })
    }

    static func dismissTodayCard(_ kind: TodayCardKind, now: Date = .now, calendar: Calendar = .autoupdatingCurrent, store: any DecisionStore = LibraryDecisions.shared) {
        store.set(TodayCardPolicy.dayKey(for: now, calendar: calendar), forKey: TodayCardPolicy.storageKey(for: kind))
    }

    static func remindersEnabled(defaults: UserDefaults = .standard, policy: CoupleRitualPolicy = .default) -> Bool {
        defaults.object(forKey: milestoneRemindersKey) != nil ? defaults.bool(forKey: milestoneRemindersKey) : policy.milestoneRemindersEnabledByDefault
    }

    static func setRemindersEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: milestoneRemindersKey)
    }

    static func togetherStart(in milestones: [MilestoneDate]) -> MilestoneDate? {
        milestones.first { $0.id == MilestoneDate.togetherStartID } ?? milestones.first { $0.kind == .togetherStart }
    }

    static func daysTogetherSnapshot(in milestones: [MilestoneDate], now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default) -> DaysTogetherSnapshot? {
        guard let start = togetherStart(in: milestones), let day = parseDayKey(start.dayKey) else { return nil }
        return DaysTogetherCounter.snapshot(startDay: day, now: now, calendar: calendar, policy: policy)
    }

    static func anniversaryToday(in milestones: [MilestoneDate], now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default) -> (title: String, yearCount: Int?)? {
        if let snap = daysTogetherSnapshot(in: milestones, now: now, calendar: calendar, policy: policy), snap.isAnniversaryToday {
            let custom = togetherStart(in: milestones)?.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return (custom?.isEmpty == false ? custom! : String(localized: "Anniversary", table: "Recent"), snap.nextAnniversaryNumber)
        }
        guard let hit = importantDays(in: milestones, now: now, calendar: calendar, policy: policy).first(where: { $0.countdown.isToday }) else { return nil }
        let name = hit.model.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return (name.isEmpty ? String(localized: "Important Day", table: "Recent") : name, hit.countdown.upcomingYearCount)
    }

    /// The days other than the start of being together, each with its own
    /// countdown. Two rows can share an id; only the first counts, so a title
    /// never stands beside the other row's date.
    static func importantDays(in milestones: [MilestoneDate], now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default) -> [(model: MilestoneDate, countdown: MilestoneCountdown)] {
        var byID: [String: MilestoneDate] = [:]
        var items: [MilestoneItem] = []
        for row in milestones where row.id != MilestoneDate.togetherStartID && row.kind != .togetherStart && byID[row.id] == nil {
            byID[row.id] = row
            guard let day = parseDayKey(row.dayKey) else { continue }
            items.append(MilestoneItem(id: row.id, day: day, repeatsYearly: row.repeatsYearly))
        }
        return DaysTogetherCounter.sortedCountdowns(items, now: now, calendar: calendar, policy: policy).compactMap { (countdown: MilestoneCountdown) -> (model: MilestoneDate, countdown: MilestoneCountdown)? in
            byID[countdown.id].map { (row: MilestoneDate) -> (model: MilestoneDate, countdown: MilestoneCountdown) in (row, countdown) }
        }
    }

    static func capsuleState(for capsule: TimeCapsule, openedIDs: Set<String>, now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default) -> TimeCapsuleState {
        TimeCapsuleRules.evaluate(
            unlockDay: parseDayKey(capsule.unlockDayKey), sealedAt: capsule.sealedAt,
            isOpened: openedIDs.contains(capsule.id), author: AuthorNames.isLocal(capsule.authorAccountID) ? .me : .partner,
            viewer: .me, now: now, calendar: calendar, policy: policy
        )
    }

    static func dueCapsules(in capsules: [TimeCapsule], openedIDs: Set<String>, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> [TimeCapsule] {
        capsules.filter { if case .readyToOpen = capsuleState(for: $0, openedIDs: openedIDs, now: now, calendar: calendar) { return true }; return false }
            .sorted { ($0.unlockDayKey, $0.createdAt, $0.id) < ($1.unlockDayKey, $1.createdAt, $1.id) }
    }

    static func groupedLetters(for target: TimeCapsule, in all: [TimeCapsule]) -> [TimeCapsule] {
        guard let gid = target.groupID?.trimmingCharacters(in: .whitespacesAndNewlines), !gid.isEmpty else { return [target] }
        let matched = all.filter { $0.groupID == gid }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        return matched.isEmpty ? [target] : matched
    }

    static func isUnlockedOrOpened(_ state: TimeCapsuleState) -> Bool {
        switch state {
        case .readyToOpen, .opened: true
        case .sealed, .notSealed: false
        }
    }

    static func unlockedLettersToOpen(
        for target: TimeCapsule, in all: [TimeCapsule], openedIDs: Set<String>,
        now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default
    ) -> [TimeCapsule] {
        guard isUnlockedOrOpened(capsuleState(for: target, openedIDs: openedIDs, now: now, calendar: calendar, policy: policy)) else {
            return []
        }
        return groupedLetters(for: target, in: all).filter {
            isUnlockedOrOpened(capsuleState(for: $0, openedIDs: openedIDs, now: now, calendar: calendar, policy: policy))
        }
    }

    @MainActor
    static func fetchMilestones(in context: ModelContext) -> [MilestoneDate] {
        (try? context.fetch(FetchDescriptor<MilestoneDate>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
    }

    @MainActor
    static func deleteMilestone(_ milestone: MilestoneDate, in context: ModelContext) {
        context.delete(milestone)
        context.saveOrReport()
    }

    @MainActor
    static func upsertTogetherStart(_ day: CalendarDay, existing: MilestoneDate?, in context: ModelContext, now: Date = .now) {
        let key = formatDayKey(day)
        if let existing {
            existing.dayKey = key; existing.kind = .togetherStart; existing.repeatsYearly = true; existing.updatedAt = .edited(after: existing.updatedAt, now: now); existing.updatedBy = MomentsAccount.localID
        } else {
            context.insert(MilestoneDate(id: MilestoneDate.togetherStartID, title: "", kind: .togetherStart, dayKey: key, repeatsYearly: true, createdAt: now, updatedAt: now))
        }
        context.saveOrReport()
    }

    @MainActor @discardableResult
    static func addMilestone(title: String, kind: MilestoneDate.Kind, day: CalendarDay, repeatsYearly: Bool, note: String?, in context: ModelContext, now: Date = .now) -> MilestoneDate? {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = MilestoneDate(title: cleanTitle, kind: kind, dayKey: formatDayKey(day), repeatsYearly: repeatsYearly, note: cleanNote?.isEmpty == false ? cleanNote : nil, createdAt: now, updatedAt: now)
        context.insert(model); context.saveOrReport()
        return model
    }

    @MainActor @discardableResult
    static func sealCapsule(
        editing existing: TimeCapsule?, title: String?, text: String, tripID: String?, unlockDay: CalendarDay,
        in context: ModelContext, now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default
    ) -> TimeCapsule? {
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty, case .valid = TimeCapsuleRules.validateUnlockDay(unlockDay, sealedAt: now, calendar: calendar) else { return nil }
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanTitle?.isEmpty == false ? cleanTitle : nil
        let key = formatDayKey(unlockDay)
        if let existing {
            guard capsuleState(for: existing, openedIDs: [], now: now, calendar: calendar, policy: policy).canUndoSeal else { return nil }
            let before = (title: existing.title, text: existing.text, tripID: existing.tripID, day: existing.unlockDayKey, sealedAt: existing.sealedAt, updatedAt: existing.updatedAt)
            existing.title = resolvedTitle; existing.text = cleanText; existing.tripID = tripID; existing.unlockDayKey = key; existing.sealedAt = now; existing.updatedAt = .edited(after: existing.updatedAt, now: now)
            // Not on disk: as below. A changed letter has no draft, so its sheet must stay.
            guard context.saveOrReport() else {
                existing.title = before.title; existing.text = before.text; existing.tripID = before.tripID
                existing.unlockDayKey = before.day; existing.sealedAt = before.sealedAt; existing.updatedAt = before.updatedAt // stamp: nothing was saved
                return nil
            }
            return existing
        }
        let capsule = TimeCapsule(tripID: tripID, title: resolvedTitle, text: cleanText, unlockDayKey: key, sealedAt: now, createdAt: now, updatedAt: now)
        context.insert(capsule)
        // Not on disk: the sheet stays open with the words, and their draft stays kept.
        guard context.saveOrReport() else { context.delete(capsule); return nil }
        return capsule
    }

    @MainActor @discardableResult
    static func deleteRetractableCapsule(
        _ existing: TimeCapsule, in context: ModelContext,
        now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default
    ) -> Bool {
        guard capsuleState(for: existing, openedIDs: [], now: now, calendar: calendar, policy: policy).canUndoSeal else { return false }
        context.delete(existing)
        context.saveOrReport()
        return true
    }

    static func anniversaryStatusText(for snapshot: DaysTogetherSnapshot) -> String {
        snapshot.isAnniversaryToday
            ? String(localized: "Year \(snapshot.nextAnniversaryNumber) today", table: "Recent")
            : String(localized: "\(snapshot.daysUntilNextAnniversary) days to year \(snapshot.nextAnniversaryNumber)", table: "Recent")
    }

    static func plannedReminders(
        for milestones: [MilestoneDate],
        now: Date = .now,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [PlannedMilestoneReminder] {
        let gregorian = CalendarDay.gregorianCalendar(timeZone: calendar.timeZone)
        let today = CalendarDay(date: now, in: calendar)

        func triggerFor(_ occurrence: CalendarDay) -> (day: CalendarDay, date: Date)? {
            let prev = occurrence.addingDays(-1)
            guard let date = gregorian.date(from: DateComponents(year: prev.year, month: prev.month, day: prev.day, hour: 9)) else {
                return nil
            }
            return (prev, date)
        }

        return milestones.compactMap { m in
            guard let origin = parseDayKey(m.dayKey) else { return nil }
            let isTogetherStart = m.id == MilestoneDate.togetherStartID || m.kind == .togetherStart
            let resolvedOccurrence: CalendarDay
            let resolvedTrigger: (day: CalendarDay, date: Date)

            if isTogetherStart || m.repeatsYearly {
                var year = max(today.year, isTogetherStart ? origin.year + 1 : origin.year)
                var occ = CalendarDay.clamped(year: year, month: origin.month, day: origin.day)
                guard var trigger = triggerFor(occ) else { return nil }
                if !(now < trigger.date) {
                    year += 1
                    occ = CalendarDay.clamped(year: year, month: origin.month, day: origin.day)
                    guard let nextTrigger = triggerFor(occ), now < nextTrigger.date else { return nil }
                    trigger = nextTrigger
                }
                resolvedOccurrence = occ
                resolvedTrigger = trigger
            } else {
                guard let trigger = triggerFor(origin), now < trigger.date else { return nil }
                resolvedOccurrence = origin
                resolvedTrigger = trigger
            }

            let name = m.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = name.isEmpty ? String(localized: "Anniversary", table: "Recent") : name
            return PlannedMilestoneReminder(
                id: m.id,
                title: label,
                occurrenceDay: resolvedOccurrence,
                triggerDay: resolvedTrigger.day,
                triggerDate: resolvedTrigger.date
            )
        }
    }

    @MainActor
    @discardableResult
    static func applyRemindersToggle(
        _ enabled: Bool,
        in context: ModelContext,
        defaults: UserDefaults = .standard,
        scheduler: any MilestoneNotificationScheduling = SystemMilestoneNotificationScheduler.shared,
        now: Date = .now,
        calendar: Calendar = .autoupdatingCurrent
    ) async -> Bool {
        await scheduler.clearMilestoneReminders(prefix: reminderPrefix)
        guard enabled else {
            setRemindersEnabled(false, defaults: defaults)
            return false
        }
        let granted = await scheduler.requestAuthorization()
        guard granted else {
            setRemindersEnabled(false, defaults: defaults)
            return false
        }
        setRemindersEnabled(true, defaults: defaults)
        let reminders = plannedReminders(for: fetchMilestones(in: context), now: now, calendar: calendar)
        await scheduler.scheduleMilestoneReminders(
            reminders,
            prefix: reminderPrefix,
            body: String(localized: "Tomorrow is a day you marked together.", table: "Recent")
        )
        return true
    }

    @MainActor
    static func syncLocalReminders(
        in context: ModelContext,
        enabled: Bool,
        defaults: UserDefaults = .standard,
        scheduler: any MilestoneNotificationScheduling = SystemMilestoneNotificationScheduler.shared,
        now: Date = .now,
        calendar: Calendar = .autoupdatingCurrent
    ) {
        let milestones = fetchMilestones(in: context)
        let reminders = enabled ? plannedReminders(for: milestones, now: now, calendar: calendar) : []
        let body = String(localized: "Tomorrow is a day you marked together.", table: "Recent")
        Task {
            await scheduler.clearMilestoneReminders(prefix: reminderPrefix)
            guard enabled else { return }
            let granted = await scheduler.requestAuthorization()
            guard granted else {
                setRemindersEnabled(false, defaults: defaults)
                return
            }
            await scheduler.scheduleMilestoneReminders(reminders, prefix: reminderPrefix, body: body)
        }
    }

    #if DEBUG
    @MainActor
    static func seedUITestRitualsIfNeeded(milestones: [MilestoneDate], capsules: [TimeCapsule], in context: ModelContext, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-MomentsUITesting"), args.contains("-MomentsUITestCoupleRitualsSeed"), milestones.isEmpty, capsules.isEmpty else { return }
        let today = CalendarDay(date: now, in: calendar)
        let start = CalendarDay.clamped(year: today.year - 3, month: today.month, day: today.day).addingDays(5)
        context.insert(MilestoneDate(id: MilestoneDate.togetherStartID, title: "", kind: .togetherStart, dayKey: formatDayKey(start), repeatsYearly: true, createdAt: now, updatedAt: now))
        context.insert(MilestoneDate(id: "seed-birthday", title: "Partner’s Birthday", kind: .birthday, dayKey: formatDayKey(today.addingDays(42)), repeatsYearly: true, createdAt: now, updatedAt: now))
        context.insert(TimeCapsule(id: "seed-due", tripID: "journeyB", authorAccountID: "partner-seed", title: "Winter Letter", text: "Hope we still laugh over warm tea and snowy trains when we open this together.", unlockDayKey: formatDayKey(today), sealedAt: now.addingTimeInterval(-365 * 86_400), createdAt: now.addingTimeInterval(-365 * 86_400), updatedAt: now.addingTimeInterval(-365 * 86_400)))
        context.insert(TimeCapsule(id: "seed-sealed", authorAccountID: MomentsAccount.localID, title: "Next Year Note", text: "Secret body that must stay hidden until unlock day.", unlockDayKey: formatDayKey(CalendarDay.clamped(year: today.year + 1, month: today.month, day: today.day)), sealedAt: now.addingTimeInterval(-7_200), createdAt: now.addingTimeInterval(-7_200), updatedAt: now.addingTimeInterval(-7_200)))
        context.saveOrReport()
    }
    #endif
}

// MARK: - Recent Page Days Capsule & Today Card

struct MacDaysTogetherCapsule: View {
    let snapshot: DaysTogetherSnapshot?
    let onOpen: () -> Void
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Image(systemName: "heart").font(.caption.weight(.medium)).foregroundStyle(Paper.accent).inlineIcon()
                if let snapshot {
                    Text(String(localized: "Day \(snapshot.daysTogether) together", table: "Recent")).font(.callout.weight(.medium).monospacedDigit()).foregroundStyle(Paper.ink)
                    Text("·").font(.callout).foregroundStyle(Paper.muted)
                    Text(MacCoupleRitualsStore.anniversaryStatusText(for: snapshot))
                        .font(.callout.weight(snapshot.isAnniversaryApproaching ? .medium : .regular).monospacedDigit())
                        .foregroundStyle(snapshot.isAnniversaryApproaching ? Paper.accent : Paper.muted)
                } else {
                    Text(String(localized: "Set the day your story began", table: "Recent")).font(.callout).foregroundStyle(Paper.muted)
                }
                Spacer(minLength: 10)
                HStack(spacing: 3) {
                    Text(String(localized: "Important Days", table: "Recent"))
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                }.font(.caption.weight(.medium)).foregroundStyle(Paper.accent)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(isHovering ? Paper.wellHover : Paper.well, in: Capsule()).contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) { isHovering = h } }
        .accessibilityIdentifier("recent.daysTogether")
    }
}

struct MacRecentTodayRitualCard: View {
    enum Content { case dueCapsule(TimeCapsule), anniversary(title: String, yearCount: Int?) }
    let content: Content
    let onAction: () -> Void
    let onDismiss: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        switch content {
        case let .dueCapsule(capsule):
            let raw = capsule.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let year = Calendar.autoupdatingCurrent.component(.year, from: capsule.sealedAt)
            let title = raw?.isEmpty == false ? raw! : String(localized: "A time capsule from \(String(year))", table: "Recent")
            let sealed = capsule.sealedAt.formatted(.dateTime.year().month(.abbreviated).day().locale(locale))
            PaperBanner(symbol: "envelope.badge.fill", title: title, detail: String(localized: "Ready to open today · Sealed \(sealed)", table: "Recent")) {
                Button(String(localized: "Open"), action: onAction).buttonStyle(.borderedProminent).accessibilityIdentifier("recent.todayCapsule.open")
            }
            .closable(String(localized: "Dismiss for today", table: "Recent"), action: onDismiss)
            .accessibilityIdentifier("recent.todayCapsule")
        case let .anniversary(title, yearCount):
            let detail = yearCount.map { String(localized: "Year \($0) today", table: "Recent") } ?? String(localized: "Today is a day you marked together.", table: "Recent")
            PaperBanner(symbol: "heart.fill", title: title, detail: detail) {
                Button(String(localized: "Important Days", table: "Recent"), action: onAction).buttonStyle(.borderedProminent).accessibilityIdentifier("recent.todayAnniversary.open")
            }
            .closable(String(localized: "Dismiss for today", table: "Recent"), action: onDismiss)
            .accessibilityIdentifier("recent.todayAnniversary")
        }
    }
}

// MARK: - Important Days, Seal & Read Sheets

struct MacImportantDaysSheet: View {
    let milestones: [MilestoneDate]
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var editingStart = false
    @State private var startDateDraft = Date.now
    @State private var showingAddForm = false
    @State private var newTitle = ""
    @State private var newKind: MilestoneDate.Kind = .anniversary
    @State private var newDate = Date.now
    @State private var newRepeatsYearly = true
    @State private var newNote = ""
    @State private var remindersEnabled = MacCoupleRitualsStore.remindersEnabled()

    private var togetherStart: MilestoneDate? { MacCoupleRitualsStore.togetherStart(in: milestones) }
    private var snapshot: DaysTogetherSnapshot? { MacCoupleRitualsStore.daysTogetherSnapshot(in: milestones) }
    private var otherMilestones: [(model: MilestoneDate, countdown: MilestoneCountdown)] {
        MacCoupleRitualsStore.importantDays(in: milestones)
    }

    var body: some View {
        PaperSheet(String(localized: "Important Days", table: "Recent")) {
            ScrollView { VStack(alignment: .leading, spacing: 16) { heroCard; milestonesSection; remindersSection } }
                .accessibilityElement(children: .contain).accessibilityIdentifier("milestones.sheet")
        } footer: {
            Button(String(localized: "Done")) { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).accessibilityIdentifier("milestones.done")
        }
        .frame(width: 480, height: 540)
        .onAppear { if let existing = togetherStart, let day = MacCoupleRitualsStore.parseDayKey(existing.dayKey) { startDateDraft = day.startOfDay(in: .autoupdatingCurrent) } }
    }

    private var heroCard: some View {
        VStack(spacing: 8) {
            if let snapshot, !editingStart {
                HStack(spacing: 6) {
                    Text(String(localized: "Together since · \(MacCoupleRitualsStore.displayDate(snapshot.startDay, locale: locale, wideMonth: true))", table: "Recent")).font(.caption).foregroundStyle(Paper.muted)
                    Button(String(localized: "Edit")) { startDateDraft = snapshot.startDay.startOfDay(in: .autoupdatingCurrent); editingStart = true }.buttonStyle(.link).font(.caption).accessibilityIdentifier("milestones.startDate.edit")
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(snapshot.daysTogether, format: .number).font(PaperType.numeral).monospacedDigit().foregroundStyle(Paper.ink)
                    Text(String(localized: "days", table: "Recent")).font(.callout).foregroundStyle(Paper.muted)
                }
                HStack(spacing: 6) {
                    Text(MacCoupleRitualsStore.anniversaryStatusText(for: snapshot))
                    if let round = snapshot.nextRoundDayMilestone {
                        Text("·"); Text(String(localized: "\(round.targetDay) days on \(MacCoupleRitualsStore.displayDate(round.day, locale: locale, includeYear: false))", table: "Recent"))
                    }
                }.font(.caption.weight(.medium).monospacedDigit()).foregroundStyle(snapshot.isAnniversaryApproaching ? Paper.accent : Paper.muted).paperChip(selected: snapshot.isAnniversaryApproaching)
            } else {
                Text(String(localized: "When did your story begin?", table: "Recent")).font(PaperType.heading).foregroundStyle(Paper.ink)
                DatePicker(String(localized: "Start date", table: "Recent"), selection: $startDateDraft, in: ...Date.now, displayedComponents: .date).labelsHidden().accessibilityIdentifier("milestones.startDate.picker")
                HStack(spacing: 10) {
                    if togetherStart != nil { Button(String(localized: "Cancel")) { editingStart = false } }
                    Button(String(localized: "Save")) {
                        MacCoupleRitualsStore.upsertTogetherStart(CalendarDay(date: startDateDraft, in: .autoupdatingCurrent), existing: togetherStart, in: context)
                        editingStart = false; MacCoupleRitualsStore.syncLocalReminders(in: context, enabled: remindersEnabled)
                    }.buttonStyle(.borderedProminent).accessibilityIdentifier("milestones.startDate.save")
                }
            }
        }.frame(maxWidth: .infinity).paperCard(padding: 16).accessibilityElement(children: .contain).accessibilityIdentifier("milestones.hero")
    }

    private var milestonesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(String(localized: "Days we remember", table: "Recent")).font(.headline).foregroundStyle(Paper.ink)
                Spacer(minLength: 8)
                Button(showingAddForm ? String(localized: "Cancel") : String(localized: "Add Day", table: "Recent")) { showingAddForm.toggle() }
                    .buttonStyle(.link).font(.callout).accessibilityIdentifier("milestones.add.toggle")
            }
            if showingAddForm {
                VStack(alignment: .leading, spacing: 10) {
                    TextField(String(localized: "Day title", table: "Recent"), text: $newTitle).textFieldStyle(.paper).accessibilityIdentifier("milestones.add.title")
                    HStack(spacing: 12) {
                        Picker(String(localized: "Type", table: "Recent"), selection: $newKind) {
                            Text(String(localized: "Anniversary", table: "Recent")).tag(MilestoneDate.Kind.anniversary)
                            Text(String(localized: "Birthday", table: "Recent")).tag(MilestoneDate.Kind.birthday)
                            Text(String(localized: "Other", table: "Recent")).tag(MilestoneDate.Kind.custom)
                        }.labelsHidden()
                        DatePicker("", selection: $newDate, displayedComponents: .date).labelsHidden().accessibilityLabel(String(localized: "Start date", table: "Recent"))
                    }
                    Toggle(String(localized: "Repeats every year", table: "Recent"), isOn: $newRepeatsYearly).font(.callout)
                    TextField(String(localized: "Short note (optional)", table: "Recent"), text: $newNote).textFieldStyle(.paper)
                    HStack {
                        Spacer()
                        Button(String(localized: "Add")) {
                            if MacCoupleRitualsStore.addMilestone(title: newTitle, kind: newKind, day: CalendarDay(date: newDate, in: .autoupdatingCurrent), repeatsYearly: newRepeatsYearly, note: newNote, in: context) != nil {
                                newTitle = ""; newNote = ""; showingAddForm = false
                                MacCoupleRitualsStore.syncLocalReminders(in: context, enabled: remindersEnabled)
                            }
                        }.buttonStyle(.borderedProminent).disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty).accessibilityIdentifier("milestones.add.save")
                    }
                }.paperWell(padding: 12)
            }
            if otherMilestones.isEmpty {
                Text(String(localized: "Add birthdays, anniversaries, or any date worth keeping.", table: "Recent")).font(.callout).foregroundStyle(Paper.muted).frame(maxWidth: .infinity, alignment: .leading).paperWell(padding: 12)
            } else {
                VStack(spacing: 6) {
                    ForEach(otherMilestones, id: \.model.id) { entry in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.model.title).font(.body.weight(.medium)).foregroundStyle(Paper.ink)
                                let dateText = MacCoupleRitualsStore.parseDayKey(entry.model.dayKey).map { MacCoupleRitualsStore.displayDate($0, locale: locale, includeYear: false, wideMonth: true) } ?? entry.model.dayKey
                                Text(entry.model.note.map { "\(dateText) · \($0)" } ?? dateText).font(.caption).foregroundStyle(Paper.muted).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            if let days = entry.countdown.daysUntil {
                                Text(days == 0 ? String(localized: "Today", table: "Recent") : String(localized: "In \(days) days", table: "Recent"))
                                    .font(.caption.weight(entry.countdown.isApproaching ? .semibold : .regular).monospacedDigit()).foregroundStyle(entry.countdown.isApproaching ? Paper.accent : Paper.muted)
                            }
                            Button { MacCoupleRitualsStore.deleteMilestone(entry.model, in: context); MacCoupleRitualsStore.syncLocalReminders(in: context, enabled: remindersEnabled) } label: {
                                Image(systemName: "trash").font(.caption).foregroundStyle(Paper.muted)
                            }.buttonStyle(.borderless).help(String(localized: "Delete")).accessibilityLabel(String(localized: "Delete"))
                        }.padding(.horizontal, 8).padding(.vertical, 6)
                    }
                }.paperWell(padding: 8)
            }
        }
    }

    private var remindersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Quiet reminders", table: "Recent")).font(.headline).foregroundStyle(Paper.ink)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Gentle reminder the day before", table: "Recent")).font(.body).foregroundStyle(Paper.ink)
                    Text(String(localized: "Off by default · Stays on this Mac only", table: "Recent")).font(.caption).foregroundStyle(Paper.muted)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: $remindersEnabled).labelsHidden().toggleStyle(.switch)
                    .accessibilityLabel(String(localized: "Gentle reminder the day before", table: "Recent")).accessibilityIdentifier("milestones.reminder.toggle")
                    .onChange(of: remindersEnabled) { _, next in
                        Task { @MainActor in
                            let effective = await MacCoupleRitualsStore.applyRemindersToggle(next, in: context)
                            if remindersEnabled != effective {
                                remindersEnabled = effective
                            }
                        }
                    }
            }.paperWell(padding: 12)
        }
    }
}

struct MacTimeCapsuleListSheet: View {
    let capsules: [TimeCapsule]
    let openedIDs: Set<String>
    let onCompose: () -> Void
    let onRetract: (TimeCapsule) -> Void
    let onOpen: (TimeCapsule) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    private var ordered: [TimeCapsule] {
        capsules.sorted { lhs, rhs in
            func rank(_ s: TimeCapsuleState) -> Int { switch s { case .readyToOpen: 0; case .sealed: 1; case .opened: 2; case .notSealed: 3 } }
            let l = rank(MacCoupleRitualsStore.capsuleState(for: lhs, openedIDs: openedIDs))
            let r = rank(MacCoupleRitualsStore.capsuleState(for: rhs, openedIDs: openedIDs))
            return l != r ? l < r : lhs.unlockDayKey < rhs.unlockDayKey
        }
    }

    var body: some View {
        PaperSheet(String(localized: "Time Capsules", table: "Recent")) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if ordered.isEmpty {
                        Button(action: onCompose) {
                            HStack(spacing: 12) {
                                Image(systemName: "envelope").foregroundStyle(Paper.accent).inlineIcon()
                                Text(String(localized: "Seal a letter to open together on a future date.", table: "Recent")).font(.callout).foregroundStyle(Paper.muted)
                                Spacer(minLength: 8)
                            }.padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("recent.capsules.emptyCompose")
                    } else {
                        ForEach(ordered, id: \.id) { capsuleRow($0) }
                    }
                }.paperCard(padding: 12).accessibilityElement(children: .contain).accessibilityIdentifier("recent.capsules")
            }.accessibilityElement(children: .contain).accessibilityIdentifier("capsules.list.sheet")
        } footer: {
            Button(String(localized: "Seal in a time capsule…", table: "Recent"), action: onCompose).accessibilityIdentifier("recent.capsules.compose")
            Button(String(localized: "Done")) { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).accessibilityIdentifier("capsules.list.close")
        }.frame(width: 480, height: 480)
    }

    @ViewBuilder
    private func capsuleRow(_ capsule: TimeCapsule) -> some View {
        let state = MacCoupleRitualsStore.capsuleState(for: capsule, openedIDs: openedIDs)
        let raw = capsule.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = raw?.isEmpty == false ? raw! : String(localized: "Letter to the future", table: "Recent")
        let unlockText = MacCoupleRitualsStore.parseDayKey(capsule.unlockDayKey).map { MacCoupleRitualsStore.displayDate($0, locale: locale) } ?? capsule.unlockDayKey
        let isOpened: Bool = if case .opened = state { true } else { false }
        HStack(spacing: 12) {
            Image(systemName: isOpened ? "envelope.open" : "envelope").foregroundStyle(isOpened ? Paper.positive : Paper.accent).inlineIcon()
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.body.weight(.medium)).foregroundStyle(Paper.ink).lineLimit(1)
                switch state {
                case let .sealed(days, canUndo, _, _):
                    let base = String(localized: "Opens \(unlockText) · \(days) days left", table: "Recent")
                    Text(canUndo ? String(localized: "\(base) · Editable within 24 hours", table: "Recent") : base).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted)
                case .readyToOpen:
                    Text(String(localized: "Ready to open today", table: "Recent")).font(.caption).foregroundStyle(Paper.accent)
                case .opened:
                    Text(String(localized: "Opened · \(unlockText)", table: "Recent")).font(.caption).foregroundStyle(Paper.positive)
                case .notSealed:
                    EmptyView()
                }
            }
            Spacer(minLength: 8)
            switch state {
            case let .sealed(_, canUndo, _, _):
                if canUndo { Button(String(localized: "Retract & edit", table: "Recent")) { onRetract(capsule) }.accessibilityIdentifier("recent.capsule.retract.\(capsule.id)") }
            case .readyToOpen:
                Button(String(localized: "Open")) { onOpen(capsule) }.buttonStyle(.borderedProminent).accessibilityIdentifier("recent.capsule.open.\(capsule.id)")
            case .opened:
                Button(String(localized: "Read", table: "Recent")) { onOpen(capsule) }.accessibilityIdentifier("recent.capsule.read.\(capsule.id)")
            case .notSealed:
                EmptyView()
            }
        }.padding(.horizontal, 8).padding(.vertical, 6).background(Paper.well.opacity(0.55), in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
    }
}

struct MacTimeCapsuleSealSheet: View {
    let editingCapsule: TimeCapsule?
    let coupleStartDay: CalendarDay?
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    private enum DateChoice: Equatable { case oneYear, anniversary, custom }
    @State private var title: String
    @State private var text: String
    @State private var choice: DateChoice
    @State private var customDate: Date
    @State private var tripID: String?
    @State private var isChoosingChapter = false
    @State private var chapters: CapsuleChapterPicker?
    @State private var keeper: TimeCapsuleDraftKeeper
    @State private var titleShown = FieldWords(.line)
    @State private var textShown = FieldWords(.editor)
    @FocusState private var titleFocused: Bool
    @FocusState private var bodyFocused: Bool
    @Environment(LibraryStore.self) private var store
    @Environment(SharingController.self) private var sharing: SharingController?

    init(editingCapsule: TimeCapsule? = nil, coupleStartDay: CalendarDay? = nil) {
        self.editingCapsule = editingCapsule; self.coupleStartDay = coupleStartDay
        let p = TimeCapsuleRules.presets(from: .now, coupleStartDay: coupleStartDay, calendar: .autoupdatingCurrent)
        let draft = editingCapsule == nil
            ? TimeCapsuleDraft.load(from: LibraryDecisions.shared)
            : TimeCapsuleDraft(title: editingCapsule?.title ?? "", text: editingCapsule?.text ?? "", tripID: editingCapsule?.tripID)
        _title = State(initialValue: draft.title); _text = State(initialValue: draft.text); _tripID = State(initialValue: draft.tripID)
        _keeper = State(initialValue: TimeCapsuleDraftKeeper(store: LibraryDecisions.shared, isNew: editingCapsule == nil))
        if let existing = editingCapsule, let day = MacCoupleRitualsStore.parseDayKey(existing.unlockDayKey) {
            _choice = State(initialValue: day == p.oneYearFromToday ? .oneYear : (day == p.nextAnniversary ? .anniversary : .custom))
            _customDate = State(initialValue: day.startOfDay(in: .autoupdatingCurrent))
        } else {
            _choice = State(initialValue: .oneYear); _customDate = State(initialValue: p.oneYearFromToday.startOfDay(in: .autoupdatingCurrent))
        }
    }

    private var presets: TimeCapsulePresets { TimeCapsuleRules.presets(from: .now, coupleStartDay: coupleStartDay, calendar: .autoupdatingCurrent) }
    private var chosenDay: CalendarDay {
        switch choice { case .oneYear: presets.oneYearFromToday; case .anniversary: presets.nextAnniversary ?? presets.oneYearFromToday; case .custom: CalendarDay(date: customDate, in: .autoupdatingCurrent) }
    }
    private var isDateValid: Bool { if case .valid = TimeCapsuleRules.validateUnlockDay(chosenDay, sealedAt: .now, calendar: .autoupdatingCurrent) { return true }; return false }

    var body: some View {
        PaperSheet(
            editingCapsule == nil ? String(localized: "Seal in a Time Capsule", table: "Recent") : String(localized: "Edit Sealed Capsule", table: "Recent"),
            subtitle: String(localized: "Keep this moment for your future selves. Until the day arrives, it stays quietly sealed.", table: "Recent")
        ) {
            VStack(alignment: .leading, spacing: 12) {
                TextField(String(localized: "Short title (optional)", table: "Recent"), text: $title).textFieldStyle(.paper).focused($titleFocused).read(by: titleShown, in: $title, isFocused: titleFocused).accessibilityIdentifier("capsule.seal.title")
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $text).font(PaperType.memory).foregroundStyle(Paper.ink).scrollContentBackground(.hidden).focused($bodyFocused).read(by: textShown, in: $text, isFocused: bodyFocused).padding(8)
                        .accessibilityLabel(String(localized: "Write a letter to open together later…", table: "Recent")).accessibilityIdentifier("capsule.seal.text")
                    FieldWordsReader {
                        if textShown.words(text).isEmpty { Text(String(localized: "Write a letter to open together later…", table: "Recent")).font(PaperType.memory).foregroundStyle(Paper.muted).padding(.horizontal, 12).padding(.vertical, 8).allowsHitTesting(false) }
                    }
                }.frame(minHeight: 76, maxHeight: 140).background(bodyFocused ? Paper.raised : Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)).paperFocusRing(bodyFocused)
                if let chapters { MacCapsuleChapterRow(picker: chapters, tripID: $tripID, isChoosing: $isChoosingChapter) }
                Text(String(localized: "When should it open?", table: "Recent")).font(.headline).foregroundStyle(Paper.ink)
                VStack(spacing: 6) {
                    presetRow(String(localized: "Next year today", table: "Recent"), day: presets.oneYearFromToday, selected: choice == .oneYear, id: "capsule.seal.preset.oneYear") { choice = .oneYear }
                    if let anniv = presets.nextAnniversary { presetRow(String(localized: "Next anniversary", table: "Recent"), day: anniv, selected: choice == .anniversary, id: "capsule.seal.preset.anniversary") { choice = .anniversary } }
                    HStack {
                        Button { choice = .custom } label: {
                            HStack { Text(String(localized: "Choose a date…", table: "Recent")).foregroundStyle(choice == .custom ? Paper.accent : Paper.ink); Spacer() }.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("capsule.seal.preset.custom")
                        if choice == .custom {
                            DatePicker("", selection: $customDate, in: CalendarDay(date: .now, in: .autoupdatingCurrent).addingDays(1).startOfDay(in: .autoupdatingCurrent)..., displayedComponents: .date).labelsHidden().accessibilityLabel(String(localized: "Choose a date…", table: "Recent"))
                        }
                    }.padding(.horizontal, 10).padding(.vertical, 8).background(choice == .custom ? Paper.accent.opacity(0.09) : Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                }.paperWell(padding: 8)
                if !isDateValid { PaperStatus(.problem, String(localized: "Choose a date after today.", table: "Recent")).font(.caption) }
                Text(String(localized: "Neither of you can peek before the open date. Within 24 hours, you can still retract and edit it.", table: "Recent")).font(.caption).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
            }.accessibilityElement(children: .contain).accessibilityIdentifier("capsule.seal.sheet")
        } footer: {
            if let existing = editingCapsule {
                Button(String(localized: "Delete"), role: .destructive) {
                    if MacCoupleRitualsStore.deleteRetractableCapsule(existing, in: context) { dismiss() }
                }.accessibilityIdentifier("capsule.seal.delete")
                Spacer(minLength: 8)
            }
            // Esc closes an open drop-down first, never the unsealed letter with it.
            Button(String(localized: "Cancel")) { keeper.close(with: letterNow()); dismiss() }.keyboardShortcut(isChoosingChapter ? nil : .cancelAction)
            FieldWordsReader {
                Button(editingCapsule == nil ? String(localized: "Seal", table: "Recent") : String(localized: "Seal Again", table: "Recent")) {
                    let letter = letterNow()
                    if MacCoupleRitualsStore.sealCapsule(editing: editingCapsule, title: letter.title, text: letter.text, tripID: tripID, unlockDay: chosenDay, in: context) != nil {
                        keeper.finish()
                        PaperAnnouncement.post(String(localized: "Sealed in a time capsule", table: "Recent")); dismiss()
                    } else {
                        keeper.keep(letter)
                    }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(textShown.words(text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !isDateValid).accessibilityIdentifier("capsule.seal.confirm")
            }
        }.frame(width: 460, height: 540)
            .keepingTimeCapsuleDraft(TimeCapsuleDraft(title: title, text: text, tripID: tripID), with: keeper, shown: shownLetter)
            // As long as the sheet is open: an unchanged letter keeps nothing.
            .savesBeforeQuit(when: true) { keeper.keep(shownLetter()) }
            .onChange(of: sharing?.phase, initial: true) { loadChapters() }
            .onChange(of: sharing?.effectiveSharedTripIDs) { loadChapters() }
    }

    /// The letter with what is still being composed in it.
    private func shownLetter() -> TimeCapsuleDraft {
        TimeCapsuleDraft(title: titleShown.words(title), text: textShown.words(text), tripID: tripID)
    }

    /// The same, for a button: read from the fields themselves.
    private func letterNow() -> TimeCapsuleDraft {
        TimeCapsuleDraft(title: titleShown.now(title), text: textShown.now(text), tripID: tripID)
    }

    private func loadChapters() { chapters = CapsuleChapterPicker(store: store, sharing: sharing, in: context) }

    private func presetRow(_ label: String, day: CalendarDay, selected: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(.body.weight(selected ? .medium : .regular)).foregroundStyle(selected ? Paper.accent : Paper.ink)
                    Text(MacCoupleRitualsStore.displayDate(day, locale: locale, wideMonth: true)).font(.caption).foregroundStyle(Paper.muted)
                }
                Spacer()
                if selected { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(Paper.accent) }
            }.padding(.horizontal, 10).padding(.vertical, 8).background(selected ? Paper.accent.opacity(0.09) : Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier(id)
    }
}

struct MacTimeCapsuleReadSheet: View {
    let letters: [TimeCapsule]
    let itemByID: [String: MediaItem]
    let onOpenChapter: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.modelContext) private var context
    @Environment(LibraryStore.self) private var store
    @Environment(SharingController.self) private var sharing: SharingController?
    @State private var chapters: CapsuleChapterPicker?

    var body: some View {
        let primary = letters.first
        let raw = primary?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let heading = raw?.isEmpty == false ? raw! : String(localized: "Time Capsule", table: "Recent")
        let sealedText = primary.map { String(localized: "Sealed on \($0.sealedAt.formatted(.dateTime.year().month(.wide).day().locale(locale)))", table: "Recent") }
        PaperSheet(heading, subtitle: sealedText) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let mediaID = primary?.mediaID, let media = itemByID[mediaID] {
                        ThumbnailView(item: media, width: 640, height: 480).frame(maxWidth: .infinity).frame(height: 220)
                            .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)).padding(8)
                            .background(Paper.printPaper, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous)).shadow(color: Paper.shadow.opacity(0.08), radius: 6, y: 2)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(Array(letters.enumerated()), id: \.element.id) { index, letter in
                            if index > 0 { Rectangle().fill(Paper.line).frame(height: 1) }
                            let isOwn = AuthorNames.isLocal(letter.authorAccountID)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(AuthorNames.label(isOwn: isOwn)).font(.caption.weight(.semibold)).foregroundStyle(isOwn ? Paper.accent : Paper.partner)
                                Text(letter.text).font(PaperType.memory).foregroundStyle(Paper.ink).lineSpacing(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("capsule.read.body")
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).paperCard(padding: 20)
                    PaperStatus(.done, String(localized: "Saved here so you can read it anytime", table: "Recent")).font(.caption)
                }
            }.accessibilityElement(children: .contain).accessibilityIdentifier("capsule.read.sheet")
        } footer: {
            // Only a chapter that is still on this Mac.
            if let chapter = chapters?.chapter(primary?.tripID) {
                Button(String(localized: "Open Chapter", table: "Recent")) { dismiss(); onOpenChapter(chapter.id) }
                    .help(chapter.name).accessibilityIdentifier("capsule.read.openChapter")
            }
            Button(String(localized: "Done")) { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).accessibilityIdentifier("capsule.read.done")
        }.frame(width: 480, height: 480)
            .onAppear { if letters.first?.tripID != nil { chapters = CapsuleChapterPicker(store: store, sharing: sharing, in: context) } }
    }
}
