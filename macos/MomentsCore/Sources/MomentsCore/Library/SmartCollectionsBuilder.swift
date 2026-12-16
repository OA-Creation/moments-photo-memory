import Foundation

// Three zero-maintenance automatic collections computed locally on device:
// "The Two of Us", "Both Favorited", and "Full of Stories".
// Copy keys, display order, and story rules live in `SmartCollectionsPolicy`.

public enum SmartCollectionKind: String, CaseIterable, Hashable, Sendable, Identifiable {
    case bothOfUsInFrame, bothFavorited, fullOfStories
    public var id: String { rawValue }
}

public struct SmartCollectionCopy: Equatable, Hashable, Sendable {
    public var stringTable, titleKey, subtitleKey, emptyMessageKey: String
    public init(stringTable: String = "Review", titleKey: String, subtitleKey: String, emptyMessageKey: String) {
        self.stringTable = stringTable; self.titleKey = titleKey
        self.subtitleKey = subtitleKey; self.emptyMessageKey = emptyMessageKey
    }
}

/// Centralized policy and warm copy map for the three automatic collections.
public struct SmartCollectionsPolicy: Equatable, Hashable, Sendable {
    public static let `default` = SmartCollectionsPolicy()
    public static let defaultCopyByKind: [SmartCollectionKind: SmartCollectionCopy] = [
        .bothOfUsInFrame: SmartCollectionCopy(
            titleKey: "The Two of Us", subtitleKey: "Photos of both of you, year by year",
            emptyMessageKey: "Tag yourself and your sweetheart in People to gather photos of you two together."
        ),
        .bothFavorited: SmartCollectionCopy(
            titleKey: "Both Favorited", subtitleKey: "Moments you both gave a heart",
            emptyMessageKey: "Moments you both favorite will gather here on their own."
        ),
        .fullOfStories: SmartCollectionCopy(
            titleKey: "Full of Stories", subtitleKey: "Memories written together and replies back and forth",
            emptyMessageKey: "Photos where you both write memories or reply to each other will appear here."
        ),
    ]

    public var order: [SmartCollectionKind]
    public var requireTwoPersonStory: Bool
    public var minimumRepliesForSingleAuthorStory: Int
    public var copyByKind: [SmartCollectionKind: SmartCollectionCopy]

    public init(
        order: [SmartCollectionKind] = [.bothOfUsInFrame, .bothFavorited, .fullOfStories],
        requireTwoPersonStory: Bool = true, minimumRepliesForSingleAuthorStory: Int = 2,
        copyByKind: [SmartCollectionKind: SmartCollectionCopy] = Self.defaultCopyByKind
    ) {
        self.order = order; self.requireTwoPersonStory = requireTwoPersonStory
        self.minimumRepliesForSingleAuthorStory = max(1, minimumRepliesForSingleAuthorStory)
        self.copyByKind = copyByKind
    }

    public func copy(for kind: SmartCollectionKind) -> SmartCollectionCopy {
        copyByKind[kind] ?? Self.defaultCopyByKind[kind]
            ?? SmartCollectionCopy(titleKey: kind.rawValue, subtitleKey: "", emptyMessageKey: "")
    }
}

public enum SmartCollectionEmptyReason: Equatable, Hashable, Sendable {
    case none, coupleRelationsNotSet, noMatchingMoments
}

public struct SmartCollectionYearSection: Equatable, Hashable, Sendable, Identifiable {
    public var id: Int { year }
    public let year: Int
    public let photoIDs: [String]
}

public struct SmartCollectionResult: Equatable, Hashable, Sendable, Identifiable {
    public var id: SmartCollectionKind { kind }
    public let kind: SmartCollectionKind
    public let copy: SmartCollectionCopy
    public let photoIDs: [String]
    public let yearSections: [SmartCollectionYearSection]
    public let coverPhotoID: String?
    public let emptyReason: SmartCollectionEmptyReason
    public var count: Int { photoIDs.count }
    public var isEmpty: Bool { photoIDs.isEmpty }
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
            return SmartCollectionResult(kind: kind, copy: copy, photoIDs: [], yearSections: [], coverPhotoID: nil, emptyReason: .coupleRelationsNotSet)
        }
        let matched: [(moment: RecapMomentInput, day: (year: Int, month: Int, day: Int)?)] = moments.compactMap { m in
            guard m.isEligible, matches(kind, moment: m, couple: couple, policy: policy) else { return nil }
            let day = m.resolvedDay(in: calendar)
            if let year, day?.year != year { return nil }
            return (m, day)
        }.sorted(by: newestFirst)

        let grouped = Dictionary(grouping: matched.compactMap { e in e.day.map { ($0.year, e.moment.id) } }, by: \.0)
        let sections = grouped.keys.sorted(by: >).map {
            SmartCollectionYearSection(year: $0, photoIDs: (grouped[$0] ?? []).map(\.1))
        }
        let ids = matched.map(\.moment.id)
        let cover = matched.first(where: { !$0.moment.isVideo })?.moment.id ?? ids.first
        return SmartCollectionResult(
            kind: kind, copy: copy, photoIDs: ids, yearSections: sections,
            coverPhotoID: cover, emptyReason: ids.isEmpty ? .noMatchingMoments : .none
        )
    }

    private static func matches(_ kind: SmartCollectionKind, moment m: RecapMomentInput, couple: RecapCouplePeople, policy: SmartCollectionsPolicy) -> Bool {
        switch kind {
        case .bothOfUsInFrame: return couple.containsBoth(m.personIDs)
        case .bothFavorited: return m.isOwnFavorite && m.isPartnerFavorite
        case .fullOfStories:
            if m.hasOwnMemory && m.hasPartnerMemory { return true }
            if (m.hasOwnMemory && m.partnerReplyCount > 0) || (m.hasPartnerMemory && m.ownReplyCount > 0) { return true }
            return !policy.requireTwoPersonStory && (m.hasOwnMemory || m.hasPartnerMemory) && m.totalReplyCount >= policy.minimumRepliesForSingleAuthorStory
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
