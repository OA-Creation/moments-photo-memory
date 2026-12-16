import Foundation

/// Metadata stored alongside a photo's searchable text in `SearchCorpus` / `SearchIndex`.
public struct SearchPhotoMeta: Equatable, Sendable {
    /// Capture local day key (`"YYYY-MM-DD"`) in the photo's own capture time zone.
    public var dayKey: String?
    /// Whole-word-only folded tokens (EN/DE relation words and structured short
    /// pinyin initials). Matched ONLY on exact query-word equality, never as substrings.
    public var exactTokens: [String]
    public var isVideo: Bool
    public var isLivePhoto: Bool
    public var isFavorite: Bool
    public var hasWrittenMemory: Bool
    /// Number of leading entries in a photo's `texts` array that belong to
    /// high-signal primary fields (place, person, chapter/photo title, user tags).
    public var primaryTextCount: Int
    /// Number of entries immediately following primary fields that belong to
    /// memory bodies (photo/day/chapter/place memories). Any remaining entries
    /// are scored as comments/replies, visual scene tags, or expansions.
    public var memoryTextCount: Int

    public init(
        dayKey: String? = nil,
        exactTokens: [String] = [],
        isVideo: Bool = false,
        isLivePhoto: Bool = false,
        isFavorite: Bool = false,
        hasWrittenMemory: Bool = false,
        primaryTextCount: Int = 0,
        memoryTextCount: Int = 0
    ) {
        self.dayKey = dayKey
        self.exactTokens = exactTokens
        self.isVideo = isVideo
        self.isLivePhoto = isLivePhoto
        self.isFavorite = isFavorite
        self.hasWrittenMemory = hasWrittenMemory
        self.primaryTextCount = max(0, primaryTextCount)
        self.memoryTextCount = max(0, memoryTextCount)
    }

    public static let empty = SearchPhotoMeta()
}

/// Structured date constraint extracted from a natural-language query.
public enum SearchDateFilter: Equatable, Sendable {
    /// Inclusive calendar day range (`YYYYMMDD` integers, e.g. `20251201...20260228`).
    case range(start: Int32, end: Int32, fallbackText: String?)
    /// Specific calendar months (1...12), optionally restricted to a year.
    case months(Set<Int>, year: Int?, fallbackText: String?)
    /// Saturdays and Sundays based on each photo's local capture date.
    case weekends(fallbackText: String?)

    public func matches(packedDay: Int32) -> Bool {
        guard packedDay > 0 else { return false }
        switch self {
        case .range(let start, let end, _):
            return packedDay >= start && packedDay <= end
        case .months(let allowed, let year, _):
            let y = Int(packedDay / 10_000)
            let m = Int((packedDay / 100) % 100)
            if let year, y != year { return false }
            return allowed.contains(m)
        case .weekends:
            let y = Int(packedDay / 10_000)
            let m = Int((packedDay / 100) % 100)
            let d = Int(packedDay % 100)
            let weekday = Self.weekdaySakamoto(year: y, month: m, day: d) // 0=Sun, 6=Sat
            return weekday == 0 || weekday == 6
        }
    }

    public var fallbackText: String? {
        switch self {
        case .range(_, _, let text), .months(_, _, let text), .weekends(let text):
            return text
        }
    }

    /// Parses `"YYYY-MM-DD"` into packed `YYYYMMDD` `Int32` (0 if invalid).
    public static func pack(dayKey: String?) -> Int32 {
        guard let dayKey, dayKey.count >= 10 else { return 0 }
        let bytes = Array(dayKey.utf8)
        guard bytes[4] == 0x2D, bytes[7] == 0x2D else { return 0 }
        func digit(_ idx: Int) -> Int32? {
            let b = bytes[idx]
            guard b >= 0x30 && b <= 0x39 else { return nil }
            return Int32(b - 0x30)
        }
        guard let y1 = digit(0), let y2 = digit(1), let y3 = digit(2), let y4 = digit(3),
              let m1 = digit(5), let m2 = digit(6),
              let d1 = digit(8), let d2 = digit(9) else { return 0 }
        let year = y1 * 1000 + y2 * 100 + y3 * 10 + y4
        let month = m1 * 10 + m2
        let day = d1 * 10 + d2
        guard month >= 1 && month <= 12 && day >= 1 && day <= 31 else { return 0 }
        return year * 10_000 + month * 100 + day
    }

    /// Sakamoto's algorithm: 0 = Sunday, 1 = Monday, ..., 6 = Saturday.
    private static func weekdaySakamoto(year: Int, month: Int, day: Int) -> Int {
        let offsets = [0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4]
        var y = year
        if month < 3 { y -= 1 }
        return (y + y / 4 - y / 100 + y / 400 + offsets[month - 1] + day) % 7
    }
}

/// Implicit media/state facet parsed from a natural-language query.
/// Soft facet: matches a photo when either the metadata flag is true OR the
/// folded word appears in the photo's text.
public enum SearchFacet: Equatable, Sendable {
    case video(word: String)
    case livePhoto(word: String)
    case favorite(word: String)
    case hasWrittenMemory(word: String)

    public var word: String {
        switch self {
        case .video(let w), .livePhoto(let w), .favorite(let w), .hasWrittenMemory(let w):
            return w
        }
    }
}

/// One substantive query term. A photo matches a term if ANY of its
/// `alternatives` matches (where every token inside an alternative must match,
/// either as a text substring or as an exact whole-word token).
public struct SearchQueryTerm: Equatable, Sendable {
    public let raw: String
    public let alternatives: [[String]]

    public init(raw: String, alternatives: [[String]]) {
        self.raw = raw
        self.alternatives = alternatives
    }
}

/// Structured result of parsing a user's search query.
public struct ParsedSearchQuery: Equatable, Sendable {
    public let terms: [SearchQueryTerm]
    public let dateFilters: [SearchDateFilter]
    public let facets: [SearchFacet]

    public var isEmpty: Bool {
        terms.isEmpty && dateFilters.isEmpty && facets.isEmpty
    }
}

/// Pure, cross-platform multilingual natural-language search query parser.
///
/// Extracts:
/// - connector stop words (stripped only when other substantive clauses remain)
/// - absolute & relative dates/seasons/weekends (matched against `localDayKey`)
/// - soft media/state facets (`video`, `favorite`, `收藏`, `视频`, `实况`, `有回忆`)
/// - spaceless CJK compound segments (`"卡萨布兰卡日落"` -> `["卡萨布兰卡", "日落"]`)
public enum NaturalSearchQueryParser {
    public struct CalendarDay: Equatable, Sendable {
        public let year: Int
        public let month: Int
        public let day: Int

        public init(year: Int, month: Int, day: Int) {
            self.year = year
            self.month = month
            self.day = day
        }

        public static func today(calendar: Calendar = .current, now: Date = Date()) -> CalendarDay {
            let parts = calendar.dateComponents([.year, .month, .day], from: now)
            return CalendarDay(
                year: parts.year ?? 2026,
                month: parts.month ?? 1,
                day: parts.day ?? 1
            )
        }
    }

    public static func parse(_ query: String, referenceDay: CalendarDay? = nil) -> ParsedSearchQuery {
        let foldedWords = SearchFolding.words(of: query)
        guard !foldedWords.isEmpty else {
            return ParsedSearchQuery(terms: [], dateFilters: [], facets: [])
        }
        let today = referenceDay ?? CalendarDay.today()

        var dateFilters: [SearchDateFilter] = []
        var facets: [SearchFacet] = []
        var remaining: [String] = []

        var i = 0
        while i < foldedWords.count {
            let word = foldedWords[i]

            // 1. Two-word expressions (e.g. "Nov 2026", "last fall", "this year", "live photo")
            if i + 1 < foldedWords.count {
                let next = foldedWords[i + 1]
                if let filter = parseTwoWordDate(word, next, today: today) {
                    dateFilters.append(filter)
                    i += 2
                    continue
                }
                if word == "live" && (next == "photo" || next == "photos") {
                    facets.append(.livePhoto(word: "live photo"))
                    i += 2
                    continue
                }
            }

            // 2. Single-word date expressions (e.g. "2026", "2026-05", "2026/05",
            //    "2026年05月", "November", "Oktober", "去年冬天", "周末")
            if let filter = parseSingleWordDate(word, today: today) {
                dateFilters.append(filter)
                i += 1
                continue
            }

            // 3. Single-word soft facets
            if let facet = parseFacet(word) {
                facets.append(facet)
                i += 1
                continue
            }

            remaining.append(word)
            i += 1
        }

        // 4. Strip connector stop words ONLY when other substantive content exists
        //    (e.g. "Me and Sarah in Morocco" strips "and", "in"; bare "in" stays "in"!).
        let hasOtherClauses = !dateFilters.isEmpty || !facets.isEmpty
        let nonConnectors = remaining.filter { !connectorStopWords.contains($0) }
        let keptWords: [String]
        if !nonConnectors.isEmpty || hasOtherClauses {
            keptWords = nonConnectors
        } else {
            keptWords = remaining
        }

        // 5. Build terms, expanding spaceless CJK compound words while keeping
        //    the original word as the first alternative so exact phrases always hit.
        var terms: [SearchQueryTerm] = []
        for word in keptWords {
            if let segments = SearchTokenizer.segmentCJKCompound(word) {
                var subDateFilters: [SearchDateFilter] = []
                var subFacets: [SearchFacet] = []
                var subTerms: [String] = []
                for seg in segments {
                    if let d = parseSingleWordDate(seg, today: today) {
                        subDateFilters.append(d)
                    } else if let f = parseFacet(seg) {
                        subFacets.append(f)
                    } else if !connectorStopWords.contains(seg) {
                        subTerms.append(seg)
                    }
                }
                // If the compound embedded a date or facet (e.g. "摩洛哥视频" or
                // "去年冬天摩洛哥"), promote those clauses cleanly.
                if !subDateFilters.isEmpty || !subFacets.isEmpty {
                    dateFilters.append(contentsOf: subDateFilters)
                    facets.append(contentsOf: subFacets)
                    for sub in subTerms {
                        terms.append(SearchQueryTerm(raw: sub, alternatives: [[sub]]))
                    }
                    continue
                }
                if subTerms.count >= 2 {
                    terms.append(SearchQueryTerm(raw: word, alternatives: [[word], subTerms]))
                    continue
                } else if subTerms.count == 1 && subTerms[0] != word {
                    terms.append(SearchQueryTerm(raw: word, alternatives: [[word], subTerms]))
                    continue
                }
            }
            terms.append(SearchQueryTerm(raw: word, alternatives: [[word]]))
        }

        return ParsedSearchQuery(terms: terms, dateFilters: dateFilters, facets: facets)
    }

    // MARK: - Stop words & facets

    private static let connectorStopWords: Set<String> = [
        "and", "with", "in", "at", "on", "of", "&",
        "und", "mit",
        "和", "与", "跟", "在", "的"
    ]

    private static func parseFacet(_ word: String) -> SearchFacet? {
        switch word {
        case "视频", "video", "videos":
            return .video(word: word)
        case "实况", "实况照片", "livephoto":
            return .livePhoto(word: word)
        case "收藏", "红心", "favorite", "favorites", "favourite", "favourites", "starred", "favorit", "favoriten":
            return .favorite(word: word)
        case "有回忆", "written":
            return .hasWrittenMemory(word: word)
        default:
            return nil
        }
    }

    // MARK: - Date parsing

    private static func parseTwoWordDate(_ first: String, _ second: String, today: CalendarDay) -> SearchDateFilter? {
        // "<Month> <Year>" or "<Year> <Month>" (e.g. "Nov 2026", "November 2026", "Mai 2026")
        if let month = monthNumber(first), let year = parseYear(second) {
            return .range(start: pack(year, month, 1), end: pack(year, month, daysInMonth(year, month)), fallbackText: "\(first) \(second)")
        }
        if let year = parseYear(first), let month = monthNumber(second) {
            return .range(start: pack(year, month, 1), end: pack(year, month, daysInMonth(year, month)), fallbackText: "\(first) \(second)")
        }

        // Relative Chinese two-word month expressions ("去年 10月", "去年 十月", "今年 5月")
        if first == "去年" || first == "今年" {
            if second.hasSuffix("月"),
               let month = parseChineseOrArabicMonth(String(second.dropLast())) {
                let y = first == "去年" ? today.year - 1 : today.year
                return .range(start: pack(y, month, 1), end: pack(y, month, daysInMonth(y, month)), fallbackText: nil)
            }
        }

        // Relative English/German two-word month expressions ("last October", "this May", "letzten Oktober", "diesen Mai")
        if (first == "last" || first == "letzten"), let month = monthNumber(second) {
            let y = month >= today.month ? today.year - 1 : today.year
            return .range(start: pack(y, month, 1), end: pack(y, month, daysInMonth(y, month)), fallbackText: nil)
        }
        if (first == "this" || first == "diesen"), let month = monthNumber(second) {
            return .range(start: pack(today.year, month, 1), end: pack(today.year, month, daysInMonth(today.year, month)), fallbackText: nil)
        }

        // Relative English/German two-word dates
        let pair = "\(first) \(second)"
        switch pair {
        case "this year", "dieses jahr":
            return .range(start: pack(today.year, 1, 1), end: pack(today.year, 12, 31), fallbackText: nil)
        case "last year", "letztes jahr":
            let y = today.year - 1
            return .range(start: pack(y, 1, 1), end: pack(y, 12, 31), fallbackText: nil)
        case "this month", "diesen monat":
            return .range(start: pack(today.year, today.month, 1), end: pack(today.year, today.month, daysInMonth(today.year, today.month)), fallbackText: nil)
        case "last month", "letzten monat":
            let (y, m) = previousMonth(year: today.year, month: today.month)
            return .range(start: pack(y, m, 1), end: pack(y, m, daysInMonth(y, m)), fallbackText: nil)
        case "last week", "letzte woche":
            let end = shiftDays(today, by: -1)
            let start = shiftDays(today, by: -7)
            return .range(start: pack(start.year, start.month, start.day), end: pack(end.year, end.month, end.day), fallbackText: nil)
        case "last spring", "letzten fruhling":
            let y = today.year - 1
            return .range(start: pack(y, 3, 1), end: pack(y, 5, 31), fallbackText: nil)
        case "last summer", "letzten sommer":
            let y = today.year - 1
            return .range(start: pack(y, 6, 1), end: pack(y, 8, 31), fallbackText: nil)
        case "last fall", "last autumn", "letzten herbst":
            let y = today.year - 1
            return .range(start: pack(y, 9, 1), end: pack(y, 11, 30), fallbackText: nil)
        case "last winter", "letzten winter":
            let y = today.year - 1
            return .range(start: pack(y, 12, 1), end: pack(y + 1, 2, daysInMonth(y + 1, 2)), fallbackText: nil)
        case "this spring":
            return .range(start: pack(today.year, 3, 1), end: pack(today.year, 5, 31), fallbackText: nil)
        case "this summer":
            return .range(start: pack(today.year, 6, 1), end: pack(today.year, 8, 31), fallbackText: nil)
        case "this fall", "this autumn":
            return .range(start: pack(today.year, 9, 1), end: pack(today.year, 11, 30), fallbackText: nil)
        case "this winter":
            return .range(start: pack(today.year, 12, 1), end: pack(today.year + 1, 2, daysInMonth(today.year + 1, 2)), fallbackText: nil)
        default:
            return nil
        }
    }

    private static func parseSingleWordDate(_ word: String, today: CalendarDay) -> SearchDateFilter? {
        // 1. Bare 4-digit year ("2026")
        if let year = parseYear(word) {
            return .range(start: pack(year, 1, 1), end: pack(year, 12, 31), fallbackText: word)
        }

        // 2. Numeric YYYY-M / YYYY-MM / YYYY/M / YYYY/MM / YYYY.MM / YYYY-MM-DD / YYYY/M/D
        if let numeric = parseNumericDate(word) {
            return numeric
        }

        // 3. Chinese absolute & relative date ("2026年5月", "2026年05月", "2026年11月15日", "11月", "五月", "去年10月", "去年十月")
        if let chinese = parseChineseDate(word, today: today) {
            return chinese
        }

        // 4. Relative Chinese/English/German single-word dates & seasons
        switch word {
        case "今年":
            return .range(start: pack(today.year, 1, 1), end: pack(today.year, 12, 31), fallbackText: nil)
        case "去年":
            let y = today.year - 1
            return .range(start: pack(y, 1, 1), end: pack(y, 12, 31), fallbackText: nil)
        case "这个月", "本月":
            return .range(start: pack(today.year, today.month, 1), end: pack(today.year, today.month, daysInMonth(today.year, today.month)), fallbackText: nil)
        case "上个月", "上月":
            let (y, m) = previousMonth(year: today.year, month: today.month)
            return .range(start: pack(y, m, 1), end: pack(y, m, daysInMonth(y, m)), fallbackText: nil)
        case "上周":
            let end = shiftDays(today, by: -1)
            let start = shiftDays(today, by: -7)
            return .range(start: pack(start.year, start.month, start.day), end: pack(end.year, end.month, end.day), fallbackText: nil)
        case "昨天", "yesterday", "gestern":
            let yest = shiftDays(today, by: -1)
            let p = pack(yest.year, yest.month, yest.day)
            return .range(start: p, end: p, fallbackText: nil)
        case "去年春天", "去年春季":
            let y = today.year - 1
            return .range(start: pack(y, 3, 1), end: pack(y, 5, 31), fallbackText: nil)
        case "去年夏天", "去年夏季":
            let y = today.year - 1
            return .range(start: pack(y, 6, 1), end: pack(y, 8, 31), fallbackText: nil)
        case "去年秋天", "去年秋季":
            let y = today.year - 1
            return .range(start: pack(y, 9, 1), end: pack(y, 11, 30), fallbackText: nil)
        case "去年冬天", "去年冬季":
            let y = today.year - 1
            return .range(start: pack(y, 12, 1), end: pack(y + 1, 2, daysInMonth(y + 1, 2)), fallbackText: nil)
        case "今年春天", "今年春季":
            return .range(start: pack(today.year, 3, 1), end: pack(today.year, 5, 31), fallbackText: nil)
        case "今年夏天", "今年夏季":
            return .range(start: pack(today.year, 6, 1), end: pack(today.year, 8, 31), fallbackText: nil)
        case "今年秋天", "今年秋季":
            return .range(start: pack(today.year, 9, 1), end: pack(today.year, 11, 30), fallbackText: nil)
        case "今年冬天", "今年冬季":
            return .range(start: pack(today.year, 12, 1), end: pack(today.year + 1, 2, daysInMonth(today.year + 1, 2)), fallbackText: nil)
        case "春天", "春季", "spring", "fruhling":
            return .months([3, 4, 5], year: nil, fallbackText: word)
        case "夏天", "夏季", "summer", "sommer":
            return .months([6, 7, 8], year: nil, fallbackText: word)
        case "秋天", "秋季", "autumn", "fall", "herbst":
            return .months([9, 10, 11], year: nil, fallbackText: word)
        case "冬天", "冬季", "winter":
            return .months([12, 1, 2], year: nil, fallbackText: word)
        case "周末", "weekend", "wochenende":
            return .weekends(fallbackText: word)
        default:
            break
        }

        // 5. Standalone English/German month name ("November", "Nov", "Oktober", "May")
        if let month = monthNumber(word) {
            return .months([month], year: nil, fallbackText: word)
        }
        return nil
    }

    private static func parseYear(_ word: String) -> Int? {
        guard word.count == 4, let year = Int(word), year >= 1900 && year <= 2100 else { return nil }
        return year
    }

    private static func parseNumericDate(_ word: String) -> SearchDateFilter? {
        let separators: [Character] = ["-", "/", "."]
        for sep in separators where word.contains(sep) {
            let parts = word.split(separator: sep, omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2,
               let year = parseYear(parts[0]),
               let month = Int(parts[1]), month >= 1 && month <= 12 {
                return .range(start: pack(year, month, 1), end: pack(year, month, daysInMonth(year, month)), fallbackText: word)
            }
            if parts.count == 3,
               let year = parseYear(parts[0]),
               let month = Int(parts[1]), month >= 1 && month <= 12,
               let day = Int(parts[2]), day >= 1 && day <= daysInMonth(year, month) {
                let p = pack(year, month, day)
                return .range(start: p, end: p, fallbackText: word)
            }
        }
        return nil
    }

    private static func parseChineseDate(_ word: String, today: CalendarDay) -> SearchDateFilter? {
        // Relative Chinese year + month ("去年10月", "去年十月", "今年5月", "今年十二月")
        if word.hasPrefix("去年") || word.hasPrefix("今年") {
            let isLastYear = word.hasPrefix("去年")
            let rest = String(word.dropFirst(2))
            if rest.hasSuffix("月"),
               let month = parseChineseOrArabicMonth(String(rest.dropLast())) {
                let year = isLastYear ? today.year - 1 : today.year
                return .range(
                    start: pack(year, month, 1),
                    end: pack(year, month, daysInMonth(year, month)),
                    fallbackText: nil
                )
            }
        }
        // "2026年", "2026年5月", "2026年05月", "2026年11月15日", "2026年11月15号"
        if let yearIdx = word.firstIndex(of: "年") {
            let yearStr = String(word[..<yearIdx])
            guard let year = parseYear(yearStr) else { return nil }
            let rest = String(word[word.index(after: yearIdx)...])
            if rest.isEmpty {
                return .range(start: pack(year, 1, 1), end: pack(year, 12, 31), fallbackText: word)
            }
            if let monthIdx = rest.firstIndex(of: "月") {
                let monthStr = String(rest[..<monthIdx])
                guard let month = parseChineseOrArabicMonth(monthStr) else { return nil }
                let dayRest = String(rest[rest.index(after: monthIdx)...])
                if dayRest.isEmpty {
                    return .range(start: pack(year, month, 1), end: pack(year, month, daysInMonth(year, month)), fallbackText: word)
                }
                let dayStr = dayRest.replacingOccurrences(of: "日", with: "").replacingOccurrences(of: "号", with: "")
                if let day = Int(dayStr), day >= 1 && day <= daysInMonth(year, month) {
                    let p = pack(year, month, day)
                    return .range(start: p, end: p, fallbackText: word)
                }
            }
            return nil
        }
        // Standalone Chinese month: "11月", "05月", "五月", "十二月"
        if word.hasSuffix("月") {
            let prefix = String(word.dropLast())
            if let month = parseChineseOrArabicMonth(prefix) {
                return .months([month], year: nil, fallbackText: word)
            }
        }
        return nil
    }

    private static func parseChineseOrArabicMonth(_ text: String) -> Int? {
        if let value = Int(text), value >= 1 && value <= 12 { return value }
        switch text {
        case "一", "正": return 1
        case "二": return 2
        case "三": return 3
        case "四": return 4
        case "五": return 5
        case "六": return 6
        case "七": return 7
        case "八": return 8
        case "九": return 9
        case "十": return 10
        case "十一": return 11
        case "十二", "腊": return 12
        default: return nil
        }
    }

    private static func monthNumber(_ folded: String) -> Int? {
        switch folded {
        case "jan", "january", "januar": return 1
        case "feb", "february", "februar": return 2
        case "mar", "march", "marz": return 3
        case "apr", "april": return 4
        case "may", "mai": return 5
        case "jun", "june", "juni": return 6
        case "jul", "july", "juli": return 7
        case "aug", "august": return 8
        case "sep", "sept", "september": return 9
        case "oct", "october", "okt", "oktober": return 10
        case "nov", "november": return 11
        case "dec", "december", "dez", "dezember": return 12
        default: return nil
        }
    }

    private static func pack(_ year: Int, _ month: Int, _ day: Int) -> Int32 {
        Int32(year * 10_000 + month * 100 + day)
    }

    private static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    private static func daysInMonth(_ year: Int, _ month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return isLeapYear(year) ? 29 : 28
        default: return 30
        }
    }

    private static func previousMonth(year: Int, month: Int) -> (Int, Int) {
        month == 1 ? (year - 1, 12) : (year, month - 1)
    }

    private static func shiftDays(_ day: CalendarDay, by delta: Int) -> CalendarDay {
        var y = day.year
        var m = day.month
        var d = day.day + delta
        while d < 1 {
            (y, m) = previousMonth(year: y, month: m)
            d += daysInMonth(y, m)
        }
        while d > daysInMonth(y, m) {
            d -= daysInMonth(y, m)
            if m == 12 { y += 1; m = 1 } else { m += 1 }
        }
        return CalendarDay(year: y, month: m, day: d)
    }
}
