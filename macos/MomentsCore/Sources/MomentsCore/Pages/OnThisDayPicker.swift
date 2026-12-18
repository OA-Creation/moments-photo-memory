import Foundation

/// Pure, calendar-aware selection and dismissal logic for the single-slot
/// "On This Day" Today card on Recent (Product #1).
///
/// Works with ``TodayCardPolicy`` so one Today card occupies Recent's top slot,
/// `×` hides it for today only (`yyyy-MM-dd`), and it quietly returns on a
/// later day with zero push notifications or reminders.
public enum OnThisDayPicker {
    public struct Policy: Equatable, Hashable, Sendable {
        public let requiresMemoryOrFavorite: Bool; public let excludesScreenshots: Bool
        public let includesLeapDayOnFeb28InNonLeapYear: Bool; public let maxYears: Int; public let maxMemoryLines: Int
        public init(
            requiresMemoryOrFavorite: Bool = true, excludesScreenshots: Bool = true,
            includesLeapDayOnFeb28InNonLeapYear: Bool = true, maxYears: Int = 5, maxMemoryLines: Int = 2
        ) {
            self.requiresMemoryOrFavorite = requiresMemoryOrFavorite; self.excludesScreenshots = excludesScreenshots
            self.includesLeapDayOnFeb28InNonLeapYear = includesLeapDayOnFeb28InNonLeapYear
            self.maxYears = maxYears; self.maxMemoryLines = maxMemoryLines
        }
        public static let current = Policy()
    }

    public struct MemoryLine: Equatable, Hashable, Sendable {
        public let text: String; public let isOwn: Bool; public let isMasked: Bool
        public init(text: String, isOwn: Bool, isMasked: Bool = false) {
            self.text = text; self.isOwn = isOwn; self.isMasked = isMasked
        }
    }

    public struct Candidate: Equatable, Hashable, Sendable {
        public let photoID: String; public let chapterID: String?; public let chapterName: String?
        public let placeName: String?; public let captureDate: Date?; public let localDayKey: String?
        public let memoryLines: [MemoryLine]; public let isFavorite: Bool; public let isScreenshot: Bool

        public init(
            photoID: String, chapterID: String? = nil, chapterName: String? = nil, placeName: String? = nil,
            captureDate: Date? = nil, localDayKey: String? = nil, memoryLines: [MemoryLine] = [],
            isFavorite: Bool = false, isScreenshot: Bool = false
        ) {
            self.photoID = photoID; self.chapterID = chapterID; self.chapterName = chapterName
            self.placeName = placeName; self.captureDate = captureDate; self.localDayKey = localDayKey
            self.memoryLines = memoryLines; self.isFavorite = isFavorite; self.isScreenshot = isScreenshot
        }
    }

    public struct YearHighlight: Identifiable, Equatable, Hashable, Sendable {
        public let id: String; public let year: Int; public let yearsAgo: Int
        public let photoID: String; public let chapterID: String?; public let title: String
        public let memoryLines: [MemoryLine]; public let photoCount: Int
        public let isFavorite: Bool; public let isLeapDayFallback: Bool

        public init(
            year: Int, yearsAgo: Int, photoID: String, chapterID: String?, title: String,
            memoryLines: [MemoryLine], photoCount: Int, isFavorite: Bool, isLeapDayFallback: Bool
        ) {
            self.id = "\(year)-\(photoID)"; self.year = year; self.yearsAgo = yearsAgo
            self.photoID = photoID; self.chapterID = chapterID; self.title = title
            self.memoryLines = memoryLines; self.photoCount = max(1, photoCount)
            self.isFavorite = isFavorite; self.isLeapDayFallback = isLeapDayFallback
        }
    }

    public struct Selection: Equatable, Hashable, Sendable {
        public let dayKey: String; public let highlights: [YearHighlight]
        public init(dayKey: String, highlights: [YearHighlight]) { self.dayKey = dayKey; self.highlights = highlights }
    }

    public static let dismissedStorageKey: String = TodayCardPolicy.storageKey(for: .onThisDay)

    public static func isDismissedToday(dismissedDayKey: String?, now: Date, calendar: Calendar = .autoupdatingCurrent) -> Bool {
        guard let dismissedDayKey, !dismissedDayKey.isEmpty else { return false }
        return dismissedDayKey == TodayCardPolicy.dayKey(for: now, calendar: calendar)
    }

    public static func isLeapYear(_ year: Int, calendar: Calendar = .autoupdatingCurrent) -> Bool {
        guard let date = calendar.date(from: DateComponents(year: year, month: 2, day: 29)) else { return false }
        let p = calendar.dateComponents([.year, .month, .day], from: date)
        return p.year == year && p.month == 2 && p.day == 29
    }

    public static func parseDayKey(_ key: String) -> (year: Int, month: Int, day: Int)? {
        let parts = key.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), (1...12).contains(m),
              let d = Int(parts[2]), (1...31).contains(d) else { return nil }
        return (y, m, d)
    }

    public static func referenceDate(fromDayKey key: String, calendar: Calendar = .autoupdatingCurrent) -> Date? {
        guard let p = parseDayKey(key),
              let date = calendar.date(from: DateComponents(year: p.year, month: p.month, day: p.day, hour: 12)) else { return nil }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        return check.year == p.year && check.month == p.month && check.day == p.day ? date : nil
    }

    public static func highlights(
        from candidates: [Candidate], now: Date, calendar: Calendar = .autoupdatingCurrent,
        favoritePhotoIDs: Set<String> = [], policy: Policy = .current
    ) -> [YearHighlight] {
        guard policy.maxYears > 0 else { return [] }
        let p = calendar.dateComponents([.year, .month, .day], from: now)
        guard let currentYear = p.year, let currentMonth = p.month, let currentDay = p.day else { return [] }
        let allowFeb29 = policy.includesLeapDayOnFeb28InNonLeapYear
            && currentMonth == 2 && currentDay == 28 && !isLeapYear(currentYear, calendar: calendar)

        var seen: Set<String> = []
        var counts: [BucketKey: Int] = [:]
        var bestByYear: [Int: Matched] = [:]

        for candidate in candidates {
            if policy.excludesScreenshots && candidate.isScreenshot { continue }
            guard let (year, month, day) = resolvedDay(for: candidate, calendar: calendar), year < currentYear else { continue }
            let isExact = (month == currentMonth && day == currentDay)
            let isLeap = !isExact && allowFeb29 && month == 2 && day == 29
            guard isExact || isLeap, seen.insert(candidate.photoID).inserted else { continue }

            let bucket = BucketKey(year: year, isLeap: isLeap)
            counts[bucket, default: 0] += 1

            let lines = selectMemoryLines(from: candidate.memoryLines, maxLines: policy.maxMemoryLines)
            let isFavorite = candidate.isFavorite || favoritePhotoIDs.contains(candidate.photoID)
            if policy.requiresMemoryOrFavorite && lines.isEmpty && !isFavorite { continue }

            let hasBoth = lines.contains(where: \.isOwn) && lines.contains { !$0.isOwn }
            let score = (lines.isEmpty ? 0 : 2) + (hasBoth ? 1 : 0) + (isFavorite ? 1 : 0)
            let title = [candidate.chapterName, candidate.placeName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
            let match = Matched(candidate: candidate, year: year, isLeap: isLeap, lines: lines, title: title, score: score, isFavorite: isFavorite)
            if let existing = bestByYear[year] {
                if ranksHigher(match, than: existing) { bestByYear[year] = match }
            } else {
                bestByYear[year] = match
            }
        }

        return bestByYear.values.sorted { $0.year > $1.year }.prefix(policy.maxYears).map { m in
            YearHighlight(
                year: m.year, yearsAgo: currentYear - m.year, photoID: m.candidate.photoID,
                chapterID: m.candidate.chapterID, title: m.title, memoryLines: m.lines,
                photoCount: counts[BucketKey(year: m.year, isLeap: m.isLeap)] ?? 1,
                isFavorite: m.isFavorite, isLeapDayFallback: m.isLeap
            )
        }
    }

    public static func selectCard(
        candidates: [Candidate], now: Date, calendar: Calendar = .autoupdatingCurrent,
        favoritePhotoIDs: Set<String> = [], dismissedDayKey: String? = nil,
        hasDueCapsule: Bool = false, hasAnniversaryToday: Bool = false,
        hasYearRecap: Bool = false, isFiltered: Bool = false,
        policy: Policy = .current, todayRules: TodayCardPolicy.Rules = .current
    ) -> Selection? {
        let picked = highlights(from: candidates, now: now, calendar: calendar, favoritePhotoIDs: favoritePhotoIDs, policy: policy)
        let dismissed: Set<TodayCardKind> = isDismissedToday(dismissedDayKey: dismissedDayKey, now: now, calendar: calendar) ? [.onThisDay] : []
        let inputs = TodayCardInputs(hasDueCapsule: hasDueCapsule, hasAnniversaryToday: hasAnniversaryToday, hasOnThisDay: !picked.isEmpty, hasYearRecap: hasYearRecap, isFiltered: isFiltered)
        guard TodayCardPolicy.select(inputs: inputs, now: now, calendar: calendar, dismissedKinds: dismissed, rules: todayRules) == .onThisDay,
              !picked.isEmpty else { return nil }
        return Selection(dayKey: TodayCardPolicy.dayKey(for: now, calendar: calendar), highlights: picked)
    }

    private struct Matched {
        let candidate: Candidate; let year: Int; let isLeap: Bool
        let lines: [MemoryLine]; let title: String; let score: Int; let isFavorite: Bool
    }
    private struct BucketKey: Hashable { let year: Int; let isLeap: Bool }

    private static func resolvedDay(for candidate: Candidate, calendar: Calendar) -> (year: Int, month: Int, day: Int)? {
        if let local = candidate.localDayKey, let parsed = parseDayKey(local) { return parsed }
        guard let date = candidate.captureDate else { return nil }
        let p = calendar.dateComponents([.year, .month, .day], from: date)
        guard let y = p.year, let m = p.month, let d = p.day else { return nil }
        return (y, m, d)
    }

    private static func selectMemoryLines(from raw: [MemoryLine], maxLines: Int) -> [MemoryLine] {
        guard maxLines > 0 else { return [] }
        let cleaned = raw.compactMap { line -> MemoryLine? in
            let first = line.text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
            return first.isEmpty ? nil : MemoryLine(text: first, isOwn: line.isOwn, isMasked: line.isMasked)
        }
        if maxLines >= 2, let partner = cleaned.first(where: { !$0.isOwn }), let own = cleaned.first(where: \.isOwn) { return [partner, own] }
        return Array(cleaned.prefix(maxLines))
    }

    private static func ranksHigher(_ lhs: Matched, than rhs: Matched) -> Bool {
        if lhs.isLeap != rhs.isLeap { return !lhs.isLeap && rhs.isLeap }
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        if lhs.title.isEmpty != rhs.title.isEmpty { return !lhs.title.isEmpty }
        let lDate = lhs.candidate.captureDate ?? .distantPast, rDate = rhs.candidate.captureDate ?? .distantPast
        if lDate != rDate { return lDate > rDate }
        return lhs.candidate.photoID < rhs.candidate.photoID
    }
}
