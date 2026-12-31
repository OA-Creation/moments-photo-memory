// high-risk: sharing: who is in a chapter with friends, who asks, and the starter's yes or no
import Foundation
import Observation

/// The people of a chapter that this person started: who is in, who asks, and
/// what somebody's leaving left unfinished. One for a chapter in the whole
/// app, so that all its pages show the same and only one of them asks iCloud
/// for something at a time.
///
/// Nothing is sent without a tap, and nothing is shown as done that a read
/// didn't confirm. What is unfinished is in the journal; names and addresses
/// are only in memory.
@MainActor
@Observable
public final class FriendPeopleModel {
    public struct Person: Equatable, Sendable, Identifiable {
        public let id: String
        /// Nil if iCloud doesn't say.
        public let name: String?
        /// Nil if nobody can tell which are theirs.
        public let photos: Int?
        /// The person who started the chapter, and looks at it.
        public let isMe: Bool
        public let isStarter: Bool
        /// Let in just now, and iCloud says that they have yet to come.
        public let isExpected: Bool
        let member: FriendMember?
        public var mayBeRemoved: Bool { member != nil && !isExpected }
    }

    /// Something about one person that is not settled.
    public struct Card: Equatable, Sendable, Identifiable {
        public enum Kind: Equatable, Sendable {
            /// Not on the list any more, without having left in the app. Their
            /// photos may go or stay.
            case gone(photos: Int)
            /// They are out, and this many photos may still be there. Nil if
            /// nobody can tell which: then there is nothing to go on with.
            case photosLeft(Int?, wasRemoved: Bool)
            /// They weren't removed, and neither was any photo.
            case stillIn
            /// Whether an answer or a removal got there isn't known.
            case notSettled
        }

        public let id: String
        public let kind: Kind
        public let name: String?
        let account: String?
        let note: FriendAction?
    }

    /// What the person has to say yes to first.
    public struct Question: Equatable, Sendable, Identifiable {
        public enum Kind: Equatable, Sendable {
            /// This many photos go with them; nil if nobody can tell.
            case remove(photos: Int?)
            /// Somebody who asks was in before, and that isn't finished.
            case first(Card)
        }

        public let id = UUID()
        public let kind: Kind
        public let name: String?
        let member: FriendMember?
        let photos: Set<String>
    }

    public enum Notice: Equatable, Sendable { case offline, failed }

    public private(set) var askers: [FriendAsker] = []
    public private(set) var people: [Person] = []
    public private(set) var cards: [Card] = []
    public private(set) var notice: Notice?
    /// It is about an answer or a removal, not about looking.
    public private(set) var isAboutAnswer = false
    public internal(set) var question: Question?
    /// This system can't let anybody in or put anybody out.
    public private(set) var needsNewerSystem = false
    /// The list was seen since the chapter was opened.
    public private(set) var hasLooked = false
    /// How many are in, once that was seen.
    public var count: Int? { hasLooked ? people.count { !$0.isExpected } : nil }
    /// To send to others, who then ask. Nil until iCloud told it.
    public private(set) var link: URL?
    public var isWorking: Bool { work.isWorking }
    /// Each look is good for one answer.
    public var mayAnswer: Bool { look != nil && !isWorking }
    /// One deletion at a time in a chapter, on all its pages.
    public var mayRemove: Bool { mayAnswer && writing.deletion(in: zone.zoneName) == nil }

    @ObservationIgnored let door: any FriendStarterDoor
    @ObservationIgnored let zone: FriendChapterZone
    @ObservationIgnored private let account: String
    @ObservationIgnored let writing: MyWriting
    @ObservationIgnored private let findLink: () async -> URL?
    @ObservationIgnored var pages: [Page] = []
    let work = FriendPageWork()
    /// Nil once an answer used it, until the next one.
    var look: FriendPeopleLook?
    /// What iCloud called them while the app runs: whoever left has no name.
    @ObservationIgnored private var names: [String: String] = [:]
    @ObservationIgnored private var expected: Set<String> = []
    /// The question that had its yes. It counts once.
    @ObservationIgnored var accepted: UUID?
    /// "Keep for now", until the app ends.
    @ObservationIgnored var kept: Set<String> = []
    /// Said once, until the next answer or the next opening.
    @ObservationIgnored var told: [Card] = []
    /// An answer without a note may still land.
    @ObservationIgnored private var hasOpenAnswer = false

    struct Page { weak var model: FriendReadingModel? }

    /// - Parameter writing: the one of `account`.
    public init(
        zone: FriendChapterZone, account: String, door: any FriendStarterDoor, writing: MyWriting,
        link: @escaping () async -> URL? = { nil }
    ) {
        self.zone = zone
        self.account = account
        self.door = door
        self.writing = writing
        findLink = link
    }

    /// An open page of the chapter, to be read again after each change.
    func show(on page: FriendReadingModel) {
        pages.removeAll { $0.model == nil }
        pages.append(Page(model: page))
    }

    /// Somebody else is signed in now.
    public func close() {
        work.close()
        look = nil
        question = nil
        notice = nil
        link = nil
        (askers, people, cards) = ([], [], [])
        names = [:]
    }

    // MARK: Looking

    /// On opening the chapter or its list, on coming back to the app, and for
    /// "Check" and "Try again". What was answered before is only looked after.
    public func refresh() async {
        await work.run {
            self.begin()
            if let trouble = await self.lookAgain() { self.notice = trouble }
        }
    }

    /// Beside the list, which waits for nothing here.
    public func loadLink() async {
        guard link == nil, let found = await findLink(), !work.isClosed else { return }
        link = found
    }

    func begin() {
        notice = nil
        isAboutAnswer = false
        told = []
    }

    /// Without a look, or while a page deletes something.
    func couldNotBegin() {
        notice = notice ?? .failed
        isAboutAnswer = true
    }

    /// - Returns: why it couldn't; what was seen before stays then.
    private func lookAgain() async -> Notice? {
        do {
            for note in try door.notes() where note.kind == .approve { await door.finish(note) }
            let look = try await door.look()
            guard !work.isClosed else { return nil }
            // Over in another way: that ends the note and sends nothing.
            for note in try door.notes() where look.standing(of: note) == .over { await door.finish(note) }
            guard !work.isClosed else { return nil }
            hasOpenAnswer = false
            show(look)
            return nil
        } catch {
            guard !work.isClosed else { return nil }
            load()
            if error as? FriendNotAnswered == .needsNewerSystem {
                needsNewerSystem = true
                return nil
            }
            return Self.notice(error)
        }
    }

    private func show(_ look: FriendPeopleLook) {
        self.look = look
        hasLooked = true
        askers = look.askers
        for asker in look.askers { keep(asker.name, of: asker.account) }
        for member in look.members { keep(member.name, of: member.account) }
        func photos(_ person: String) -> Int { look.chapter.photos.count { $0.writer == person } }
        people = [Person(id: account, name: names[account], photos: photos(account), isMe: true, isStarter: true, isExpected: false, member: nil)]
        for member in look.members where member.account != account {
            let isExpected = !member.isIn && member.account.map(expected.contains) == true
            guard member.isIn || isExpected else { continue }
            people.append(Person(
                id: member.account ?? "#\(member.id)", name: member.name ?? member.account.flatMap { names[$0] },
                photos: member.account.map(photos), isMe: false, isStarter: false, isExpected: isExpected, member: member
            ))
        }
        load()
    }

    private func keep(_ name: String?, of person: String?) {
        if let person, let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { names[person] = name }
    }

    /// The cards, from the notes and the last look. The notes are there also
    /// while iCloud can't be reached.
    func load() {
        // A wish that never arrived says nothing about them any more.
        let notes = ((try? door.notes()) ?? []).filter { look?.standing(of: $0) != .neverCame }
        var cards = notes.map { (note: FriendAction) -> Card in
            var kind = Card.Kind.notSettled
            if case .clearing(let left) = note.phase, !left.isEmpty { kind = .photosLeft(left.count, wasRemoved: note.kind == .remove) }
            // It arrived, unheard: the photos wait for a tap that names them.
            if case .photosLeft(let left)? = look?.standing(of: note) { kind = .photosLeft(left, wasRemoved: note.kind == .remove) }
            return Card(id: note.id, kind: kind, name: names[note.person], account: note.person, note: note)
        }
        if let look {
            let noted = Set(notes.map(\.person))
            for (person, writing) in look.chapter.writers.sorted(by: { $0.key < $1.key }) where person != account && !noted.contains(person) {
                // Ended on another device, which may have stopped halfway.
                guard case .closing(let reason) = writing.state, let inside = look.inside, !inside.contains(person) else { continue }
                let left = look.photos(of: person).count
                if left > 0 { cards.append(card(.photosLeft(left, wasRemoved: reason == .removed), of: person)) }
            }
            for gone in look.gone where gone.photos > 0 && !noted.contains(gone.account) && !kept.contains(gone.account) {
                cards.append(card(.gone(photos: gone.photos), of: gone.account))
            }
        }
        if hasOpenAnswer { cards.append(Card(id: "answer", kind: .notSettled, name: nil, account: nil, note: nil)) }
        self.cards = cards + told.filter { (each: Card) in each.account.map { person in !cards.contains { $0.account == person } } ?? true }
    }

    func card(_ kind: Card.Kind, of person: String?, name: String? = nil) -> Card {
        Card(id: person ?? "nobody", kind: kind, name: name ?? person.flatMap { names[$0] }, account: person, note: nil)
    }

    // MARK: Letting in

    /// The starter's answer to exactly this person, as they were shown.
    public func approve(_ asker: FriendAsker) async { await answer(asker, isYes: true) }

    /// They aren't told, and may ask again.
    public func refuse(_ asker: FriendAsker) async { await answer(asker, isYes: false) }

    private func answer(_ asker: FriendAsker, isYes: Bool) async {
        await work.run {
            guard let look = self.look, look.askers.contains(asker) else { return }
            self.begin()
            var isOpen = false, isDone = false, why: Notice?
            do {
                let outcome: FriendDoorOutcome
                if isYes {
                    let first = self.unfinished(of: asker, in: look)
                    if let first, first.photosToGo > 0 {
                        return self.question = Question(
                            kind: .first(first), name: first.name, member: nil, photos: asker.account.map(look.photos) ?? []
                        )
                    }
                    outcome = try await self.letIn(asker, after: first, seen: look)
                } else {
                    self.look = nil
                    outcome = try await self.door.refuse(asker, seen: look)
                }
                switch outcome {
                case .done:
                    isDone = true
                    if isYes, let person = asker.account { self.expected.insert(person) }
                case .notDone: why = .failed
                case .notKnown(let trouble):
                    // An approval of somebody iCloud names has its note.
                    isOpen = !isYes || asker.account == nil
                    why = Self.notice(trouble)
                case .outdated: return
                }
            } catch { why = Self.notice(error) }
            await self.lookAfter(isOpen: isOpen, why: why) { (now: FriendPeopleLook) in !isDone && now.askers.contains { Self.isSame($0, asker) } }
            // Perhaps the chapter was stopped: its page finds out.
            guard self.look == nil else { return }
            for page in self.pages.compactMap(\.model) { await page.refresh() }
        }
    }

    /// What the answer changed, or didn't.
    /// - Parameter isAsBefore: whether this look shows it as it was.
    func lookAfter(isOpen: Bool, why: Notice?, isAsBefore: (FriendPeopleLook) -> Bool) async {
        look = nil
        isAboutAnswer = true
        let trouble = await lookAgain()
        guard !work.isClosed else { return }
        if let look {
            // Changed as wished, by this answer or by another device.
            guard isAsBefore(look) else { return }
            if isOpen { hasOpenAnswer = true; load() } else { notice = why }
        } else {
            hasOpenAnswer = hasOpenAnswer || isOpen
            load()
            notice = trouble ?? why ?? .failed
        }
    }

    /// Somebody who was in before: what is left of that comes first.
    private func unfinished(of asker: FriendAsker, in look: FriendPeopleLook) -> Card? {
        guard let person = asker.account, let writing = look.chapter.writers[person],
              !look.members.contains(where: { $0.account == person && $0.isIn }) else { return nil }
        let photos = look.photos(of: person).count
        if let card = cards.first(where: { $0.account == person && [.remove, .leave].contains($0.note?.kind) }) { return card }
        return switch writing.state {
        case .open where writing.isUsed: card(.gone(photos: photos), of: person)
        case .closing(let reason): card(.photosLeft(photos, wasRemoved: reason == .removed), of: person)
        case .open, .closed: nil
        }
    }

    /// - Parameter first: what is left of an earlier stay, without photos.
    private func letIn(_ asker: FriendAsker, after first: Card?, seen look: FriendPeopleLook) async throws -> FriendDoorOutcome {
        self.look = nil
        guard let first else { return try await door.approve(asker, seen: look) }
        switch try await clear(first, seen: look) {
        case .done?, .tidied?: break
        case .notKnown(_, let why)?: return .notDone(why: why)
        default: return .notDone(why: nil)
        }
        let now = try await door.look()
        guard let again = now.askers.first(where: { Self.isSame($0, asker) }) else { return .notDone(why: .conflict) }
        return try await door.approve(again, seen: now)
    }

    private static func isSame(_ one: FriendAsker, _ other: FriendAsker) -> Bool {
        if let account = one.account, let another = other.account { return account == another }
        return one.account == other.account && one.name == other.name && one.contact == other.contact
    }

    /// What is left of somebody's stay, as the card said.
    func clear(_ card: Card, seen look: FriendPeopleLook) async throws -> FriendDepartureOutcome? {
        if let note = card.note {
            // What may still land isn't gone on with: only a look tells, and
            // then the photos are named first.
            if card.kind == .notSettled, look.standing(of: note) != .toEnd { return nil }
            return await door.finish(note)
        }
        guard let person = card.account else { return nil }
        return switch card.kind {
        case .gone(let photos): try await door.takeOutPhotos(of: FriendGone(account: person, photos: photos), seen: look)
        // None that this look could tell; one it couldn't read may be theirs.
        case .photosLeft(0, _) where look.chapter.unavailable.contains { $0.reason == .notRead }: nil
        case .photosLeft: try await door.tidy(after: person, seen: look)
        case .stillIn, .notSettled: nil
        }
    }

    // MARK: Words for errors

    static func notice(_ why: FriendSendTrouble?) -> Notice {
        if case .wait = why { return .offline }
        return .failed
    }

    static func notice(_ error: any Error) -> Notice { notice(FriendSendTrouble(error)) }
}

extension FriendPeopleModel.Card {
    /// Photos that go if one goes on with it.
    var photosToGo: Int {
        switch kind {
        case .gone(let photos): photos
        case .photosLeft(let photos, _): photos ?? 0
        case .stillIn, .notSettled: 0
        }
    }
}
