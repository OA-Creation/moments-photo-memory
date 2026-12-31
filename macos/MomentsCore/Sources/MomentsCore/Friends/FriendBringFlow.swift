// high-risk: sharing: bringing words and photos from a person's own chapter into one with friends, step by step
import Foundation
import Observation

/// Where the page gets everything from: the library, iCloud and the pictures
/// of the open chapter, or a made-up state for tests.
@MainActor
public struct FriendBringTools {
    /// One of the person's own chapters.
    public struct Chapter: Equatable, Sendable, Identifiable {
        public let id: String
        public let title: String
        /// In the chapter's order.
        public let items: [FriendStartChoice.Item]
        /// In the library.
        public let cover: String?
        /// Nil without a date.
        public let days: ChapterDays?

        public init(id: String, title: String, items: [FriendStartChoice.Item], cover: String? = nil, days: ChapterDays? = nil) {
            self.id = id
            self.title = title
            self.items = items
            self.cover = cover
            self.days = days
        }

        var photos: [String] { items.filter { !$0.isVideo }.map(\.id) }
    }

    /// Whether the person has to say first whose words these are.
    public var mustAsk: () -> LibraryAccounts.Doubt?
    public var keepAnswer: (Bool) throws -> Void
    /// The newest first.
    public var chapters: () async -> [Chapter]
    /// `FriendWordsOffer.make` with `isBringing`; nil if it can't be told now.
    public var offer: (Chapter) async -> FriendChapterWords?
    /// Whether exactly this offer would still be made, and the copies are of
    /// the photos as they are now.
    public var isStill: (Chapter, FriendChapterWords) async -> Bool
    /// `FriendPhotoLooks.own`.
    public var own: ([String]) -> [FriendPhotoMatcher.Own]
    /// How these pictures of the open chapter look. One that can't be had is
    /// missing.
    public var looks: ([FriendPhotoID]) async -> [FriendPhotoID: FriendPhotoMatcher.Look]
    /// Both as in `FriendStartTools`.
    public var prepare: ([String], @escaping @MainActor (Int) -> Void) async throws -> [String: Int]
    public var lend: ([String], ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome

    public init(
        mustAsk: @escaping () -> LibraryAccounts.Doubt?, keepAnswer: @escaping (Bool) throws -> Void, chapters: @escaping () async -> [Chapter],
        offer: @escaping (Chapter) async -> FriendChapterWords?, isStill: @escaping (Chapter, FriendChapterWords) async -> Bool,
        own: @escaping ([String]) -> [FriendPhotoMatcher.Own],
        looks: @escaping ([FriendPhotoID]) async -> [FriendPhotoID: FriendPhotoMatcher.Look],
        prepare: @escaping ([String], @escaping @MainActor (Int) -> Void) async throws -> [String: Int],
        lend: @escaping ([String], ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome
    ) {
        self.mustAsk = mustAsk
        self.keepAnswer = keepAnswer
        self.chapters = chapters
        self.offer = offer
        self.isStill = isStill
        self.own = own
        self.looks = looks
        self.prepare = prepare
        self.lend = lend
    }
}

/// One opening of "Bring from my chapter…" in a chapter this person is in.
/// They pick a chapter of theirs, see which words go where, and only then
/// anything is sent. What the button named goes at once; if some of it can't
/// be loaded or doesn't fit into one step, they see first what does.
@MainActor
@Observable
public final class FriendBringFlow: Identifiable {
    public enum Page: Equatable, Sendable {
        /// Did they write all the words here?
        case asking
        /// From which chapter?
        case chapters
        case reading
        /// The library or iCloud couldn't be read, so nothing is offered.
        case unread
        /// Nothing in that chapter can be brought.
        case nothing
        case choose
        case preparing(done: Int, total: Int)
        /// Only a part of what was ticked can go now. Nothing of it was sent.
        case confirm
        case sending
        /// None of the round is in the chapter, and it can't appear later.
        case notAdded
        /// The round may be in the chapter, or still appear.
        case notKnown
    }

    public private(set) var page: Page
    public private(set) var chapters: [FriendBringTools.Chapter] = []
    /// The library was read for them, so an empty list is the answer.
    public private(set) var hasListed = false
    /// By chapter: how many of its photos are surely in the open one.
    public private(set) var same: [String: Int] = [:]
    /// The one they picked.
    public private(set) var chapter: FriendBringTools.Chapter?
    /// Nil until it was read.
    public private(set) var choice: FriendBringChoice?
    public private(set) var round: FriendBringChoice.Round?
    /// The library or the open chapter changed after this was shown, so
    /// nothing was sent; it is shown anew.
    public private(set) var hasChanged = false
    /// With `notAdded`: whether it surely never was in the chapter.
    public private(set) var wasNever = true
    public private(set) var trouble: FriendSendTrouble?
    /// An earlier round is in the chapter.
    public private(set) var hasLanded = false
    /// "Cancel" while it was being sent: it is looked what became of it.
    public private(set) var isCalledOff = false
    /// The page can close.
    public private(set) var isDone = false
    public var isWorking: Bool { work.isWorking }

    @ObservationIgnored private let tools: FriendBringTools
    @ObservationIgnored private weak var open: FriendReadingModel?
    /// Why they are asked whose words these are.
    public let doubt: LibraryAccounts.Doubt?
    @ObservationIgnored private let writing: FriendWritingModel
    private let work = FriendPageWork()
    @ObservationIgnored private var looks: [FriendPhotoID: FriendPhotoMatcher.Look] = [:]
    @ObservationIgnored private var comparing: Task<Void, Never>?
    /// What was sent last, with its names.
    @ObservationIgnored private var sent: FriendPost?
    /// The first of all photos that were added, as the chapter orders them.
    @ObservationIgnored private(set) var first: FriendPhotoID?

    init(tools: FriendBringTools, chapter: FriendReadingModel, writing: FriendWritingModel) {
        self.tools = tools
        open = chapter
        self.writing = writing
        // At once, so that nothing shows before the question.
        doubt = tools.mustAsk()
        page = doubt == nil ? .chapters : .asking
    }

    public var starter: FriendChapterPage.Writer { open?.page?.starter ?? .unknown }

    /// Whether this person may still add something here, by the last read.
    public var mayAdd: Bool { page == .choose && !isWorking && choice?.isEmpty == false && writing.mayWrite }
    public var mayTryAgain: Bool { page == .notAdded && !isWorking && writing.mayWrite }
    /// Everything that is ticked goes in this step.
    public var isInOneGo: Bool { round.flatMap { choice?.isAll($0) } == true }
    /// Ticked photos that wait for another round.
    public var left: Int { (choice?.chosenPhotos.count ?? 0) - (round?.photos.count ?? 0) }

    // MARK: Which chapter

    func begin() { if page == .chapters { showChapters() } }

    /// Asked once. If the answer can't be kept, the words stay out.
    public func answer(allMine: Bool) {
        guard page == .asking else { return }
        try? tools.keepAnswer(allMine)
        page = .chapters
        showChapters()
    }

    /// The list comes first; what is alike follows.
    private func showChapters() {
        comparing?.cancel()
        comparing = Task { [weak self, tools] in
            let all = await tools.chapters()
            guard !Task.isCancelled, let self, !self.isDone else { return }
            self.chapters = all
            self.hasListed = true
            await self.compare()
        }
    }

    private func compare() async {
        guard !chapters.isEmpty, let reading = open?.reading else { return }
        await look(at: reading)
        for chapter in chapters {
            guard !Task.isCancelled, !isDone else { return }
            let matches = FriendPhotoMatcher.matches(tools.own(chapter.photos), in: reading, looks: looks)
            same[chapter.id] = matches.values.count { if case .sure = $0 { true } else { false } }
            await Task.yield()
        }
    }

    private func look(at reading: FriendChapterReading) async {
        let missing = reading.photos.map(\.id).filter { looks[$0] == nil }
        guard !missing.isEmpty else { return }
        looks.merge(await tools.looks(missing)) { (_: FriendPhotoMatcher.Look, new: FriendPhotoMatcher.Look) in new }
    }

    /// "Another chapter", and back to the list. What was decided is let go.
    public func chooseAnother() {
        guard [.unread, .nothing, .choose].contains(page), !isWorking else { return }
        chapter = nil
        choice = nil
        hasChanged = false
        trouble = nil
        page = .chapters
        showChapters()
    }

    public func pick(_ id: String) async {
        guard page == .chapters, !isWorking, let picked = chapters.first(where: { $0.id == id }) else { return }
        comparing?.cancel()
        chapter = picked
        await read()
    }

    /// Also after `unread`.
    public func read() async {
        guard page == .chapters || page == .unread, chapter != nil else { return }
        await work.run { await self.readNow() }
    }

    // MARK: Reading

    private func readNow() async {
        guard let chapter else { return }
        page = .reading
        round = nil
        trouble = nil
        do {
            let seen = try await writing.sender.read()
            guard let offer = await tools.offer(chapter), let now = await choice(offer, seen.reading) else { throw FriendNotSent.unread }
            try Task.checkCancellation()
            guard !isDone else { return }
            choice = now
            page = now.hasNothing ? .nothing : .choose
        } catch {
            guard !isDone else { return }
            trouble = error is FriendNotSent ? nil : FriendSendTrouble(error)
            page = .unread
            readAgain()
        }
    }

    /// With everything the person decided so far.
    private func choice(_ offer: FriendChapterWords, _ reading: FriendChapterReading) async -> FriendBringChoice? {
        guard let chapter else { return nil }
        await look(at: reading)
        let basis = FriendBringChoice.Basis(
            offer: offer, videos: Set(chapter.items.filter(\.isVideo).map(\.id)), own: tools.own(chapter.photos), chapter: reading, looks: looks
        )
        return choice.map { $0.on(basis) } ?? FriendBringChoice(basis)
    }

    // MARK: Choosing

    /// While the person chooses; never later.
    private func change(_ body: (inout FriendBringChoice) -> Void) {
        guard page == .choose, !isWorking, var now = choice else { return }
        body(&now)
        choice = now
    }

    public func toggle(photo id: String) { change { $0.toggle(photo: id) } }
    /// - Parameter isNotThere: words that may be there; the person was asked,
    ///   and says that they aren't.
    public func toggle(word id: String, isNotThere: Bool = false) { change { $0.toggle(word: id, isNotThere: isNotThere) } }
    public func put(_ id: String, _ target: FriendBringChoice.Target) { change { $0.put(id, target) } }

    // MARK: Sending

    /// The button that says how much is ticked, and the one that says how much
    /// of it can go.
    public func add() async {
        if page == .confirm, let round { return await send(round) }
        guard mayAdd else { return }
        await work.run {
            guard await self.prepare(), let round = self.round else { return }
            if self.isInOneGo { await self.sendNow(round) } else { self.page = .confirm }
        }
    }

    /// False if the page is another one now.
    private func prepare() async -> Bool {
        guard var now = choice else { return false }
        hasChanged = false
        isCalledOff = false
        trouble = nil
        round = nil
        let ids = now.next
        let sizes: [String: Int]
        if !ids.isEmpty { page = .preparing(done: 0, total: ids.count) }
        do {
            // Also without photos: the copies of an earlier round are let go.
            sizes = try await tools.prepare(ids) { [weak self] done in
                guard let self, case .preparing = self.page else { return }
                self.page = .preparing(done: done, total: ids.count)
            }
            try Task.checkCancellation()
        } catch {
            isCalledOff = false
            if !isDone { page = .choose }
            return false
        }
        round = now.round(of: ids, sizes: sizes)
        choice = now
        if round == nil { page = .choose }
        return round != nil
    }

    /// From `confirm`.
    public func back() {
        guard page == .confirm, !isWorking else { return }
        round = nil
        page = .choose
    }

    private func send(_ round: FriendBringChoice.Round) async { await work.run { await self.sendNow(round) } }

    private func sendNow(_ round: FriendBringChoice.Round) async {
        wasTold()
        trouble = nil
        wasNever = true
        isCalledOff = false
        sent = nil
        page = .sending
        do {
            let outcome = try await writing.sendOnce { try await self.post(round, seen: $0) }
            // Called off: whether it got there is only looked at.
            if case .notKnown = outcome, Task.isCancelled, let found = await writing.lookAfterLibrary() {
                await took(found, round)
            } else {
                await took(outcome, round)
            }
        } catch is CancellationError {
            // Nothing was sent.
            isCalledOff = false
            page = before(round)
        } catch let why as FriendNotSent where [.wordsChanged, .alreadyThere, .mayBeThere, .photoGone, .unread].contains(why) {
            await readNow()
            if page == .choose { hasChanged = true }
        } catch {
            trouble = error is FriendNotSent ? nil : FriendSendTrouble(error)
            page = .notAdded
            readAgain()
        }
    }

    /// Where the person decides about it again.
    private func before(_ round: FriendBringChoice.Round) -> Page { choice?.isAll(round) == true ? .choose : .confirm }

    /// `seen` is newer than what the page shows. Unless that would look the
    /// same, the person has to see it first.
    private func post(_ round: FriendBringChoice.Round, seen: FriendWholeChapter) async throws -> FriendPostOutcome {
        guard let shown = choice, let chapter else { throw FriendNotSent.wordsChanged }
        guard let now = await choice(shown.offer, seen.reading) else { throw FriendNotSent.unread }
        try Task.checkCancellation()
        guard now.sends(sameAs: shown) else { throw FriendNotSent.wordsChanged }
        let isStill = { (offer: FriendChapterWords) async -> Bool in await self.tools.isStill(chapter, offer) }
        return try await tools.lend(round.photos) { photos in
            // With words, the step asks by itself.
            if round.words.isEmpty {
                let isSame = await isStill(shown.offer)
                try Task.checkCancellation()
                guard isSame else { throw FriendNotSent.wordsChanged }
            }
            return try await self.writing.sender.send(now.step(round, photos: photos), seen: seen, naming: { self.sent = $0 }, isStill: isStill)
        }
    }

    private func took(_ outcome: FriendPostOutcome, _ round: FriendBringChoice.Round) async {
        // The page is gone. Whoever comes back is told there.
        guard !isDone else { return }
        let wasCalledOff = isCalledOff
        isCalledOff = false
        switch outcome {
        case .added(let notThereNow):
            let photos = sent?.photos.map(\.id) ?? []
            if let sent { writing.show(sent, except: notThereNow) }
            first = (photos + [first].compactMap { $0 }).min()
            choice?.landed(round, photos: photos)
            let isAll = choice?.isAll(round) == true
            hasLanded = true
            trouble = nil
            self.round = nil
            if isAll {
                readAgain()
                leave()
            } else {
                // What is left stands there, and waits for the person.
                // Also if this was called off.
                let photosLeft = Set(choice?.chosenPhotos ?? []).subtracting(round.photos)
                let wordsLeft = (choice?.chosenWords ?? []).subtracting(round.words)
                await Task { await self.readNow() }.value
                // Something else changed: they see that it isn't ticked any more.
                if page == .choose, let choice, !photosLeft.isSubset(of: choice.chosenPhotos) || !wordsLeft.isSubset(of: choice.chosenWords) {
                    hasChanged = true
                }
                readAgain()
            }
        case .notThere(let wasNever, let why):
            self.wasNever = wasNever
            trouble = why == .stopped ? nil : why
            page = wasCalledOff && wasNever ? before(round) : .notAdded
            if page != .notAdded { wasTold() }
            readAgain()
        case .notKnown(_, let why):
            trouble = why == .stopped ? nil : why
            page = .notKnown
            readAgain()
        case .outdated: leave()
        }
    }

    /// Also tells whether the chapter is still open for this person.
    private func readAgain() {
        let open = open
        Task { await open?.refresh() }
    }

    /// The same once more, as the person asks.
    public func tryAgain() async {
        guard mayTryAgain, let round else { return }
        await send(round)
    }

    /// Looks what became of it. Sends nothing of it.
    public func check() async {
        guard page == .notKnown, !isWorking, let round else { return }
        await work.run {
            if let outcome = await self.writing.lookAfterLibrary() { return await self.took(outcome, round) }
            // Settled somewhere else meanwhile: then the chapter tells.
            guard let sent = self.sent, let names = try? await self.writing.sender.read().reading.names else { return }
            let all = self.writing.names(of: sent)
            await self.took(
                all.isDisjoint(with: names) ? .notThere(wasNever: false, why: nil) : .added(notThereNow: all.subtracting(names)), round
            )
        }
    }

    // MARK: Leaving

    /// "Cancel" and "Not now". While something is prepared or sent it is
    /// called off, and the page then says what became of it. Whoever doesn't
    /// want to wait for that leaves with a second press, and finds it in the
    /// chapter.
    public func cancel() {
        switch page {
        case .preparing where isWorking && !isCalledOff, .sending where isWorking && !isCalledOff:
            isCalledOff = true
            work.cancel()
        default: leave()
        }
    }

    private func leave() {
        guard !isDone else { return }
        close()
        open?.closeBringing(self)
    }

    /// This page said that it wasn't added, and the person went on from there.
    /// Until then the chapter would say it.
    func wasTold() { if let sent { writing.sender.forgetNotAdded(writing.names(of: sent)) } }

    /// The page went away. What was not sent yet is not sent any more.
    func close() {
        isDone = true
        comparing?.cancel()
        work.close()
    }
}

// MARK: The chapter's side

extension FriendWritingModel {
    /// The records of a post, as far as this device kept its words.
    func names(of post: FriendPost) -> Set<String> {
        Set(post.photos.map(\.id.name) + entries(of: post).map(\.name))
    }

    private func entries(of post: FriendPost) -> [FriendChapterReading.Entry] {
        let known = (try? writing.contents().entries.flatMap(\.submissions)) ?? []
        return post.words.compactMap { words in
            guard let kept = known.first(where: { $0.id == words.submissionID }), let record = kept.record else { return nil }
            var place = FriendChapterReading.Entry.Place.chapter
            if case .newUnder(let photo) = words.target { place = .photo(photo) }
            return .init(name: record, writer: sender.account, text: kept.text, place: place, created: kept.writtenAt)
        }
    }

    /// iCloud confirmed all of it: shown at once, and the next read decides.
    func show(_ post: FriendPost, except gone: Set<String>) {
        page?.landed(post.photos.map(\.id).filter { !gone.contains($0.name) })
        for entry in entries(of: post) where !gone.contains(entry.name) { landed(entry) }
    }
}
