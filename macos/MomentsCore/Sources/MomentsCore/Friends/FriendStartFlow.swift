// high-risk: sharing: starting a chapter with friends, step by step: which photos and words go in, and when
import Foundation
import Observation

/// Where the start page gets everything from: the library and iCloud, or a
/// made-up state for tests.
@MainActor
public struct FriendStartTools {
    /// Whether the person has to say first whose words these are.
    public var mustAsk: () -> LibraryAccounts.Doubt?
    public var keepAnswer: (Bool) throws -> Void
    /// `FriendWordsOffer.make` for these photos; nil if it can't be told now.
    public var offer: ([String]) async -> FriendChapterWords?
    public var isStill: (FriendChapterWords) async -> Bool
    /// Makes the clean copies, telling how many are done, and says how many
    /// bytes each takes. One that is missing couldn't be loaded. Throws only
    /// when it was called off.
    public var prepare: ([String], @escaping @MainActor (Int) -> Void) async throws -> [String: Int]
    /// Hands these copies over as files while the work runs.
    public var lend: ([String], ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome
    /// A new chapter for every try; nil if nobody is signed in any more.
    public var newChapter: () -> (any FriendStartChapter)?

    public init(
        mustAsk: @escaping () -> LibraryAccounts.Doubt?, keepAnswer: @escaping (Bool) throws -> Void,
        offer: @escaping ([String]) async -> FriendChapterWords?, isStill: @escaping (FriendChapterWords) async -> Bool,
        prepare: @escaping ([String], @escaping @MainActor (Int) -> Void) async throws -> [String: Int],
        lend: @escaping ([String], ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome,
        newChapter: @escaping () -> (any FriendStartChapter)?
    ) {
        self.mustAsk = mustAsk
        self.keepAnswer = keepAnswer
        self.offer = offer
        self.isStill = isStill
        self.prepare = prepare
        self.lend = lend
        self.newChapter = newChapter
    }
}

/// One opening of "Share with friends…" on the Mac. The person chooses photos
/// and words, sees what friends will get and how much it takes, and only then
/// anything is sent. More than one step holds goes in rounds, each of them
/// started by the person.
@MainActor
@Observable
public final class FriendStartFlow: Identifiable {
    public enum Page: Equatable, Sendable {
        case reading
        /// Did they write all the words here?
        case asking
        /// The library or iCloud couldn't be read, so nothing is offered.
        case unread
        case choose
        case preparing(done: Int, total: Int)
        /// What friends will see. Nothing has been sent of this round.
        case confirm
        case sending
        /// Everything of the round is in the chapter.
        case ready
        /// None of the round is in the chapter, and it can't appear later.
        case notAdded
        /// The round may be in the chapter, or still appear.
        case notKnown
        /// An empty chapter may stand in iCloud. Nothing of the person's is in it.
        case unfinished
    }

    public private(set) var page = Page.reading
    /// Why they are asked whose words these are.
    public let doubt: LibraryAccounts.Doubt?
    /// The page can close.
    public private(set) var isDone = false
    public var isWorking: Bool { work.isWorking }
    public private(set) var choice: FriendStartChoice
    public private(set) var round: FriendStartChoice.Round?
    /// The name friends see. It can't change once the chapter stands.
    public var name: String
    /// The library changed after the words were shown; they are shown anew.
    public private(set) var hasNewWords = false
    public private(set) var trouble: FriendSendTrouble?
    public private(set) var link: URL?
    /// Something of this chapter is in it already.
    public private(set) var hasLanded = false
    /// Taking the empty chapter away wasn't confirmed. It may still vanish, so
    /// nothing goes into it any more; the person can only ask for it again.
    public private(set) var isRemoving = false
    /// None of the photos and words was ever in the chapter.
    public private(set) var isNothingThere = true
    /// A chapter stands in iCloud, perhaps an empty one.
    public private(set) var stands = false
    /// Not even an empty chapter: only then it may be said that none was made.
    public var isNotCreated: Bool { page == .notAdded && !stands }

    private let tools: FriendStartTools
    @ObservationIgnored private var sentTexts: [String] = []
    @ObservationIgnored private var chapter: (any FriendStartChapter)?
    /// The chapter as it was read last; nil once something was sent.
    @ObservationIgnored private var seen: FriendWholeChapter?
    private let work = FriendPageWork()

    public init(items: [FriendStartChoice.Item], name: String, tools: FriendStartTools) {
        choice = FriendStartChoice(items: items)
        self.name = name
        self.tools = tools
        // At once, so that nothing shows before the question.
        doubt = tools.mustAsk()
        if doubt != nil { page = .asking }
    }

    /// While the person chooses; never later.
    public func toggle(photo id: String) {
        guard page == .choose else { return }
        choice.toggle(photo: id)
    }

    public func toggle(word id: String) {
        guard page == .choose else { return }
        choice.toggle(word: id)
    }

    /// Ticked photos that wait for another round, after the one that is shown.
    public var left: Int { later.count }
    /// Of those, the ones that nothing but the size of a round holds up.
    public var waiting: Int { later.filter { !choice.failed.contains($0) }.count }
    private var later: [String] {
        let now = Set(round?.photos ?? [])
        return choice.chosenPhotos.filter { !now.contains($0) }
    }

    public var mayGoOn: Bool { !isWorking && !choice.isEmpty }
    public var mayCreate: Bool {
        !isWorking && page == .confirm && round != nil && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    /// The empty chapter that was made can be taken away again. Never while a
    /// post may be in it.
    public var mayRemove: Bool {
        switch page {
        // Its setup has no answer, or its removal. No post was sent yet, or it is known not to be there.
        case .unfinished: true
        case .notAdded: stands && !hasLanded
        case .reading, .asking, .unread, .choose, .preparing, .confirm, .sending, .ready, .notKnown: false
        }
    }

    // MARK: Choosing

    /// Right after the page opened. Again after `answer`, if they are asked.
    public func begin() async {
        guard page == .reading else { return }
        await read()
    }

    /// Asked once; `begin` goes on. If the answer can't be kept, the words
    /// stay out.
    public func answer(allMine: Bool) {
        guard page == .asking else { return }
        try? tools.keepAnswer(allMine)
        page = .reading
    }

    /// Also after `unread`.
    public func read() async {
        guard [.reading, .unread].contains(page) else { return }
        await run { await self.readNow() }
    }

    private func readNow() async {
        page = .reading
        round = nil
        let offer = await tools.offer(choice.items.map(\.id))
        guard !Task.isCancelled, !work.isClosed else {
            if hasLanded { page = .ready } else if stands { page = .notAdded }
            return
        }
        if choice.show(offer) { hasNewWords = true }
        page = offer == nil ? .unread : .choose
    }

    public func next() async {
        guard page == .choose, mayGoOn else { return }
        await run { await self.prepareRound() }
    }

    /// The next round, when the person asks for it.
    public func addMore() async {
        guard page == .ready, left > 0 else { return }
        await run { await self.prepareRound() }
    }

    private func prepareRound() async {
        hasNewWords = false
        trouble = nil
        round = nil
        let ids = choice.next
        page = .preparing(done: 0, total: ids.count)
        let sizes: [String: Int]
        do {
            sizes = try await tools.prepare(ids) { [weak self] done in
                guard let self, case .preparing = self.page else { return }
                self.page = .preparing(done: done, total: ids.count)
            }
            try Task.checkCancellation()
        } catch { goBack(); return }
        round = choice.round(of: ids, sizes: sizes)
        guard round != nil else { goBack(); return }
        page = .confirm
    }

    /// From the confirmation.
    public func back() {
        guard !isWorking, page == .confirm else { return }
        goBack()
    }

    private func goBack() {
        round = nil
        page = hasLanded ? .ready : .choose
    }

    // MARK: Sending

    /// The person saw what friends will get, and how much it takes.
    public func create() async {
        guard mayCreate, let round else { return }
        trouble = nil
        page = .sending
        await run { await self.send(round) }
    }

    private func send(_ round: FriendStartChoice.Round) async {
        do {
            guard let offer = choice.offer else { throw FriendNotSent.wordsChanged }
            // Before anything is made.
            if !stands { try await makeSure(offer) }
            guard let chapter = chapter ?? tools.newChapter() else { throw FriendSendTrouble.wrongAccount }
            if !stands {
                switch try await chapter.create(name: name) {
                case .ready(let whole):
                    self.chapter = chapter
                    stands = true
                    seen = whole
                case .unfinished(let why):
                    self.chapter = chapter
                    trouble = why
                    page = .unfinished
                    return
                case .outdated: isDone = true; return
                case .notThere, .notEmpty: page = .notAdded; return
                }
            }
            let whole = if let seen { seen } else { try await chapter.read() }
            seen = nil
            try Task.checkCancellation()
            // Nobody but this page brought words of theirs in, so none of
            // these can stand there already.
            let mine = whole.reading.entries.filter { $0.writer == whole.reading.me }.map(\.text).sorted()
            let notThere = mine == sentTexts.sorted() ? round.words : []
            let outcome = try await tools.lend(round.photos) { photos in
                // With words, the step asks by itself.
                if round.words.isEmpty { try await self.makeSure(offer) }
                return try await chapter.send(
                    FriendStep(photos: photos, offer: offer, ticked: round.words, notThere: notThere), seen: whole,
                    isStill: self.tools.isStill
                )
            }
            await took(outcome, of: round)
        } catch FriendNotSent.wordsChanged {
            // Or it couldn't be read: only the new read can tell.
            await readNow()
        } catch is CancellationError {
            // Nothing was sent. With an empty chapter there, say so.
            page = stands ? .notAdded : .confirm
        } catch {
            trouble = error as? FriendSendTrouble
            page = .notAdded
        }
    }

    private func makeSure(_ offer: FriendChapterWords) async throws {
        let isSame = await tools.isStill(offer)
        try Task.checkCancellation()
        guard isSame else { throw FriendNotSent.wordsChanged }
    }

    private func took(_ outcome: FriendPostOutcome, of round: FriendStartChoice.Round) async {
        switch outcome {
        case .added:
            sentTexts += choice.chosenWords.filter { round.words.contains($0.id) }.map(\.text)
            choice.landed(round)
            hasLanded = true
            isNothingThere = false
            self.round = nil
            trouble = nil
            page = .ready
            if link == nil { link = await chapter?.link() }
        case .notThere(let wasNever, let why):
            if !wasNever { isNothingThere = false }
            trouble = why
            page = .notAdded
        case .notKnown(_, let why):
            trouble = why
            page = .notKnown
        case .outdated: isDone = true
        }
    }

    /// Looks what became of it. Sends no contents and never goes on by itself.
    public func check() async {
        guard let chapter, !isWorking else { return }
        switch page {
        case .notKnown:
            guard let round else { return }
            await run {
                if let outcome = await chapter.finish() { await self.took(outcome, of: round) }
            }
        case .unfinished where !isRemoving: await run { self.took(await chapter.look()) }
        default: break
        }
    }

    private func took(_ setup: FriendSetupOutcome) {
        switch setup {
        case .ready(let whole):
            stands = true
            seen = whole
            trouble = nil
            page = .confirm
        case .unfinished(let why):
            trouble = why
            page = .unfinished
        case .notThere:
            forgetChapter()
            page = .notAdded
        // It is a chapter like any other: the list shows it.
        case .notEmpty, .outdated: isDone = true
        }
    }

    /// Takes the empty chapter away.
    public func remove() async {
        guard mayRemove, !isWorking, let chapter else { return }
        await run {
            self.isRemoving = true
            let outcome = await chapter.remove()
            self.took(outcome)
            if outcome == .notThere { self.isDone = true }
        }
    }

    /// Back to the confirmation, where the person decides again.
    public func tryAgain() {
        guard page == .notAdded, !isWorking, !isDone else { return }
        if round == nil { goBack() } else { page = .confirm }
    }

    public func loadLink() async {
        guard page == .ready, link == nil, let chapter else { return }
        await run { self.link = await chapter.link() }
    }

    // MARK: Leaving

    /// "Cancel", "Not now", "Later" and "Done". While something is prepared or
    /// sent it is called off, and the page then says what became of it. An
    /// empty chapter isn't left behind without a word.
    public func cancel() {
        switch page {
        case .preparing, .sending: work.cancel()
        case .notAdded, .notKnown, .unfinished:
            if isWorking { work.cancel() } else if page == .notAdded, hasLanded { goBack() } else { leave() }
        case .ready: leave()
        case .reading, .asking, .unread, .choose, .confirm:
            if isWorking, stands { work.cancel() } else if hasLanded { goBack() } else if stands { page = .notAdded } else { leave() }
        }
    }

    private func leave() {
        isDone = true
        close()
    }

    /// The page went away. What was not sent yet is not sent any more.
    public func close() { work.close() }

    private func forgetChapter() {
        chapter = nil
        isRemoving = false
        stands = false
        seen = nil
    }

    /// One thing at a time, and nothing once the page may close.
    private func run(_ work: @escaping @MainActor () async -> Void) async {
        guard !isDone else { return }
        await self.work.run(work)
    }
}
