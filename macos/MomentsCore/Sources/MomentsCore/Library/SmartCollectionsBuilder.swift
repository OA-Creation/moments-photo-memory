import Foundation

// Three zero-maintenance automatic collections computed locally on device:
// "The Two of Us", "Both Favorited", and "Full of Stories".
// Copy keys, display order, and story rules live in `SmartCollectionsPolicy`.

public enum SmartCollectionKind: String, CaseIterable, Hashable, Sendable, Identifiable {
    case bothOfUsInFrame, bothFavorited, fullOfStories
    public var id: String { rawValue }
}

public struct SmartCollectionCopy: Hashable, Sendable {
    public var stringTable, titleKey, subtitleKey, emptyMessageKey: String
    public var setupRequiredMessageKey: String?

    public init(
        stringTable: String = "Review",
        titleKey: String, subtitleKey: String,
        emptyMessageKey: String, setupRequiredMessageKey: String? = nil
    ) {
        self.stringTable = stringTable
        self.titleKey = titleKey
        self.subtitleKey = subtitleKey
        self.emptyMessageKey = emptyMessageKey
        self.setupRequiredMessageKey = setupRequiredMessageKey
    }

    public func emptyMessageKey(for reason: SmartCollectionEmptyReason) -> String? {
        switch reason {
        case .none: return nil
        case .coupleRelationsNotSet: return setupRequiredMessageKey ?? emptyMessageKey
        case .noMatchingMoments: return emptyMessageKey
        }
    }
}

/// Centralized policy and warm copy map for the three automatic collections.
public struct SmartCollectionsPolicy: Hashable, Sendable {
    public static let `default` = SmartCollectionsPolicy()

    public static func defaultCopy(for kind: SmartCollectionKind) -> SmartCollectionCopy {
        switch kind {
        case .bothOfUsInFrame:
            return SmartCollectionCopy(
                titleKey: "The Two of Us",
                subtitleKey: "Photos of both of you, year by year",
                emptyMessageKey: "Photos with both of you in frame will gather here on their own.",
                setupRequiredMessageKey: "Once you’re both named in People, photos of the two of you will gather here."
            )
        case .bothFavorited:
            return SmartCollectionCopy(
                titleKey: "Both Favorited",
                subtitleKey: "Moments you both gave a heart",
                emptyMessageKey: "Moments you both favorite will gather here on their own."
            )
        case .fullOfStories:
            return SmartCollectionCopy(
                titleKey: "Full of Stories",
                subtitleKey: "Memories written together and replies back and forth",
                emptyMessageKey: "Photos where you both write memories or reply to each other will appear here."
            )
        }
    }

    public var order: [SmartCollectionKind] = [.bothOfUsInFrame, .bothFavorited, .fullOfStories]
    public var requireTwoPersonStory = true
    public var minimumRepliesForSingleAuthorStory = 2
    public var copyByKind: [SmartCollectionKind: SmartCollectionCopy] = Dictionary(
        uniqueKeysWithValues: SmartCollectionKind.allCases.map { ($0, Self.defaultCopy(for: $0)) }
    )

    public init() {}

    public func copy(for kind: SmartCollectionKind) -> SmartCollectionCopy {
        copyByKind[kind] ?? Self.defaultCopy(for: kind)
    }
}

public enum SmartCollectionEmptyReason: Hashable, Sendable {
    case none, coupleRelationsNotSet, noMatchingMoments
}

public struct SmartCollectionYearSection: Hashable, Sendable, Identifiable {
    public var id: Int { year ?? Int.min }
    /// Calendar year, or `nil` for undated moments (placed last).
    public let year: Int?
    public let photoIDs: [String]
}

public struct SmartCollectionResult: Hashable, Sendable, Identifiable {
    public var id: SmartCollectionKind { kind }
    public let kind: SmartCollectionKind
    public let copy: SmartCollectionCopy
    public let photoIDs: [String]
    public let yearSections: [SmartCollectionYearSection]
    public let coverPhotoID: String?
    public let emptyReason: SmartCollectionEmptyReason
    public var count: Int { photoIDs.count }
    public var isEmpty: Bool { photoIDs.isEmpty }
    public var emptyMessageKey: String? { copy.emptyMessageKey(for: emptyReason) }
}

/// Builds the three automatic collections locally from plain moment records.
public enum SmartCollectionsBuilder {
    public static func buildAll(
        from moments: [RecapMomentInput], couple: RecapCouplePeople,
        year: Int? = nil, calendar: Calendar, policy: SmartCollectionsPolicy = .default
    ) -> [SmartCollectionResult] {
        policy.order.map { build($0, from: moments, couple: couple, year: year, calendar: calendar, policy: policy) }
    }

    public static func build(
        _ kind: SmartCollectionKind, from moments: [RecapMomentInput], couple: RecapCouplePeople,
        year: Int? = nil, calendar: Calendar, policy: SmartCollectionsPolicy = .default
    ) -> SmartCollectionResult {
        let copy = policy.copy(for: kind)
        if kind == .bothOfUsInFrame && !couple.hasDistinctCouple {
            return SmartCollectionResult(
                kind: kind, copy: copy, photoIDs: [], yearSections: [],
                coverPhotoID: nil, emptyReason: .coupleRelationsNotSet
            )
        }
        let matched: [(moment: RecapMomentInput, day: (year: Int, month: Int, day: Int)?)] = moments.compactMap { m in
            guard m.isEligible, matches(kind, moment: m, couple: couple, policy: policy) else { return nil }
            let day = m.resolvedDay(in: calendar)
            if let year, day?.year != year { return nil }
            return (m, day)
        }.sorted(by: newestFirst)

        let dated = Dictionary(grouping: matched.compactMap { e in e.day.map { ($0.year, e.moment.id) } }, by: \.0)
        var sections = dated.keys.sorted(by: >).map {
            SmartCollectionYearSection(year: $0, photoIDs: (dated[$0] ?? []).map(\.1))
        }
        let undatedIDs = matched.filter { $0.day == nil }.map(\.moment.id)
        if !undatedIDs.isEmpty {
            sections.append(SmartCollectionYearSection(year: nil, photoIDs: undatedIDs))
        }
        let ids = matched.map(\.moment.id)
        let cover = matched.first(where: { !$0.moment.isVideo })?.moment.id ?? ids.first
        return SmartCollectionResult(
            kind: kind, copy: copy, photoIDs: ids, yearSections: sections,
            coverPhotoID: cover, emptyReason: ids.isEmpty ? .noMatchingMoments : .none
        )
    }

    private static func matches(
        _ kind: SmartCollectionKind, moment m: RecapMomentInput,
        couple: RecapCouplePeople, policy: SmartCollectionsPolicy
    ) -> Bool {
        switch kind {
        case .bothOfUsInFrame: return couple.containsBoth(m.personIDs)
        case .bothFavorited: return m.isOwnFavorite && m.isPartnerFavorite
        case .fullOfStories:
            if m.hasOwnMemory && m.hasPartnerMemory { return true }
            if (m.hasOwnMemory && m.partnerReplyCount > 0) || (m.hasPartnerMemory && m.ownReplyCount > 0) { return true }
            return !policy.requireTwoPersonStory && (m.hasOwnMemory || m.hasPartnerMemory)
                && m.totalReplyCount >= max(1, policy.minimumRepliesForSingleAuthorStory)
        }
    }

    private static func newestFirst(
        _ lhs: (moment: RecapMomentInput, day: (year: Int, month: Int, day: Int)?),
        _ rhs: (moment: RecapMomentInput, day: (year: Int, month: Int, day: Int)?)
    ) -> Bool {
        switch (lhs.day, rhs.day) {
        case let (l?, r?) where l != r: return l > r
        case (.some, .none): return true
        case (.none, .some): return false
        default: break
        }
        switch (lhs.moment.captureDate, rhs.moment.captureDate) {
        case let (l?, r?) where l != r: return r < l
        case (.some, .none): return true
        case (.none, .some): return false
        default: return lhs.moment.id < rhs.moment.id
        }
    }
}
