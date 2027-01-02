import Foundation
import MomentsCore
import SwiftUI
import UIKit
import UserNotifications

// MARK: - Plain-Value Models & Opt-In Local Reminder Scheduler

struct PhoneMilestoneItem: Identifiable, Codable, Equatable, Sendable {
    static let togetherStartID = MilestoneDate.togetherStartID
    let id: String; var title, kindRaw, dayKey: String; var repeatsYearly: Bool
    var note: String?; var createdAt, updatedAt: Date; var updatedBy: String?
    var kind: MilestoneDate.Kind { get { MilestoneDate.Kind(rawValue: kindRaw) ?? .custom } set { kindRaw = newValue.rawValue } }
}

struct PhonePlannedMilestoneReminder: Equatable, Hashable, Sendable {
    let id, title: String; let occurrenceDay, triggerDay: CalendarDay; let triggerDate: Date
}

protocol PhoneMilestoneNotificationScheduling: Sendable {
    func requestAuthorization() async -> Bool
    /// Whether iOS lets Moments send notifications now; never asks.
    func isAuthorized() async -> Bool
    func clearMilestoneReminders(prefix: String) async
    func scheduleMilestoneReminders(_ reminders: [PhonePlannedMilestoneReminder], prefix: String, body: String) async
}

struct PhoneSystemMilestoneNotificationScheduler: PhoneMilestoneNotificationScheduling {
    static let shared = PhoneSystemMilestoneNotificationScheduler()
    private var isTestEnv: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") || UnitTestHostDelegate.isUnitTestHost
        #else
        false
        #endif
    }
    /// UI tests: iOS answers as if notifications had been refused.
    private var isRefusedInTest: Bool { ProcessInfo.processInfo.arguments.contains("-MomentsPhoneUITestNotificationsRefused") }
    func isAuthorized() async -> Bool {
        guard !isTestEnv else { return !isRefusedInTest }
        return await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .authorized
    }
    func requestAuthorization() async -> Bool { isTestEnv ? !isRefusedInTest : ((try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false) }
    func clearMilestoneReminders(prefix: String) async {
        guard !isTestEnv else { return }
        let center = UNUserNotificationCenter.current()
        let old = (await center.pendingNotificationRequests()).map(\.identifier).filter { $0.hasPrefix(prefix) }
        if !old.isEmpty { center.removePendingNotificationRequests(withIdentifiers: old) }
    }
    func scheduleMilestoneReminders(_ reminders: [PhonePlannedMilestoneReminder], prefix: String, body: String) async {
        guard !isTestEnv, !reminders.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        for item in reminders {
            let c = UNMutableNotificationContent(); c.title = item.title; c.body = body; c.sound = .default
            let trigger = UNCalendarNotificationTrigger(dateMatching: DateComponents(year: item.triggerDay.year, month: item.triggerDay.month, day: item.triggerDay.day, hour: 9), repeats: false)
            try? await center.add(UNNotificationRequest(identifier: prefix + item.id, content: c, trigger: trigger))
        }
    }
}

// MARK: - Store & Shared MomentsCore Rules Bridge

@MainActor
protocol PhoneCoupleRitualsStoring: AnyObject {
    func loadMilestones() -> [PhoneMilestoneItem]
    func upsertTogetherStart(_ day: CalendarDay, now: Date)
    @discardableResult func addMilestone(title: String, kind: MilestoneDate.Kind, day: CalendarDay, repeatsYearly: Bool, note: String?, now: Date) -> PhoneMilestoneItem?
    func deleteMilestone(id: String)
    func loadCapsules(now: Date, calendar: Calendar) -> [PhoneTimeCapsuleItem]
    @discardableResult func sealCapsule(editingID: String?, title: String?, text: String, tripID: String?, unlockDay: CalendarDay, now: Date, calendar: Calendar, policy: CoupleRitualPolicy) -> PhoneTimeCapsuleItem?
    @discardableResult func deleteRetractableCapsule(id: String, now: Date, calendar: Calendar, policy: CoupleRitualPolicy) -> Bool
    func letterDraft() -> TimeCapsuleDraft
    func letterDraftKeeper(isNew: Bool) -> TimeCapsuleDraftKeeper
    func openedCapsuleIDs() -> Set<String>
    @discardableResult func markCapsulesOpened(_ ids: [String]) -> Set<String>
    func dismissedTodayRitualKinds(now: Date, calendar: Calendar) -> Set<TodayCardKind>
    func dismissTodayCard(_ kind: TodayCardKind, now: Date, calendar: Calendar)
}

/// Milestones and opened IDs are decisions. Letters use the same library models as the Mac.
@MainActor
final class LocalDecisionCoupleRitualsStore: PhoneCoupleRitualsStoring {
    static let milestonesDecisionKey = "moments.milestones.localItems"
    private let store: any DecisionStore
    private let capsules: TimeCapsuleStore

    init(store: any DecisionStore, capsules: TimeCapsuleStore, seedMilestones: [PhoneMilestoneItem] = [], seedCapsules: [PhoneTimeCapsuleItem] = []) {
        self.store = store
        self.capsules = capsules
        #if DEBUG
        if !seedMilestones.isEmpty, loadMilestones().isEmpty { save(seedMilestones, key: Self.milestonesDecisionKey) }
        if !seedCapsules.isEmpty { capsules.seedIfEmpty(seedCapsules) }
        #endif
    }
    private func load<T: Decodable>(_ type: T.Type, key: String) -> T? { store.string(forKey: key).flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(type, from: $0) } }
    private func save<T: Encodable>(_ value: T, key: String) { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; if let d = try? e.encode(value) { store.set(String(decoding: d, as: UTF8.self), forKey: key) } }
    func loadMilestones() -> [PhoneMilestoneItem] { load([PhoneMilestoneItem].self, key: Self.milestonesDecisionKey) ?? [] }
    func loadCapsules(now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> [PhoneTimeCapsuleItem] {
        // Retry a failed start-up migration when Recent next reads the library.
        if let decisions = store as? LibraryDecisions, decisions.object(forKey: TimeCapsuleStore.legacyKey) != nil {
            capsules.migrateLegacyLetters(decisions: decisions)
        }
        return capsules.load(now: now, calendar: calendar)
    }
    func upsertTogetherStart(_ day: CalendarDay, now: Date = .now) {
        var items = loadMilestones(); let key = day.isoString
        if let i = items.firstIndex(where: { $0.id == PhoneMilestoneItem.togetherStartID || $0.kind == .togetherStart }) {
            items[i].dayKey = key; items[i].kindRaw = MilestoneDate.Kind.togetherStart.rawValue; items[i].repeatsYearly = true; items[i].updatedAt = .edited(after: items[i].updatedAt, now: now); items[i].updatedBy = MomentsAccount.localID
        } else {
            items.insert(.init(id: PhoneMilestoneItem.togetherStartID, title: "", kindRaw: MilestoneDate.Kind.togetherStart.rawValue, dayKey: key, repeatsYearly: true, note: nil, createdAt: now, updatedAt: now, updatedBy: MomentsAccount.localID), at: 0)
        }
        save(items, key: Self.milestonesDecisionKey)
    }
    @discardableResult func addMilestone(title: String, kind: MilestoneDate.Kind, day: CalendarDay, repeatsYearly: Bool, note: String?, now: Date = .now) -> PhoneMilestoneItem? {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty else { return nil }
        let n = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = PhoneMilestoneItem(id: UUID().uuidString, title: t, kindRaw: kind.rawValue, dayKey: day.isoString, repeatsYearly: repeatsYearly, note: n?.isEmpty == false ? n : nil, createdAt: now, updatedAt: now, updatedBy: MomentsAccount.localID)
        var items = loadMilestones(); items.append(item); save(items, key: Self.milestonesDecisionKey); return item
    }
    func deleteMilestone(id: String) { var items = loadMilestones(); items.removeAll { $0.id == id }; save(items, key: Self.milestonesDecisionKey) }
    @discardableResult func sealCapsule(editingID: String?, title: String?, text: String, tripID: String? = nil, unlockDay: CalendarDay, now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default) -> PhoneTimeCapsuleItem? {
        capsules.seal(editingID: editingID, title: title, text: text, tripID: tripID, unlockDay: unlockDay, now: now, calendar: calendar, policy: policy)
    }
    @discardableResult func deleteRetractableCapsule(id: String, now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default) -> Bool {
        capsules.withdraw(id: id, now: now, calendar: calendar, policy: policy)
    }
    func letterDraft() -> TimeCapsuleDraft { TimeCapsuleDraft.load(from: store) }
    func letterDraftKeeper(isNew: Bool) -> TimeCapsuleDraftKeeper { TimeCapsuleDraftKeeper(store: store, isNew: isNew) }
    func openedCapsuleIDs() -> Set<String> { PhoneCoupleRitualsStore.openedCapsuleIDs(store: store) }
    @discardableResult func markCapsulesOpened(_ ids: [String]) -> Set<String> { PhoneCoupleRitualsStore.markCapsulesOpened(ids, store: store) }
    func dismissedTodayRitualKinds(now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> Set<TodayCardKind> { PhoneCoupleRitualsStore.dismissedTodayRitualKinds(now: now, calendar: calendar, store: store) }
    func dismissTodayCard(_ kind: TodayCardKind, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) { PhoneCoupleRitualsStore.dismissTodayCard(kind, now: now, calendar: calendar, store: store) }
}

enum PhoneCoupleRitualsStore {
    static let openedCapsulesKey = SyncMerger.capsuleOpenedIDsDecisionKey
    static let milestoneRemindersKey = "moments.milestones.remindersEnabled"
    static let reminderPrefix = "moments.milestone."

    @MainActor
    static func makeStore(capsules: TimeCapsuleStore, arguments: [String] = ProcessInfo.processInfo.arguments, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> any PhoneCoupleRitualsStoring {
        #if DEBUG
        if arguments.contains("-MomentsUITesting"), arguments.contains("-MomentsUITestCoupleRitualsSeed") {
            let today = CalendarDay(date: now, in: calendar), yearAgo = now.addingTimeInterval(-365 * 86_400), twoHoursAgo = now.addingTimeInterval(-7_200)
            let start = CalendarDay.clamped(year: today.year - 3, month: today.month, day: today.day).addingDays(5)
            let zh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
            return LocalDecisionCoupleRitualsStore(store: InMemoryDecisionStore(), capsules: capsules, seedMilestones: [
                .init(id: PhoneMilestoneItem.togetherStartID, title: "", kindRaw: MilestoneDate.Kind.togetherStart.rawValue, dayKey: start.isoString, repeatsYearly: true, note: nil, createdAt: now, updatedAt: now, updatedBy: MomentsAccount.localID),
                .init(id: "seed-birthday", title: zh ? "对方的生日" : "Partner’s Birthday", kindRaw: MilestoneDate.Kind.birthday.rawValue, dayKey: today.addingDays(42).isoString, repeatsYearly: true, note: nil, createdAt: now, updatedAt: now, updatedBy: MomentsAccount.localID),
            ], seedCapsules: [
                .init(id: "seed-due", groupID: nil, mediaID: nil, tripID: "journeyB", authorAccountID: "partner-seed", title: zh ? "冬日来信" : "Winter Letter", text: zh ? "希望拆开这封信的时候，我们依然会在雪夜里捧着热茶笑出声来。" : "Hope we still laugh over warm tea and snowy trains when we open this together.", unlockDayKey: today.isoString, sealedAt: yearAgo, createdAt: yearAgo, updatedAt: yearAgo),
                .init(id: "seed-sealed", groupID: nil, mediaID: nil, tripID: nil, authorAccountID: MomentsAccount.localID, title: zh ? "写给明年的约定" : "Next Year Note", text: zh ? "到期前不准偷看的秘密正文。" : "Secret body that must stay hidden until unlock day.", unlockDayKey: CalendarDay.clamped(year: today.year + 1, month: today.month, day: today.day).isoString, sealedAt: twoHoursAgo, createdAt: twoHoursAgo, updatedAt: twoHoursAgo),
            ])
        }
        if arguments.contains("-MomentsUITesting") { return LocalDecisionCoupleRitualsStore(store: InMemoryDecisionStore(), capsules: capsules) }
        #endif
        return LocalDecisionCoupleRitualsStore(store: LibraryDecisions.shared, capsules: capsules)
    }

    static func parseDayKey(_ key: String) -> CalendarDay? { CalendarDay(isoString: key.trimmingCharacters(in: .whitespacesAndNewlines)) }
    static func displayDate(_ day: CalendarDay, locale: Locale, includeYear: Bool = true, wideMonth: Bool = false) -> String {
        let d = day.startOfDay(in: .autoupdatingCurrent), m: Date.FormatStyle.Symbol.Month = wideMonth ? .wide : .abbreviated
        return includeYear ? d.formatted(.dateTime.year().month(m).day().locale(locale)) : d.formatted(.dateTime.month(m).day().locale(locale))
    }
    static func openedCapsuleIDs(store: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        let raw = store.object(forKey: openedCapsulesKey)
        let list: [String]? = (raw as? String).flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? (raw as? [String])
        return Set((list ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }
    @discardableResult static func markCapsulesOpened(_ ids: some Sequence<String>, store: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        var cur = openedCapsuleIDs(store: store); let inc = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !inc.isSubset(of: cur) else { return cur }; cur.formUnion(inc)
        if let d = try? JSONEncoder().encode(Array(cur).sorted()) { store.set(String(decoding: d, as: UTF8.self), forKey: openedCapsulesKey) }
        return cur
    }
    static func dismissedTodayRitualKinds(now: Date = .now, calendar: Calendar = .autoupdatingCurrent, store: any DecisionStore = LibraryDecisions.shared) -> Set<TodayCardKind> {
        let today = TodayCardPolicy.dayKey(for: now, calendar: calendar)
        return Set([TodayCardKind.dueCapsule, .anniversaryToday].filter { store.string(forKey: TodayCardPolicy.storageKey(for: $0)) == today })
    }
    static func dismissTodayCard(_ kind: TodayCardKind, now: Date = .now, calendar: Calendar = .autoupdatingCurrent, store: any DecisionStore = LibraryDecisions.shared) {
        store.set(TodayCardPolicy.dayKey(for: now, calendar: calendar), forKey: TodayCardPolicy.storageKey(for: kind))
    }
    static func remindersEnabled(defaults: UserDefaults = .standard, arguments: [String] = ProcessInfo.processInfo.arguments, policy: CoupleRitualPolicy = .default) -> Bool {
        if defaults === UserDefaults.standard, arguments.contains("-MomentsUITesting") { return policy.milestoneRemindersEnabledByDefault }
        return defaults.object(forKey: milestoneRemindersKey) != nil ? defaults.bool(forKey: milestoneRemindersKey) : policy.milestoneRemindersEnabledByDefault
    }
    static func setRemindersEnabled(_ enabled: Bool, defaults: UserDefaults = .standard, arguments: [String] = ProcessInfo.processInfo.arguments) {
        if defaults === UserDefaults.standard, arguments.contains("-MomentsUITesting") { return }
        defaults.set(enabled, forKey: milestoneRemindersKey)
    }
    static func togetherStart(in milestones: [PhoneMilestoneItem]) -> PhoneMilestoneItem? { milestones.first { $0.id == PhoneMilestoneItem.togetherStartID } ?? milestones.first { $0.kind == .togetherStart } }
    static func daysTogetherSnapshot(in milestones: [PhoneMilestoneItem], now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default) -> DaysTogetherSnapshot? {
        guard let start = togetherStart(in: milestones), let day = parseDayKey(start.dayKey) else { return nil }
        return DaysTogetherCounter.snapshot(startDay: day, now: now, calendar: calendar, policy: policy)
    }
    static func anniversaryToday(in milestones: [PhoneMilestoneItem], now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default) -> (title: String, yearCount: Int?)? {
        if let snap = daysTogetherSnapshot(in: milestones, now: now, calendar: calendar, policy: policy), snap.isAnniversaryToday {
            let custom = togetherStart(in: milestones)?.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return (custom?.isEmpty == false ? custom! : String(localized: "Anniversary", table: "Recent"), snap.nextAnniversaryNumber)
        }
        let others = milestones.filter { $0.id != PhoneMilestoneItem.togetherStartID && $0.kind != .togetherStart }
        let byID = Dictionary(uniqueKeysWithValues: others.map { ($0.id, $0) })
        let items = others.compactMap { m in parseDayKey(m.dayKey).map { MilestoneItem(id: m.id, day: $0, repeatsYearly: m.repeatsYearly) } }
        guard let hit = DaysTogetherCounter.sortedCountdowns(items, now: now, calendar: calendar, policy: policy).first(where: \.isToday), let m = byID[hit.id] else { return nil }
        let name = m.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return (name.isEmpty ? String(localized: "Important Day", table: "Recent") : name, hit.upcomingYearCount)
    }
    static func anniversaryStatusText(for s: DaysTogetherSnapshot) -> String {
        s.isAnniversaryToday ? String(localized: "Year \(s.nextAnniversaryNumber) today", table: "Recent") : String(localized: "\(s.daysUntilNextAnniversary) days to year \(s.nextAnniversaryNumber)", table: "Recent")
    }
    static func capsuleState(for c: PhoneTimeCapsuleItem, openedIDs: Set<String>, now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default) -> TimeCapsuleState {
        c.state(openedIDs: openedIDs, now: now, calendar: calendar, policy: policy)
    }
    static func dueCapsules(in capsules: [PhoneTimeCapsuleItem], openedIDs: Set<String>, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> [PhoneTimeCapsuleItem] {
        capsules.filter { if case .readyToOpen = capsuleState(for: $0, openedIDs: openedIDs, now: now, calendar: calendar) { return true }; return false }
            .sorted { ($0.unlockDayKey, $0.createdAt, $0.id) < ($1.unlockDayKey, $1.createdAt, $1.id) }
    }
    static func isUnlockedOrOpened(_ s: TimeCapsuleState) -> Bool { switch s { case .readyToOpen, .opened: true; case .sealed, .notSealed: false } }
    static func unlockedLettersToOpen(for target: PhoneTimeCapsuleItem, in all: [PhoneTimeCapsuleItem], openedIDs: Set<String>, now: Date = .now, calendar: Calendar = .autoupdatingCurrent, policy: CoupleRitualPolicy = .default) -> [PhoneTimeCapsuleItem] {
        guard isUnlockedOrOpened(capsuleState(for: target, openedIDs: openedIDs, now: now, calendar: calendar, policy: policy)) else { return [] }
        let gid = target.groupID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = (gid?.isEmpty == false) ? all.filter { $0.groupID == gid }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) } : []
        return (matched.isEmpty ? [target] : matched).filter { isUnlockedOrOpened(capsuleState(for: $0, openedIDs: openedIDs, now: now, calendar: calendar, policy: policy)) }
    }
    static func plannedReminders(for milestones: [PhoneMilestoneItem], now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> [PhonePlannedMilestoneReminder] {
        let gregorian = CalendarDay.gregorianCalendar(timeZone: calendar.timeZone), today = CalendarDay(date: now, in: calendar)
        func triggerFor(_ occ: CalendarDay) -> (day: CalendarDay, date: Date)? {
            let p = occ.addingDays(-1); return gregorian.date(from: DateComponents(year: p.year, month: p.month, day: p.day, hour: 9)).map { (p, $0) }
        }
        return milestones.compactMap { m in
            guard let origin = parseDayKey(m.dayKey) else { return nil }
            let isTogether = m.id == PhoneMilestoneItem.togetherStartID || m.kind == .togetherStart
            var occ = origin; var trig: (day: CalendarDay, date: Date)
            if isTogether || m.repeatsYearly {
                var y = max(today.year, isTogether ? origin.year + 1 : origin.year)
                occ = CalendarDay.clamped(year: y, month: origin.month, day: origin.day)
                guard var t = triggerFor(occ) else { return nil }
                if !(now < t.date) { y += 1; occ = CalendarDay.clamped(year: y, month: origin.month, day: origin.day); guard let n = triggerFor(occ), now < n.date else { return nil }; t = n }
                trig = t
            } else { guard let t = triggerFor(origin), now < t.date else { return nil }; trig = t }
            let name = m.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return PhonePlannedMilestoneReminder(id: m.id, title: name.isEmpty ? String(localized: "Anniversary", table: "Recent") : name, occurrenceDay: occ, triggerDay: trig.day, triggerDate: trig.date)
        }
    }
    @MainActor @discardableResult
    static func applyRemindersToggle(_ enabled: Bool, milestones: [PhoneMilestoneItem], defaults: UserDefaults = .standard, scheduler: any PhoneMilestoneNotificationScheduling = PhoneSystemMilestoneNotificationScheduler.shared, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) async -> Bool {
        await scheduler.clearMilestoneReminders(prefix: reminderPrefix)
        guard enabled else { setRemindersEnabled(false, defaults: defaults); return false }
        guard await scheduler.requestAuthorization() else { setRemindersEnabled(false, defaults: defaults); return false }
        setRemindersEnabled(true, defaults: defaults)
        await scheduler.scheduleMilestoneReminders(plannedReminders(for: milestones, now: now, calendar: calendar), prefix: reminderPrefix, body: String(localized: "Tomorrow is a day you marked together.", table: "Recent"))
        return true
    }
    @MainActor static func syncLocalRemindersIfEnabled(milestones: [PhoneMilestoneItem], enabled: Bool, defaults: UserDefaults = .standard, scheduler: any PhoneMilestoneNotificationScheduling = PhoneSystemMilestoneNotificationScheduler.shared, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) {
        guard enabled else { return }
        Task { _ = await applyRemindersToggle(true, milestones: milestones, defaults: defaults, scheduler: scheduler, now: now, calendar: calendar) }
    }
}

// MARK: - Overlay Host (Mounted ONLY when CoupleRitualsFlag.isEnabled == true)

enum PhoneRecentRitualSheet: Identifiable {
    case importantDays, capsuleList, sealCapsule(PhoneTimeCapsuleItem?), readCapsule([PhoneTimeCapsuleItem])
    var id: String { switch self { case .importantDays: "importantDays"; case .capsuleList: "capsuleList"; case let .sealCapsule(c): "seal.\(c?.id ?? "new")"; case let .readCapsule(l): "read.\(l.first?.id ?? "")" } }
}

struct PhoneRecentRitualOverlay {
    let daysTogetherSnapshot: DaysTogetherSnapshot?; let dueCapsule: PhoneTimeCapsuleItem?; let anniversaryToday: (title: String, yearCount: Int?)?
    let dismissedRitualKinds: Set<TodayCardKind>
    let onOpenImportantDays, onOpenCapsuleList: () -> Void; let onOpenCapsule: (PhoneTimeCapsuleItem) -> Void
    let onDismissRitualCard: (TodayCardKind) -> Void

    @ViewBuilder func daysCapsuleView() -> some View {
        PhoneDaysTogetherCapsule(snapshot: daysTogetherSnapshot, onOpen: onOpenImportantDays).padding(.horizontal, PhoneMetrics.screenInset)
    }
    @ViewBuilder func todayCardView(kind: TodayCardKind?, reduceMotion: Bool) -> some View {
        let transition: AnyTransition = reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: MotionTiming.minimumEntryScale))
        if kind == .dueCapsule, let due = dueCapsule {
            PhoneRecentTodayRitualCard(content: .dueCapsule(due), onAction: { onOpenCapsule(due) }, onDismiss: { withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { onDismissRitualCard(.dueCapsule) } })
                .padding(.horizontal, PhoneMetrics.screenInset).transition(transition)
        } else if kind == .anniversaryToday, let anniv = anniversaryToday {
            PhoneRecentTodayRitualCard(content: .anniversary(title: anniv.title, yearCount: anniv.yearCount), onAction: onOpenImportantDays, onDismiss: { withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { onDismissRitualCard(.anniversaryToday) } })
                .padding(.horizontal, PhoneMetrics.screenInset).transition(transition)
        }
    }
}

struct PhoneRecentRitualsHost<Content: View>: View {
    let onOpenChapter: (String) -> Void; let nowProvider: () -> Date; let content: (PhoneRecentRitualOverlay) -> Content
    @AppStorage(AuthorNames.myNameKey) private var storedMyName = ""; @AppStorage(AuthorNames.partnerNameKey) private var storedPartnerName = ""
    @Environment(\.calendar) private var calendar; @Environment(\.scenePhase) private var scenePhase
    @Environment(PhoneActions.self) private var actions: PhoneActions?
    private let injectedStore: (any PhoneCoupleRitualsStoring)?
    private var store: any PhoneCoupleRitualsStoring {
        if let injectedStore { return injectedStore }
        guard let actions else { preconditionFailure("Missing phone session") }
        return actions.rituals
    }
    @State private var milestones: [PhoneMilestoneItem] = []; @State private var capsules: [PhoneTimeCapsuleItem] = []
    @State private var openedIDs: Set<String> = []; @State private var dismissedKinds: Set<TodayCardKind> = []
    /// `nestedSheet` sits on top of the capsule list and returns to it when closed.
    @State private var activeSheet: PhoneRecentRitualSheet?; @State private var nestedSheet: PhoneRecentRitualSheet?; @State private var pendingChapterID: String?
    @State private var hasLoaded = false; @State private var clockTick = 0

    init(store: (any PhoneCoupleRitualsStoring)? = nil, nowProvider: @escaping () -> Date = { .now }, onOpenChapter: @escaping (String) -> Void, @ViewBuilder content: @escaping (PhoneRecentRitualOverlay) -> Content) {
        self.onOpenChapter = onOpenChapter; self.nowProvider = nowProvider; self.content = content
        self.injectedStore = store
    }
    var body: some View {
        let _ = clockTick; let now = nowProvider()
        let snapshot = PhoneCoupleRitualsStore.daysTogetherSnapshot(in: milestones, now: now, calendar: calendar)
        let overlay = PhoneRecentRitualOverlay(
            daysTogetherSnapshot: snapshot, dueCapsule: PhoneCoupleRitualsStore.dueCapsules(in: capsules, openedIDs: openedIDs, now: now, calendar: calendar).first,
            anniversaryToday: PhoneCoupleRitualsStore.anniversaryToday(in: milestones, now: now, calendar: calendar), dismissedRitualKinds: dismissedKinds,
            onOpenImportantDays: { activeSheet = .importantDays }, onOpenCapsuleList: { activeSheet = .capsuleList },
            onOpenCapsule: { openCapsule($0) }, onDismissRitualCard: { k in store.dismissTodayCard(k, now: nowProvider(), calendar: calendar); dismissedKinds.insert(k) }
        )
        content(overlay)
            .onAppear { if !hasLoaded { hasLoaded = true; reload() } }
            .onChange(of: actions?.capsuleRevision) { _, _ in reload() }
            .onChange(of: scenePhase) { _, phase in if phase == .active, hasLoaded { clockTick &+= 1; reload() } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in clockTick &+= 1; reload() }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in clockTick &+= 1; reload() }
            .onReceive(NotificationCenter.default.publisher(for: .libraryDecisionChanged)) { n in if (n.object as? String) == PhoneCoupleRitualsStore.openedCapsulesKey { openedIDs = store.openedCapsuleIDs() } }
            .sheet(item: $activeSheet) { sheet in
                if case .capsuleList = sheet {
                    PhoneTimeCapsuleListSheet(capsules: capsules, openedIDs: openedIDs, now: now, onCompose: { nestedSheet = .sealCapsule(nil) }, onRetract: { nestedSheet = .sealCapsule($0) }, onOpen: { openCapsule($0, fromList: true) })
                        .sheet(item: $nestedSheet, onDismiss: openPendingChapter) { ritualSheet($0, startDay: snapshot?.startDay) { pendingChapterID = $0 } }
                } else {
                    ritualSheet(sheet, startDay: snapshot?.startDay, onOpenChapter: onOpenChapter)
                }
            }
    }
    @ViewBuilder private func ritualSheet(_ sheet: PhoneRecentRitualSheet, startDay: CalendarDay?, onOpenChapter: @escaping (String) -> Void) -> some View {
        switch sheet {
        case .importantDays: PhoneImportantDaysSheet(milestones: milestones, store: store, onMutated: reload)
        case .capsuleList: EmptyView()
        case let .sealCapsule(editing): PhoneTimeCapsuleSealSheet(editingCapsule: editing, coupleStartDay: startDay, store: store, onMutated: reload)
        case let .readCapsule(letters): PhoneTimeCapsuleReadSheet(letters: letters, myName: AuthorNames.label(isOwn: true, myName: storedMyName, partnerName: storedPartnerName), partnerName: AuthorNames.label(isOwn: false, myName: storedMyName, partnerName: storedPartnerName), onOpenChapter: onOpenChapter)
        }
    }
    /// A chapter link in a letter read from the list closes the list too.
    private func openPendingChapter() {
        guard let id = pendingChapterID else { return }
        pendingChapterID = nil; activeSheet = nil; onOpenChapter(id)
    }
    private func reload() { let now = nowProvider(); milestones = store.loadMilestones(); capsules = store.loadCapsules(now: now, calendar: calendar); openedIDs = store.openedCapsuleIDs(); dismissedKinds = store.dismissedTodayRitualKinds(now: now, calendar: calendar) }
    private func openCapsule(_ c: PhoneTimeCapsuleItem, fromList: Bool = false) {
        let now = nowProvider()
        let current = store.loadCapsules(now: now, calendar: calendar)
        guard let target = current.first(where: { $0.id == c.id }) else { return }
        let letters = PhoneCoupleRitualsStore.unlockedLettersToOpen(for: target, in: current, openedIDs: openedIDs, now: now, calendar: calendar)
        guard !letters.isEmpty else { return }; openedIDs = store.markCapsulesOpened(letters.map(\.id))
        if fromList { nestedSheet = .readCapsule(letters) } else { activeSheet = .readCapsule(letters) }
    }
}

// MARK: - Recent Page Days Capsule & Today Ritual Card

struct PhoneDaysTogetherCapsule: View {
    let snapshot: DaysTogetherSnapshot?; let onOpen: () -> Void
    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 6) {
                Image(systemName: "heart").font(.caption.weight(.medium)).foregroundStyle(Paper.accent).accessibilityHidden(true)
                if let snapshot {
                    Text(String(localized: "Day \(snapshot.daysTogether) together", table: "Recent")).font(.subheadline.weight(.medium).monospacedDigit()).foregroundStyle(Paper.ink).lineLimit(1)
                    Text("·").font(.subheadline).foregroundStyle(Paper.muted).accessibilityHidden(true)
                    Text(PhoneCoupleRitualsStore.anniversaryStatusText(for: snapshot)).font(.subheadline.weight(snapshot.isAnniversaryApproaching ? .medium : .regular).monospacedDigit())
                        .foregroundStyle(snapshot.isAnniversaryApproaching ? Paper.accent : Paper.muted).lineLimit(1)
                } else {
                    Text("Set the day your story began", tableName: "Recent").font(.subheadline).foregroundStyle(Paper.muted).lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.forward").font(.caption2.weight(.semibold)).foregroundStyle(Paper.muted).accessibilityHidden(true)
            }.padding(.horizontal, 14).padding(.vertical, 8).background(Paper.well, in: Capsule()).frame(minHeight: PhoneMetrics.control).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("recent.daysTogether")
    }
}

private func ritualPillButton(_ title: String, prominent: Bool = false, foreground: Color? = nil, id: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Text(title).font(.caption.weight(prominent ? .semibold : .medium)).foregroundStyle(foreground ?? (prominent ? .white : Paper.ink))
            .padding(.horizontal, 12).padding(.vertical, 6).background(prominent ? PhoneGlass.accentFill : Paper.well, in: Capsule())
            .frame(minHeight: PhoneMetrics.control).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityIdentifier(id)
}

struct PhoneRecentTodayRitualCard: View {
    static let dismissButtonMinHeight: CGFloat = PhoneMetrics.control
    enum Content { case dueCapsule(PhoneTimeCapsuleItem), anniversary(title: String, yearCount: Int?) }
    let content: Content; let onAction, onDismiss: () -> Void
    @Environment(\.locale) private var locale
    var body: some View {
        switch content {
        case let .dueCapsule(c):
            let raw = c.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let year = Calendar.autoupdatingCurrent.component(.year, from: c.sealedAt)
            let title = raw?.isEmpty == false ? raw! : String(localized: "A time capsule from \(String(year))", table: "Recent")
            let sealed = c.sealedAt.formatted(.dateTime.year().month(.abbreviated).day().locale(locale))
            cardBody(symbol: "envelope.badge.fill", title: title, detail: String(localized: "Ready to open today · Sealed \(sealed)", table: "Recent"), actionTitle: String(localized: "Open"), cardID: "recent.todayCapsule", actionID: "recent.todayCapsule.open", dismissID: "recent.todayCapsule.dismiss")
        case let .anniversary(title, yearCount):
            let detail = yearCount.map { String(localized: "Year \($0) today", table: "Recent") } ?? String(localized: "Today is a day you marked together.", table: "Recent")
            cardBody(symbol: "heart.fill", title: title, detail: detail, actionTitle: String(localized: "Important Days", table: "Recent"), cardID: "recent.todayAnniversary", actionID: "recent.todayAnniversary.open", dismissID: "recent.todayAnniversary.dismiss")
        }
    }
    private func cardBody(symbol: String, title: String, detail: String, actionTitle: String, cardID: String, actionID: String, dismissID: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol).font(.callout.weight(.semibold)).foregroundStyle(Paper.accent)
                .frame(width: 40, height: 40).background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(PaperType.heading).foregroundStyle(Paper.ink).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Text(detail).font(.caption).foregroundStyle(Paper.muted).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 6) {
                Button(action: onDismiss) {
                    Image(systemName: "xmark").font(.caption2.weight(.semibold)).foregroundStyle(Paper.muted)
                        .frame(width: 24, height: 24).background(Paper.well, in: Circle()).frame(minWidth: PhoneMetrics.control, minHeight: Self.dismissButtonMinHeight).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(String(localized: "Dismiss for today", table: "Recent")).accessibilityIdentifier(dismissID)
                ritualPillButton(actionTitle, prominent: true, id: actionID, action: onAction)
            }
        }.phoneCard(padding: 14).accessibilityElement(children: .contain).accessibilityIdentifier(cardID)
    }
}

// MARK: - Important Days, Seal / Retract & Open / Read Sheets

struct PhoneImportantDaysSheet: View {
    let milestones: [PhoneMilestoneItem]; let store: any PhoneCoupleRitualsStoring; let onMutated: () -> Void
    @Environment(\.dismiss) private var dismiss; @Environment(\.locale) private var locale; @Environment(\.calendar) private var calendar
    @State private var editingStart = false; @State private var startDateDraft = Date.now; @State private var showingAddForm = false
    @State private var newTitle = ""; @State private var newKind: MilestoneDate.Kind = .anniversary; @State private var newDate = Date.now
    @Environment(\.scenePhase) private var scenePhase; @Environment(\.openURL) private var openURL
    /// The switch was turned on, but iOS does not let Moments send notifications.
    @State private var remindersRefused = false
    @State private var newRepeatsYearly = true; @State private var newNote = ""; @State private var remindersEnabled = PhoneCoupleRitualsStore.remindersEnabled()

    private var togetherStart: PhoneMilestoneItem? { PhoneCoupleRitualsStore.togetherStart(in: milestones) }
    private var snapshot: DaysTogetherSnapshot? { PhoneCoupleRitualsStore.daysTogetherSnapshot(in: milestones, calendar: calendar) }
    private var otherMilestones: [(model: PhoneMilestoneItem, countdown: MilestoneCountdown)] {
        let others = milestones.filter { $0.id != PhoneMilestoneItem.togetherStartID && $0.kind != .togetherStart }
        let byID = Dictionary(uniqueKeysWithValues: others.map { ($0.id, $0) })
        let items = others.compactMap { m in PhoneCoupleRitualsStore.parseDayKey(m.dayKey).map { MilestoneItem(id: m.id, day: $0, repeatsYearly: m.repeatsYearly) } }
        return DaysTogetherCounter.sortedCountdowns(items, now: .now, calendar: calendar).compactMap { cd in byID[cd.id].map { ($0, cd) } }
    }

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage { VStack(alignment: .leading, spacing: 20) { heroCard; milestonesSection; remindersSection } }
                .navigationTitle(Text("Important Days", tableName: "Recent"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() }.accessibilityIdentifier("milestones.done") }
                    ToolbarItem(placement: .primaryAction) {
                        Button { showingAddForm.toggle() } label: { Image(systemName: showingAddForm ? "xmark" : "plus").font(.body.weight(.semibold)) }
                            .accessibilityLabel(showingAddForm ? String(localized: "Cancel") : String(localized: "Add Day", table: "Recent")).accessibilityIdentifier("milestones.add.toggle")
                    }
                }
        }.presentationDetents([.large])
            .onAppear { if let existing = togetherStart, let d = PhoneCoupleRitualsStore.parseDayKey(existing.dayKey) { startDateDraft = d.startOfDay(in: calendar) } }
            .accessibilityIdentifier("milestones.sheet")
    }

    private var heroCard: some View {
        VStack(spacing: 10) {
            if let snapshot, !editingStart {
                HStack(spacing: 6) {
                    Text(String(localized: "Together since · \(PhoneCoupleRitualsStore.displayDate(snapshot.startDay, locale: locale, wideMonth: true))", table: "Recent")).font(.caption).foregroundStyle(Paper.muted)
                    Button(String(localized: "Edit")) { startDateDraft = snapshot.startDay.startOfDay(in: calendar); editingStart = true }.font(.caption.weight(.medium)).foregroundStyle(Paper.accent).accessibilityIdentifier("milestones.startDate.edit")
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(snapshot.daysTogether, format: .number).font(PaperType.numeral).monospacedDigit().foregroundStyle(Paper.ink)
                    Text("days", tableName: "Recent").font(.callout).foregroundStyle(Paper.muted)
                }
                HStack(spacing: 6) {
                    Text(PhoneCoupleRitualsStore.anniversaryStatusText(for: snapshot))
                    if let r = snapshot.nextRoundDayMilestone { Text("·"); Text(String(localized: "\(r.targetDay) days on \(PhoneCoupleRitualsStore.displayDate(r.day, locale: locale, includeYear: false))", table: "Recent")) }
                }.font(.caption.weight(.medium).monospacedDigit()).foregroundStyle(snapshot.isAnniversaryApproaching ? Paper.accent : Paper.muted)
                    .padding(.horizontal, 12).padding(.vertical, 6).background(snapshot.isAnniversaryApproaching ? Paper.accent.opacity(0.12) : Paper.well, in: Capsule())
            } else {
                Text("When did your story begin?", tableName: "Recent").font(PaperType.heading).foregroundStyle(Paper.ink)
                DatePicker(String(localized: "Start date", table: "Recent"), selection: $startDateDraft, in: ...Date.now, displayedComponents: .date).datePickerStyle(.compact).labelsHidden().accessibilityIdentifier("milestones.startDate.picker")
                HStack(spacing: 12) {
                    if togetherStart != nil { PhoneActionButton(String(localized: "Cancel"), kind: .plain, size: .small) { editingStart = false } }
                    PhoneActionButton(String(localized: "Save"), kind: .prominent, size: .small) {
                        store.upsertTogetherStart(CalendarDay(date: startDateDraft, in: calendar), now: .now); editingStart = false; onMutated()
                        PhoneCoupleRitualsStore.syncLocalRemindersIfEnabled(milestones: store.loadMilestones(), enabled: remindersEnabled, calendar: calendar)
                    }.accessibilityIdentifier("milestones.startDate.save")
                }
            }
        }.frame(maxWidth: .infinity).phoneCard(padding: 16).accessibilityElement(children: .contain).accessibilityIdentifier("milestones.hero")
    }

    private var milestonesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Days we remember", tableName: "Recent").font(.footnote.weight(.medium)).foregroundStyle(Paper.muted)
            if showingAddForm {
                VStack(alignment: .leading, spacing: 12) {
                    TextField(String(localized: "Day title", table: "Recent"), text: $newTitle).textFieldStyle(.plain).font(.body).foregroundStyle(Paper.ink)
                        .padding(12).background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)).accessibilityIdentifier("milestones.add.title")
                    HStack(spacing: 12) {
                        Picker(String(localized: "Type", table: "Recent"), selection: $newKind) {
                            Text("Anniversary", tableName: "Recent").tag(MilestoneDate.Kind.anniversary)
                            Text("Birthday", tableName: "Recent").tag(MilestoneDate.Kind.birthday)
                            Text("Other", tableName: "Recent").tag(MilestoneDate.Kind.custom)
                        }.labelsHidden()
                        Spacer(minLength: 8)
                        DatePicker(String(localized: "Start date", table: "Recent"), selection: $newDate, displayedComponents: .date).labelsHidden()
                    }
                    Toggle(String(localized: "Repeats every year", table: "Recent"), isOn: $newRepeatsYearly).font(.subheadline)
                    TextField(String(localized: "Short note (optional)", table: "Recent"), text: $newNote).textFieldStyle(.plain).font(.subheadline).foregroundStyle(Paper.ink)
                        .padding(12).background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
                    HStack {
                        Spacer()
                        PhoneActionButton(String(localized: "Add"), kind: .prominent, size: .small) {
                            if store.addMilestone(title: newTitle, kind: newKind, day: CalendarDay(date: newDate, in: calendar), repeatsYearly: newRepeatsYearly, note: newNote, now: .now) != nil {
                                newTitle = ""; newNote = ""; showingAddForm = false; onMutated()
                                PhoneCoupleRitualsStore.syncLocalRemindersIfEnabled(milestones: store.loadMilestones(), enabled: remindersEnabled, calendar: calendar)
                            }
                        }.disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty).accessibilityIdentifier("milestones.add.save")
                    }
                }.padding(14).phoneGroup()
            }
            if otherMilestones.isEmpty {
                Text("Add birthdays, anniversaries, or any date worth keeping.", tableName: "Recent").font(.subheadline).foregroundStyle(Paper.muted).padding(16).phoneGroup()
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(otherMilestones.enumerated()), id: \.element.model.id) { idx, e in
                        if idx > 0 { Divider().overlay(Paper.line) }
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(e.model.title).font(.body.weight(.medium)).foregroundStyle(Paper.ink)
                                let dt = PhoneCoupleRitualsStore.parseDayKey(e.model.dayKey).map { PhoneCoupleRitualsStore.displayDate($0, locale: locale, includeYear: false, wideMonth: true) } ?? e.model.dayKey
                                Text(e.model.note.map { "\(dt) · \($0)" } ?? dt).font(.caption).foregroundStyle(Paper.muted).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            if let d = e.countdown.daysUntil {
                                Text(d == 0 ? String(localized: "Today", table: "Recent") : String(localized: "In \(d) days", table: "Recent"))
                                    .font(.caption.weight(e.countdown.isApproaching ? .semibold : .regular).monospacedDigit()).foregroundStyle(e.countdown.isApproaching ? Paper.accent : Paper.muted)
                            }
                        }.padding(.horizontal, 16).padding(.vertical, 12).contextMenu {
                            Button(String(localized: "Delete"), role: .destructive) {
                                store.deleteMilestone(id: e.model.id); onMutated()
                                PhoneCoupleRitualsStore.syncLocalRemindersIfEnabled(milestones: store.loadMilestones(), enabled: remindersEnabled, calendar: calendar)
                            }
                        }
                    }
                }.phoneGroup()
            }
        }
    }

    private var remindersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Quiet reminders", tableName: "Recent").font(.footnote.weight(.medium)).foregroundStyle(Paper.muted)
            VStack(alignment: .leading, spacing: 10) {
                reminderSwitch
                if remindersRefused { remindersRefusedLine }
            }.padding(.horizontal, 16).padding(.vertical, 12).phoneGroup()
        }.onChange(of: scenePhase) { _, phase in
            // Back from Settings with notifications allowed: finish what the switch was turned on for.
            guard phase == .active, remindersRefused else { return }
            Task { @MainActor in
                if await PhoneSystemMilestoneNotificationScheduler.shared.isAuthorized() { remindersEnabled = true }
            }
        }
    }

    private var remindersRefusedLine: some View {
        VStack(alignment: .leading, spacing: 8) {
            PaperStatus(.problem, String(localized: "Notifications are off for Moments.", table: "Recent")).font(.footnote)
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("milestones.reminder.refused")
            PhoneActionButton("Allow in Settings", kind: .plain, size: .small) {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
            }.accessibilityIdentifier("milestones.reminder.openSettings")
        }
    }

    private var reminderSwitch: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Gentle reminder the day before", tableName: "Recent").font(.body).foregroundStyle(Paper.ink)
                Text("Off by default · Stays on this iPhone only", tableName: "Recent").font(.caption).foregroundStyle(Paper.muted)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $remindersEnabled).labelsHidden().accessibilityLabel(String(localized: "Gentle reminder the day before", table: "Recent")).accessibilityIdentifier("milestones.reminder.toggle")
                .onChange(of: remindersEnabled) { _, next in
                    Task { @MainActor in
                        let eff = await PhoneCoupleRitualsStore.applyRemindersToggle(next, milestones: store.loadMilestones(), calendar: calendar)
                        if next {
                            remindersRefused = !eff
                            if !eff { AccessibilityNotification.Announcement(String(localized: "Notifications are off for Moments.", table: "Recent")).post() }
                        }
                        if remindersEnabled != eff { remindersEnabled = eff }
                    }
                }
        }
    }
}

struct PhoneTimeCapsuleListSheet: View {
    let capsules: [PhoneTimeCapsuleItem]; let openedIDs: Set<String>; let now: Date
    let onCompose: () -> Void; let onRetract, onOpen: (PhoneTimeCapsuleItem) -> Void
    @Environment(\.dismiss) private var dismiss; @Environment(\.locale) private var locale; @Environment(\.calendar) private var calendar
    private var ordered: [PhoneTimeCapsuleItem] {
        capsules.sorted { l, r in
            func rank(_ s: TimeCapsuleState) -> Int { switch s { case .readyToOpen: 0; case .sealed: 1; case .opened: 2; case .notSealed: 3 } }
            let a = rank(PhoneCoupleRitualsStore.capsuleState(for: l, openedIDs: openedIDs, now: now, calendar: calendar)), b = rank(PhoneCoupleRitualsStore.capsuleState(for: r, openedIDs: openedIDs, now: now, calendar: calendar))
            return a != b ? a < b : l.unlockDayKey < r.unlockDayKey
        }
    }
    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(spacing: 0) {
                    if ordered.isEmpty {
                        Button(action: onCompose) {
                            HStack(spacing: 12) {
                                Image(systemName: "envelope").foregroundStyle(Paper.accent).accessibilityHidden(true)
                                Text("Seal a letter to open together on a future date.", tableName: "Recent").font(.subheadline).foregroundStyle(Paper.muted).frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.forward").font(.caption2.weight(.semibold)).foregroundStyle(Paper.muted).accessibilityHidden(true)
                            }.padding(.horizontal, 14).padding(.vertical, 14).contentShape(Rectangle())
                        }.buttonStyle(RecentRowPressStyle()).accessibilityIdentifier("recent.capsules.emptyCompose")
                    } else {
                        ForEach(Array(ordered.enumerated()), id: \.element.id) { i, cap in
                            if i > 0 { Rectangle().fill(Paper.line).frame(height: 0.5).padding(.horizontal, 14).accessibilityHidden(true) }
                            capsuleRow(cap)
                        }
                    }
                }.phoneGroup().accessibilityElement(children: .contain).accessibilityIdentifier("recent.capsules")
            }
            .navigationTitle(Text("Time Capsules", tableName: "Recent"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() }.accessibilityIdentifier("capsules.list.close") }
                ToolbarItem(placement: .primaryAction) {
                    Button(action: onCompose) { Image(systemName: "plus").font(.body.weight(.semibold)) }
                        .accessibilityLabel(String(localized: "Seal in a time capsule…", table: "Recent")).accessibilityIdentifier("recent.capsules.compose")
                }
            }
        }.presentationDetents([.large]).accessibilityIdentifier("capsules.list.sheet")
    }
    @ViewBuilder private func capsuleRow(_ c: PhoneTimeCapsuleItem) -> some View {
        let state = PhoneCoupleRitualsStore.capsuleState(for: c, openedIDs: openedIDs, now: now, calendar: calendar)
        let raw = c.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = raw?.isEmpty == false ? raw! : String(localized: "Letter to the future", table: "Recent")
        let unlock = PhoneCoupleRitualsStore.parseDayKey(c.unlockDayKey).map { PhoneCoupleRitualsStore.displayDate($0, locale: locale) } ?? c.unlockDayKey
        let isOpened: Bool = if case .opened = state { true } else { false }
        HStack(spacing: 12) {
            Image(systemName: isOpened ? "envelope.open" : "envelope").foregroundStyle(isOpened ? Paper.positive : Paper.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.subheadline.weight(.semibold)).foregroundStyle(Paper.ink).lineLimit(1)
                switch state {
                case let .sealed(d, canUndo, _, _):
                    let base = String(localized: "Opens \(unlock) · \(d) days left", table: "Recent")
                    Text(canUndo ? String(localized: "\(base) · Editable within 24 hours", table: "Recent") : base).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted)
                case .readyToOpen: Text("Ready to open today", tableName: "Recent").font(.caption).foregroundStyle(Paper.accent)
                case .opened: Text(String(localized: "Opened · \(unlock)", table: "Recent")).font(.caption).foregroundStyle(Paper.positive)
                case .notSealed: EmptyView()
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            switch state {
            case let .sealed(_, canUndo, _, _): if canUndo { ritualPillButton(String(localized: "Retract & edit", table: "Recent"), foreground: Paper.accent, id: "recent.capsule.retract.\(c.id)") { onRetract(c) } }
            case .readyToOpen: ritualPillButton(String(localized: "Open"), prominent: true, id: "recent.capsule.open.\(c.id)") { onOpen(c) }
            case .opened: ritualPillButton(String(localized: "Read", table: "Recent"), id: "recent.capsule.read.\(c.id)") { onOpen(c) }
            case .notSealed: EmptyView()
            }
        }.padding(.horizontal, 14).padding(.vertical, 12)
    }
}

struct PhoneTimeCapsuleSealSheet: View {
    let editingCapsule: PhoneTimeCapsuleItem?; let coupleStartDay: CalendarDay?; let store: any PhoneCoupleRitualsStoring; let onMutated: () -> Void
    @Environment(\.dismiss) private var dismiss; @Environment(\.locale) private var locale; @Environment(\.calendar) private var calendar
    private enum DateChoice: Equatable { case oneYear, anniversary, custom }
    @State private var title: String; @State private var text: String; @State private var choice: DateChoice; @State private var customDate: Date
    @State private var tripID: String?
    @State private var keeper: TimeCapsuleDraftKeeper

    init(editingCapsule: PhoneTimeCapsuleItem? = nil, coupleStartDay: CalendarDay? = nil, store: any PhoneCoupleRitualsStoring, onMutated: @escaping () -> Void) {
        self.editingCapsule = editingCapsule; self.coupleStartDay = coupleStartDay; self.store = store; self.onMutated = onMutated
        let p = TimeCapsuleRules.presets(from: .now, coupleStartDay: coupleStartDay, calendar: .autoupdatingCurrent)
        let draft = editingCapsule == nil ? store.letterDraft() : TimeCapsuleDraft(title: editingCapsule?.title ?? "", text: editingCapsule?.text ?? "", tripID: editingCapsule?.tripID)
        _title = State(initialValue: draft.title); _text = State(initialValue: draft.text); _tripID = State(initialValue: draft.tripID)
        _keeper = State(initialValue: store.letterDraftKeeper(isNew: editingCapsule == nil))
        if let ex = editingCapsule, let d = PhoneCoupleRitualsStore.parseDayKey(ex.unlockDayKey) {
            _choice = State(initialValue: d == p.oneYearFromToday ? .oneYear : (d == p.nextAnniversary ? .anniversary : .custom))
            _customDate = State(initialValue: d.startOfDay(in: .autoupdatingCurrent))
        } else { _choice = State(initialValue: .oneYear); _customDate = State(initialValue: p.oneYearFromToday.startOfDay(in: .autoupdatingCurrent)) }
    }
    private var presets: TimeCapsulePresets { TimeCapsuleRules.presets(from: .now, coupleStartDay: coupleStartDay, calendar: calendar) }
    private var chosenDay: CalendarDay { switch choice { case .oneYear: presets.oneYearFromToday; case .anniversary: presets.nextAnniversary ?? presets.oneYearFromToday; case .custom: CalendarDay(date: customDate, in: calendar) } }
    private var isDateValid: Bool { if case .valid = TimeCapsuleRules.validateUnlockDay(chosenDay, sealedAt: .now, calendar: calendar) { return true }; return false }

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(spacing: 8) {
                        Image(systemName: "envelope.badge.fill").font(.headline).foregroundStyle(Paper.accent).frame(width: 48, height: 48).background(Paper.well, in: Circle()).accessibilityHidden(true)
                        Text("Keep this moment for your future selves. Until the day arrives, it stays quietly sealed.", tableName: "Recent").font(.footnote).foregroundStyle(Paper.muted).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity)
                    VStack(alignment: .leading, spacing: 10) {
                        TextField(String(localized: "Short title (optional)", table: "Recent"), text: $title).textFieldStyle(.plain).font(.body).foregroundStyle(Paper.ink)
                            .padding(14).background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)).accessibilityIdentifier("capsule.seal.title")
                        TextField(String(localized: "Write a letter to open together later…", table: "Recent"), text: $text, axis: .vertical).textFieldStyle(.plain).font(PaperType.memory).foregroundStyle(Paper.ink).lineLimit(4...8)
                            .padding(14).background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)).accessibilityIdentifier("capsule.seal.text")
                    }
                    PhoneCapsuleChapterRow(tripID: $tripID)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("When should it open?", tableName: "Recent").font(.footnote.weight(.medium)).foregroundStyle(Paper.muted)
                        VStack(spacing: 0) {
                            presetRow(String(localized: "Next year today", table: "Recent"), day: presets.oneYearFromToday, selected: choice == .oneYear, id: "capsule.seal.preset.oneYear") { choice = .oneYear }
                            if let anniv = presets.nextAnniversary { Divider().overlay(Paper.line); presetRow(String(localized: "Next anniversary", table: "Recent"), day: anniv, selected: choice == .anniversary, id: "capsule.seal.preset.anniversary") { choice = .anniversary } }
                            Divider().overlay(Paper.line)
                            HStack {
                                Button { choice = .custom } label: { HStack { Text("Choose a date…", tableName: "Recent").font(.body.weight(choice == .custom ? .medium : .regular)).foregroundStyle(choice == .custom ? Paper.accent : Paper.ink); Spacer() }.contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityIdentifier("capsule.seal.preset.custom")
                                if choice == .custom { DatePicker(String(localized: "Choose a date…", table: "Recent"), selection: $customDate, in: CalendarDay(date: .now, in: calendar).addingDays(1).startOfDay(in: calendar)..., displayedComponents: .date).labelsHidden() }
                            }.padding(.horizontal, 16).padding(.vertical, 12).background(choice == .custom ? Paper.accent.opacity(0.08) : Color.clear)
                        }.phoneGroup()
                    }
                    if !isDateValid { Text("Choose a date after today.", tableName: "Recent").font(.caption).foregroundStyle(Paper.accent) }
                    Text("Neither of you can peek before the open date. Within 24 hours, you can still retract and edit it.", tableName: "Recent").font(.caption).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                    if let ex = editingCapsule {
                        Button(String(localized: "Delete"), role: .destructive) { if store.deleteRetractableCapsule(id: ex.id, now: .now, calendar: calendar, policy: .default) { onMutated(); dismiss() } }
                            .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: PhoneMetrics.control).accessibilityIdentifier("capsule.seal.delete")
                    }
                }
            }
            .navigationTitle(Text(editingCapsule == nil ? "Seal in a Time Capsule" : "Edit Sealed Capsule", tableName: "Recent"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() }.accessibilityIdentifier("capsule.seal.close") }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editingCapsule == nil ? String(localized: "Seal", table: "Recent") : String(localized: "Seal Again", table: "Recent")) {
                        if store.sealCapsule(editingID: editingCapsule?.id, title: title, text: text, tripID: tripID, unlockDay: chosenDay, now: .now, calendar: calendar, policy: .default) != nil {
                            keeper.finish()
                            UIAccessibility.post(notification: .announcement, argument: String(localized: "Sealed in a time capsule", table: "Recent")); onMutated(); dismiss()
                        }
                    }.disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !isDateValid).accessibilityIdentifier("capsule.seal.confirm")
                }
            }
        }
        .keepingTimeCapsuleDraft(TimeCapsuleDraft(title: title, text: text, tripID: tripID), with: keeper)
        // A sealed letter being changed keeps no draft: no closing it by accident.
        .interactiveDismissDisabled(editingCapsule.map { (letter: PhoneTimeCapsuleItem) -> Bool in letter.text != text || (letter.title ?? "") != title || letter.tripID != tripID } ?? false)
        .presentationDetents([.large]).accessibilityIdentifier("capsule.seal.sheet")
    }
    private func presetRow(_ label: String, day: CalendarDay, selected: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(.body.weight(selected ? .medium : .regular)).foregroundStyle(selected ? Paper.accent : Paper.ink)
                    Text(PhoneCoupleRitualsStore.displayDate(day, locale: locale, wideMonth: true)).font(.caption).foregroundStyle(Paper.muted)
                }; Spacer(minLength: 8)
                if selected { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(Paper.accent).accessibilityHidden(true) }
            }.padding(.horizontal, 16).padding(.vertical, 12).background(selected ? Paper.accent.opacity(0.08) : Color.clear).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier(id)
    }
}

struct PhoneTimeCapsuleReadSheet: View {
    let letters: [PhoneTimeCapsuleItem]; let myName, partnerName: String; let onOpenChapter: (String) -> Void
    @Environment(\.dismiss) private var dismiss; @Environment(\.locale) private var locale
    var body: some View {
        let primary = letters.first, raw = primary?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let heading = raw?.isEmpty == false ? raw! : String(localized: "Time Capsule", table: "Recent")
        let sealedSubtitle = primary.map { String(localized: "Sealed on \($0.sealedAt.formatted(.dateTime.year().month(.wide).day().locale(locale)))", table: "Recent") } ?? heading
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 16) {
                    if let mediaID = primary?.mediaID, !mediaID.isEmpty {
                        RecentThumbnailView(photoID: mediaID, size: CGSize(width: 340, height: 220), cornerRadius: PhoneRadius.photo)
                            .frame(maxWidth: .infinity).padding(8).background(Paper.printPaper, in: RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous))
                            .shadow(color: Paper.shadow.opacity(0.08), radius: 6, y: 2)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        Text(heading).font(PaperType.title).foregroundStyle(Paper.ink)
                        ForEach(Array(letters.enumerated()), id: \.element.id) { index, letter in
                            if index > 0 { Rectangle().fill(Paper.line).frame(height: 0.5).accessibilityHidden(true) }
                            let isOwn = AuthorNames.isLocal(letter.authorAccountID)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(AuthorNames.label(isOwn: isOwn, myName: myName, partnerName: partnerName)).font(.caption.weight(.semibold)).foregroundStyle(isOwn ? Paper.accent : Paper.partner)
                                Text(letter.text).font(PaperType.memory).foregroundStyle(Paper.ink).lineSpacing(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("capsule.read.body")
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).phoneCard(padding: 20)
                    PhoneCapsuleChapterLink(tripID: primary?.tripID) { dismiss(); onOpenChapter($0) }
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(Paper.positive).accessibilityHidden(true)
                        Text("Saved here so you can read it anytime", tableName: "Recent").font(.caption).foregroundStyle(Paper.muted)
                    }.padding(.horizontal, 4)
                }
            }.phoneSheetFillsScreen().navigationTitle(sealedSubtitle)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() }.accessibilityIdentifier("capsule.read.done") } }
        }.presentationDetents([.large]).accessibilityIdentifier("capsule.read.sheet")
    }
}
