import Foundation

/// A single restrained entity suggestion shown below the Library search bar
/// while typing (`Person`, `PersonRelation`, `Place`, or `Chapter`).
public struct SearchSuggestion: Identifiable, Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case person
        case relation
        case place
        case chapter
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let subtitle: String?
    public let queryText: String
    public let personID: String?

    public init(
        id: String,
        kind: Kind,
        title: String,
        subtitle: String? = nil,
        queryText: String,
        personID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.queryText = queryText
        self.personID = personID
    }
}

/// Pure, cross-platform autocomplete matcher returning at most `limit` (4)
/// high-confidence entity suggestions for a non-empty search query.
public enum SearchAutocomplete {
    /// Hard upper bound for visible autocomplete pills to keep the Paper chrome calm.
    public static let defaultLimit = 4

    public struct Candidate: Equatable, Sendable {
        public let id: String
        public let kind: SearchSuggestion.Kind
        public let title: String
        public let subtitle: String?
        public let queryText: String
        /// Additional folded/unfolded search terms (e.g. relation synonyms,
        /// trilingual country names, or short pinyin) that can match the query.
        public let matchTerms: [String]
        /// Higher weight breaks ties (e.g. photo count of a person or place).
        public let weight: Int
        public let personID: String?

        public init(
            id: String,
            kind: SearchSuggestion.Kind,
            title: String,
            subtitle: String? = nil,
            queryText: String,
            matchTerms: [String] = [],
            weight: Int = 0,
            personID: String? = nil
        ) {
            self.id = id
            self.kind = kind
            self.title = title
            self.subtitle = subtitle
            self.queryText = queryText
            self.matchTerms = matchTerms
            self.weight = weight
            self.personID = personID
        }
    }

    /// Returns up to `limit` matching entity pills for `query`.
    ///
    /// - Empty or whitespace-only queries return `[]`.
    /// - Candidates whose `queryText` already equals the trimmed query (folded)
    ///   are omitted so clicking a pill cleanly dismisses the completed item.
    /// - Supports case/diacritic/Traditional-Simplified folding as well as
    ///   controlled pinyin full/initials matching on short entity titles.
    public static func suggestions(
        for query: String,
        candidates: [Candidate],
        limit: Int = defaultLimit
    ) -> [SearchSuggestion] {
        guard limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let foldedQuery = SearchFolding.fold(trimmed)
        guard !foldedQuery.isEmpty else { return [] }

        var scored: [(candidate: Candidate, score: Int)] = []
        var seenQueries = Set<String>()

        for candidate in candidates {
            let foldedQueryText = SearchFolding.fold(candidate.queryText)
            guard !foldedQueryText.isEmpty, foldedQueryText != foldedQuery else { continue }
            guard let score = matchScore(foldedQuery: foldedQuery, candidate: candidate) else { continue }
            scored.append((candidate, score))
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let lhsRank = kindPriority(lhs.candidate.kind)
            let rhsRank = kindPriority(rhs.candidate.kind)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            if lhs.candidate.weight != rhs.candidate.weight { return lhs.candidate.weight > rhs.candidate.weight }
            return lhs.candidate.title.localizedCaseInsensitiveCompare(rhs.candidate.title) == .orderedAscending
        }

        var results: [SearchSuggestion] = []
        results.reserveCapacity(min(limit, scored.count))
        for item in scored {
            let key = "\(item.candidate.kind.rawValue)|\(SearchFolding.fold(item.candidate.queryText))"
            guard seenQueries.insert(key).inserted else { continue }
            results.append(SearchSuggestion(
                id: item.candidate.id,
                kind: item.candidate.kind,
                title: item.candidate.title,
                subtitle: item.candidate.subtitle,
                queryText: item.candidate.queryText,
                personID: item.candidate.personID
            ))
            if results.count >= limit { break }
        }
        return results
    }

    private static func kindPriority(_ kind: SearchSuggestion.Kind) -> Int {
        switch kind {
        case .person: return 0
        case .relation: return 1
        case .place: return 2
        case .chapter: return 3
        }
    }

    private static func matchScore(foldedQuery: String, candidate: Candidate) -> Int? {
        let foldedTitle = SearchFolding.fold(candidate.title)
        if !foldedTitle.isEmpty {
            if foldedTitle == foldedQuery { return 120 }
            if foldedTitle.hasPrefix(foldedQuery) { return 100 }
            if foldedTitle.contains(foldedQuery) { return 80 }
            if let pinyin = SearchPinyin.expand(candidate.title) {
                if pinyin.full == foldedQuery { return 90 }
                if pinyin.full.hasPrefix(foldedQuery) { return 75 }
                if let initials = pinyin.initials, initials == foldedQuery { return 85 }
                if let initials = pinyin.initials, initials.hasPrefix(foldedQuery), foldedQuery.count >= 2 { return 70 }
            }
        }

        var bestTermScore: Int?
        for term in candidate.matchTerms {
            let folded = SearchFolding.fold(term)
            guard !folded.isEmpty else { continue }
            let candidateScore: Int?
            if folded == foldedQuery {
                candidateScore = 95
            } else if folded.hasPrefix(foldedQuery) {
                candidateScore = 82
            } else if foldedQuery.count >= 2 && folded.contains(foldedQuery) {
                candidateScore = 65
            } else {
                candidateScore = nil
            }
            if let candidateScore, bestTermScore.map({ candidateScore > $0 }) ?? true {
                bestTermScore = candidateScore
            }
        }
        return bestTermScore
    }
}
