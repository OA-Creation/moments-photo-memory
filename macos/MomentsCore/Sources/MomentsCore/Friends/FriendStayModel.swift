// high-risk: sharing: a guest's own stay in a chapter with friends: leaving it, and coming back
import Foundation
import Observation

/// What the page of a guest may ask of iCloud about the guest's own stay.
/// When something throws, nothing was sent.
@MainActor
public protocol FriendStayDoor: AnyObject {
    /// This chapter's notes about the person: leaving, coming back, going in.
    func notes() throws -> [FriendAction]
    func look() async throws -> FriendWholeChapter
    func standing(in seen: FriendWholeChapter) throws -> FriendStanding
    func leave(seen: FriendWholeChapter) async throws -> FriendDepartureOutcome
    func comeBack(keepingPhotos: Bool, seen: FriendWholeChapter) async throws -> FriendDepartureOutcome
    func finish(_ note: FriendAction) async -> FriendDepartureOutcome
    /// The newer wish is to leave: nobody asks any more what is to stay.
    func forgetGoingIn() throws
}

extension FriendDeparture: FriendStayDoor {
    public func notes() throws -> [FriendAction] {
        try journal.contents().actions.filter {
            $0.zone == zone && $0.person == account && [.leave, .comeBack, .enter].contains($0.kind)
        }
    }

    public func look() async throws -> FriendWholeChapter {
        try await FriendChapterReader(zone: zone, account: account, source: source).read()
    }

    public func forgetGoingIn() throws { for note in try notes() where note.kind == .enter { try journal.giveUp(note) } }
}

/// This person's stay in a chapter that somebody else started. One for a
/// chapter in the whole app.
///
/// Photos and words go only after a yes that named how many. A leaving that
/// was interrupted is never gone on with by itself: "Check" looks, and if the
/// person is still in, it asks again.
@MainActor
@Observable
public final class FriendStayModel {
    /// Not settled, with "Check" or "Continue" beside it.
    public enum Card: Equatable, Sendable {
        /// The photos are gone, but whether the person is out isn't known.
        case leaving
        /// They began to leave, and this many photos are still there.
        case photosLeft(Int)
        /// Whether anything of it arrived isn't known.
        case notSettled
    }

    public struct Question: Equatable, Sendable, Identifiable {
        public enum Kind: Equatable, Sendable {
            /// - words: how many own pieces could go along.
            case leave(photos: Int, words: Int)
            /// They may have been here before, and this many photos are.
            case cameBack(photos: Int)
        }

        public let id = UUID()
        public let kind: Kind
        let photos: Set<String>
        /// Own words as they stood there, by record.
        let words: [String: String]

        /// Whether some of her words are there, also those not read this time.
        public let mayDeleteWords: Bool

        init(kind: Kind, photos: Set<String>, words: [String: String], mayDeleteWords: Bool = false) {
            (self.kind, self.photos, self.words, self.mayDeleteWords) = (kind, photos, words, mayDeleteWords)
        }

        /// The same thing asked again counts as the same question.
        func asksTheSame(as other: Question?) -> Bool { kind == other?.kind && photos == other?.photos && words == other?.words }
    }

    public private(set) var card: Card?
    public private(set) var question: Question?
    public private(set) var notice: FriendPeopleModel.Notice?
    /// iCloud confirmed that they are out: every page of the chapter goes.
    public private(set) var hasLeft = false
    public var isWorking: Bool { work.isWorking }
    /// One deletion at a time in a chapter, on all its pages.
    public var mayLeave: Bool { !isWorking && !hasLeft && words.writing.deletion(in: words.zone.zoneName) == nil }

    @ObservationIgnored private let door: any FriendStayDoor
    /// The chapter's one sender.
    @ObservationIgnored private let words: any FriendContributing
    @ObservationIgnored private var pages: [FriendPeopleModel.Page] = []
    @ObservationIgnored private var answered: Set<UUID> = []
    /// The photos that `card` counts.
    @ObservationIgnored private var counted: Set<String> = []
    /// Once for each opening of the page.
    @ObservationIgnored private var triedToComeIn = false
    /// A leaving of this device may still arrive.
    @ObservationIgnored private var mayStillLeave = false
    /// The last read found them in, with no leaving that could still arrive.
    @ObservationIgnored private var isSurelyIn = false
    /// Goes up when the pages that asked to leave went away.
    @ObservationIgnored private var hidden = 0
    private let work = FriendPageWork()

    public init(door: any FriendStayDoor, words: any FriendContributing) {
        self.door = door
        self.words = words
    }

    func show(on page: FriendReadingModel) {
        pages.removeAll { $0.model == nil }
        pages.append(FriendPeopleModel.Page(model: page))
        notice = nil
        // They went in again.
        hasLeft = false
        triedToComeIn = false
    }

    /// Somebody else is signed in now.
    public func close() {
        work.close()
        (card, question, notice) = (nil, nil, nil)
    }

    // MARK: After each whole read

    /// What the page just read says of this person. Sends only one thing:
    /// whoever left, and then went in again on this device, begins a new stay
    /// with that, as they were told when they went in.
    public func saw(_ chapter: FriendWholeChapter) {
        guard !work.isWorking, !work.isClosed else { return }
        settle(chapter)
        guard beginsAgain(chapter), !triedToComeIn else { return }
        triedToComeIn = true
        card = nil
        Task { await self.comeIn() }
    }

    private func settle(_ chapter: FriendWholeChapter) {
        guard let standing = try? door.standing(in: chapter), let notes = try? door.notes() else { return }
        mayStillLeave = hasWish(in: chapter.reading, notes: notes, kind: .leave)
        isSurelyIn = !mayStillLeave && chapter.reading.writers[words.account]?.state == .open
        if mayStillLeave {
            card = .notSettled
            if case .cameBack? = question?.kind { question = nil }
            return
        }
        card = nil
        var next: Question?
        counted = photos(in: chapter)
        switch standing {
        case .cameBack: next = ask(chapter, .cameBack)
        case .isLeaving, .hasLeft:
            // One that couldn't be read may still be there.
            card = !counted.isEmpty ? .photosLeft(counted.count) : wantsIn || !allPhotosAreTold(chapter) ? .notSettled : .leaving
        case .mayPost, .needsStarter, .recordUnclear: break
        }
        // What the person is reading stays while it is still true.
        if case .cameBack? = question?.kind, next?.asksTheSame(as: question) != true { question = nil }
        if question == nil { question = next }
    }

    /// A wish of this device that hasn't arrived but may.
    private func hasWish(in reading: FriendChapterReading, notes: [FriendAction], kind: FriendAction.Kind) -> Bool {
        notes.contains { (note: FriendAction) in
            note.kind == kind && note.phase == .unanswered && note.writer?.writing?.state == .open
                && note.writer?.writing?.mark == reading.writers[words.account]?.mark
        }
    }

    /// They went in again after the end of a stay, and none of its photos is
    /// left that would go with it.
    private func beginsAgain(_ chapter: FriendWholeChapter) -> Bool {
        [.hasLeft, .isLeaving(photos: 0)].contains(try? door.standing(in: chapter)) && wantsIn && photos(in: chapter).isEmpty
    }

    /// The last wish was to be in.
    private var wantsIn: Bool { (try? door.notes())?.contains { $0.kind == .enter || $0.kind == .comeBack } == true }

    private func photos(in chapter: FriendWholeChapter) -> Set<String> {
        guard let writing = chapter.reading.writers[words.account] else { return [] }
        return Set(chapter.reading.photosToTakeOut(of: words.account, period: writing.period).names)
    }

    private func allPhotosAreTold(_ chapter: FriendWholeChapter) -> Bool {
        guard let writing = chapter.reading.writers[words.account] else { return true }
        return chapter.reading.photosToTakeOut(of: words.account, period: writing.period).unclear.isEmpty
    }

    private enum Asking { case leave, cameBack }

    private func ask(_ chapter: FriendWholeChapter, _ asking: Asking) -> Question {
        let photos = photos(in: chapter)
        guard asking == .leave else { return Question(kind: .cameBack(photos: photos.count), photos: photos, words: [:]) }
        let mine = chapter.reading.entries.filter { $0.writer == words.account }
        return Question(
            kind: .leave(photos: photos.count, words: mine.count), photos: photos,
            words: Dictionary(mine.map { ($0.name, $0.text) }, uniquingKeysWith: { first, _ in first }),
            mayDeleteWords: !mine.isEmpty || !allWordsAreRead(chapter)
        )
    }

    /// Whether no words of this person may be hidden among what can't be read.
    private func allWordsAreRead(_ chapter: FriendWholeChapter) -> Bool {
        !chapter.reading.unavailable.contains { (record: FriendChapterReading.Unavailable) in
            guard record.creator == nil || record.creator == words.account else { return false }
            return record.kind == .entry || record.kind == .unknown && record.reason == .notRead
        }
    }

    // MARK: Leaving

    /// "Leave this chapter…": reads again first, so that the question names
    /// what is there now.
    public func askToLeave() async {
        guard mayLeave else { return }
        await work.run {
            self.notice = nil
            let hidden = self.hidden
            if let chapter = await self.lookAgain(), hidden == self.hidden { self.question = self.ask(chapter, .leave) }
        }
    }

    /// "Check" and "Continue". For a leaving it only looks, and asks again.
    /// Whoever went in again goes on with that: the photos that the card
    /// counted go, and a new stay begins.
    public func goOn() async {
        await work.idle()
        guard let shown = card, !isWorking, !hasLeft else { return }
        // The person always sees something of it.
        guard mayLeave else { return notice = .failed }
        if shown != .leaving, wantsIn {
            let asked = Question(kind: .cameBack(photos: counted.count), photos: counted, words: [:])
            return await change(asked) { (chapter: FriendWholeChapter) in
                // Open again, with photos in it: that is the question.
                guard self.wantsIn, chapter.reading.writers[self.words.account]?.state != .open else { return .changed }
                return try await self.comeBack(keepingPhotos: false, asked, seen: chapter)
            }
        }
        await work.run {
            self.notice = nil
            let hidden = self.hidden
            guard let chapter = await self.lookAgain(), self.card != nil, hidden == self.hidden else { return }
            self.question = self.ask(chapter, .leave)
        }
    }

    /// The page or its list went away with the question whether to leave. The
    /// other one is asked again by the next read.
    public func hideLeaving() {
        hidden += 1
        if case .leave? = question?.kind { question = nil }
    }

    /// The question went away without an answer, or right before one is heard.
    public func hide(_ asked: Question) { if question == asked { question = nil } }

    /// "Cancel" where it asks whether to leave. An older wish that may still
    /// arrive ends with it: from now on the person stays.
    @discardableResult
    public func cancel(_ asked: Question) -> Task<Void, Never>? {
        guard answered.insert(asked.id).inserted else { return nil }
        if question == asked { question = nil }
        guard case .leave = asked.kind, mayStillLeave else { return nil }
        return Task {
            await self.work.idle()
            await self.change(asked) { (chapter: FriendWholeChapter) in
                guard chapter.reading.writers[self.words.account]?.state == .open else { return .changed }
                return try await self.door.comeBack(keepingPhotos: true, seen: chapter)
            }
        }
    }

    /// The person's yes to leaving. It counts once.
    /// - Parameter withWords: also deletes the words they wrote here. A copy
    ///   stays on this device.
    @discardableResult
    public func leave(_ asked: Question, withWords: Bool) -> Task<Void, Never>? {
        guard case .leave = asked.kind, answered.insert(asked.id).inserted else { return nil }
        if question == asked { question = nil }
        return Task {
            await self.work.idle()
            await self.change(asked) { (chapter: FriendWholeChapter) in
                try await self.leaveNow(asked, withWords: withWords, seen: chapter)
            }
        }
    }

    private func leaveNow(_ asked: Question, withWords: Bool, seen chapter: FriendWholeChapter) async throws -> FriendDepartureOutcome {
        var chapter = chapter
        let now = ask(chapter, .leave)
        guard now.photos.isSubset(of: asked.photos), !withWords || now.words.allSatisfy({ asked.words[$0.key] == $0.value }) else {
            // More is there than was named.
            question = now
            return .changed
        }
        // Words that can't be read may be theirs: nothing goes before all can.
        if withWords, !allWordsAreRead(chapter) { return .changed }
        try door.forgetGoingIn()
        if withWords, !now.words.isEmpty {
            // First: whoever is out can't delete them any more.
            guard try await deleteWords(Set(now.words.keys), seen: chapter) else { return .notKnown(.asked, why: nil) }
            chapter = try await door.look()
        }
        guard mayGo(chapter, asked, withWords: withWords) else { return .changed }
        // An older try may have come further than this device heard.
        let old = try door.notes().filter { $0.kind == .leave }
        for note in old {
            switch await door.finish(note) {
            case .done(let unclear): return .done(unclear: unclear)
            case .out: return .out
            case .notKnown(let stage, let why): return .notKnown(stage, why: why)
            case .stillIn, .changed, .tidied, .back, .outdated: break
            }
        }
        if !old.isEmpty {
            chapter = try await door.look()
            guard mayGo(chapter, asked, withWords: withWords) else { return .changed }
        }
        // What is added after this read makes the leaving fail.
        isSurelyIn = false
        return try await door.leave(seen: chapter)
    }

    /// Nothing came in meanwhile that would go unasked, or stay for good
    /// though it was to go. Otherwise it asks again.
    private func mayGo(_ chapter: FriendWholeChapter, _ asked: Question, withWords: Bool) -> Bool {
        let now = ask(chapter, .leave)
        guard now.photos.isSubset(of: asked.photos), !withWords || now.words.isEmpty else {
            question = now
            return false
        }
        return !withWords || allWordsAreRead(chapter)
    }

    /// - Returns: false if some may still be there. Then nobody leaves yet.
    private func deleteWords(_ names: Set<String>, seen chapter: FriendWholeChapter) async throws -> Bool {
        for note in try words.notes() where note.kind == .post { _ = await words.finish(note) }
        // One that is still under way could bring words back.
        guard try !words.notes().contains(where: { $0.kind == .post }) else { return false }
        for entry in chapter.reading.entries where names.contains(entry.name) {
            var photo: FriendPhotoID?
            if case .photo(let id) = entry.place { photo = id }
            try words.writing.keepCopy(
                entry.text, place: MyWriting.Place(chapterID: words.zone.zoneName, photoID: photo?.name), record: entry.name, writtenAt: entry.created
            )
        }
        guard try await words.takeOut(names, seen: chapter) == .takenOut else { return false }
        words.writing.tellPages(gone: names)
        return true
    }

    // MARK: Coming back

    /// The answer to `cameBack`: the photos from before stay, or they go and
    /// a new stay begins. Words stay either way.
    @discardableResult
    public func answer(_ asked: Question, keepsPhotos: Bool) -> Task<Void, Never>? {
        guard case .cameBack = asked.kind, answered.insert(asked.id).inserted else { return nil }
        if question == asked { question = nil }
        return Task {
            await self.work.idle()
            await self.change(asked) { (chapter: FriendWholeChapter) in
                try await self.comeBack(keepingPhotos: keepsPhotos, asked, seen: chapter)
            }
        }
    }

    private func comeBack(keepingPhotos: Bool, _ asked: Question, seen chapter: FriendWholeChapter) async throws -> FriendDepartureOutcome {
        var chapter = chapter
        guard photos(in: chapter).isSubset(of: asked.photos) else { return .changed }
        if !keepingPhotos {
            let old = try door.notes().filter { $0.kind == .comeBack }
            for note in old {
                switch await door.finish(note) {
                case .back(let unclear): return .back(unclear: unclear)
                case .out: return .out
                case .notKnown(let stage, let why): return .notKnown(stage, why: why)
                case .done, .stillIn, .changed, .tidied, .outdated: break
                }
            }
            if !old.isEmpty { chapter = try await door.look() }
        }
        return try await door.comeBack(keepingPhotos: keepingPhotos, seen: chapter)
    }

    private func comeIn() async {
        await change(Question(kind: .cameBack(photos: 0), photos: [], words: [:])) { (chapter: FriendWholeChapter) in
            guard self.beginsAgain(chapter) else { return .changed }
            return try await self.comeBack(keepingPhotos: false, Question(kind: .cameBack(photos: 0), photos: [], words: [:]), seen: chapter)
        }
    }

    // MARK: Steps

    /// Everything that sends goes through here, one at a time in the chapter,
    /// also with what the pages take out.
    private func change(_ asked: Question, _ step: @escaping @MainActor (FriendWholeChapter) async throws -> FriendDepartureOutcome) async {
        let zone = words.zone.zoneName
        await work.run {
            guard self.words.writing.deletion(in: zone) == nil else { return self.notice = .failed }
            self.notice = nil
            self.words.writing.setDeletion(MyWritingDeletion(name: FriendRecordName.heading), in: zone)
            var why: FriendPeopleModel.Notice?, isOpenEnd = false
            do {
                let outcome = try await step(try await self.door.look())
                switch outcome {
                case .done, .out: self.isOut()
                case .back: break
                // A new question says it.
                case .changed: why = self.question == nil ? .failed : nil
                case .notKnown(_, let trouble): (why, isOpenEnd) = (FriendPeopleModel.notice(trouble), true)
                case .stillIn, .tidied: why = .failed
                case .outdated: break
                }
            } catch FriendReadFailure.notThere { await self.isGone() } catch { why = FriendPeopleModel.notice(error) }
            self.words.writing.setDeletion(nil, in: zone)
            guard !self.hasLeft, !self.work.isClosed else { return }
            if let now = await self.lookAgain() {
                self.words.writing.tellPages(gone: asked.photos.subtracting(now.reading.names))
            }
            // The card says that already.
            self.notice = isOpenEnd && self.card != nil ? nil : why
            for page in self.pages.compactMap(\.model) { await page.refresh() }
        }
    }

    /// Nil if it couldn't be read, or the person is out.
    private func lookAgain() async -> FriendWholeChapter? {
        do {
            let chapter = try await door.look()
            guard !work.isClosed else { return nil }
            settle(chapter)
            return chapter
        } catch FriendReadFailure.notThere {
            await isGone()
        } catch {
            guard !work.isClosed else { return nil }
            notice = FriendPeopleModel.notice(error)
        }
        return nil
    }

    // MARK: Out

    private func isOut() {
        guard !work.isClosed else { return }
        hasLeft = true
        (card, question, notice) = (nil, nil, nil)
        for page in pages.compactMap(\.model) { page.end() }
    }

    /// Its pages read that themselves, and say why they close.
    private func isGone() async {
        guard await !endsLeaving() else { return }
        for page in pages.compactMap(\.model) { Task { await page.refresh() } }
    }

    /// iCloud has no such chapter for this person any more. After a wish to
    /// leave that is what they wanted, and nothing more is said.
    ///
    /// If they were surely in after that wish, somebody else ended it.
    func endsLeaving() async -> Bool {
        let left = ((try? door.notes()) ?? []).filter { $0.kind == .leave }
        guard !left.isEmpty else { return false }
        for note in left { _ = await door.finish(note) }
        guard !isSurelyIn else { return false }
        isOut()
        return true
    }
}
