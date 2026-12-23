import Foundation
import MomentsCore
import SwiftUI

/// Browse mode for the iPhone Moments tab (`Grid | Calendar`, P-FilterCal Q3 A, #41).
enum PhoneMomentsBrowseMode: String, CaseIterable, Identifiable, Sendable {
    case grid, calendar
    static let storageKey = "moments.phone.browseMode"
    var id: String { rawValue }
}

/// Persists the chosen Moments browse mode in `UserDefaults`, resetting cleanly
/// to `.grid` under `-MomentsUITesting` without mutating `UserDefaults.standard`.
enum PhoneMomentsBrowseModePersistence {
    static func loadInitialMode(defaults: UserDefaults = .standard, arguments: [String] = ProcessInfo.processInfo.arguments) -> PhoneMomentsBrowseMode {
        if defaults === UserDefaults.standard, arguments.contains(MomentsGridZoomTier.uiTestingLaunchArgument) { return .grid }
        return defaults.string(forKey: PhoneMomentsBrowseMode.storageKey).flatMap(PhoneMomentsBrowseMode.init(rawValue:)) ?? .grid
    }

    static func save(_ mode: PhoneMomentsBrowseMode, defaults: UserDefaults = .standard, arguments: [String] = ProcessInfo.processInfo.arguments) {
        if defaults === UserDefaults.standard, arguments.contains(MomentsGridZoomTier.uiTestingLaunchArgument) { return }
        defaults.set(mode.rawValue, forKey: PhoneMomentsBrowseMode.storageKey)
    }
}

/// Centralized policy for the iPhone calendar & four-season view (P-FilterCal Q3 A + Q4 A, #41).
struct PhoneCalendarPolicy: Equatable, Sendable {
    var calendarPolicy: CalendarMemoryPolicy = .recommended
    var showsYearOverview = true
    var maxCardPreviewPhotos = 4
    var maxCardMemories = 4
    static let recommended = PhoneCalendarPolicy()
}

/// Pure cell model for one slot of the 7-column iPhone month calendar grid.
struct PhoneCalendarDayCell: Identifiable, Equatable, Sendable {
    let id: String
    let dayKey: CalendarDayKey?
    let dayNumber: Int?
    let coverPhotoID: String?
    let photoCount: Int
    let writers: PhoneWriters?
    let primaryPlaceName: String?
    let seasonTone: SeasonToneLevel
    var hasPhotos: Bool { photoCount > 0 }

    static func writers(for writer: CalendarDayWriter) -> PhoneWriters? {
        switch writer { case .me: .me; case .partner: .partner; case .both: .both; case .none: nil }
    }

    static func slots(for month: CalendarMonthSummary, calendar: Calendar = .current) -> [PhoneCalendarDayCell] {
        month.gridSlots(calendar: calendar).map { slot in
            let s = slot.summary
            return PhoneCalendarDayCell(
                id: slot.id, dayKey: slot.dayKey, dayNumber: slot.dayNumber, coverPhotoID: s?.coverPhotoID,
                photoCount: s?.photoCount ?? 0, writers: writers(for: s?.writer ?? .none),
                primaryPlaceName: s?.primaryPlaceName, seasonTone: s?.seasonTone ?? .empty
            )
        }
    }
}

struct PhoneCalendarMemoryEntry: Identifiable, Equatable, Sendable {
    let id: String; let isOwn: Bool; let authorName: String; let text: String
    var isMasked: Bool = false
}

/// Pure calendar projection, formatting, and tone helpers reusing `MomentsCore.CalendarMemorySummary`.
enum PhoneCalendarBuilder {
    static let emptyIndex: CalendarMemoryIndex = CalendarMemorySummary.aggregate(photos: [], dayMemories: [])

    nonisolated static func build(
        sections: [MomentsGridSection],
        dayMemories: [ChapterReadCollectionMemory],
        calendar: Calendar = .current,
        policy: CalendarMemoryPolicy = .recommended
    ) -> CalendarMemoryIndex {
        let gregorian = formattingCalendar(from: calendar)
        var seenIDs = Set<String>()
        var photos: [CalendarPhotoItem] = []
        var activeDayKeys = Set<String>()
        let estimatedCount = sections.reduce(0) { $0 + $1.photos.count }
        seenIDs.reserveCapacity(estimatedCount)
        photos.reserveCapacity(estimatedCount)

        for section in sections {
            for entry in section.photos where seenIDs.insert(entry.id).inserted {
                photos.append(CalendarPhotoItem(
                    id: entry.id, localDayKey: entry.dayKey, dateWasCorrected: false, captureDate: entry.date,
                    isFavorite: entry.isFavorite,
                    hasOwnMemory: entry.writers == .me || entry.writers == .both,
                    hasPartnerMemory: entry.writers == .partner || entry.writers == .both,
                    writtenMemoryCount: entry.memoryTexts.count, placeName: entry.primaryPlaceName
                ))
                if let raw = entry.dayKey, let parsed = CalendarDayKey(parsing: raw) {
                    activeDayKeys.insert(parsed.keyString)
                } else if let date = entry.date, let parsed = CalendarDayKey(date: date, calendar: gregorian) {
                    activeDayKeys.insert(parsed.keyString)
                }
            }
        }
        let scopedDayMemories: [CalendarDayMemoryItem] = dayMemories.compactMap { m in
            guard m.scope == .day, !m.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let parsed = CalendarDayKey(parsing: m.scopeKey), activeDayKeys.contains(parsed.keyString) else { return nil }
            return CalendarDayMemoryItem(dayKey: parsed.keyString, isOwn: m.isOwn, count: 1)
        }
        return CalendarMemorySummary.aggregate(
            photos: photos, dayMemories: scopedDayMemories, calendar: calendar, policy: policy
        )
    }

    @MainActor
    static func dayMemoryEntries(
        for day: CalendarDaySummary,
        shelf: ChapterShelf,
        dayMemories: [ChapterReadCollectionMemory],
        myName: String,
        partnerName: String,
        limit: Int = PhoneCalendarPolicy.recommended.maxCardMemories,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> [PhoneCalendarMemoryEntry] {
        guard day.photoCount > 0, limit > 0 else { return [] }
        var entries: [PhoneCalendarMemoryEntry] = []
        var seen = Set<String>()
        func appendIfNew(id: String, isOwn: Bool, text: String, isMasked: Bool = false) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert("\(isOwn)|\(isMasked)|\(trimmed)").inserted else { return false }
            entries.append(PhoneCalendarMemoryEntry(
                id: id, isOwn: isOwn, authorName: AuthorNames.label(isOwn: isOwn, myName: myName, partnerName: partnerName), text: trimmed, isMasked: isMasked
            ))
            return entries.count >= limit
        }
        for memory in dayMemories where memory.scope == .day && memory.scopeKey == day.dayKey.keyString {
            if appendIfNew(id: "day-\(memory.id)", isOwn: memory.isOwn, text: memory.text) { return entries }
        }
        for photoID in day.photoIDs {
            for candidateID in shelf.foldedPhotoIDs(for: photoID) {
                guard let snapshot = shelf.photo(id: candidateID) else { continue }
                for snippet in snapshot.memories {
                    let trimmed = snippet.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let masked = snapshot.isMasked(snippet, surface: .gridPreview, enabled: ritualsEnabled)
                    let shownText = masked ? BlindBoxVisibility.sealedPartnerPlaceholder : trimmed
                    if appendIfNew(id: "mem-\(snippet.id)", isOwn: snippet.isOwn, text: shownText, isMasked: masked) { return entries }
                }
            }
        }
        return entries
    }

    static func weekdaySymbols(calendar: Calendar = .current) -> [String] {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        guard !symbols.isEmpty else { return [] }
        let first = max(0, min(calendar.firstWeekday - 1, symbols.count - 1))
        return Array(symbols[first...] + symbols[..<first])
    }

    nonisolated private static func formattingCalendar(from calendar: Calendar) -> Calendar {
        if calendar.identifier == .gregorian { return calendar }
        var g = Calendar(identifier: .gregorian)
        g.timeZone = calendar.timeZone; g.firstWeekday = calendar.firstWeekday; g.locale = calendar.locale
        return g
    }

    static func monthTitle(for ym: CalendarYearMonth, calendar: Calendar = .current, locale: Locale? = nil) -> String {
        format(ym.firstDay, .dateTime.year().month(.wide), calendar: calendar, locale: locale) ?? ym.keyString
    }

    static func monthName(for ym: CalendarYearMonth, abbreviated: Bool, calendar: Calendar = .current, locale: Locale? = nil) -> String {
        format(ym.firstDay, .dateTime.month(abbreviated ? .abbreviated : .wide), calendar: calendar, locale: locale) ?? "\(ym.month)"
    }

    static func dayHeading(for key: CalendarDayKey, calendar: Calendar = .current, locale: Locale? = nil) -> String {
        format(key, .dateTime.month(.abbreviated).day(), calendar: calendar, locale: locale) ?? key.keyString
    }

    private static func format(_ key: CalendarDayKey, _ base: Date.FormatStyle, calendar: Calendar, locale: Locale?) -> String? {
        let g = formattingCalendar(from: calendar)
        var style = base; style.calendar = g; style.timeZone = g.timeZone
        if let resolved = locale ?? calendar.locale { style.locale = resolved }
        return key.startOfDay(in: g)?.formatted(style)
    }

    static func availableYears(from index: CalendarMemoryIndex, activeYear: Int) -> [Int] {
        var years = Set(index.availableYears); years.insert(activeYear)
        return years.sorted(by: >)
    }

    static func dayCellAccessibilityLabel(
        for cell: PhoneCalendarDayCell, calendar: Calendar = .current, locale: Locale? = nil, bundle: Bundle = .main
    ) -> String {
        guard let dayKey = cell.dayKey else { return "" }
        let heading = dayHeading(for: dayKey, calendar: calendar, locale: locale)
        guard cell.hasPhotos else { return heading }
        let loc = locale ?? calendar.locale ?? .autoupdatingCurrent
        var parts = [heading, String(localized: "\(cell.photoCount) photos", bundle: bundle, locale: loc)]
        if let place = cell.primaryPlaceName, !place.isEmpty { parts.append(place) }
        switch cell.writers {
        case .me: parts.append(String(localized: "Written by me", table: "MainWindow", bundle: bundle, locale: loc))
        case .partner: parts.append(String(localized: "Written by partner", table: "MainWindow", bundle: bundle, locale: loc))
        case .both: parts.append(String(localized: "Both wrote", table: "MainWindow", bundle: bundle, locale: loc))
        case nil: break
        }
        return parts.joined(separator: ", ")
    }

    static func seasonToneColor(for level: SeasonToneLevel) -> Color {
        switch level {
        case .empty: Paper.well; case .whisper: Paper.accent.opacity(0.22); case .soft: Paper.accent.opacity(0.44)
        case .warm: Paper.accent.opacity(0.70); case .rich: Paper.accent
        }
    }
}

/// Compact native segmented switch (`Grid | Calendar`) reused by `MomentsPage` and `MomentsCalendarView`.
struct MomentsBrowseModePicker: View {
    @Binding var selection: PhoneMomentsBrowseMode

    var body: some View {
        Picker(String(localized: "View mode", table: "MainWindow"), selection: $selection) {
            Text("Grid", tableName: "MainWindow").tag(PhoneMomentsBrowseMode.grid)
            Text("Calendar", tableName: "MainWindow").tag(PhoneMomentsBrowseMode.calendar)
        }
        .pickerStyle(.segmented).labelsHidden()
        .accessibilityLabel(String(localized: "View mode", table: "MainWindow"))
        .accessibilityIdentifier("moments.browseMode")
    }
}

/// Header strip placing the `Grid | Calendar` switcher cleanly above the Moments grid.
struct MomentsBrowseModeRow: View {
    @Binding var selection: PhoneMomentsBrowseMode
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack {
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            MomentsBrowseModePicker(selection: $selection)
                .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 168)
        }
        .padding(.horizontal, PhoneMetrics.screenInset).padding(.top, 4).padding(.bottom, 8)
    }
}

/// iPhone Moments calendar view: 7-column month photo grid with writer dots,
/// selected day quick-look card, and "Through the Year" (四季时光) 12-month gentle
/// tone overview in both warm-paper light and warm-night dark appearances (#41).
struct MomentsCalendarView: View {
    let sections: [MomentsGridSection]
    let sectionsVersion: Int
    @Binding var browseMode: PhoneMomentsBrowseMode

    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneActions.self) private var actions
    @Environment(PhoneRouter.self) private var router: PhoneRouter?
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    private let policy = PhoneCalendarPolicy.recommended
    @State private var index: CalendarMemoryIndex = PhoneCalendarBuilder.emptyIndex
    @State private var cachedDayMemories: [ChapterReadCollectionMemory] = []
    @State private var hasBuilt = false
    @State private var shownMonth: CalendarYearMonth?
    @State private var selectedDayKey: CalendarDayKey?
    @State private var showingYearOverview = false
    @State private var zoomFrames = CalendarZoomFrames()
    @State private var scrollPosition = ScrollPosition(edge: .top)

    private var effectiveReduceMotion: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITestReduceMotion") { return true }
        #endif
        return reduceMotion
    }

    private var rebuildKey: Int {
        var h = Hasher()
        h.combine(sectionsVersion); h.combine(shelf.collectionMemoriesRevision)
        h.combine(actions.recentDayDraftVersion); h.combine(MomentsGridCalendarKey(calendar))
        return h.finalize()
    }

    private var activeMonth: CalendarYearMonth { shownMonth ?? index.initialMonth(today: .now, calendar: calendar) }
    private var monthSummary: CalendarMonthSummary { index.monthSummary(for: activeMonth) }
    private var selectedDay: CalendarDaySummary? {
        if let key = selectedDayKey, let exact = monthSummary.day(for: key) { return exact }
        return monthSummary.defaultSelectedDayKey(today: CalendarDayKey(date: .now, calendar: calendar)).flatMap { monthSummary.day(for: $0) }
    }

    var body: some View {
        ScrollView {
            if !hasBuilt {
                WaitingIndicator().frame(maxWidth: .infinity, minHeight: 220).padding(.horizontal, PhoneMetrics.screenInset)
            } else {
                CalendarZoomStack(
                    showsYear: showingYearOverview && policy.showsYearOverview, monthID: monthSummary.id,
                    frames: zoomFrames, cardRadius: PhoneRadius.field, reduceMotion: effectiveReduceMotion,
                    onReturn: scrollToTop, onTurn: { showingYearOverview = $0 },
                    month: { monthBrowseContent }, year: { yearOverviewContent }
                )
            }
        }
        .onScrollGeometryChange(for: CGRect.self) { (geometry: ScrollGeometry) -> CGRect in
            geometry.visibleRect
        } action: { (_: CGRect, rect: CGRect) in
            zoomFrames.visible = rect
        }
        .scrollPosition($scrollPosition)
        .scrollDismissesKeyboard(.interactively)
        .phoneTabBarScrollTracking(for: .moments)
        .background(Paper.canvas.ignoresSafeArea())
        .task(id: rebuildKey) {
            let capturedSections = sections
            let capturedDayMemories = actions.collectionMemories(forChapter: "", dayKeys: []).filter { $0.scope == .day }
            let cal = calendar
            let pol = policy.calendarPolicy
            let built = await Task.detached(priority: .userInitiated) {
                PhoneCalendarBuilder.build(sections: capturedSections, dayMemories: capturedDayMemories, calendar: cal, policy: pol)
            }.value
            guard !Task.isCancelled else { return }
            index = built; cachedDayMemories = capturedDayMemories; hasBuilt = true
            let todayKey = CalendarDayKey(date: .now, calendar: calendar)
            if let current = shownMonth, built.monthSummary(for: current).photoCount > 0 {
                if let sel = selectedDayKey, built.monthSummary(for: current).day(for: sel) != nil { return }
                selectedDayKey = built.monthSummary(for: current).defaultSelectedDayKey(today: todayKey)
            } else {
                let target = built.initialMonth(today: .now, calendar: calendar)
                shownMonth = target
                selectedDayKey = built.monthSummary(for: target).defaultSelectedDayKey(today: todayKey)
            }
        }
    }

    // MARK: - Month View

    private var monthBrowseContent: some View {
        let symbols = PhoneCalendarBuilder.weekdaySymbols(calendar: calendar)
        let slots = PhoneCalendarDayCell.slots(for: monthSummary, calendar: calendar)
        let activeKey = selectedDay?.dayKey
        let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 7)

        return VStack(alignment: .leading, spacing: 14) {
            monthHeaderRow
            monthControlsRow
            LazyVGrid(columns: columns, spacing: 0) {
                ForEach(Array(symbols.enumerated()), id: \.offset) { _, symbol in
                    Text(symbol).font(.caption.weight(.semibold)).foregroundStyle(Paper.muted).frame(maxWidth: .infinity)
                }
            }.accessibilityHidden(true)

            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(slots) { cell in
                    if let dayKey = cell.dayKey {
                        PhoneCalendarDayTile(
                            cell: cell, isSelected: dayKey == activeKey,
                            accessibilityLabel: PhoneCalendarBuilder.dayCellAccessibilityLabel(for: cell, calendar: calendar, locale: locale)
                        ) { selectedDayKey = dayKey }
                    } else {
                        Color.clear.aspectRatio(1, contentMode: .fit)
                    }
                }
            }
            .calendarZoomFrame(.grid, in: zoomFrames)
            .accessibilityElement(children: .contain).accessibilityIdentifier("moments.calendar.month.grid")

            monthLegendRow
            dayQuickLookCard
        }
        .padding(.horizontal, PhoneMetrics.screenInset).padding(.top, 4).padding(.bottom, 48)
        .accessibilityElement(children: .contain).accessibilityIdentifier("moments.calendar.month")
    }

    private var monthHeaderRow: some View {
        let title = Text(PhoneCalendarBuilder.monthTitle(for: activeMonth, calendar: calendar, locale: locale))
            .font(PaperType.title).foregroundStyle(Paper.ink).accessibilityIdentifier("moments.calendar.month.title")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                title.lineLimit(1).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                MomentsBrowseModePicker(selection: $browseMode).frame(maxWidth: 160)
            }
            VStack(alignment: .leading, spacing: 10) { title.lineLimit(2); MomentsBrowseModePicker(selection: $browseMode) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var monthControlsRow: some View {
        let nav = HStack(spacing: 6) {
            iconPill("chevron.left", label: String(localized: "Previous month"), id: "moments.calendar.month.prev") {
                if let next = activeMonth.shifted(byMonths: -1) { jumpToMonth(next) }
            }
            textPill(String(localized: "Today", table: "MainWindow"), id: "moments.calendar.month.today") {
                jumpToMonth(CalendarYearMonth(date: .now, calendar: calendar))
            }
            iconPill("chevron.right", label: String(localized: "Next month"), id: "moments.calendar.month.next") {
                if let next = activeMonth.shifted(byMonths: 1) { jumpToMonth(next) }
            }
        }
        let yearButton = Group {
            if policy.showsYearOverview {
                Button {
                    showingYearOverview = true
                } label: {
                    HStack(spacing: 4) {
                        Text("Through the Year", tableName: "MainWindow").lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                    }
                    .font(.footnote.weight(.semibold)).foregroundStyle(Paper.accent)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Paper.accent.opacity(colorScheme == .dark ? 0.18 : 0.10), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain).accessibilityIdentifier("moments.calendar.year.open")
                .calendarZoomFrame(.toYear, in: zoomFrames)
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { nav; Spacer(minLength: 6); yearButton }
            VStack(alignment: .leading, spacing: 8) { nav; yearButton }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var monthLegendRow: some View {
        let me = legendItem(.me, String(localized: "Written by me", table: "MainWindow"))
        let partner = legendItem(.partner, String(localized: "Written by partner", table: "MainWindow"))
        let both = legendItem(.both, String(localized: "Both wrote", table: "MainWindow"))
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { me; partner; both }
            VStack(alignment: .leading, spacing: 6) { HStack(spacing: 14) { me; partner }; both }
        }
        .frame(maxWidth: .infinity, alignment: .center).padding(.top, 2)
        .accessibilityElement(children: .contain).accessibilityIdentifier("moments.calendar.month.legend")
    }

    private func legendItem(_ writers: PhoneWriters, _ label: String) -> some View {
        HStack(spacing: 5) {
            PhoneCalendarDotBadge(writers: writers, size: 8, ringed: false)
            Text(label).font(.caption).foregroundStyle(Paper.muted).lineLimit(1).fixedSize(horizontal: true, vertical: false)
        }
    }

    // MARK: - Day Quick Look Card

    private var dayQuickLookCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let day = selectedDay {
                let entries = PhoneCalendarBuilder.dayMemoryEntries(
                    for: day, shelf: shelf, dayMemories: cachedDayMemories, myName: myName, partnerName: partnerName, limit: policy.maxCardMemories
                )
                let heading = PhoneCalendarBuilder.dayHeading(for: day.dayKey, calendar: calendar, locale: locale)
                let titleLine = day.primaryPlaceName.map { "\(heading) · \($0)" } ?? heading
                let countText = String(localized: "\(day.photoCount) photos")

                Button {
                    if let firstID = day.photoIDs.first { openDayPhoto(firstID, dayPhotoIDs: day.photoIDs) }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(titleLine).font(PaperType.heading).foregroundStyle(Paper.ink)
                            .multilineTextAlignment(.leading).accessibilityIdentifier("moments.calendar.dayCard.date")
                        Spacer(minLength: 6)
                        HStack(spacing: 4) {
                            Text(countText).monospacedDigit()
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                        }
                        .font(.footnote.weight(.semibold)).foregroundStyle(Paper.accent).fixedSize(horizontal: true, vertical: false)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("moments.calendar.dayCard.open")

                let previews = Array(day.photoIDs.prefix(policy.maxCardPreviewPhotos))
                if !previews.isEmpty {
                    let cols = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)
                    LazyVGrid(columns: cols, spacing: 6) {
                        ForEach(Array(previews.enumerated()), id: \.element) { index, photoID in
                            Button { openDayPhoto(photoID, dayPhotoIDs: day.photoIDs) } label: {
                                PhoneCalendarThumbnail(photoID: photoID, targetLongEdge: 140)
                                    .aspectRatio(1, contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(String(localized: "Photo \(index + 1) of \(day.photoCount)"))
                            .accessibilityIdentifier("moments.calendar.dayCard.photo.\(photoID)")
                        }
                    }
                }

                if entries.isEmpty {
                    Text("No memories written for this day yet.", tableName: "MainWindow")
                        .font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(entries) { entry in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    Circle().fill(entry.isOwn ? Paper.accent : Paper.partner).frame(width: 6, height: 6).accessibilityHidden(true)
                                    Text(entry.authorName).font(.caption.weight(.semibold)).foregroundStyle(entry.isOwn ? Paper.accent : Paper.partner)
                                }
                                if entry.isMasked {
                                    HStack(alignment: .top, spacing: 5) {
                                        Image(systemName: "envelope")
                                            .font(.caption)
                                            .foregroundStyle(Paper.partner)
                                            .inlineIcon()
                                            .accessibilityHidden(true)
                                        Text(entry.text)
                                            .font(.caption)
                                            .foregroundStyle(Paper.muted)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .accessibilityElement(children: .combine)
                                    .accessibilityIdentifier("moments.calendar.dayCard.memory.masked")
                                } else {
                                    Text(entry.text).font(PaperType.comment).foregroundStyle(Paper.ink).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
            } else {
                Text(monthSummary.photoCount == 0
                     ? String(localized: "No photos in this month.", table: "MainWindow")
                     : String(localized: "Tap any day to browse its photos and memories.", table: "MainWindow"))
                    .font(.footnote).foregroundStyle(Paper.muted).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .phoneCard().accessibilityElement(children: .contain).accessibilityIdentifier("moments.calendar.dayCard")
    }

    // MARK: - Through the Year (四季时光)

    private var yearOverviewContent: some View {
        let yearSummary = index.yearSummary(year: activeMonth.year)
        let years = PhoneCalendarBuilder.availableYears(from: index, activeYear: activeMonth.year)
        let backLabel = PhoneCalendarBuilder.monthName(for: activeMonth, abbreviated: true, calendar: calendar, locale: locale)
        let fullBackLabel = PhoneCalendarBuilder.monthName(for: activeMonth, abbreviated: false, calendar: calendar, locale: locale)
        let cardColumns = Array(repeating: GridItem(.flexible(), spacing: 10), count: dynamicTypeSize.isAccessibilitySize ? 2 : 3)
        let yearCountLine = "\(String(localized: "\(yearSummary.photoCount) photos")) · \(String(localized: "\(yearSummary.writtenMemoryCount) memories"))"
        let yearTitle = Text("Through the Year", tableName: "MainWindow").font(PaperType.title).foregroundStyle(Paper.ink)
            .accessibilityIdentifier("moments.calendar.year.title")

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Button {
                    showingYearOverview = false
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.caption.weight(.semibold)).accessibilityHidden(true)
                        Text(backLabel).font(.subheadline.weight(.medium)).lineLimit(1)
                    }
                    .foregroundStyle(Paper.ink).padding(.horizontal, 12).padding(.vertical, 8).modifier(CalendarPillSurface(isDark: colorScheme == .dark))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Back to \(fullBackLabel)", table: "MainWindow"))
                .accessibilityIdentifier("moments.calendar.year.back")
                .calendarZoomFrame(.toMonth, in: zoomFrames)

                Spacer(minLength: 8)

                Menu {
                    ForEach(years, id: \.self) { year in
                        Button(String(year)) {
                            if let next = CalendarYearMonth(year: year, month: activeMonth.month) { jumpToMonth(next) }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(String(activeMonth.year)).font(.subheadline.weight(.semibold)).monospacedDigit()
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                    }
                    .foregroundStyle(Paper.ink).padding(.horizontal, 12).padding(.vertical, 8).modifier(CalendarPillSurface(isDark: colorScheme == .dark))
                }
                .accessibilityLabel(String(localized: "Year")).accessibilityIdentifier("moments.calendar.year.picker")
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    yearTitle.lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 6)
                    Text(yearCountLine).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 4) {
                    yearTitle
                    Text(yearCountLine).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted)
                }
            }

            LazyVGrid(columns: cardColumns, spacing: 10) {
                ForEach(yearSummary.months) { yearMonthCard(for: $0) }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("No streaks, no pressure; the gentle tones quietly trace the rhythm of the year you captured and wrote together.", tableName: "MainWindow")
                    .font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Spacer(minLength: 0)
                    Text("Light", tableName: "MainWindow").font(.caption2).foregroundStyle(Paper.muted)
                    ForEach(SeasonToneLevel.allCases, id: \.rawValue) { tone in
                        RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous)
                            .fill(PhoneCalendarBuilder.seasonToneColor(for: tone)).frame(width: 10, height: 10)
                    }
                    Text("Rich", tableName: "MainWindow").font(.caption2).foregroundStyle(Paper.muted)
                }
                .accessibilityHidden(true)
            }
            .phoneCard()
        }
        .padding(.horizontal, PhoneMetrics.screenInset).padding(.top, 4).padding(.bottom, 48)
        .accessibilityElement(children: .contain).accessibilityIdentifier("moments.calendar.year")
    }

    private func yearMonthCard(for month: CalendarMonthSummary) -> some View {
        let isCurrent = month.yearMonth == activeMonth
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        let night = colorScheme == .dark
        let shortName = PhoneCalendarBuilder.monthName(for: month.yearMonth, abbreviated: true, calendar: calendar, locale: locale)
        let fullName = PhoneCalendarBuilder.monthName(for: month.yearMonth, abbreviated: false, calendar: calendar, locale: locale)
        let countText = String(localized: "\(month.photoCount) photos")

        return Button {
            guard !zoomFrames.isMoving else { return }
            jumpToMonth(month.yearMonth)
            showingYearOverview = false
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(shortName).font(.caption.weight(.semibold)).foregroundStyle(Paper.ink).lineLimit(1)
                    Spacer(minLength: 2)
                    Text(countText).font(.caption2.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1).minimumScaleFactor(0.75)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 7), spacing: 3) {
                    ForEach(Array(month.dayTones().enumerated()), id: \.offset) { _, tone in
                        RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous)
                            .fill(PhoneCalendarBuilder.seasonToneColor(for: tone)).aspectRatio(1, contentMode: .fit)
                    }
                }
                .calendarZoomFrame(.tones(month.id), in: zoomFrames, active: isCurrent)
                .accessibilityHidden(true)
            }
            .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Paper.raised, in: shape)
            .calendarZoomFrame(.card(month.id), in: zoomFrames, active: isCurrent)
            .overlay(shape.strokeBorder(isCurrent ? Paper.accent : Paper.ink.opacity(night ? 0.05 : 0), lineWidth: isCurrent ? 1.5 : 0.5))
            .shadow(color: Paper.shadow.opacity(night ? 0.22 : 0.05), radius: night ? 6 : 4, y: night ? 4 : 2)
            .contentShape(shape)
        }
        .buttonStyle(ChapterCardButtonStyle())
        .accessibilityLabel("\(fullName), \(countText)").accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityIdentifier("moments.calendar.year.month.\(month.yearMonth.month)")
    }

    // MARK: - Helpers

    private func iconPill(_ icon: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.caption.weight(.semibold)).foregroundStyle(Paper.ink)
                .frame(width: 34, height: 34).modifier(CalendarPillSurface(isDark: colorScheme == .dark))
        }
        .buttonStyle(.plain).accessibilityLabel(label).accessibilityIdentifier(id)
    }

    private func textPill(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.footnote.weight(.medium)).foregroundStyle(Paper.ink).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 12).padding(.vertical, 8).modifier(CalendarPillSurface(isDark: colorScheme == .dark))
        }
        .buttonStyle(.plain).accessibilityIdentifier(id)
    }

    private func jumpToMonth(_ target: CalendarYearMonth) {
        shownMonth = target
        selectedDayKey = index.monthSummary(for: target).defaultSelectedDayKey(today: CalendarDayKey(date: .now, calendar: calendar))
    }

    /// Both pages share one scroll view, so a month opened from further down
    /// the year comes back up to its title while it grows.
    private func scrollToTop() {
        withAnimation(Motion.animation(Motion.move, reduceMotion: effectiveReduceMotion)) { scrollPosition.scrollTo(edge: .top) }
    }

    private func openDayPhoto(_ photoID: String, dayPhotoIDs: [String]) {
        guard let router else { return }
        MomentsGridProjection.recordDisplayedPhotoIDs(dayPhotoIDs, shelfRevision: shelf.revision)
        MomentsGridProjection.openPhoto(photoID, on: router)
    }
}

private struct CalendarPillSurface: ViewModifier {
    let isDark: Bool
    func body(content: Content) -> some View {
        content
            .background(Paper.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(Paper.ink.opacity(isDark ? 0.08 : 0.06), lineWidth: 0.5))
            .contentShape(Capsule())
    }
}

private struct PhoneCalendarDayTile: View {
    let cell: PhoneCalendarDayCell
    let isSelected: Bool
    let accessibilityLabel: String
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous)
        Button(action: action) {
            ZStack {
                if cell.hasPhotos, let coverID = cell.coverPhotoID {
                    PhoneCalendarThumbnail(photoID: coverID, targetLongEdge: 120).clipShape(shape)
                } else {
                    shape.fill(Paper.well)
                }
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        if let num = cell.dayNumber {
                            Text(String(num)).font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(cell.hasPhotos ? Color.white : Paper.muted)
                                .padding(.horizontal, cell.hasPhotos ? 4 : 0).padding(.vertical, cell.hasPhotos ? 1 : 0)
                                .background { if cell.hasPhotos { Capsule().fill(Paper.shadow.opacity(colorScheme == .dark ? 0.62 : 0.45)) } }
                        }
                    }
                    Spacer(minLength: 0)
                    if cell.hasPhotos, let writers = cell.writers {
                        HStack(spacing: 0) { PhoneCalendarDotBadge(writers: writers, size: 8, ringed: true); Spacer(minLength: 0) }
                    }
                }
                .padding(4)
            }
            .aspectRatio(1, contentMode: .fit)
            .overlay { if isSelected { shape.strokeBorder(Paper.accent, lineWidth: 2.5) } }
            .shadow(color: Paper.shadow.opacity(isSelected ? (colorScheme == .dark ? 0.36 : 0.16) : 0), radius: isSelected ? 6 : 0, y: isSelected ? 2 : 0)
            .contentShape(shape)
        }
        .buttonStyle(.plain).disabled(!cell.hasPhotos)
        .accessibilityLabel(accessibilityLabel).accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("moments.calendar.day.\(cell.id)")
    }
}

private struct PhoneCalendarDotBadge: View {
    let writers: PhoneWriters; let size: CGFloat; let ringed: Bool

    var body: some View {
        Group {
            switch writers {
            case .me: Circle().fill(Paper.accent)
            case .partner: Circle().fill(Paper.partner)
            case .both: HStack(spacing: 0) { Paper.accent; Paper.partner }.clipShape(Circle())
            }
        }
        .frame(width: size, height: size)
        .overlay { if ringed { Circle().strokeBorder(Paper.printPaper, lineWidth: 1.5) } }
        .shadow(color: Paper.shadow.opacity(ringed ? 0.28 : 0), radius: 2, y: 1)
        .accessibilityHidden(true)
    }
}

/// Flicker-free thumbnail loader for calendar day tiles and day-card previews,
/// holding any cached resolution via `ThumbnailSlot` until the crisp copy arrives.
private struct PhoneCalendarThumbnail: View {
    let photoID: String
    let targetLongEdge: CGFloat
    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var slot = ThumbnailSlot<ThumbnailImage>()

    var body: some View {
        let targetSize = CGSize(width: targetLongEdge, height: targetLongEdge)
        let picture: ThumbnailImage? = slot.shown(
            for: photoID,
            exact: thumbnails.cachedImage(for: photoID, size: targetSize, scale: displayScale),
            best: thumbnails.bestCachedImage(for: photoID)
        )
        let loadKey = "\(photoID)|\(thumbnails.edition(of: photoID))|\(Int(displayScale))"
        ZStack {
            Paper.well
            if let picture { PhoneFocusedFill(image: picture, focus: shelf?.photoFocus(for: photoID)).transition(.opacity) }
        }
        .clipped()
        .task(id: loadKey) {
            let id = photoID
            slot.begin(id)
            if let immediate = thumbnails.cachedImage(for: id, size: targetSize, scale: displayScale) {
                slot.finish(id, loaded: immediate); return
            }
            guard let fetched = await thumbnails.image(for: id, size: targetSize, scale: displayScale), !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) { slot.finish(id, loaded: fetched) }
        }
    }
}
