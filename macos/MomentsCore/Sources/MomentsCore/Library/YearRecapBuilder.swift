import Foundation

// Pure on-device year recap builder and seasonal shelf-hint policy (§5.6).
// Display conditions and warm copy keys live in `YearRecapHintPolicy` so
// flipping surfaces, active months, or wording is a one-line edit.

/// Identifiers for "me" and "sweetheart", resolved locally from `PersonRelation`.
public struct RecapCouplePeople: Equatable, Hashable, Sendable {
    public var mePersonID, partnerPersonID: String?
    public init(mePersonID: String? = nil, partnerPersonID: String? = nil) {
        self.mePersonID = mePersonID; self.partnerPersonID = partnerPersonID
    }
    public var hasValidPartner: Bool {
        guard let partner = partnerPersonID, !partner.isEmpty else { return false }
        return partner != mePersonID
    }

    public var hasDistinctCouple: Bool {
        guard let me = mePersonID, !me.isEmpty else { return false }
        return hasValidPartner
    }

    public func containsBoth(_ ids: Set<String>) -> Bool {
        guard hasDistinctCouple, let me = mePersonID, let partner = partnerPersonID else { return false }
        return ids.contains(me) && ids.contains(partner)
    }

    public func containsPartner(_ ids: Set<String>) -> Bool {
        guard hasValidPartner, let partner = partnerPersonID else { return false }
        return ids.contains(partner)
    }
}

/// Plain-value photo or video facts for year recaps and smart collections.
public struct RecapMomentInput: Equatable, Hashable, Sendable {
    public var id: String
    public var captureDate: Date?
    public var localDayKey, featuredMemoryText, countryKey, cityName, chapterID: String?
    public var isVideo, isScreenshot, isDeleted, isOwnFavorite, isPartnerFavorite: Bool
    public var hasOwnMemory, hasPartnerMemory, isChapterCover, isPortrait: Bool
    public var ownReplyCount, partnerReplyCount: Int
    public var personIDs: Set<String>

    public init(
        id: String, captureDate: Date? = nil, localDayKey: String? = nil,
        isVideo: Bool = false, isScreenshot: Bool = false, isDeleted: Bool = false,
        isOwnFavorite: Bool = false, isPartnerFavorite: Bool = false,
        hasOwnMemory: Bool = false, hasPartnerMemory: Bool = false,
        ownReplyCount: Int = 0, partnerReplyCount: Int = 0,
        featuredMemoryText: String? = nil, countryKey: String? = nil,
        cityName: String? = nil, chapterID: String? = nil,
        personIDs: Set<String> = [], isChapterCover: Bool = false, isPortrait: Bool = false
    ) {
        self.id = id; self.captureDate = captureDate; self.localDayKey = localDayKey
        self.isVideo = isVideo; self.isScreenshot = isScreenshot; self.isDeleted = isDeleted
        self.isOwnFavorite = isOwnFavorite; self.isPartnerFavorite = isPartnerFavorite
        self.hasOwnMemory = hasOwnMemory; self.hasPartnerMemory = hasPartnerMemory
        self.ownReplyCount = max(0, ownReplyCount); self.partnerReplyCount = max(0, partnerReplyCount)
        self.featuredMemoryText = featuredMemoryText; self.countryKey = countryKey
        self.cityName = cityName; self.chapterID = chapterID
        self.personIDs = personIDs; self.isChapterCover = isChapterCover; self.isPortrait = isPortrait
    }

    public var isEligible: Bool { !isDeleted && !isScreenshot }
    public var memoryCount: Int { (hasOwnMemory ? 1 : 0) + (hasPartnerMemory ? 1 : 0) }
    public var totalReplyCount: Int { ownReplyCount + partnerReplyCount }

    func resolvedDay(in calendar: Calendar) -> (year: Int, month: Int, day: Int)? {
        if let key = localDayKey, let parsed = Self.parseDayKey(key) { return parsed }
        guard let captureDate else { return nil }
        let gregorian = Self.gregorianCalendar(timeZone: calendar.timeZone)
        let p = gregorian.dateComponents([.year, .month, .day], from: captureDate)
        guard let y = p.year, let m = p.month, let d = p.day else { return nil }
        return (y, m, d)
    }

    static func gregorianCalendar(timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    static func parseDayKey(_ raw: String) -> (year: Int, month: Int, day: Int)? {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-", omittingEmptySubsequences: false)
        guard p.count == 3, p[0].count == 4, p[1].count == 2, p[2].count == 2,
              p.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]),
              y >= 1, (1...12).contains(m), (1...31).contains(d) else { return nil }
        let utc = gregorianCalendar(timeZone: TimeZone(secondsFromGMT: 0) ?? .current)
        var components = DateComponents()
        components.year = y
        components.month = m
        components.day = d
        guard let date = utc.date(from: components) else { return nil }
        let verified = utc.dateComponents([.year, .month, .day], from: date)
        guard verified.year == y, verified.month == m, verified.day == d else { return nil }
        return (y, m, d)
    }

    func formattedDayKey(in calendar: Calendar) -> String? {
        guard let d = resolvedDay(in: calendar) else { return nil }
        return "\(d.year)-\(d.month < 10 ? "0" : "")\(d.month)-\(d.day < 10 ? "0" : "")\(d.day)"
    }
}

/// Surfaces that may query whether to show the Dec–Jan year recap hint bar.
public enum YearRecapHintSurface: String, CaseIterable, Hashable, Sendable {
    case chaptersShelf, recentTodayCard
}

/// Single policy & warm-copy type for the Dec–Jan recap hint (§5.6).
/// Lives only on Chapters > Shelf and never on Recent's Today card by default.
public struct YearRecapHintPolicy: Equatable, Hashable, Sendable {
    public static let dismissalDecisionKey = "moments.recap.dismissedHintYears"
    public static let `default` = YearRecapHintPolicy()

    public var allowedSurfaces: Set<YearRecapHintSurface>
    public var activeMonths, previousYearMonths: Set<Int>
    public var stringTable, shelfHintKey, openRecapActionKey, dismissActionKey: String
    public var yearHeadingKey, saveBookActionKey: String

    public init(
        allowedSurfaces: Set<YearRecapHintSurface> = [.chaptersShelf],
        activeMonths: Set<Int> = [12, 1], previousYearMonths: Set<Int> = [1],
        stringTable: String = "Review",
        shelfHintKey: String = "Our %lld recap and collections are ready whenever you want to look back",
        openRecapActionKey: String = "Open Recap", dismissActionKey: String = "Hide for this year",
        yearHeadingKey: String = "Our %lld", saveBookActionKey: String = "Save Year as Memory Book PDF…"
    ) {
        self.allowedSurfaces = allowedSurfaces; self.activeMonths = activeMonths
        self.previousYearMonths = previousYearMonths; self.stringTable = stringTable
        self.shelfHintKey = shelfHintKey; self.openRecapActionKey = openRecapActionKey
        self.dismissActionKey = dismissActionKey; self.yearHeadingKey = yearHeadingKey
        self.saveBookActionKey = saveBookActionKey
    }

    public func targetYear(for date: Date, calendar: Calendar) -> Int? {
        let gregorian = RecapMomentInput.gregorianCalendar(timeZone: calendar.timeZone)
        let p = gregorian.dateComponents([.year, .month], from: date)
        guard let y = p.year, let m = p.month, activeMonths.contains(m) else { return nil }
        return previousYearMonths.contains(m) ? (y - 1) : y
    }

    public func hint(
        for surface: YearRecapHintSurface, on date: Date,
        availableYears: Set<Int>, dismissedYears: Set<Int>, calendar: Calendar
    ) -> YearRecapShelfHint? {
        guard allowedSurfaces.contains(surface),
              let year = targetYear(for: date, calendar: calendar),
              availableYears.contains(year), !dismissedYears.contains(year) else { return nil }
        return YearRecapShelfHint(year: year, surface: surface, policy: self)
    }

    public static func recordDismissal(year: Int, into dismissedYears: Set<Int>) -> Set<Int> {
        dismissedYears.union([year])
    }
}

public struct YearRecapShelfHint: Equatable, Hashable, Sendable {
    public let year: Int
    public let surface: YearRecapHintSurface
    public let policy: YearRecapHintPolicy
}

public enum YearRecapSeason: String, CaseIterable, Equatable, Hashable, Sendable {
    case winter, spring, summer, autumn
    public static func forMonth(_ month: Int) -> YearRecapSeason {
        switch month {
        case 3...5: return .spring
        case 6...8: return .summer
        case 9...11: return .autumn
        default: return .winter
        }
    }
}

public struct YearRecapMonthCard: Equatable, Hashable, Sendable, Identifiable {
    public var id: String { "\(year)-\(month)" }
    public let year, month, photoCount, videoCount, memoryCount: Int
    public let season: YearRecapSeason
    public let representativePhotoID: String
    public let highlightSnippet, placeName, chapterID, dayKey: String?
}

public struct YearRecapSummary: Equatable, Hashable, Sendable {
    public let year, photoCount, videoCount, chapterCount, countryCount, cityCount, memoryCount, replyCount: Int
    public let cities: [String]
    public let firstHighlightCity, lastHighlightCity: String?
}

public struct YearRecap: Equatable, Hashable, Sendable {
    public let summary: YearRecapSummary
    public let coverPhotoID: String
    public let months, seasonalHighlights: [YearRecapMonthCard]
}

/// Builds deterministic, fully local year recaps from plain moment records.
public enum YearRecapBuilder {
    private typealias Scored = (moment: RecapMomentInput, month: Int, day: Int, score: Int)

    public static func availableYears(from moments: [RecapMomentInput], calendar: Calendar) -> [Int] {
        Set(moments.filter(\.isEligible).compactMap { $0.resolvedDay(in: calendar)?.year }).sorted(by: >)
    }

    public static func build(
        year: Int, from moments: [RecapMomentInput],
        couple: RecapCouplePeople = RecapCouplePeople(), calendar: Calendar
    ) -> YearRecap? {
        let scored: [Scored] = moments.compactMap { m in
            guard m.isEligible, let d = m.resolvedDay(in: calendar), d.year == year else { return nil }
            return (m, d.month, d.day, highlightScore(m, couple: couple))
        }
        guard let cover = pickBest(from: scored) else { return nil }

        let byMonth = Dictionary(grouping: scored, by: \.month)
        let videoCount = scored.reduce(0) { $0 + ($1.moment.isVideo ? 1 : 0) }
        let sortedCities = rankedCities(in: scored)
        let canonicalCity = Dictionary(uniqueKeysWithValues: sortedCities.map { ($0.lowercased(), $0) })
        let orderedCities = scored
            .compactMap { item -> (month: Int, day: Int, captureDate: Date?, id: String, city: String)? in
                cleaned(item.moment.cityName).map {
                    (item.month, item.day, item.moment.captureDate, item.moment.id, canonicalCity[$0.lowercased()] ?? $0)
                }
            }
            .sorted { lhs, rhs in
                if (lhs.month, lhs.day) != (rhs.month, rhs.day) { return (lhs.month, lhs.day) < (rhs.month, rhs.day) }
                switch (lhs.captureDate, rhs.captureDate) {
                case let (l?, r?) where l != r: return l < r
                case (.some, .none): return true
                case (.none, .some): return false
                default: return lhs.id < rhs.id
                }
            }

        let months: [YearRecapMonthCard] = byMonth.keys.sorted().compactMap { month in
            guard let items = byMonth[month], let rep = pickBest(from: items) else { return nil }
            let photos = items.reduce(0) { $0 + ($1.moment.isVideo ? 0 : 1) }
            let rawPlace = cleaned(rep.moment.cityName) ?? rankedCities(in: items).first
            return YearRecapMonthCard(
                year: year, month: month, photoCount: photos, videoCount: items.count - photos,
                memoryCount: items.reduce(0) { $0 + $1.moment.memoryCount },
                season: YearRecapSeason.forMonth(month), representativePhotoID: rep.moment.id,
                highlightSnippet: firstSnippet(in: rep.moment, fallback: items),
                placeName: rawPlace.map { canonicalCity[$0.lowercased()] ?? $0 },
                chapterID: cleaned(rep.moment.chapterID), dayKey: rep.moment.formattedDayKey(in: calendar)
            )
        }
        let summary = YearRecapSummary(
            year: year, photoCount: scored.count - videoCount, videoCount: videoCount,
            chapterCount: Set(scored.compactMap { cleaned($0.moment.chapterID) }).count,
            countryCount: Set(scored.compactMap { cleaned($0.moment.countryKey)?.lowercased() }).count,
            cityCount: sortedCities.count,
            memoryCount: scored.reduce(0) { $0 + $1.moment.memoryCount },
            replyCount: scored.reduce(0) { $0 + $1.moment.totalReplyCount },
            cities: sortedCities, firstHighlightCity: orderedCities.first?.city, lastHighlightCity: orderedCities.last?.city
        )
        return YearRecap(
            summary: summary, coverPhotoID: cover.moment.id,
            months: months, seasonalHighlights: selectSeasonal(from: months, byMonth: byMonth)
        )
    }

    private static func highlightScore(_ m: RecapMomentInput, couple: RecapCouplePeople) -> Int {
        var score = (m.isVideo ? 0 : 40) + (couple.containsBoth(m.personIDs) ? 36 : (couple.containsPartner(m.personIDs) ? 14 : 0))
        score += (m.isOwnFavorite && m.isPartnerFavorite) ? 30 : ((m.isOwnFavorite || m.isPartnerFavorite) ? 14 : 0)
        score += (m.hasOwnMemory && m.hasPartnerMemory) ? 24 : ((m.hasOwnMemory || m.hasPartnerMemory) ? 12 : 0)
        return score + min(m.totalReplyCount, 3) * 4 + (m.isChapterCover ? 16 : 0) + (m.isPortrait ? 0 : 6)
    }

    private static func pickBest(from items: [Scored]) -> Scored? {
        items.max { l, r in
            l.score != r.score ? l.score < r.score
                : ((l.month, l.day) != (r.month, r.day) ? (l.month, l.day) < (r.month, r.day) : l.moment.id > r.moment.id)
        }
    }

    private static func selectSeasonal(from months: [YearRecapMonthCard], byMonth: [Int: [Scored]]) -> [YearRecapMonthCard] {
        var best: [YearRecapSeason: (card: YearRecapMonthCard, weight: Int)] = [:]
        for card in months {
            let weight = (byMonth[card.month]?.map(\.score).max() ?? 0) * 10
                + card.memoryCount * 5 + card.photoCount + card.videoCount
            if let cur = best[card.season], weight < cur.weight || (weight == cur.weight && card.month >= cur.card.month) { continue }
            best[card.season] = (card, weight)
        }
        return best.values.map(\.card).sorted { $0.month < $1.month }
    }

    private static func firstSnippet(in primary: RecapMomentInput, fallback items: [Scored]) -> String? {
        if let text = firstLine(primary.featuredMemoryText) { return text }
        let ordered = items.filter { $0.moment.id != primary.id }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.moment.id < $1.moment.id }
        for item in ordered {
            if let text = firstLine(item.moment.featuredMemoryText) { return text }
        }
        return nil
    }

    private static func firstLine(_ raw: String?) -> String? {
        guard let raw else { return nil }
        for line in raw.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t.count > 80 ? String(t.prefix(80)) + "…" : t }
        }
        return nil
    }

    private static func rankedCities(in items: [Scored]) -> [String] {
        var spellingsByKey: [String: [String: Int]] = [:]
        var totalsByKey: [String: Int] = [:]
        for item in items {
            guard let city = cleaned(item.moment.cityName) else { continue }
            let key = city.lowercased()
            totalsByKey[key, default: 0] += 1
            spellingsByKey[key, default: [:]][city, default: 0] += 1
        }
        let entries: [(display: String, total: Int)] = totalsByKey.compactMap { key, total in
            guard let spellings = spellingsByKey[key],
                  let display = spellings.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key })?.key else {
                return nil
            }
            return (display, total)
        }
        return entries.sorted {
            $0.total != $1.total ? $0.total > $1.total : $0.display.localizedStandardCompare($1.display) == .orderedAscending
        }.map(\.display)
    }

    private static func cleaned(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}
