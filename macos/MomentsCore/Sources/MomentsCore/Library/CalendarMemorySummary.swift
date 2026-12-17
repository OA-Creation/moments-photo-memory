import Foundation

/// How the four-season ("Through the Year") colour scale weights photos and written memories (P-FilterCal Q4).
public enum SeasonColoringMode: String, Equatable, Hashable, Sendable {
    /// Recommended (Q4 A): photo count plus a gentle warmth step for written memories.
    case photosAndMemories
    /// Alternative (Q4 B): photo count only; (Q4 C): written memory count only.
    case photosOnly, memoriesOnly
}

/// Five gentle visual steps for the four-season year overview (no numbers, no streaks).
public enum SeasonToneLevel: Int, CaseIterable, Comparable, Equatable, Hashable, Sendable {
    case empty = 0, whisper = 1, soft = 2, warm = 3, rich = 4
    public static func < (lhs: SeasonToneLevel, rhs: SeasonToneLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Centralized policy for calendar aggregation and the four-season colour scale.
public struct CalendarMemoryPolicy: Equatable, Hashable, Sendable {
    public let coloringMode: SeasonColoringMode
    public let level2PhotoThreshold, level3PhotoThreshold, level4PhotoThreshold, writtenMemoryToneBoost: Int
    /// Four-season tiles never show raw numbers; Moments never tracks streaks.
    public let showsNumbersOnSeasonTiles, tracksStreaks: Bool

    public init(
        coloringMode: SeasonColoringMode = .photosAndMemories,
        level2PhotoThreshold: Int = 3, level3PhotoThreshold: Int = 8, level4PhotoThreshold: Int = 15,
        writtenMemoryToneBoost: Int = 1, showsNumbersOnSeasonTiles: Bool = false, tracksStreaks: Bool = false
    ) {
        self.coloringMode = coloringMode
        let t2 = max(2, level2PhotoThreshold), t3 = max(t2 + 1, level3PhotoThreshold)
        self.level2PhotoThreshold = t2; self.level3PhotoThreshold = t3
        self.level4PhotoThreshold = max(t3 + 1, level4PhotoThreshold)
        self.writtenMemoryToneBoost = max(0, writtenMemoryToneBoost)
        self.showsNumbersOnSeasonTiles = showsNumbersOnSeasonTiles
        self.tracksStreaks = tracksStreaks
    }

    public static let recommended = CalendarMemoryPolicy()

    /// Computes the gentle four-season colour tone for one calendar day.
    public func toneLevel(photoCount: Int, writtenMemoryCount: Int) -> SeasonToneLevel {
        let photos = max(0, photoCount), memories = max(0, writtenMemoryCount)
        switch coloringMode {
        case .photosAndMemories:
            if photos == 0 { return memories == 0 ? .empty : (memories >= 2 ? .soft : .whisper) }
            let base = photoBaseLevel(photos)
            return SeasonToneLevel(rawValue: memories > 0 ? min(4, base + writtenMemoryToneBoost) : base) ?? .rich
        case .photosOnly:
            return SeasonToneLevel(rawValue: photoBaseLevel(photos)) ?? .rich
        case .memoriesOnly:
            return memories == 0 ? .empty : (memories == 1 ? .whisper : (memories == 2 ? .soft : (memories <= 4 ? .warm : .rich)))
        }
    }

    private func photoBaseLevel(_ photos: Int) -> Int {
        photos <= 0 ? 0 : (photos < level2PhotoThreshold ? 1 : (photos < level3PhotoThreshold ? 2 : (photos < level4PhotoThreshold ? 3 : 4)))
    }
}

/// Who wrote a memory on a calendar day: none, me, partner, or both.
public enum CalendarDayWriter: String, Equatable, Hashable, Sendable {
    case none, me, partner, both

    public static func resolve(hasOwnMemory: Bool, hasPartnerMemory: Bool) -> CalendarDayWriter {
        switch (hasOwnMemory, hasPartnerMemory) {
        case (true, true): .both; case (true, false): .me
        case (false, true): .partner; case (false, false): .none
        }
    }
}

/// A calendar month `(year, month)` independent of time zone or DST.
public struct CalendarYearMonth: Identifiable, Equatable, Hashable, Comparable, Sendable {
    public let year, month: Int

    public var id: String { keyString }
    public var keyString: String { "\(Self.pad4(year))-\(Self.pad2(month))" }
    public var daysInMonth: Int { Self.gregorianDaysInMonth(year: year, month: month) }
    public var firstDay: CalendarDayKey { CalendarDayKey(uncheckedYear: year, month: month, day: 1) }
    public var lastDay: CalendarDayKey { CalendarDayKey(uncheckedYear: year, month: month, day: daysInMonth) }

    fileprivate init(uncheckedYear year: Int, month: Int) { self.year = year; self.month = month }

    public init?(year: Int, month: Int) {
        guard (1...9999).contains(year), (1...12).contains(month) else { return nil }
        self.year = year; self.month = month
    }

    public init(date: Date, calendar: Calendar = .current) {
        let gregorian = calendar.momentsGregorian()
        let parts = gregorian.dateComponents([.year, .month], from: date)
        self.year = min(9999, max(1, parts.year ?? 1970))
        self.month = min(12, max(1, parts.month ?? 1))
    }

    public func shifted(byMonths delta: Int) -> CalendarYearMonth? {
        let total = (year - 1) * 12 + (month - 1) + delta
        return total >= 0 ? CalendarYearMonth(year: total / 12 + 1, month: total % 12 + 1) : nil
    }

    public func dateRange(in calendar: Calendar = .current) -> DateQuickRange? {
        let gregorian = calendar.momentsGregorian()
        guard let start = firstDay.startOfDay(in: gregorian),
              let end = lastDay.startOfDay(in: gregorian) else {
            return nil
        }
        return DateQuickRange(from: start, to: end)
    }

    public static func < (lhs: CalendarYearMonth, rhs: CalendarYearMonth) -> Bool {
        lhs.year != rhs.year ? lhs.year < rhs.year : lhs.month < rhs.month
    }

    static func gregorianDaysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return ((year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)) ? 29 : 28
        default: return 30
        }
    }

    static func pad2(_ v: Int) -> String { v < 10 ? "0\(v)" : "\(v)" }
    static func pad4(_ v: Int) -> String { v < 10 ? "000\(v)" : v < 100 ? "00\(v)" : v < 1000 ? "0\(v)" : "\(v)" }
}

/// A validated Gregorian calendar day (`YYYY-MM-DD`) matching `PhotoNoteDay`.
public struct CalendarDayKey: Identifiable, Equatable, Hashable, Comparable, Sendable {
    public let year, month, day: Int

    public var id: String { keyString }
    public var keyString: String { "\(CalendarYearMonth.pad4(year))-\(CalendarYearMonth.pad2(month))-\(CalendarYearMonth.pad2(day))" }
    public var yearMonth: CalendarYearMonth { CalendarYearMonth(uncheckedYear: year, month: month) }

    fileprivate init(uncheckedYear year: Int, month: Int, day: Int) { self.year = year; self.month = month; self.day = day }

    public init?(year: Int, month: Int, day: Int) {
        guard (1...9999).contains(year), (1...12).contains(month),
              (1...CalendarYearMonth.gregorianDaysInMonth(year: year, month: month)).contains(day) else { return nil }
        self.year = year; self.month = month; self.day = day
    }

    public init?(parsing raw: String) {
        let b = Array(raw.utf8)
        guard b.count == 10, b[4] == 45, b[7] == 45,
              let y = Self.digits(b, 0..<4), let m = Self.digits(b, 5..<7), let d = Self.digits(b, 8..<10) else { return nil }
        self.init(year: y, month: m, day: d)
    }

    public init?(date: Date, calendar: Calendar = .current) {
        let gregorian = calendar.momentsGregorian()
        let parts = gregorian.dateComponents([.year, .month, .day], from: date)
        guard let y = parts.year, let m = parts.month, let d = parts.day else { return nil }
        self.init(year: y, month: m, day: d)
    }

    public func startOfDay(in calendar: Calendar = .current) -> Date? {
        let gregorian = calendar.momentsGregorian()
        return gregorian
            .date(from: DateComponents(year: year, month: month, day: day))
            .map(gregorian.startOfDay(for:))
    }

    public static func < (lhs: CalendarDayKey, rhs: CalendarDayKey) -> Bool {
        lhs.year != rhs.year ? lhs.year < rhs.year : (lhs.month != rhs.month ? lhs.month < rhs.month : lhs.day < rhs.day)
    }

    private static func digits(_ bytes: [UInt8], _ range: Range<Int>) -> Int? {
        var value = 0
        for index in range {
            guard bytes[index] >= 48, bytes[index] <= 57 else { return nil }
            value = value * 10 + Int(bytes[index] - 48)
        }
        return value
    }
}

/// Pure-value projection of one photo fed into calendar aggregation.
public struct CalendarPhotoItem: Equatable, Hashable, Sendable {
    public let id: String
    /// Capture-local day (`YYYY-MM-DD`). Ignored when `dateWasCorrected` is `true`,
    /// matching `PhotoNoteDay`.
    public let localDayKey: String?
    /// `true` when the user corrected the capture date (`userCorrectedCaptureDateUTC != nil`),
    /// so `captureDate` takes precedence over any stale `localDayKey`.
    public let dateWasCorrected: Bool
    public let captureDate: Date?
    public let isFavorite: Bool
    public let hasOwnMemory: Bool
    public let hasPartnerMemory: Bool
    public let writtenMemoryCount: Int
    public let placeName: String?

    public init(
        id: String,
        localDayKey: String? = nil,
        dateWasCorrected: Bool = false,
        captureDate: Date? = nil,
        isFavorite: Bool = false,
        hasOwnMemory: Bool = false,
        hasPartnerMemory: Bool = false,
        writtenMemoryCount: Int? = nil,
        placeName: String? = nil
    ) {
        self.id = id
        self.localDayKey = localDayKey
        self.dateWasCorrected = dateWasCorrected
        self.captureDate = captureDate
        self.isFavorite = isFavorite
        self.hasOwnMemory = hasOwnMemory
        self.hasPartnerMemory = hasPartnerMemory
        let inferred = (hasOwnMemory ? 1 : 0) + (hasPartnerMemory ? 1 : 0)
        self.writtenMemoryCount = max(inferred, writtenMemoryCount ?? inferred)
        let trimmed = placeName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.placeName = (trimmed?.isEmpty == false) ? trimmed : nil
    }
}

/// Optional whole-day memory contribution (e.g. day-scoped `CollectionMemory`).
public struct CalendarDayMemoryItem: Equatable, Hashable, Sendable {
    public let dayKey: String
    public let isOwn: Bool
    public let count: Int
    public init(dayKey: String, isOwn: Bool, count: Int = 1) {
        self.dayKey = dayKey; self.isOwn = isOwn; self.count = max(0, count)
    }
}

/// Aggregated summary for a single calendar day.
public struct CalendarDaySummary: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { dayKey.keyString }
    public let dayKey: CalendarDayKey
    public let photoIDs: [String]
    public let coverPhotoID, primaryPlaceName: String?
    public let writtenMemoryCount: Int
    public let writer: CalendarDayWriter
    public let seasonTone: SeasonToneLevel
    public var photoCount: Int { photoIDs.count }

    public init(
        dayKey: CalendarDayKey, photoIDs: [String], coverPhotoID: String?,
        writtenMemoryCount: Int, writer: CalendarDayWriter, primaryPlaceName: String?, seasonTone: SeasonToneLevel
    ) {
        self.dayKey = dayKey; self.photoIDs = photoIDs; self.coverPhotoID = coverPhotoID
        self.writtenMemoryCount = max(0, writtenMemoryCount); self.writer = writer
        self.primaryPlaceName = primaryPlaceName; self.seasonTone = seasonTone
    }
}

/// One cell in a 7-column month calendar grid (leading blank or actual day).
public struct CalendarMonthSlot: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let dayKey: CalendarDayKey?
    public let summary: CalendarDaySummary?
    public var dayNumber: Int? { dayKey?.day }
    public var hasPhotos: Bool { (summary?.photoCount ?? 0) > 0 }
}

/// Aggregated summary for one calendar month.
public struct CalendarMonthSummary: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { yearMonth.keyString }
    public let yearMonth: CalendarYearMonth
    public let days: [CalendarDaySummary]
    public let photoCount, writtenMemoryCount: Int
    private let daysByNumber: [Int: CalendarDaySummary]
    public var daysInMonth: Int { yearMonth.daysInMonth }
    public var activeDayCount: Int { days.count }

    public init(yearMonth: CalendarYearMonth, days: [CalendarDaySummary]) {
        self.yearMonth = yearMonth
        let sorted = days.sorted { $0.dayKey < $1.dayKey }
        self.days = sorted
        self.photoCount = sorted.reduce(0) { $0 + $1.photoCount }
        self.writtenMemoryCount = sorted.reduce(0) { $0 + $1.writtenMemoryCount }
        self.daysByNumber = Dictionary(uniqueKeysWithValues: sorted.map { ($0.dayKey.day, $0) })
    }

    public func day(number: Int) -> CalendarDaySummary? { daysByNumber[number] }
    public func day(for key: CalendarDayKey) -> CalendarDaySummary? { key.yearMonth == yearMonth ? daysByNumber[key.day] : nil }

    /// Seven-column grid slots padded with leading blanks according to `calendar.firstWeekday`.
    public func gridSlots(calendar: Calendar = .current) -> [CalendarMonthSlot] {
        let gregorian = calendar.momentsGregorian()
        let leading = yearMonth.firstDay.startOfDay(in: gregorian).map {
            (gregorian.component(.weekday, from: $0) - gregorian.firstWeekday + 7) % 7
        } ?? 0
        var slots = (0..<leading).map {
            CalendarMonthSlot(id: "blank-\(yearMonth.keyString)-\($0)", dayKey: nil, summary: nil)
        }
        slots.reserveCapacity(leading + daysInMonth)
        for dayNumber in 1...daysInMonth {
            let key = CalendarDayKey(uncheckedYear: yearMonth.year, month: yearMonth.month, day: dayNumber)
            slots.append(CalendarMonthSlot(id: key.keyString, dayKey: key, summary: daysByNumber[dayNumber]))
        }
        return slots
    }

    /// One gentle `SeasonToneLevel` per day of the month (index `day - 1`).
    public func dayTones() -> [SeasonToneLevel] { (1...daysInMonth).map { daysByNumber[$0]?.seasonTone ?? .empty } }

    /// Picks `today` if it has photos in this month, else the latest day with photos.
    public func defaultSelectedDayKey(today: CalendarDayKey?) -> CalendarDayKey? {
        if let today, today.yearMonth == yearMonth, let match = daysByNumber[today.day], match.photoCount > 0 { return today }
        return days.last(where: { $0.photoCount > 0 })?.dayKey ?? days.last?.dayKey
    }
}

/// Aggregated "Through the Year" (四季时光) summary for all 12 months of a year.
public struct CalendarYearSummary: Identifiable, Equatable, Hashable, Sendable {
    public var id: Int { year }
    public let year: Int
    public let months: [CalendarMonthSummary]
    public var photoCount: Int { months.reduce(0) { $0 + $1.photoCount } }
    public var writtenMemoryCount: Int { months.reduce(0) { $0 + $1.writtenMemoryCount } }
    public var activeDayCount: Int { months.reduce(0) { $0 + $1.activeDayCount } }
    public init(year: Int, months: [CalendarMonthSummary]) { self.year = year; self.months = months }
    public func month(_ number: Int) -> CalendarMonthSummary? { (1...12).contains(number) && number <= months.count ? months[number - 1] : nil }
}

/// Pre-aggregated multi-year calendar index built in a single pass over photos.
public struct CalendarMemoryIndex: Equatable, Sendable {
    public let daysByKey: [CalendarDayKey: CalendarDaySummary]
    public let availableYears: [Int]
    public let availableMonths: [CalendarYearMonth]
    public let totalPhotoCount, totalWrittenMemoryCount: Int
    public let policy: CalendarMemoryPolicy
    private let daysByMonth: [CalendarYearMonth: [CalendarDaySummary]]

    fileprivate init(daysByKey: [CalendarDayKey: CalendarDaySummary], policy: CalendarMemoryPolicy) {
        self.daysByKey = daysByKey; self.policy = policy
        var grouped: [CalendarYearMonth: [CalendarDaySummary]] = [:], years: Set<Int> = []
        var photoTotal = 0, memoryTotal = 0
        for s in daysByKey.values {
            let ym = s.dayKey.yearMonth
            grouped[ym, default: []].append(s)
            years.insert(ym.year); photoTotal += s.photoCount; memoryTotal += s.writtenMemoryCount
        }
        for key in grouped.keys { grouped[key]?.sort { $0.dayKey < $1.dayKey } }
        self.daysByMonth = grouped; self.availableYears = years.sorted(by: >)
        self.availableMonths = grouped.keys.sorted(by: >)
        self.totalPhotoCount = photoTotal; self.totalWrittenMemoryCount = memoryTotal
    }

    public func monthSummary(for yearMonth: CalendarYearMonth) -> CalendarMonthSummary {
        CalendarMonthSummary(yearMonth: yearMonth, days: daysByMonth[yearMonth] ?? [])
    }
    public func monthSummary(year: Int, month: Int) -> CalendarMonthSummary? {
        CalendarYearMonth(year: year, month: month).map(monthSummary(for:))
    }
    public func yearSummary(year: Int) -> CalendarYearSummary {
        CalendarYearSummary(year: year, months: (1...12).compactMap { CalendarYearMonth(year: year, month: $0) }.map(monthSummary(for:)))
    }

    /// Opens `today`'s month if it has photos, else the newest month with photos, else `today`'s month.
    public func initialMonth(today: Date, calendar: Calendar = .current) -> CalendarYearMonth {
        let gregorian = calendar.momentsGregorian()
        let current = CalendarYearMonth(date: today, calendar: gregorian)
        if daysByMonth[current]?.contains(where: { $0.photoCount > 0 }) == true { return current }
        if let newest = availableMonths.first(where: { daysByMonth[$0]?.contains(where: { $0.photoCount > 0 }) == true }) { return newest }
        return availableMonths.first ?? current
    }
}

/// Entry points for building month and four-season year summaries.
public enum CalendarMemorySummary {
    public static func aggregate(
        photos: [CalendarPhotoItem], dayMemories: [CalendarDayMemoryItem] = [],
        calendar: Calendar = .current, policy: CalendarMemoryPolicy = .recommended
    ) -> CalendarMemoryIndex {
        struct Bucket {
            var photos: [CalendarPhotoItem] = []
            var ownDay = false, partnerDay = false, dayMemories = 0
        }
        let gregorian = calendar.momentsGregorian()
        var buckets: [CalendarDayKey: Bucket] = [:]
        for photo in photos {
            guard let key = resolveDayKey(for: photo, calendar: gregorian) else { continue }
            buckets[key, default: Bucket()].photos.append(photo)
        }
        for mem in dayMemories where mem.count > 0 {
            guard let key = CalendarDayKey(parsing: mem.dayKey) else { continue }
            var b = buckets[key, default: Bucket()]
            if mem.isOwn { b.ownDay = true } else { b.partnerDay = true }
            b.dayMemories += mem.count
            buckets[key] = b
        }

        var daysByKey: [CalendarDayKey: CalendarDaySummary] = [:]
        daysByKey.reserveCapacity(buckets.count)
        for (key, b) in buckets {
            let ordered = b.photos.sorted(by: chronologicalOrder)
            var own = b.ownDay, partner = b.partnerDay, memories = b.dayMemories
            var places: [String: (count: Int, first: Int)] = [:]
            for (idx, p) in ordered.enumerated() {
                own = own || p.hasOwnMemory; partner = partner || p.hasPartnerMemory; memories += p.writtenMemoryCount
                if let name = p.placeName { let prev = places[name]; places[name] = ((prev?.count ?? 0) + 1, prev?.first ?? idx) }
            }
            let primaryPlace = places.max { $0.value.count != $1.value.count ? $0.value.count < $1.value.count : $0.value.first > $1.value.first }?.key
            let coverID = ordered.max { let l = coverPriority($0), r = coverPriority($1); return l != r ? l < r : chronologicalOrder($1, $0) }?.id
            daysByKey[key] = CalendarDaySummary(
                dayKey: key, photoIDs: ordered.map(\.id), coverPhotoID: coverID, writtenMemoryCount: memories,
                writer: CalendarDayWriter.resolve(hasOwnMemory: own, hasPartnerMemory: partner),
                primaryPlaceName: primaryPlace, seasonTone: policy.toneLevel(photoCount: ordered.count, writtenMemoryCount: memories)
            )
        }
        return CalendarMemoryIndex(daysByKey: daysByKey, policy: policy)
    }

    private static func resolveDayKey(for photo: CalendarPhotoItem, calendar: Calendar) -> CalendarDayKey? {
        if !photo.dateWasCorrected, let raw = photo.localDayKey, let parsed = CalendarDayKey(parsing: raw) {
            return parsed
        }
        return photo.captureDate.flatMap { CalendarDayKey(date: $0, calendar: calendar) }
    }

    private static func chronologicalOrder(_ lhs: CalendarPhotoItem, _ rhs: CalendarPhotoItem) -> Bool {
        switch (lhs.captureDate, rhs.captureDate) {
        case let (l?, r?) where l != r: return l < r
        case (_?, nil): return true
        case (nil, _?): return false
        default: return lhs.id < rhs.id
        }
    }

    private static func coverPriority(_ p: CalendarPhotoItem) -> Int {
        let mem = (p.hasOwnMemory && p.hasPartnerMemory) ? 4 : ((p.hasOwnMemory || p.hasPartnerMemory || p.writtenMemoryCount > 0) ? 2 : 0)
        return mem + (p.isFavorite ? 1 : 0)
    }
}
