import Foundation

/// How the four-season ("Through the Year") colour scale weights photos and written memories (P-FilterCal Q4).
public enum SeasonColoringMode: String, Equatable, Hashable, Sendable {
    /// Recommended (Q4 A): photo count plus a gentle warmth step for written memories.
    case photosAndMemories
    /// Alternative (Q4 B): photo count only.
    case photosOnly
    /// Alternative (Q4 C): written memory count only.
    case memoriesOnly
}

/// Five gentle visual steps for the four-season year overview (no numbers, no streaks).
public enum SeasonToneLevel: Int, CaseIterable, Comparable, Equatable, Hashable, Sendable {
    case empty = 0
    case whisper = 1
    case soft = 2
    case warm = 3
    case rich = 4

    public static func < (lhs: SeasonToneLevel, rhs: SeasonToneLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Centralized policy for calendar aggregation and the four-season colour scale.
public struct CalendarMemoryPolicy: Equatable, Hashable, Sendable {
    public let coloringMode: SeasonColoringMode
    public let level2PhotoThreshold: Int
    public let level3PhotoThreshold: Int
    public let level4PhotoThreshold: Int
    public let level2MemoryThreshold: Int
    public let level3MemoryThreshold: Int
    public let level4MemoryThreshold: Int
    public let writtenMemoryToneBoost: Int

    /// Fixed product invariants centralized in one place: four-season tiles never show raw counts
    /// and Moments never tracks consecutive check-in streaks.
    public let showsNumbersOnSeasonTiles: Bool = false
    public let tracksStreaks: Bool = false

    public init(
        coloringMode: SeasonColoringMode = .photosAndMemories,
        level2PhotoThreshold: Int = 3,
        level3PhotoThreshold: Int = 8,
        level4PhotoThreshold: Int = 15,
        level2MemoryThreshold: Int = 2,
        level3MemoryThreshold: Int = 3,
        level4MemoryThreshold: Int = 5,
        writtenMemoryToneBoost: Int = 1
    ) {
        self.coloringMode = coloringMode
        let p2 = max(2, level2PhotoThreshold)
        let p3 = max(p2 + 1, level3PhotoThreshold)
        self.level2PhotoThreshold = p2
        self.level3PhotoThreshold = p3
        self.level4PhotoThreshold = max(p3 + 1, level4PhotoThreshold)

        let m2 = max(2, level2MemoryThreshold)
        let m3 = max(m2 + 1, level3MemoryThreshold)
        self.level2MemoryThreshold = m2
        self.level3MemoryThreshold = m3
        self.level4MemoryThreshold = max(m3 + 1, level4MemoryThreshold)

        self.writtenMemoryToneBoost = max(0, writtenMemoryToneBoost)
    }

    public static let recommended = CalendarMemoryPolicy()

    /// Computes the gentle four-season colour tone for one calendar day.
    ///
    /// Guaranteed monotonically non-decreasing in both `photoCount` and `writtenMemoryCount`
    /// for every valid configuration (including `writtenMemoryToneBoost == 0`).
    public func toneLevel(photoCount: Int, writtenMemoryCount: Int) -> SeasonToneLevel {
        let photos = max(0, photoCount)
        let memories = max(0, writtenMemoryCount)
        switch coloringMode {
        case .photosAndMemories:
            let memoryFloor = memoryOnlyBaseLevel(memories)
            if photos == 0 {
                return SeasonToneLevel(rawValue: memoryFloor) ?? .empty
            }
            let base = thresholdLevel(photos, t2: level2PhotoThreshold, t3: level3PhotoThreshold, t4: level4PhotoThreshold)
            let boosted = memories > 0
                ? min(SeasonToneLevel.rich.rawValue, base + writtenMemoryToneBoost)
                : base
            return SeasonToneLevel(rawValue: max(boosted, memoryFloor)) ?? .rich

        case .photosOnly:
            let level = thresholdLevel(photos, t2: level2PhotoThreshold, t3: level3PhotoThreshold, t4: level4PhotoThreshold)
            return SeasonToneLevel(rawValue: level) ?? .rich

        case .memoriesOnly:
            let level = thresholdLevel(memories, t2: level2MemoryThreshold, t3: level3MemoryThreshold, t4: level4MemoryThreshold)
            return SeasonToneLevel(rawValue: level) ?? .rich
        }
    }

    private func memoryOnlyBaseLevel(_ memories: Int) -> Int {
        if memories <= 0 { return 0 }
        if memories >= level2MemoryThreshold {
            return min(SeasonToneLevel.soft.rawValue, 1 + writtenMemoryToneBoost)
        }
        return 1
    }

    private func thresholdLevel(_ count: Int, t2: Int, t3: Int, t4: Int) -> Int {
        if count <= 0 { return 0 }
        if count < t2 { return 1 }
        if count < t3 { return 2 }
        if count < t4 { return 3 }
        return 4
    }
}

/// Who wrote a memory on a calendar day: none, me, partner, or both.
public enum CalendarDayWriter: String, Equatable, Hashable, Sendable {
    case none
    case me
    case partner
    case both

    public static func resolve(hasOwnMemory: Bool, hasPartnerMemory: Bool) -> CalendarDayWriter {
        switch (hasOwnMemory, hasPartnerMemory) {
        case (true, true): return .both
        case (true, false): return .me
        case (false, true): return .partner
        case (false, false): return .none
        }
    }
}

/// A Gregorian calendar month `(year, month)` independent of time zone or DST.
public struct CalendarYearMonth: Identifiable, Equatable, Hashable, Comparable, Sendable {
    public let year: Int
    public let month: Int

    public var id: String { keyString }
    public var keyString: String { "\(Self.pad(year, width: 4))-\(Self.pad(month, width: 2))" }
    public var daysInMonth: Int { Self.gregorianDaysInMonth(year: year, month: month) }
    public var firstDay: CalendarDayKey { CalendarDayKey(year: year, month: month, day: 1)! }
    public var lastDay: CalendarDayKey { CalendarDayKey(year: year, month: month, day: daysInMonth)! }

    public init?(year: Int, month: Int) {
        guard (1...9999).contains(year), (1...12).contains(month) else { return nil }
        self.year = year
        self.month = month
    }

    public init(date: Date, calendar: Calendar = .current) {
        let gregorian = calendar.momentsGregorian()
        let parts = gregorian.dateComponents([.year, .month], from: date)
        self.year = min(9999, max(1, parts.year ?? 1970))
        self.month = min(12, max(1, parts.month ?? 1))
    }

    public func shifted(byMonths delta: Int) -> CalendarYearMonth? {
        let total = (year - 1) * 12 + (month - 1) + delta
        guard total >= 0 else { return nil }
        return CalendarYearMonth(year: total / 12 + 1, month: total % 12 + 1)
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
        if lhs.year != rhs.year {
            return lhs.year < rhs.year
        }
        return lhs.month < rhs.month
    }

    static func gregorianDaysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return ((year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)) ? 29 : 28
        default: return 30
        }
    }

    static func pad(_ value: Int, width: Int) -> String {
        let raw = "\(value)"
        return raw.count < width ? String(repeating: "0", count: width - raw.count) + raw : raw
    }
}

/// A validated Gregorian calendar day (`YYYY-MM-DD`) matching `PhotoNoteDay`.
public struct CalendarDayKey: Identifiable, Equatable, Hashable, Comparable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int

    public var id: String { keyString }

    public var keyString: String {
        "\(CalendarYearMonth.pad(year, width: 4))-\(CalendarYearMonth.pad(month, width: 2))-\(CalendarYearMonth.pad(day, width: 2))"
    }

    public var yearMonth: CalendarYearMonth {
        CalendarYearMonth(year: year, month: month)!
    }

    public init?(year: Int, month: Int, day: Int) {
        guard (1...9999).contains(year),
              (1...12).contains(month),
              (1...CalendarYearMonth.gregorianDaysInMonth(year: year, month: month)).contains(day) else {
            return nil
        }
        self.year = year
        self.month = month
        self.day = day
    }

    public init?(parsing raw: String) {
        let bytes = Array(raw.utf8)
        guard bytes.count == 10,
              bytes[4] == 45,
              bytes[7] == 45,
              let year = Self.digits(bytes, 0..<4),
              let month = Self.digits(bytes, 5..<7),
              let day = Self.digits(bytes, 8..<10) else {
            return nil
        }
        self.init(year: year, month: month, day: day)
    }

    public init?(date: Date, calendar: Calendar = .current) {
        let gregorian = calendar.momentsGregorian()
        let parts = gregorian.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else {
            return nil
        }
        self.init(year: year, month: month, day: day)
    }

    public func startOfDay(in calendar: Calendar = .current) -> Date? {
        let gregorian = calendar.momentsGregorian()
        return gregorian
            .date(from: DateComponents(year: year, month: month, day: day))
            .map(gregorian.startOfDay(for:))
    }

    public static func < (lhs: CalendarDayKey, rhs: CalendarDayKey) -> Bool {
        if lhs.year != rhs.year {
            return lhs.year < rhs.year
        }
        if lhs.month != rhs.month {
            return lhs.month < rhs.month
        }
        return lhs.day < rhs.day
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
        self.dayKey = dayKey
        self.isOwn = isOwn
        self.count = max(0, count)
    }
}

/// Aggregated summary for a single calendar day.
public struct CalendarDaySummary: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { dayKey.keyString }
    public let dayKey: CalendarDayKey
    public let photoIDs: [String]
    public let coverPhotoID: String?
    public let writtenMemoryCount: Int
    public let writer: CalendarDayWriter
    public let primaryPlaceName: String?
    public let seasonTone: SeasonToneLevel

    public var photoCount: Int { photoIDs.count }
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
    public let photoCount: Int
    public let writtenMemoryCount: Int
    private let daysByNumber: [Int: CalendarDaySummary]

    public var daysInMonth: Int { yearMonth.daysInMonth }
    public var activeDayCount: Int { days.count }

    init(yearMonth: CalendarYearMonth, days: [CalendarDaySummary]) {
        self.yearMonth = yearMonth
        var map: [Int: CalendarDaySummary] = [:]
        map.reserveCapacity(days.count)
        for day in days where day.dayKey.yearMonth == yearMonth {
            map[day.dayKey.day] = day
        }
        let sorted = map.values.sorted { $0.dayKey < $1.dayKey }
        self.days = sorted
        self.photoCount = sorted.reduce(0) { $0 + $1.photoCount }
        self.writtenMemoryCount = sorted.reduce(0) { $0 + $1.writtenMemoryCount }
        self.daysByNumber = map
    }

    public func day(number: Int) -> CalendarDaySummary? {
        daysByNumber[number]
    }

    public func day(for key: CalendarDayKey) -> CalendarDaySummary? {
        key.yearMonth == yearMonth ? daysByNumber[key.day] : nil
    }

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
            if let key = CalendarDayKey(year: yearMonth.year, month: yearMonth.month, day: dayNumber) {
                slots.append(CalendarMonthSlot(id: key.keyString, dayKey: key, summary: daysByNumber[dayNumber]))
            }
        }
        return slots
    }

    /// One gentle `SeasonToneLevel` per day of the month (index `day - 1`).
    public func dayTones() -> [SeasonToneLevel] {
        (1...daysInMonth).map { daysByNumber[$0]?.seasonTone ?? .empty }
    }

    /// Picks `today` if it has photos in this month, else the latest day with photos.
    public func defaultSelectedDayKey(today: CalendarDayKey?) -> CalendarDayKey? {
        if let today, today.yearMonth == yearMonth, let match = daysByNumber[today.day], match.photoCount > 0 {
            return today
        }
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

    init(year: Int, months: [CalendarMonthSummary]) {
        self.year = year
        var byMonth: [Int: CalendarMonthSummary] = [:]
        byMonth.reserveCapacity(months.count)
        for summary in months where summary.yearMonth.year == year {
            byMonth[summary.yearMonth.month] = summary
        }
        self.months = byMonth.values.sorted { $0.yearMonth.month < $1.yearMonth.month }
    }

    public func month(_ number: Int) -> CalendarMonthSummary? {
        guard (1...12).contains(number) else { return nil }
        return months.first { $0.yearMonth.month == number }
    }
}

/// Pre-aggregated multi-year calendar index built in a single pass over photos.
public struct CalendarMemoryIndex: Equatable, Sendable {
    public let daysByKey: [CalendarDayKey: CalendarDaySummary]
    public let availableYears: [Int]
    public let availableMonths: [CalendarYearMonth]
    public let totalPhotoCount: Int
    public let totalWrittenMemoryCount: Int
    public let policy: CalendarMemoryPolicy
    private let daysByMonth: [CalendarYearMonth: [CalendarDaySummary]]

    fileprivate init(daysByKey: [CalendarDayKey: CalendarDaySummary], policy: CalendarMemoryPolicy) {
        self.daysByKey = daysByKey
        self.policy = policy
        var grouped: [CalendarYearMonth: [CalendarDaySummary]] = [:]
        var years: Set<Int> = []
        var photoTotal = 0
        var memoryTotal = 0
        for summary in daysByKey.values {
            let ym = summary.dayKey.yearMonth
            grouped[ym, default: []].append(summary)
            years.insert(ym.year)
            photoTotal += summary.photoCount
            memoryTotal += summary.writtenMemoryCount
        }
        self.daysByMonth = grouped
        self.availableYears = years.sorted(by: >)
        self.availableMonths = grouped.keys.sorted(by: >)
        self.totalPhotoCount = photoTotal
        self.totalWrittenMemoryCount = memoryTotal
    }

    public func monthSummary(for yearMonth: CalendarYearMonth) -> CalendarMonthSummary {
        CalendarMonthSummary(yearMonth: yearMonth, days: daysByMonth[yearMonth] ?? [])
    }

    public func monthSummary(year: Int, month: Int) -> CalendarMonthSummary? {
        CalendarYearMonth(year: year, month: month).map(monthSummary(for:))
    }

    public func yearSummary(year: Int) -> CalendarYearSummary {
        let months = (1...12)
            .compactMap { CalendarYearMonth(year: year, month: $0) }
            .map(monthSummary(for:))
        return CalendarYearSummary(year: year, months: months)
    }

    /// Opens `today`'s month if it has photos, else the newest month with photos, else `today`'s month.
    public func initialMonth(today: Date, calendar: Calendar = .current) -> CalendarYearMonth {
        let gregorian = calendar.momentsGregorian()
        let current = CalendarYearMonth(date: today, calendar: gregorian)
        if daysByMonth[current]?.contains(where: { $0.photoCount > 0 }) == true {
            return current
        }
        if let newest = availableMonths.first(where: { daysByMonth[$0]?.contains(where: { $0.photoCount > 0 }) == true }) {
            return newest
        }
        return availableMonths.first ?? current
    }
}

/// Entry points for building month and four-season year summaries.
public enum CalendarMemorySummary {
    public static func aggregate(
        photos: [CalendarPhotoItem],
        dayMemories: [CalendarDayMemoryItem] = [],
        calendar: Calendar = .current,
        policy: CalendarMemoryPolicy = .recommended
    ) -> CalendarMemoryIndex {
        struct Bucket {
            var photos: [CalendarPhotoItem] = []
            var ownDay = false
            var partnerDay = false
            var dayMemories = 0
        }

        let gregorian = calendar.momentsGregorian()
        var buckets: [CalendarDayKey: Bucket] = [:]
        for photo in photos {
            guard let key = resolveDayKey(for: photo, calendar: gregorian) else { continue }
            buckets[key, default: Bucket()].photos.append(photo)
        }
        for memory in dayMemories where memory.count > 0 {
            guard let key = CalendarDayKey(parsing: memory.dayKey) else { continue }
            var bucket = buckets[key, default: Bucket()]
            if memory.isOwn {
                bucket.ownDay = true
            } else {
                bucket.partnerDay = true
            }
            bucket.dayMemories += memory.count
            buckets[key] = bucket
        }

        var daysByKey: [CalendarDayKey: CalendarDaySummary] = [:]
        daysByKey.reserveCapacity(buckets.count)
        for (key, bucket) in buckets {
            let ordered = bucket.photos.sorted(by: chronologicalOrder)
            var own = bucket.ownDay
            var partner = bucket.partnerDay
            var memories = bucket.dayMemories
            var places: [String: (count: Int, first: Int)] = [:]

            for (index, photo) in ordered.enumerated() {
                own = own || photo.hasOwnMemory
                partner = partner || photo.hasPartnerMemory
                memories += photo.writtenMemoryCount
                if let name = photo.placeName {
                    let previous = places[name]
                    places[name] = ((previous?.count ?? 0) + 1, previous?.first ?? index)
                }
            }

            let primaryPlace = places.max { lhs, rhs in
                if lhs.value.count != rhs.value.count {
                    return lhs.value.count < rhs.value.count
                }
                return lhs.value.first > rhs.value.first
            }?.key

            let coverID = ordered.max { lhs, rhs in
                let leftPriority = coverPriority(lhs)
                let rightPriority = coverPriority(rhs)
                if leftPriority != rightPriority {
                    return leftPriority < rightPriority
                }
                return chronologicalOrder(rhs, lhs)
            }?.id

            daysByKey[key] = CalendarDaySummary(
                dayKey: key,
                photoIDs: ordered.map(\.id),
                coverPhotoID: coverID,
                writtenMemoryCount: memories,
                writer: CalendarDayWriter.resolve(hasOwnMemory: own, hasPartnerMemory: partner),
                primaryPlaceName: primaryPlace,
                seasonTone: policy.toneLevel(photoCount: ordered.count, writtenMemoryCount: memories)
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
        case let (l?, r?) where l != r:
            return l < r
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return lhs.id < rhs.id
        }
    }

    private static func coverPriority(_ photo: CalendarPhotoItem) -> Int {
        let memoryScore: Int
        if photo.hasOwnMemory && photo.hasPartnerMemory {
            memoryScore = 4
        } else if photo.hasOwnMemory || photo.hasPartnerMemory || photo.writtenMemoryCount > 0 {
            memoryScore = 2
        } else {
            memoryScore = 0
        }
        return memoryScore + (photo.isFavorite ? 1 : 0)
    }
}
