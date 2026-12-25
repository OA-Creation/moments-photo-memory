import Foundation

/// A stretch the person decided: the judge looks at it when it meets similar days.
public struct JudgeExample: Codable, Equatable, Identifiable, Sendable {
    /// The chapter it came from.
    public var id: String
    /// What the person saw as its title.
    public var title: String
    public var evidence: SegmentEvidence
    public var kind: ChapterKind
    /// True when the person changed the judge's answer, false when they
    /// confirmed it.
    public var corrected: Bool
    public var addedAt: Date

    public init(id: String, title: String, evidence: SegmentEvidence, kind: ChapterKind, corrected: Bool, addedAt: Date) {
        self.id = id
        self.title = title
        self.evidence = evidence
        self.kind = kind
        self.corrected = corrected
        self.addedAt = addedAt
    }
}

/// What the judge decided for one chapter, and what the person did with it.
public struct StoredVerdict: Codable, Equatable, Sendable {
    public var verdict: ChapterVerdict
    /// The evidence's signature when it was judged.
    public var signature: String
    public var judgedAt: Date
    /// The person answered the one-line check, or it was put away.
    public var checkClosedAt: Date?
    /// The person chose "Later" on the question.
    public var deferredAt: Date?
    /// Someone touched the chapter, or brought it back with Undo: the judge
    /// asks before it calls it daily life, however sure it is.
    public var asksFirst = false
    /// The model was asked and gave no answer: this is the rules' verdict,
    /// and the chapter is asked again (12-05 review, item 7).
    public var modelMiss: ModelMiss?
    /// A digest of the words that went along (``ChapterWords``); nil when
    /// none did, or before words went along at all.
    public var wordsKey: String?

    public init(verdict: ChapterVerdict, signature: String, judgedAt: Date) {
        self.verdict = verdict
        self.signature = signature
        self.judgedAt = judgedAt
    }

    private enum CodingKeys: String, CodingKey { case verdict, signature, judgedAt, checkClosedAt, deferredAt, asksFirst, modelMiss, wordsKey }

    /// An entry written before a field existed reads with that field unset.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        verdict = try container.decode(ChapterVerdict.self, forKey: .verdict)
        signature = try container.decode(String.self, forKey: .signature)
        judgedAt = try container.decode(Date.self, forKey: .judgedAt)
        checkClosedAt = try container.decodeIfPresent(Date.self, forKey: .checkClosedAt)
        deferredAt = try container.decodeIfPresent(Date.self, forKey: .deferredAt)
        asksFirst = try container.decodeIfPresent(Bool.self, forKey: .asksFirst) ?? false
        // A miss this version can't read (a newer kind of failure) leaves
        // the verdict as it is: it is asked again when its photos change.
        modelMiss = try? container.decodeIfPresent(ModelMiss.self, forKey: .modelMiss)
        wordsKey = try? container.decodeIfPresent(String.self, forKey: .wordsKey)
    }
}

/// The model was asked what a chapter was and gave no answer (12-05 review,
/// item 7). The rules' verdict stands meanwhile, the chapters page says so,
/// and the chapter is asked again. Holds why without the service's own
/// words, which can quote back what it was sent.
public struct ModelMiss: Codable, Equatable, Sendable {
    public var failure: AIFailure
    public var at: Date
    /// Misses in a row for this chapter, this one included.
    public var count: Int
    /// This chapter wasn't asked: another's failure held up the pass. Asked
    /// again, such chapters go first, so one chapter's own trouble can't
    /// keep the others from ever being asked.
    public var heldUp: Bool

    public init(_ failure: AIFailure, at: Date, count: Int = 1, heldUp: Bool = false) {
        self.failure = AIFailure(failure.kind, status: failure.status, networkCode: failure.networkCode, retryAfter: failure.retryAfter)
        self.at = at
        self.count = max(count, 1)
        self.heldUp = heldUp
    }

    private enum CodingKeys: String, CodingKey { case failure, at, count, heldUp }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        failure = try container.decode(AIFailure.self, forKey: .failure)
        at = try container.decode(Date.self, forKey: .at)
        count = max(try container.decode(Int.self, forKey: .count), 1)
        heldUp = try container.decodeIfPresent(Bool.self, forKey: .heldUp) ?? false
    }

    /// When it is asked again by itself, as words that couldn't be
    /// organized are: after a pause that grows (1, 5, 30 minutes, then two
    /// hours) when it comes right by itself, or longer if the service asked
    /// to wait longer, never sooner: a page left open would otherwise start
    /// a pass every few seconds; otherwise now and then, as a top-up or a
    /// proxy changes nothing in Settings. Nil when the model declined: only
    /// the setup working again brings it back.
    public var askAgainAt: Date? {
        switch OrganizeRetry.plan(for: failure) {
        case .later:
            let steps = OrganizeRetry.pause(after: AIFailure(failure.kind), tries: count)
            return at.addingTimeInterval(max(steps, OrganizeRetry.pause(after: failure, tries: count)))
        case .hold: return at.addingTimeInterval(OrganizeRetry.probeDelay(after: count - 1))
        case .declined: return nil
        }
    }

    /// True when the failure is the setup's or the service's, not this
    /// chapter's: every chapter after it in a pass would meet it too, so
    /// they aren't asked (one request, not one for each chapter) and wait
    /// with the same reason. A request not accepted as sent, an answer in
    /// the wrong form or an error nobody named can be this chapter's alone:
    /// the next chapter is still asked, and only when it fails the same way
    /// (`previous`, the chapter asked just before, in this pass) is it taken
    /// for the setup's. A refusal is the chapter's own, however many there are.
    public static func holdsUpThePass(_ failure: AIFailure, after previous: AIFailure? = nil) -> Bool {
        switch failure.kind {
        case .notSetUp, .unavailable, .badKey, .noBalance, .quotaUsedUp, .periodQuotaExhausted, .regionNotServed, .forbidden,
             .modelNotFound, .addressNotFound, .insecureAddress, .cannotConnect, .offline, .timedOut,
             .rateLimited, .serverError, .overloaded:
            return true
        case .badRequest, .badAnswer, .other:
            return previous?.kind == failure.kind
        case .refused:
            return false
        }
    }

    /// True when it is time to ask again: the pause is over, or Settings
    /// found the setup working since the miss.
    public func isDue(now: Date, setupWorksAt: Date?) -> Bool {
        if let setupWorksAt, setupWorksAt > at { return true }
        guard let askAgainAt else { return false }
        return !(now < askAgainAt)
    }
}

/// When the chapters page starts another pass to ask chapters the model
/// missed (12-05 review, item 7). Between passes, a chapter coming due or
/// Settings finding the setup working starts one at once; during a pass it
/// waits for the pass to end, as starting over would throw its work away,
/// and one more pass follows it.
public struct JudgePassPacing: Equatable, Sendable {
    /// When the pass under way started; nil between passes.
    public private(set) var passStart: Date?
    /// A pass was asked for while one was under way.
    public private(set) var waiting = false

    public init() {}

    /// A pass starts: it asks whatever is due, so nothing waits any more.
    public mutating func started(at start: Date) {
        passStart = start
        waiting = false
    }

    /// The pass that started at `start` ended, done or cancelled. True when
    /// one more is to start now: one was asked for meanwhile, or `cameDue`
    /// (a chapter came due while it ran). A cancelled pass that ends after
    /// a newer one started changes nothing.
    public mutating func ended(startedAt start: Date, finished: Bool, cameDue: Bool) -> Bool {
        guard passStart == start else { return false }
        passStart = nil
        let again = finished && (waiting || cameDue)
        waiting = false
        return again
    }

    /// A pass is wanted. True when it is to start now; during a pass,
    /// false, and one follows it.
    public mutating func ask() -> Bool {
        guard passStart != nil else { return true }
        waiting = true
        return false
    }
}

/// Everything the chapter judge keeps: its settings, its verdicts and the
/// stretches it learned from. It holds no photo and no coordinate.
public struct ChapterJudgeBook: Codable, Equatable, Sendable {
    public static let maximumExamples = 200
    /// The one-line check on a chapter puts itself away after this long.
    public static let checkLifetime: TimeInterval = 5 * 24 * 60 * 60
    /// A question put off with "Later" comes back after this long.
    public static let deferLifetime: TimeInterval = 7 * 24 * 60 * 60
    /// Chapters asked again only because their words changed: this many in a
    /// day, and one chapter at most once in it. The first time words go
    /// along, a whole library would otherwise be asked at once.
    public static let wordsPerDay = 10
    public static let wordsPause: TimeInterval = 24 * 60 * 60

    public var enabled: Bool = true
    public var askLevel: AskLevel = .balanced
    /// By chapter id.
    public var verdicts: [String: StoredVerdict] = [:]
    /// Newest first.
    public var examples: [JudgeExample] = []
    /// When each chapter was asked again only because its words had changed,
    /// in the last day. Apart from the verdicts, so that an answer or a
    /// chapter that goes makes no room for another the same day.
    public private(set) var wordsAskedAt: [String: Date] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey { case enabled, askLevel, verdicts, examples, wordsAskedAt }

    /// Reads every field it can, so a book written by another version keeps
    /// what it has in common.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        askLevel = (try? container.decodeIfPresent(AskLevel.self, forKey: .askLevel)) ?? .balanced
        // One entry at a time: an entry this version cannot read is left
        // out, and the rest stay.
        let storedVerdicts = (try? container.decodeIfPresent([String: Lossy<StoredVerdict>].self, forKey: .verdicts)) ?? [:]
        verdicts = storedVerdicts.compactMapValues(\.value)
        let storedExamples = (try? container.decodeIfPresent([Lossy<JudgeExample>].self, forKey: .examples)) ?? []
        examples = storedExamples.compactMap(\.value)
        wordsAskedAt = (try? container.decodeIfPresent([String: Date].self, forKey: .wordsAskedAt)) ?? [:]
    }

    /// An entry that may fail to decode without failing its list.
    private struct Lossy<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    // MARK: Reading

    /// The kinds to choose from: the built-in ones, then the person's own,
    /// most recently used first.
    public var candidates: [ChapterKind] {
        var kinds = ChapterKind.builtIn
        for example in examples.sorted(by: { $0.addedAt > $1.addedAt }) {
            if case .custom = example.kind, !kinds.contains(example.kind) { kinds.append(example.kind) }
        }
        return kinds
    }

    public func verdict(for id: String) -> ChapterVerdict? { verdicts[id]?.verdict }

    /// True when the chapter was never judged, or its photos have changed
    /// since and the person had not decided it.
    public func needsJudging(_ id: String, signature: String) -> Bool {
        guard let stored = verdicts[id] else { return true }
        if stored.verdict.source == .person { return false }
        return stored.signature != signature
    }

    /// Which of `chapters`, wanted most first, are asked again now because the
    /// words that would go along (`key`, empty without any) changed since the
    /// model judged them. Never one the person decided; one the model missed
    /// is asked again for that anyway.
    public func askedForWords(_ chapters: [(id: String, key: String)], now: Date) -> [String] {
        let recent = recentlyAskedForWords(now: now)
        let room = max(0, Self.wordsPerDay - recent.count)
        return Array(chapters.filter { id, key in
            guard let stored = verdicts[id], stored.verdict.source != .person, stored.modelMiss == nil else { return false }
            return (stored.wordsKey ?? "") != key && recent[id] == nil
        }.map(\.id).prefix(room))
    }

    private func recentlyAskedForWords(now: Date) -> [String: Date] {
        wordsAskedAt.filter { abs(now.timeIntervalSince($0.value)) < Self.wordsPause }
    }

    public func action(for id: String) -> JudgeAction? {
        guard enabled, let stored = verdicts[id] else { return nil }
        return ConfidencePolicy.action(for: stored.verdict, level: askLevel)
    }

    /// True when the model missed the chapter and it is time to ask again.
    /// Its photos changing is `needsJudging`'s, and the person's answer
    /// is never asked again.
    public func asksAgain(_ id: String, now: Date, setupWorksAt: Date?) -> Bool {
        guard let stored = verdicts[id], stored.verdict.source != .person, let miss = stored.modelMiss else { return false }
        return miss.isDue(now: now, setupWorksAt: setupWorksAt)
    }

    /// The chapters among `ids` whose kind the model couldn't judge: they
    /// show the rules' verdict until it is asked again and answers.
    public func misses(among ids: [String]) -> [String: ModelMiss] {
        guard enabled else { return [:] }
        var found: [String: ModelMiss] = [:]
        for id in ids {
            guard let stored = verdicts[id], stored.verdict.source != .person, let miss = stored.modelMiss else { continue }
            found[id] = miss
        }
        return found
    }

    /// True when the model missed the chapter (the person's answer is
    /// never marked): with the switch off, or with the rules alone, such a
    /// chapter is judged again once, unmarked, as before.
    public func hasMiss(_ id: String) -> Bool {
        guard let stored = verdicts[id], stored.verdict.source != .person else { return false }
        return stored.modelMiss != nil
    }

    /// When these chapters are asked again by themselves, soonest first,
    /// each time once; a chapter the model declined waits for no time.
    public func askAgainTimes(among ids: [String]) -> [Date] {
        Set(misses(among: ids).values.compactMap(\.askAgainAt)).sorted()
    }

    /// The soonest time after `now` one of these chapters is asked again by
    /// itself; nil when none is waiting for a later time. One already due
    /// is the next pass's: it doesn't hide the ones still to come.
    public func nextAskAgain(among ids: [String], after now: Date) -> Date? {
        askAgainTimes(among: ids).first { $0 > now }
    }

    /// True when one of these chapters came due after `start`, by `now`:
    /// while a pass ran, so it is asked by one more pass. One due before
    /// the pass started was that pass's to ask.
    public func cameDue(among ids: [String], after start: Date, by now: Date) -> Bool {
        askAgainTimes(among: ids).contains { $0 > start && !(now < $0) }
    }

    /// True when the chapter waits for the person's answer now.
    public func isQuestion(_ id: String, now: Date) -> Bool {
        guard let stored = verdicts[id], action(for: id) == .ask else { return false }
        if let deferred = stored.deferredAt, now.timeIntervalSince(deferred) < Self.deferLifetime { return false }
        return true
    }

    /// True when the chapter shows the one-line check now.
    public func showsCheck(_ id: String, now: Date) -> Bool {
        guard let stored = verdicts[id], action(for: id) == .applyAndCheck, stored.checkClosedAt == nil else { return false }
        return now.timeIntervalSince(stored.judgedAt) < Self.checkLifetime
    }

    /// The kind the chapter shows: the verdict's, unless it is still a question.
    public func shownKind(for id: String) -> ChapterKind? {
        guard enabled, let stored = verdicts[id] else { return nil }
        if action(for: id) == .ask { return nil }
        return stored.verdict.kind
    }

    /// The nearest examples to a stretch, for the model, closest first.
    public func nearestExamples(to evidence: SegmentEvidence, limit: Int = 5) -> [JudgeExample] {
        examples
            .map { ($0, RuleJudge.distance(evidence, $0.evidence)) }
            .sorted { $0.1 < $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    // MARK: Changing

    /// Keeps the judge's verdict for a chapter. `missed`: the model gave no
    /// answer, so this is the rules' verdict alone; `missedAt` when (a time
    /// a pass's misses share, so they are asked again together; `now`
    /// otherwise); `heldUp` when the chapter wasn't asked itself. `wordsKey`:
    /// the digest of the words the model read, empty without any; nil when it
    /// gave no answer or none was asked. `forWords`: asked again only because
    /// they changed, so a chapter already there never leaves without a question.
    public mutating func record(
        _ verdict: ChapterVerdict,
        for id: String,
        signature: String,
        now: Date,
        missed: AIFailure? = nil,
        missedAt: Date? = nil,
        heldUp: Bool = false,
        wordsKey: String? = nil,
        forWords: Bool = false
    ) {
        guard let kind = verdict.kind.normalized else { return }
        var verdict = verdict
        verdict.kind = kind
        verdict.alternatives = verdict.alternatives.compactMap(\.normalized).filter { $0 != kind }
        let earlier = verdicts[id]
        let asksFirst = (earlier?.asksFirst ?? false) || (forWords && kind == .daily)
        if asksFirst, kind == .daily { verdict.confidence = min(verdict.confidence, .low) }
        var stored = StoredVerdict(verdict: verdict, signature: signature, judgedAt: now)
        stored.asksFirst = asksFirst
        stored.wordsKey = wordsKey ?? earlier?.wordsKey
        // The same answer again: "Later" and the closed check still hold,
        // and the check keeps its age while it is the same check.
        if let earlier, earlier.verdict.source != .person, earlier.verdict.kind == kind {
            stored.deferredAt = earlier.deferredAt
            stored.checkClosedAt = earlier.checkClosedAt
            let sameAction = ConfidencePolicy.action(for: earlier.verdict, level: askLevel) == ConfidencePolicy.action(for: verdict, level: askLevel)
            if sameAction { stored.judgedAt = earlier.judgedAt }
        }
        if let missed {
            let before = earlier?.verdict.source == .person ? 0 : earlier?.modelMiss?.count ?? 0
            stored.modelMiss = ModelMiss(missed, at: missedAt ?? now, count: before + 1, heldUp: heldUp)
        }
        verdicts[id] = stored
    }

    /// The model is asked about these chapters again because of their words,
    /// whether or not it answers: a failure keeps the verdict there is.
    public mutating func noteAskedForWords(_ ids: [String], now: Date) {
        wordsAskedAt = recentlyAskedForWords(now: now)
        for id in ids { wordsAskedAt[id] = now }
    }

    /// The person decided the chapter: the kind is theirs from now on, and
    /// similar days are judged by it. False when the kind's label is no
    /// type and nothing was kept.
    @discardableResult
    public mutating func decide(
        _ kind: ChapterKind,
        for id: String,
        title: String,
        evidence: SegmentEvidence,
        now: Date
    ) -> Bool {
        guard let kind = kind.normalized else { return false }
        var evidence = evidence
        evidence.baseName = nil
        let earlier = verdicts[id]?.verdict
        let corrected = earlier.map { $0.kind != kind } ?? true
        var stored = StoredVerdict(verdict: .person(kind), signature: evidence.signature, judgedAt: now)
        stored.checkClosedAt = now
        verdicts[id] = stored
        examples.removeAll { $0.id == id }
        examples.insert(
            JudgeExample(id: id, title: title, evidence: evidence, kind: kind, corrected: corrected, addedAt: now),
            at: 0
        )
        if examples.count > Self.maximumExamples { examples.removeLast(examples.count - Self.maximumExamples) }
        return true
    }

    /// Chapters among `ids` the judge is sure were ordinary days, to remove
    /// if nobody touched them. The person's own answers are never here, nor
    /// is a verdict the model missed: the rules alone never remove a chapter
    /// the model is still to be asked about.
    public func removals(among ids: [String]) -> [String] {
        guard enabled else { return [] }
        return ids.filter { id in
            guard let stored = verdicts[id], stored.verdict.source != .person, !stored.asksFirst, stored.modelMiss == nil,
                  stored.verdict.kind == .daily else { return false }
            return action(for: id) == .apply
        }
    }

    /// The judge's answer for these chapters stays, but it asks first: for a
    /// chapter someone touched, or one brought back with Undo.
    public mutating func askInstead(_ ids: [String]) {
        for id in ids {
            guard var stored = verdicts[id], stored.verdict.source != .person else { continue }
            stored.verdict.confidence = min(stored.verdict.confidence, .low)
            stored.deferredAt = nil
            stored.asksFirst = true
            verdicts[id] = stored
        }
    }

    /// What the book holds for some chapters, to put back with Undo.
    public struct Entries: Equatable, Sendable {
        public let ids: [String]
        let verdicts: [String: StoredVerdict]
        let examples: [JudgeExample]
    }

    public func entries(for ids: [String]) -> Entries {
        let wanted = Set(ids)
        return Entries(
            ids: ids,
            verdicts: verdicts.filter { wanted.contains($0.key) },
            examples: examples.filter { wanted.contains($0.id) }
        )
    }

    /// Puts back what `entries` held for its chapters, leaving everything
    /// else, such as later answers about other chapters, as it is.
    public mutating func restore(_ entries: Entries) {
        let ids = Set(entries.ids)
        for id in ids { verdicts[id] = entries.verdicts[id] }
        examples.removeAll { ids.contains($0.id) }
        for example in entries.examples {
            let index = examples.firstIndex { $0.addedAt < example.addedAt } ?? examples.endIndex
            examples.insert(example, at: index)
        }
    }

    /// The one-line check was answered "yes", or put away.
    public mutating func closeCheck(for id: String, now: Date) {
        verdicts[id]?.checkClosedAt = now
    }

    public mutating func deferQuestion(for id: String, now: Date) {
        verdicts[id]?.deferredAt = now
    }

    /// Forgets an example. Chapters already decided keep their kind.
    public mutating func forgetExample(_ id: String) {
        examples.removeAll { $0.id == id }
    }

    /// Drops what the judge said about chapters that are gone. The person's
    /// own answers, and stretches called ordinary days, are kept, so a
    /// chapter that comes back with the same photos gets the same answer.
    public mutating func prune(keeping ids: Set<String>) {
        verdicts = verdicts.filter { id, stored in
            ids.contains(id) || stored.verdict.source == .person || stored.verdict.kind == .daily
        }
    }

    /// The person moved a chapter's photos to another chapter id.
    public mutating func rename(_ id: String, to newID: String) {
        guard id != newID else { return }
        if let stored = verdicts.removeValue(forKey: id) { verdicts[newID] = stored }
        if examples.contains(where: { $0.id == id }) { examples.removeAll { $0.id == newID } }
        for index in examples.indices where examples[index].id == id { examples[index].id = newID }
    }

    // MARK: Storage

    public static func decode(_ stored: String?) -> ChapterJudgeBook {
        guard let data = stored?.data(using: .utf8) else { return ChapterJudgeBook() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return (try? decoder.decode(ChapterJudgeBook.self, from: data)) ?? ChapterJudgeBook()
    }

    public func encoded() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
