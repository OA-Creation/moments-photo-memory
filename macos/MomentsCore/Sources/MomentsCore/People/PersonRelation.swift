import Foundation

/// What a person is to whoever uses this Mac: themselves ("me"), their
/// sweetheart, family, a friend… One of the built-in choices, or the
/// person's own words. Like the person's name, it is kept on this Mac only:
/// a relation is relative (her younger brother is not his), so each Mac has
/// its own.
public enum PersonRelation: Hashable, Sendable {
    case kind(Kind)
    /// Words typed into "Write your own…", as written.
    case custom(String)

    public enum Kind: String, CaseIterable, Sendable {
        case me
        case partner
        case father
        case mother
        case olderBrother
        case olderSister
        case youngerBrother
        case youngerSister
        case friend
        case bestFriend
        case classmate
        case colleague

        /// The family choices, in menu order.
        public static let family: [Kind] = [.father, .mother, .olderBrother, .olderSister, .youngerBrother, .youngerSister]
        /// The friends-and-others choices, in menu order.
        public static let others: [Kind] = [.friend, .bestFriend, .classmate, .colleague]
    }

    /// "Me" and the sweetheart are one person each on a Mac; every other
    /// relation can be anyone's.
    public enum Role: Hashable, Sendable {
        case me
        case partner
        case other
    }

    public var role: Role {
        switch self {
        case .kind(.me):
            return .me
        case .kind(.partner):
            return .partner
        case .kind:
            return .other
        case .custom(let text):
            // "老婆" or "boyfriend" typed by hand still means the sweetheart.
            guard let kind = Self.kind(matching: text) else { return .other }
            switch kind {
            case .me: return .me
            case .partner: return .partner
            default: return .other
            }
        }
    }

    // MARK: Stored form

    private static let customPrefix = "text:"

    /// How the relation is kept: a built-in choice by its name, typed words
    /// behind "text:", so a typed "friend" never turns into the choice.
    public var storedValue: String {
        switch self {
        case .kind(let kind): return kind.rawValue
        case .custom(let text): return Self.customPrefix + text
        }
    }

    public init?(storedValue: String) {
        if storedValue.hasPrefix(Self.customPrefix) {
            let text = String(storedValue.dropFirst(Self.customPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            self = .custom(text)
        } else if let kind = Kind(rawValue: storedValue) {
            self = .kind(kind)
        } else {
            return nil
        }
    }

    /// Words typed into "Write your own…": the built-in choice when they are
    /// its name in any of the app's languages ("妈妈", "Mom", "Mama"), else
    /// the words as written ("室友", "老婆"). Nil for nothing but spaces.
    public init?(typed: String) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let folded = SearchFolding.fold(text)
        if let kind = Kind.allCases.first(where: { (kind: Kind) -> Bool in
            Self.labels(of: kind).contains { (label: String) -> Bool in SearchFolding.fold(label) == folded }
        }) {
            self = .kind(kind)
        } else {
            self = .custom(text)
        }
    }

    /// The relation a person's name already says: a person named "我" is
    /// the one using this Mac, one named "妈妈" or "老婆" is that. Only a
    /// name that is nothing but such a word counts.
    public static func inferred(fromName name: String) -> PersonRelation? {
        kind(matching: name).map { (kind: Kind) -> PersonRelation in .kind(kind) }
    }

    // MARK: Words

    /// The built-in choice a word is a name or a common word for.
    static func kind(matching text: String) -> Kind? {
        let folded = SearchFolding.fold(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !folded.isEmpty else { return nil }
        return Kind.allCases.first { (kind: Kind) -> Bool in
            (labels(of: kind) + synonyms(of: kind)).contains { (word: String) -> Bool in SearchFolding.fold(word) == folded }
        }
    }

    /// The choice's name in the app's languages (Chinese, English, German).
    /// The app shows its own translated label; these are for matching.
    public static func labels(of kind: Kind) -> [String] {
        switch kind {
        case .me: return ["我", "Me", "Ich"]
        case .partner: return ["恋人", "Sweetheart", "Partner/in"]
        case .father: return ["爸爸", "Dad", "Papa"]
        case .mother: return ["妈妈", "Mom", "Mama"]
        case .olderBrother: return ["哥哥", "Older brother", "Älterer Bruder"]
        case .olderSister: return ["姐姐", "Older sister", "Ältere Schwester"]
        case .youngerBrother: return ["弟弟", "Younger brother", "Jüngerer Bruder"]
        case .youngerSister: return ["妹妹", "Younger sister", "Jüngere Schwester"]
        case .friend: return ["朋友", "Friend", "Freund/in"]
        case .bestFriend: return ["闺蜜", "Best friend", "Beste Freundin"]
        case .classmate: return ["同学", "Classmate", "Klassenkamerad/in"]
        case .colleague: return ["同事", "Colleague", "Kolleg/in"]
        }
    }

    /// Other common words for the same choice, which a name or typed words
    /// may use ("对象", "老婆", "boyfriend" for the sweetheart).
    static func synonyms(of kind: Kind) -> [String] {
        switch kind {
        case .me: return ["我自己", "自己", "本人", "myself"]
        case .partner:
            return ["对象", "爱人", "伴侣", "另一半", "老婆", "老公", "媳妇", "男朋友", "女朋友", "男友", "女友",
                    "partner", "boyfriend", "girlfriend", "husband", "wife", "Partnerin", "Ehemann", "Ehefrau"]
        case .father: return ["父亲", "老爸", "father", "Vater"]
        case .mother: return ["母亲", "老妈", "mother", "mum", "Mutter"]
        case .olderBrother: return ["老哥"]
        case .olderSister: return ["老姐"]
        case .youngerBrother: return ["老弟"]
        case .youngerSister: return ["老妹"]
        case .friend: return ["好友", "Freund", "Freundin"]
        case .bestFriend: return ["闺密", "好闺蜜", "死党", "bestie", "Bester Freund"]
        case .classmate: return ["老同学", "Klassenkamerad", "Klassenkameradin"]
        case .colleague: return ["coworker", "Kollege", "Kollegin"]
        }
    }

    /// Words that find this person's photos in a search, besides their
    /// name: the relation's Chinese words. A best friend is found as a
    /// friend too, family as "家人". Search finds a word inside longer text,
    /// so the English and German words are left out: "in" would find every
    /// "Freund/in", "her" every "mother". The app adds the label in the
    /// Mac's own language.
    public var searchWords: [String] {
        var words: [String] = []
        switch self {
        case .kind(let kind):
            words = Self.chineseWords(of: kind)
            if kind == .bestFriend { words += Self.chineseWords(of: .friend) }
            if Kind.family.contains(kind) { words.append(Self.familyWord) }
        case .custom(let text):
            words = [text]
            switch role {
            case .me: words += Self.chineseWords(of: .me)
            case .partner: words += Self.chineseWords(of: .partner)
            case .other: break
            }
        }
        var seen = Set<String>()
        return words.filter { (word: String) -> Bool in seen.insert(SearchFolding.fold(word)).inserted }
    }

    /// The choice's Chinese label and the Chinese ones of its common words,
    /// leaving out any word that holds another choice's label: "男朋友" holds
    /// "朋友", so it would make a search for friends find the sweetheart.
    static func chineseWords(of kind: Kind) -> [String] {
        let otherLabels: [String] = Kind.allCases
            .filter { (other: Kind) -> Bool in other != kind }
            .map { (other: Kind) -> String in chineseLabel(of: other) }
        let all: [String] = labels(of: kind) + synonyms(of: kind)
        return all.filter { (word: String) -> Bool in
            let isChinese: Bool = word.unicodeScalars.contains { (scalar: Unicode.Scalar) -> Bool in scalar.properties.isIdeographic }
            return isChinese && !otherLabels.contains { (label: String) -> Bool in word.contains(label) }
        }
    }

    /// The choice's Chinese label, the first of `labels(of:)`.
    static func chineseLabel(of kind: Kind) -> String {
        labels(of: kind).first ?? ""
    }

    /// English and German relation labels and synonyms matched only on whole
    /// query-word boundaries (never as substrings inside longer words), so
    /// searching "Mom", "wife", "family", "Freund" or "Mutter" works with zero
    /// false positives on "in", "her" or "ich".
    public var wordBoundarySearchWords: [String] {
        var words: [String] = []
        switch self {
        case .kind(let kind):
            words = Self.latinWords(of: kind)
            if kind == .bestFriend { words += Self.latinWords(of: .friend) }
            if Kind.family.contains(kind) { words += ["family", "familie"] }
        case .custom(let text):
            switch role {
            case .me: words += Self.latinWords(of: .me)
            case .partner: words += Self.latinWords(of: .partner)
            case .other:
                if !text.unicodeScalars.contains(where: { $0.properties.isIdeographic }) {
                    words.append(text)
                }
            }
        }
        var seen = Set<String>()
        return words.compactMap { raw -> String? in
            let folded = SearchFolding.fold(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !folded.isEmpty, seen.insert(folded).inserted else { return nil }
            return folded
        }
    }

    /// Non-Chinese labels and synonyms for `kind`, expanding German gendered
    /// slash forms ("Freund/in" -> ["Freund", "Freundin"]) so the bare suffix
    /// "in" is never indexed.
    static func latinWords(of kind: Kind) -> [String] {
        let all: [String] = labels(of: kind) + synonyms(of: kind)
        var result: [String] = []
        for word in all {
            guard !word.unicodeScalars.contains(where: { $0.properties.isIdeographic }) else { continue }
            if let slash = word.firstIndex(of: "/") {
                let stem = String(word[..<slash])
                let suffix = String(word[word.index(after: slash)...])
                if !stem.isEmpty { result.append(stem) }
                if !stem.isEmpty && !suffix.isEmpty { result.append(stem + suffix) }
            } else {
                result.append(word)
            }
        }
        return result
    }

    static let familyWord = "家人"

    /// True when this relation belongs to the family group (`father`, `mother`,
    /// siblings, or a custom label whose words match one of them).
    public var isFamily: Bool {
        switch self {
        case .kind(let kind):
            return Kind.family.contains(kind)
        case .custom(let text):
            guard let kind = Self.kind(matching: text) else { return false }
            return Kind.family.contains(kind)
        }
    }

    /// True when this relation belongs to friends / social circles (`friend`,
    /// `bestFriend`, `classmate`, `colleague`, or a custom non-family non-self/partner label).
    public var isFriendOrSocial: Bool {
        switch self {
        case .kind(let kind):
            return Kind.others.contains(kind)
        case .custom:
            return role == .other && !isFamily
        }
    }
}

/// Dynamic relation-based filter capsules for the People strip (`All`,
/// `Me & Sweetheart`, `Family`, `Friends`), derived directly from
/// `PersonRelation` instead of a separate manually maintained group store.
public enum PersonRelationFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case meAndPartner
    case family
    case friends

    /// Minimum number of named people required before the relation filter bar
    /// appears automatically; smaller libraries stay uncluttered.
    public static let minimumNamedPeople = 15

    public var id: String { rawValue }

    /// Shown only when the library has at least `minimumNamedPeople` named people.
    public static func shouldShow(namedPeopleCount: Int) -> Bool {
        namedPeopleCount >= minimumNamedPeople
    }

    /// Whether a person carrying `relation` belongs in this capsule.
    public func matches(_ relation: PersonRelation?) -> Bool {
        switch self {
        case .all:
            return true
        case .meAndPartner:
            guard let role = relation?.role else { return false }
            return role == .me || role == .partner
        case .family:
            return relation?.isFamily == true
        case .friends:
            return relation?.isFriendOrSocial == true
        }
    }
}

/// Everyone's relations on this Mac, by person ID. At most one person is
/// "me" and at most one is the sweetheart: giving either to someone takes
/// it from whoever had it.
public struct PersonRelations: Equatable, Sendable {
    public private(set) var values: [String: PersonRelation]

    public init(_ values: [String: PersonRelation] = [:]) {
        self.values = values
    }

    /// From the stored form (person ID → `storedValue`); values it does not
    /// understand are dropped.
    public init(stored: [String: String]) {
        var values: [String: PersonRelation] = [:]
        for (personID, value) in stored {
            if let relation = PersonRelation(storedValue: value) { values[personID] = relation }
        }
        self.values = values
    }

    public var stored: [String: String] {
        values.mapValues { (relation: PersonRelation) -> String in relation.storedValue }
    }

    public func relation(of personID: String) -> PersonRelation? {
        values[personID]
    }

    /// The person who is "me" or the sweetheart on this Mac.
    public func personID(for role: PersonRelation.Role) -> String? {
        guard role != .other else { return nil }
        // Stored values are unique by role; sorting keeps a damaged store's
        // answer stable anyway.
        return values.keys.sorted().first { (id: String) -> Bool in values[id]?.role == role }
    }

    /// Sets (or with nil clears) one person's relation.
    public func setting(_ relation: PersonRelation?, for personID: String) -> PersonRelations {
        var copy = values
        if let relation {
            let role = relation.role
            if role != .other {
                for (id, existing) in values where id != personID && existing.role == role {
                    copy[id] = nil
                }
            }
            copy[personID] = relation
        } else {
            copy[personID] = nil
        }
        return PersonRelations(copy)
    }

    /// A person whose name says what they are ("我", "妈妈") gets that
    /// relation, unless they already have one or someone else already is
    /// "me" or the sweetheart.
    public func inferringIfUnset(personID: String, name: String?) -> PersonRelations {
        guard values[personID] == nil,
              let name,
              let relation = PersonRelation.inferred(fromName: name)
        else { return self }
        let role = relation.role
        if role != .other, self.personID(for: role) != nil { return self }
        return setting(relation, for: personID)
    }

    /// Two people became one: the person kept keeps their own relation, or
    /// takes the other's when they had none.
    public func merging(sourceID: String, into targetID: String) -> PersonRelations {
        guard sourceID != targetID else { return self }
        var copy = values
        let moved = copy.removeValue(forKey: sourceID)
        if copy[targetID] == nil { copy[targetID] = moved }
        return PersonRelations(copy)
    }

    /// Drops the relations of people who are gone.
    public func keeping(only personIDs: Set<String>) -> PersonRelations {
        PersonRelations(values.filter { (entry: (key: String, value: PersonRelation)) -> Bool in personIDs.contains(entry.key) })
    }

    /// Where a person goes in a list of people: "me" first, the sweetheart
    /// second, then everyone else (who keep their own order).
    public func rank(of personID: String) -> Int {
        switch values[personID]?.role {
        case .me?: return 0
        case .partner?: return 1
        default: return 2
        }
    }

    /// Person IDs derived dynamically from `PersonRelation` for a relation
    /// filter capsule (replacing manually maintained duplicate people groups).
    public func members(matching filter: PersonRelationFilter) -> Set<String> {
        guard filter != .all else { return Set(values.keys) }
        return Set(values.compactMap { (personID: String, relation: PersonRelation) -> String? in
            filter.matches(relation) ? personID : nil
        })
    }
}

/// The name shown next to what each of the two people writes follows the
/// person marked "me" or the sweetheart. While someone is marked, the
/// author-name setting holds that person's name; the value it held before is
/// put aside and comes back when nobody is marked any more.
public enum AuthorNameMirror {
    public struct State: Equatable, Sendable {
        /// The author-name setting.
        public var value: String?
        /// What the setting held before a marked person's name replaced it;
        /// nil while nobody is marked. An empty string for "nothing".
        public var saved: String?
        /// The marked person's name as last written into the setting; nil
        /// while nobody is marked.
        public var mirrored: String?

        public init(value: String?, saved: String?, mirrored: String? = nil) {
            self.value = value
            self.saved = saved
            self.mirrored = mirrored
        }
    }

    /// The state after the marked person's name is `taggedName` (nil or
    /// blank when nobody is marked or they have no name). The last change
    /// wins: a name typed elsewhere (a memory book's name fields) stays
    /// until the marked person changes, and stays when they are unmarked.
    public static func next(_ state: State, taggedName: String?) -> State {
        let name = taggedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !name.isEmpty {
            // Nothing new about the person: whatever the setting says stands.
            if state.mirrored == name { return state }
            return State(value: name, saved: state.saved ?? (state.value ?? ""), mirrored: name)
        }
        guard let saved = state.saved else { return state }
        // Changed by hand since: that stays; otherwise what was there before.
        let untouched: Bool = state.mirrored == nil || state.value == state.mirrored
        return State(value: untouched ? (saved.isEmpty ? nil : saved) : state.value, saved: nil, mirrored: nil)
    }
}

/// Who a face most looks like among the people already named: each person's
/// faces averaged into one centre, and the closest centres first. Used to
/// put the likeliest names at the top of "Who is this?".
public enum FaceSuggestions {
    /// The unit-length mean of a person's face prints; empty when none.
    public static func centre(of embeddings: [[Float]]) -> [Double] {
        let unit = FaceGroupingMath.unitVectors(embeddings)
        return FaceGroupingMath.centre(of: Array(unit.indices), in: unit)
    }

    /// Up to `limit` person IDs, closest first (ties by ID), leaving out
    /// `excluding` and any centre of another size than the face.
    public static func closest(
        to embedding: [Float],
        centres: [String: [Double]],
        excluding: Set<String> = [],
        limit: Int
    ) -> [String] {
        guard limit > 0, let face = FaceGroupingMath.unitVectors([embedding]).first, !face.isEmpty else { return [] }
        var scored: [(id: String, distance: Double)] = []
        for (id, centre) in centres where !excluding.contains(id) && centre.count == face.count {
            scored.append((id, FaceGroupingMath.cosineDistance(face, centre)))
        }
        scored.sort { (left: (id: String, distance: Double), right: (id: String, distance: Double)) -> Bool in
            if left.distance != right.distance { return left.distance < right.distance }
            return left.id < right.id
        }
        return scored.prefix(limit).map { (entry: (id: String, distance: Double)) -> String in entry.id }
    }
}
