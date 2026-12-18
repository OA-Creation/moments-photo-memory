import Foundation
import MomentsCore
import SwiftUI

/// Per-window browse mode for the Mac Moments page (`@SceneStorage`).
enum MomentsBrowseMode: String, CaseIterable, Identifiable, Sendable {
    case grid
    case calendar

    static let sceneStorageKey = "moments.library.browseMode"
    var id: String { rawValue }

    /// Scoped person/place views hide the mode switcher, so they render as Grid without overwriting `@SceneStorage`.
    func effectiveMode(hasLibraryScope: Bool) -> MomentsBrowseMode { hasLibraryScope ? .grid : self }
    var showsZoomControl: Bool { self == .grid }
}

/// Stable rebuild identity for `CalendarBrowseView`, keyed on `gridGeneration` and calendar environment.
enum CalendarRebuildIdentity {
    static func key(gridGeneration: Int, memoriesKey: Int, libraryRowsRevision: Int, placeRevision: Int) -> Int {
        var hasher = Hasher()
        hasher.combine(gridGeneration)
        hasher.combine(memoriesKey)
        hasher.combine(libraryRowsRevision)
        hasher.combine(placeRevision)
        return hasher.finalize()
    }

    static func taskKey(baseKey: Int, calendar: Calendar) -> Int {
        var hasher = Hasher()
        hasher.combine(baseKey)
        hasher.combine(calendar.identifier)
        hasher.combine(calendar.timeZone.identifier)
        hasher.combine(calendar.timeZone.secondsFromGMT())
        hasher.combine(calendar.firstWeekday)
        return hasher.finalize()
    }
}

/// Centralized policy for the Mac calendar & four-season view (P-FilterCal Q3 A + Q4 A, #41).
struct MacCalendarPolicy: Equatable, Sendable {
    var calendarPolicy: CalendarMemoryPolicy = .recommended
    var showsYearOverview: Bool = true
    var drawerWidth: CGFloat = 244
    var maxDrawerPreviewPhotos: Int = 4
    var maxDrawerMemories: Int = 6

    static let recommended = MacCalendarPolicy()
}

/// Dot indicator shown in the lower-left of a calendar day cell.
enum CalendarDayDotStyle: String, Equatable, Hashable, Sendable {
    case none, me, partner, both
}

/// Tracks which person contributed visible photos on a calendar day.
struct CalendarContributorFlags: Equatable, Hashable, Sendable {
    var hasOwnPhoto: Bool = false
    var hasPartnerPhoto: Bool = false
    var hasBothPhotos: Bool { hasOwnPhoto && hasPartnerPhoto }
}

/// Pure cell model for one slot of the 7-column month grid (leading blank or day).
struct CalendarDayCellModel: Identifiable, Equatable, Sendable {
    let id: String
    let dayKey: CalendarDayKey?
    let dayNumber: Int?
    let coverPhotoID: String?
    let photoCount: Int
    let dotStyle: CalendarDayDotStyle
    let primaryPlaceName: String?
    let seasonTone: SeasonToneLevel
    var hasPhotos: Bool { photoCount > 0 }

    /// Shows the split two-color dot when both people wrote memories OR both
    /// contributed photos on that day; otherwise reflects who wrote a memory.
    static func resolveDot(writer: CalendarDayWriter, hasOwnPhoto: Bool, hasPartnerPhoto: Bool) -> CalendarDayDotStyle {
        if writer == .both || (hasOwnPhoto && hasPartnerPhoto) { return .both }
        switch writer {
        case .me: return .me
        case .partner: return .partner
        case .both: return .both
        case .none: return .none
        }
    }

    static func slots(
        for month: CalendarMonthSummary,
        contributorsByDay: [CalendarDayKey: CalendarContributorFlags] = [:],
        calendar: Calendar = .current
    ) -> [CalendarDayCellModel] {
        month.gridSlots(calendar: calendar).map { slot in
            let summary = slot.summary
            let flags = slot.dayKey.flatMap { contributorsByDay[$0] } ?? CalendarContributorFlags()
            return CalendarDayCellModel(
                id: slot.id, dayKey: slot.dayKey, dayNumber: slot.dayNumber,
                coverPhotoID: summary?.coverPhotoID, photoCount: summary?.photoCount ?? 0,
                dotStyle: resolveDot(writer: summary?.writer ?? .none, hasOwnPhoto: flags.hasOwnPhoto, hasPartnerPhoto: flags.hasPartnerPhoto),
                primaryPlaceName: summary?.primaryPlaceName, seasonTone: summary?.seasonTone ?? .empty
            )
        }
    }
}

struct CalendarDayMemoryEntry: Identifiable, Equatable, Sendable {
    let id: String
    let isOwn: Bool
    let authorName: String
    let text: String
}

struct CalendarBrowseSnapshot: Equatable, Sendable {
    let index: CalendarMemoryIndex
    let contributorsByDay: [CalendarDayKey: CalendarContributorFlags]
    static let empty = CalendarBrowseSnapshot(index: CalendarMemorySummary.aggregate(photos: [], dayMemories: []), contributorsByDay: [:])
}

struct CalendarAggregationInput: Sendable {
    let photos: [CalendarPhotoItem]
    let dayMemories: [CalendarDayMemoryItem]
    let ownPhotoByID: [String: Bool]
}

/// Aggregates visible photos off `@MainActor` using `MomentsCore.CalendarMemorySummary`.
enum CalendarBrowseBuilder {
    static func build(
        input: CalendarAggregationInput,
        calendar: Calendar = .current,
        policy: CalendarMemoryPolicy = .recommended
    ) -> CalendarBrowseSnapshot {
        let gregorian = formattingCalendar(from: calendar)
        var activeDayKeys: Set<String> = []
        activeDayKeys.reserveCapacity(input.photos.count)
        for photo in input.photos {
            if !photo.dateWasCorrected, let raw = photo.localDayKey, let parsed = CalendarDayKey(parsing: raw) {
                activeDayKeys.insert(parsed.keyString)
            } else if let date = photo.captureDate, let parsed = CalendarDayKey(date: date, calendar: gregorian) {
                activeDayKeys.insert(parsed.keyString)
            }
        }
        let scopedDayMemories = input.dayMemories.filter { memory in
            guard let parsed = CalendarDayKey(parsing: memory.dayKey) else { return false }
            return activeDayKeys.contains(parsed.keyString)
        }
        let index = CalendarMemorySummary.aggregate(photos: input.photos, dayMemories: scopedDayMemories, calendar: calendar, policy: policy)
        var contributors: [CalendarDayKey: CalendarContributorFlags] = [:]
        contributors.reserveCapacity(index.daysByKey.count)
        for (dayKey, summary) in index.daysByKey {
            var flags = CalendarContributorFlags()
            for photoID in summary.photoIDs {
                if input.ownPhotoByID[photoID] ?? true { flags.hasOwnPhoto = true } else { flags.hasPartnerPhoto = true }
                if flags.hasBothPhotos { break }
            }
            if flags.hasOwnPhoto || flags.hasPartnerPhoto { contributors[dayKey] = flags }
        }
        return CalendarBrowseSnapshot(index: index, contributorsByDay: contributors)
    }

    @MainActor
    static func extractInput(
        visibleItemIDs: [String],
        store: LibraryStore,
        memories: [Memory],
        dayMemories: [CollectionMemory]
    ) -> CalendarAggregationInput {
        var ownMemIDs: Set<String> = []
        var partnerMemIDs: Set<String> = []
        var memCounts: [String: Int] = [:]
        for m in memories where !m.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let mediaID = m.mediaID else { continue }
            memCounts[mediaID, default: 0] += 1
            if m.isOwn { ownMemIDs.insert(mediaID) } else { partnerMemIDs.insert(mediaID) }
        }

        let replica = store.photoReplica
        let useRecords = replica.answersRecords && !store.hasUnsavedEdits
        let placeNamesByID: [String: String] = useRecords
            ? Dictionary(store.places.map { ($0.id, PlaceDisplayName.ownName(of: $0) ?? $0.name) }, uniquingKeysWith: { first, _ in first })
            : [:]

        var photos: [CalendarPhotoItem] = []
        photos.reserveCapacity(visibleItemIDs.count)
        var ownPhotoByID: [String: Bool] = [:]
        ownPhotoByID.reserveCapacity(visibleItemIDs.count)

        for photoID in visibleItemIDs {
            guard let item = store.liveItem(id: photoID) else { continue }
            let record = useRecords ? replica.record(at: item.persistentModelID) : nil
            let ownerID = record != nil ? record?.ownerAccountID : item.ownerAccountID
            let place = record.map { $0.placeOverrideName ?? $0.placeID.flatMap { placeNamesByID[$0] } }
                ?? (item.effectivePlaceName ?? item.displayPlaceName)
            ownPhotoByID[photoID] = AuthorNames.isLocal(ownerID)
            photos.append(CalendarPhotoItem(
                id: photoID,
                localDayKey: record != nil ? record?.localDayKey : PhotoNoteDay.key(for: item),
                dateWasCorrected: record?.dateWasCorrected ?? (item.userCorrectedCaptureDateUTC != nil),
                captureDate: record != nil ? record?.effectiveCaptureDate : item.effectiveCaptureDate,
                isFavorite: record?.isFavorite ?? item.isFavorite,
                hasOwnMemory: ownMemIDs.contains(photoID),
                hasPartnerMemory: partnerMemIDs.contains(photoID),
                writtenMemoryCount: memCounts[photoID] ?? 0,
                placeName: place
            ))
        }

        let dayItems = dayMemories.compactMap { cm -> CalendarDayMemoryItem? in
            guard cm.scope == .day, !cm.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return CalendarDayMemoryItem(dayKey: cm.scopeKey, isOwn: AuthorNames.isLocal(cm.authorAccountID), count: 1)
        }
        return CalendarAggregationInput(photos: photos, dayMemories: dayItems, ownPhotoByID: ownPhotoByID)
    }

    @MainActor
    static func dayMemoryEntries(
        for day: CalendarDaySummary,
        memories: [Memory],
        dayMemories: [CollectionMemory],
        limit: Int = MacCalendarPolicy.recommended.maxDrawerMemories,
        ritualsEnabled: Bool = MacCoupleRitualPolicy.isEnabled
    ) -> [CalendarDayMemoryEntry] {
        guard day.photoCount > 0 else { return [] }
        let photoIDSet = Set(day.photoIDs)
        var entries: [CalendarDayMemoryEntry] = dayMemories.compactMap { cm in
            guard cm.scope == .day, cm.scopeKey == day.dayKey.keyString else { return nil }
            let text = cm.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let isOwn = AuthorNames.isLocal(cm.authorAccountID)
            return CalendarDayMemoryEntry(id: "day-\(cm.id)", isOwn: isOwn, authorName: AuthorNames.label(isOwn: isOwn), text: text)
        }
        var ownByMediaID: [String: Memory] = [:]
        if ritualsEnabled {
            for memory in memories where memory.isOwn {
                guard let mediaID = memory.mediaID, photoIDSet.contains(mediaID) else { continue }
                guard !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                if let existing = ownByMediaID[mediaID], existing.updatedAt.isOnOrAfter(memory.updatedAt) { continue }
                ownByMediaID[mediaID] = memory
            }
        }
        for memory in memories {
            guard let mediaID = memory.mediaID, photoIDSet.contains(mediaID) else { continue }
            let text = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let shownText = MacCoupleRitualPolicy.shouldMaskPartner(
                memory,
                own: ownByMediaID[mediaID],
                surface: .gridPreview,
                enabled: ritualsEnabled
            )
                ? MacCoupleRitualPolicy.blindBoxMaskText(for: .blindBoxWaitingForViewer)
                : text
            entries.append(CalendarDayMemoryEntry(id: "mem-\(memory.id)", isOwn: memory.isOwn, authorName: AuthorNames.label(isOwn: memory.isOwn), text: shownText))
            if entries.count >= limit { break }
        }
        return Array(entries.prefix(limit))
    }

    static func weekdaySymbols(calendar: Calendar = .current) -> [String] {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let first = max(0, min(calendar.firstWeekday - 1, symbols.count - 1))
        return Array(symbols[first...] + symbols[..<first])
    }

    private static func formattingCalendar(from calendar: Calendar) -> Calendar {
        if calendar.identifier == .gregorian { return calendar }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        gregorian.firstWeekday = calendar.firstWeekday
        gregorian.locale = calendar.locale
        return gregorian
    }

    private static func formatStyle(_ base: Date.FormatStyle, calendar: Calendar, locale: Locale?) -> Date.FormatStyle {
        let gregorian = formattingCalendar(from: calendar)
        var style = base
        style.calendar = gregorian
        style.timeZone = gregorian.timeZone
        if let resolvedLocale = locale ?? calendar.locale { style.locale = resolvedLocale }
        return style
    }

    static func monthTitle(for ym: CalendarYearMonth, calendar: Calendar = .current, locale: Locale? = nil) -> String {
        ym.firstDay.startOfDay(in: calendar)?.formatted(formatStyle(.dateTime.year().month(.wide), calendar: calendar, locale: locale)) ?? ym.keyString
    }

    static func shortMonthTitle(for ym: CalendarYearMonth, calendar: Calendar = .current, locale: Locale? = nil) -> String {
        ym.firstDay.startOfDay(in: calendar)?.formatted(formatStyle(.dateTime.month(.wide), calendar: calendar, locale: locale)) ?? "\(ym.month)"
    }

    static func dayHeading(for key: CalendarDayKey, calendar: Calendar = .current, locale: Locale? = nil) -> String {
        key.startOfDay(in: calendar)?.formatted(formatStyle(.dateTime.month(.abbreviated).day(), calendar: calendar, locale: locale)) ?? key.keyString
    }

    static func dayCellAccessibilityLabel(
        for cell: CalendarDayCellModel,
        calendar: Calendar = .current,
        locale: Locale? = nil,
        bundle: Bundle = .main
    ) -> String {
        guard let dayKey = cell.dayKey else { return "" }
        let heading = dayHeading(for: dayKey, calendar: calendar, locale: locale)
        guard cell.hasPhotos else { return heading }
        let resolvedLocale = locale ?? calendar.locale ?? .autoupdatingCurrent
        var parts = [heading, String(localized: "\(cell.photoCount) photos", bundle: bundle, locale: resolvedLocale)]
        if let place = cell.primaryPlaceName, !place.isEmpty { parts.append(place) }
        switch cell.dotStyle {
        case .me: parts.append(String(localized: "Written by me", table: "MainWindow", bundle: bundle, locale: resolvedLocale))
        case .partner: parts.append(String(localized: "Written by partner", table: "MainWindow", bundle: bundle, locale: resolvedLocale))
        case .both: parts.append(String(localized: "Both wrote", table: "MainWindow", bundle: bundle, locale: resolvedLocale))
        case .none: break
        }
        return parts.joined(separator: ", ")
    }

    static func seasonToneColor(for level: SeasonToneLevel) -> Color {
        switch level {
        case .empty: return Paper.well
        case .whisper: return Paper.accent.opacity(0.22)
        case .soft: return Paper.accent.opacity(0.44)
        case .warm: return Paper.accent.opacity(0.70)
        case .rich: return Paper.accent
        }
    }
}
