import Foundation

/// Output aspect ratios for a chapter story card (warm-paper external share image).
public enum StoryCardAspect: String, CaseIterable, Identifiable, Sendable {
    case story9x16, print4x5
    public var id: String { rawValue }
    public var pixelWidth: Int { 1_080 }
    public var pixelHeight: Int { self == .story9x16 ? 1_920 : 1_350 }
    public var aspectRatio: Double { Double(pixelWidth) / Double(pixelHeight) }
}

/// User-configurable options for rendering a chapter story card.
public struct StoryCardOptions: Equatable, Sendable {
    public var aspect: StoryCardAspect
    public var includesHighlightMemory: Bool
    /// Mirrors the couple default: partner writing on by default, can be switched off.
    public var includesPartnerWriting: Bool

    public init(aspect: StoryCardAspect = .story9x16, includesHighlightMemory: Bool = true, includesPartnerWriting: Bool = true) {
        self.aspect = aspect; self.includesHighlightMemory = includesHighlightMemory; self.includesPartnerWriting = includesPartnerWriting
    }
}

public struct StoryCardQuoteCandidate: Equatable, Sendable {
    public var text: String
    public var isOwn: Bool
    public var isChapterMemory: Bool

    public init(text: String, isOwn: Bool, isChapterMemory: Bool = false) {
        self.text = text; self.isOwn = isOwn; self.isChapterMemory = isChapterMemory
    }
}

public struct StoryCardInput: Equatable, Sendable {
    public var title, dateRangeText, statsText, myName, partnerName: String
    /// Coarse city or chapter place name only; never exact coordinates.
    public var placeName: String?
    public var quotes: [StoryCardQuoteCandidate]

    public init(
        title: String, dateRangeText: String = "", statsText: String = "",
        placeName: String? = nil, myName: String = "", partnerName: String = "",
        quotes: [StoryCardQuoteCandidate] = []
    ) {
        self.title = title; self.dateRangeText = dateRangeText; self.statsText = statsText
        self.placeName = placeName; self.myName = myName; self.partnerName = partnerName; self.quotes = quotes
    }
}

public struct StoryCardModel: Equatable, Sendable {
    public var aspect: StoryCardAspect
    public var title, subtitle, footerMeta: String
    public var quote, quoteAuthor: String?
    public var quoteIsOwn: Bool
}

/// Pure planner selecting the chapter story card's typography payload without UI dependencies.
public enum StoryCardPlan {
    public static let maxQuoteCharacters = 140

    public static func build(input: StoryCardInput, options: StoryCardOptions = StoryCardOptions()) -> StoryCardModel {
        let subtitle = [input.dateRangeText, input.statsText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " · ")
        let eligible = input.quotes.compactMap { q -> StoryCardQuoteCandidate? in
            let text = q.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, options.includesPartnerWriting || q.isOwn else { return nil }
            return StoryCardQuoteCandidate(text: text, isOwn: q.isOwn, isChapterMemory: q.isChapterMemory)
        }
        let chosen = options.includesHighlightMemory ? (eligible.first(where: \.isChapterMemory) ?? eligible.first) : nil
        let mine = input.myName.trimmingCharacters(in: .whitespacesAndNewlines)
        let partner = options.includesPartnerWriting ? input.partnerName.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let author = chosen.flatMap { q -> String? in let n = q.isOwn ? mine : partner; return n.isEmpty ? nil : n }
        let names = [mine, partner].filter { !$0.isEmpty }.joined(separator: " & ")
        let place = input.placeName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return StoryCardModel(
            aspect: options.aspect,
            title: input.title.trimmingCharacters(in: .whitespacesAndNewlines),
            subtitle: subtitle,
            footerMeta: [place, names].filter { !$0.isEmpty }.joined(separator: " · "),
            quote: chosen.map { truncated($0.text, limit: maxQuoteCharacters) },
            quoteAuthor: author,
            quoteIsOwn: chosen?.isOwn ?? true
        )
    }

    public static func hasAnyQuote(in input: StoryCardInput, includePartner: Bool) -> Bool {
        input.quotes.contains { (includePartner || $0.isOwn) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func truncated(_ text: String, limit: Int) -> String {
        let single = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard single.count > limit else { return single }
        return String(single.prefix(max(1, limit - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }
}
