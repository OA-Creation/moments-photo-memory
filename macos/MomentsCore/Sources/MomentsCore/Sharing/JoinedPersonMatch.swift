// high-risk: sharing: which of a person's own 人物 each person they share with is
import Foundation

/// Which of one's own people each person one shares with is. Kept by one
/// person's own devices and synced through their own zone only: it holds
/// person IDs, which never go to anyone else.
public struct JoinedPersonMatches: Codable, Equatable, Sendable {
    public static let decisionKey = "moments.sharing.joinedPeople"
    static let recordID = "moments.decision:" + decisionKey

    struct Choice: Codable, Equatable, Sendable {
        /// Nil by hand: none of one's own people. Nil otherwise: no match.
        var personID: String?
        var byHand = false
        var atMilliseconds: Int64 = 0
        /// The question was shown. Closing it is no choice, but it does not
        /// come back by itself.
        var wasAsked = false
        /// How often sharing with this account ended. What a device still
        /// knows from before an end counts no more.
        var ends = 0

        /// By hand beats automatic, then the later one. The IDs decide a tie,
        /// so that every device takes the same one.
        func wins(over other: Choice) -> Bool {
            if ends != other.ends { return ends > other.ends }
            if byHand != other.byHand { return byHand }
            if (personID == nil) != (other.personID == nil), !byHand { return personID != nil }
            if atMilliseconds != other.atMilliseconds { return atMilliseconds > other.atMilliseconds }
            return (personID ?? "") > (other.personID ?? "")
        }
    }

    /// By the account of the person who joined.
    private(set) var choices: [String: Choice] = [:]

    public init() {}

    /// A choice by hand: until sharing ends, only a later one by hand replaces
    /// it, also when this device's clock is behind the last choice's.
    public mutating func choose(_ personID: String?, for account: String, at date: Date) {
        guard !account.isEmpty, personID != "" else { return }
        let last = choices[account].flatMap { $0.byHand ? $0 : nil }
        set(personID, byHand: true, at: Self.time(date, after: [last].compactMap { $0 }), for: account)
    }

    /// Notes an automatic match, later than what it replaces. False, and
    /// nothing changes, where the person chose by hand.
    @discardableResult
    public mutating func note(_ personID: String, for account: String, at date: Date) -> Bool {
        guard !account.isEmpty, !personID.isEmpty, choices[account]?.byHand != true else { return false }
        let replaced = choices.filter { $0.key == account || (!$0.value.byHand && $0.value.personID == personID) }.values
        set(personID, byHand: false, at: Self.time(date, after: Array(replaced)), for: account)
        return true
    }

    private mutating func set(_ personID: String?, byHand: Bool, at time: Int64, for account: String) {
        var choice = choices[account] ?? Choice()
        (choice.personID, choice.byHand, choice.atMilliseconds) = (personID, byHand, time)
        choices[account] = choice
    }

    /// The question about this account was shown.
    public mutating func markAsked(_ account: String) {
        guard !account.isEmpty else { return }
        choices[account, default: Choice()].wasAsked = true
    }

    /// Sharing with this account ended: its match goes on every device,
    /// "none of mine" and the question too. Who joins again starts anew.
    public mutating func end(_ account: String) {
        guard !account.isEmpty else { return }
        let ends = choices[account]?.ends ?? 0
        if ends > 0, choices[account] == Choice(ends: ends) { return }
        choices[account] = Choice(ends: ends + 1)
    }

    /// The person this account is matched to. Two devices may have matched two
    /// accounts to one person: a choice by hand keeps them, then the later
    /// match, and the other account counts as not matched.
    public func personID(for account: String) -> String? { standing(account)?.personID }

    func standing(_ account: String) -> Choice? {
        guard let mine = choices[account], mine.byHand || mine.personID != nil else { return nil }
        guard !mine.byHand, let person = mine.personID else { return mine }
        let isBeaten = choices.contains { other, choice in
            guard other != account, choice.personID == person else { return false }
            if choice.byHand { return true }
            return (choice.atMilliseconds, other) > (mine.atMilliseconds, account)
        }
        return isBeaten ? nil : mine
    }

    /// What two of the person's devices know, the same in whichever order
    /// they meet.
    public static func merge(_ a: JoinedPersonMatches, _ b: JoinedPersonMatches) -> JoinedPersonMatches {
        var merged = a
        merged.choices.merge(b.choices) { one, two in
            var winner = two.wins(over: one) ? two : one
            if one.ends == two.ends { winner.wasAsked = one.wasAsked || two.wasAsked }
            return winner
        }
        return merged
    }

    public func encoded() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }

    public init?(encoded text: String?) {
        guard let text, let read = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)) else { return nil }
        self = read
    }

    /// Now, or just after the last of `earlier` when a clock is behind.
    private static func time(_ date: Date, after earlier: [Choice]) -> Int64 {
        let now = Int64((date.timeIntervalSince1970 * 1000).rounded())
        guard let last = earlier.map(\.atMilliseconds).max(), last >= now else { return now }
        return last == .max ? last : last + 1
    }
}

/// One of this device's own people, as the matching sees them.
public struct JoinedPersonCandidate: Equatable, Sendable {
    public var id: String
    public var name: String
    public var relation: PersonRelation?
    public var isHidden: Bool

    public init(id: String, name: String, relation: PersonRelation? = nil, isHidden: Bool = false) {
        (self.id, self.name, self.relation, self.isHidden) = (id, name, relation, isHidden)
    }

    var role: PersonRelation.Role? { (relation ?? .inferred(fromName: name))?.role }
}

/// Who somebody who joined is among one's own people. Worked out on the
/// device, and it sends nothing and turns no sending on.
public enum JoinedPersonAnswer: Equatable, Sendable {
    public enum Reason: Equatable, Sendable { case partner, link, picture, name }

    /// Settled before; nil when the person said it is none of theirs.
    case known(personID: String?)
    case matched(personID: String, because: Reason)
    /// Ask once. At most three people, the likeliest first; `mostSimilar` is
    /// the one whose face is nearest, when there was a picture to compare.
    case ask(people: [String], mostSimilar: String?)
    /// Nobody fits, and the question was shown before: it is not shown again.
    case unanswered

    /// - Parameters:
    ///   - partnerAccount: who shares `moments-shared`: they are the person marked 恋人.
    ///   - linkSentFrom: the person the invitation was sent from.
    ///   - face: the only face in the picture they chose; nil without one, or with several.
    ///   - people: everyone, hidden people and 「我」 too. They are never
    ///     proposed, but a picture or name that points to them must not go to
    ///     the next best instead.
    ///   - prototypes: likewise of everyone.
    public init(
        account: String,
        partnerAccount: String?,
        linkSentFrom: String?,
        chosenName: String?,
        face: FaceMatchObservation?,
        people: [JoinedPersonCandidate],
        prototypes: [BoundPersonPrototype],
        matches: JoinedPersonMatches
    ) {
        let limits = PersonBindingMatchThresholds.strict
        // Whoever is marked so; only without a mark, whoever is called so.
        let marked = people.filter { $0.relation?.role == .partner }
        let sweethearts = (marked.isEmpty ? people.filter { $0.role == .partner } : marked).map(\.id)
        let isPartner = account == partnerAccount
        var free = people.filter { !$0.isHidden && $0.role != .me }
        if let settled = matches.standing(account) {
            // An automatic match ends when its person was hidden or became
            // 「我」, and the partner's when somebody else was marked. One this
            // device does not know yet may still arrive.
            let person = settled.personID
            let isOver = people.contains { $0.id == person } && !free.contains { $0.id == person }
                || isPartner && sweethearts.count == 1 && sweethearts[0] != person
            if settled.byHand || !isOver {
                self = .known(personID: person)
                return
            }
        }

        var taken = Set(matches.choices.keys.filter { $0 != account }.compactMap(matches.personID(for:)))
        if partnerAccount != nil, !isPartner, partnerAccount.flatMap({ matches.choices[$0] })?.byHand != true {
            taken.formUnion(sweethearts)
        } else if isPartner {
            // Another account that was matched to them by itself gives way.
            let byHand = matches.choices.filter { $0.key != account && $0.value.byHand }.compactMap(\.value.personID)
            taken.subtract(Set(sweethearts).subtracting(byHand))
        }
        free.removeAll { taken.contains($0.id) }
        let freeIDs = Set(free.map(\.id))

        if isPartner, sweethearts.count == 1, freeIDs.contains(sweethearts[0]) {
            self = .matched(personID: sweethearts[0], because: .partner)
            return
        }
        // Marked, but hidden or not only one: nobody else is taken instead.
        let mayMatch = !isPartner || sweethearts.isEmpty
        if mayMatch, let linkSentFrom, freeIDs.contains(linkSentFrom) {
            self = .matched(personID: linkSentFrom, because: .link)
            return
        }

        func folded(_ name: String) -> String { SearchFolding.fold(name.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let wanted = folded(chosenName ?? "")
        let named = wanted.isEmpty ? [] : people.filter { folded($0.name) == wanted }.map(\.id)
        // Someone without a name can be asked about, not matched by itself.
        let matchable = !mayMatch ? [] : Set(free.filter { !folded($0.name).isEmpty }.map(\.id))
        let ranked = face.map { Self.ranked($0, prototypes) } ?? []

        if let face, let seen = BoundPersonMatcherRules.matchFace(face, against: prototypes, thresholds: limits)?.personID {
            if matchable.contains(seen), named.isEmpty || named.contains(seen) {
                self = .matched(personID: seen, because: .picture)
                return
            }
        } else if named.count == 1, matchable.contains(named[0]) {
            // A picture that looks like others, just not clearly like one of
            // them, points away from the name as well.
            let isClear = face.map { BoundPersonMatcherRules.isEligibleFace(quality: $0.quality, yaw: $0.yaw, thresholds: limits) } ?? false
            let near = isClear ? ranked.filter { $0.distance <= limits.maximumCosineDistance }.map(\.id) : []
            if near.isEmpty || near.contains(named[0]) {
                self = .matched(personID: named[0], because: .name)
                return
            }
        }

        if matches.choices[account]?.wasAsked == true {
            self = .unanswered
            return
        }
        let similar = ranked.map(\.id).filter(freeIDs.contains)
        var listed = Set<String>()
        let order = (similar.prefix(1) + named + similar + free.map(\.id)).filter { freeIDs.contains($0) && listed.insert($0).inserted }
        self = .ask(people: Array(order.prefix(3)), mostSimilar: similar.first)
    }

    private static func ranked(_ face: FaceMatchObservation, _ prototypes: [BoundPersonPrototype]) -> [(id: String, distance: Double)] {
        guard let mine = FaceGroupingMath.unitVectors([face.embedding]).first else { return [] }
        return prototypes.compactMap { (prototype: BoundPersonPrototype) -> (id: String, distance: Double)? in
            guard prototype.centroid.count == mine.count,
                  let other = FaceGroupingMath.unitVectors([prototype.centroid]).first else { return nil }
            let distance = FaceGroupingMath.cosineDistance(mine, other)
            return distance.isFinite ? (prototype.personID, distance) : nil
        }.sorted { $0.distance != $1.distance ? $0.distance < $1.distance : $0.id < $1.id }
    }
}
