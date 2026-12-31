// high-risk: sharing: adding photos to a chapter with friends, step by step: which of them go, and when
import Foundation
import Observation

/// The photos that the person picked for one opening of "Add photos…", by
/// their place in the selection. Nothing of them leaves the device here.
@MainActor
public struct FriendAddTools {
    /// One clean copy, as far as the person has to know it.
    public struct Copy: Equatable, Sendable {
        public var bytes: Int
        public var time: FriendPhotoTime

        public init(bytes: Int, time: FriendPhotoTime) {
            self.bytes = bytes
            self.time = time
        }
    }

    /// Makes the clean copies, telling how many are done. One that is missing
    /// couldn't be loaded. Throws only when it was called off.
    public var prepare: ([Int], @escaping @MainActor (Int) -> Void) async throws -> [Int: Copy]
    /// Hands these copies over as files while the work runs.
    public var lend: ([Int], ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome

    public init(
        prepare: @escaping ([Int], @escaping @MainActor (Int) -> Void) async throws -> [Int: Copy],
        lend: @escaping ([Int], ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome
    ) {
        self.prepare = prepare
        self.lend = lend
    }
}

/// One opening of "Add photos…" in a chapter this person is in. They see what
/// goes and how much it takes, and only then anything is sent. More than one
/// step holds goes in rounds, each of them started by the person.
@MainActor
@Observable
public final class FriendAddFlow: Identifiable {
    public enum Page: Equatable, Sendable {
        case preparing(done: Int, total: Int)
        /// What goes into the chapter. Nothing has been sent of this round.
        case confirm
        case sending
        /// None of the round is in the chapter, and it can't appear later.
        case notAdded
        /// The round may be in the chapter, or still appear.
        case notKnown
    }

    /// What goes in one step.
    public struct Round: Equatable, Sendable {
        /// By their place in the selection, in its order.
        public let photos: [Int]
        public let bytes: Int
        /// Of those with a date.
        public let days: ChapterDays?
        public let undated: Int
    }

    public private(set) var page = Page.preparing(done: 0, total: 0)
    /// How many the person picked.
    public let count: Int
    public private(set) var round: Round?
    /// Those that can't be loaded now.
    public private(set) var failed: [Int] = []
    /// With `notAdded`: whether the photos surely never were in the chapter.
    public private(set) var wasNever = true
    public private(set) var trouble: FriendSendTrouble?
    /// An earlier round is in the chapter.
    public private(set) var hasLanded = false
    /// "Cancel" while it was being sent: it is looked what became of it.
    public private(set) var isCalledOff = false
    /// The page can close.
    public private(set) var isDone = false
    public var isWorking: Bool { work.isWorking }

    @ObservationIgnored private let tools: FriendAddTools
    @ObservationIgnored private weak var chapter: FriendReadingModel?
    @ObservationIgnored private let writing: FriendWritingModel
    private let work = FriendPageWork()
    /// The copies that are made and not in the chapter yet.
    private var copies: [Int: FriendAddTools.Copy] = [:]
    /// The names of the round that was sent last.
    @ObservationIgnored private var sent: [FriendPhotoID] = []
    /// The first of all that were added, as the chapter orders them.
    @ObservationIgnored private(set) var first: FriendPhotoID?

    init(count: Int, tools: FriendAddTools, chapter: FriendReadingModel, writing: FriendWritingModel) {
        self.count = count
        self.tools = tools
        self.chapter = chapter
        self.writing = writing
        page = .preparing(done: 0, total: count)
    }

    /// Photos that wait for another round, after the one that is shown.
    public var left: Int { copies.count - (round?.photos.count ?? 0) }

    public var starter: FriendChapterPage.Writer { chapter?.page?.starter ?? .unknown }

    /// Whether this person may still add something here, by the last read.
    public var mayTryAgain: Bool { page == .notAdded && !isWorking && (round == nil || writing.mayWrite) }

    // MARK: Getting ready

    /// Right after the page opened, and again for those that couldn't be
    /// loaded, if none could.
    func prepare() async {
        await work.run {
            let wanted = Array(0..<self.count)
            self.trouble = nil
            self.failed = []
            self.page = .preparing(done: 0, total: wanted.count)
            do {
                let made = try await self.tools.prepare(wanted) { [weak self] done in
                    guard let self, case .preparing = self.page else { return }
                    self.page = .preparing(done: done, total: wanted.count)
                }
                try Task.checkCancellation()
                self.copies = made
                self.failed = wanted.filter { made[$0] == nil }
                self.nextRound()
                self.page = self.round == nil ? .notAdded : .confirm
            } catch { self.leave() }
        }
    }

    private func nextRound() {
        var room = FriendRoundRoom(bytes: FriendPostLimit.measured.bytes, records: FriendPostLimit.measured.photos)
        var photos: [Int] = [], bytes = 0
        for index in copies.keys.sorted() {
            guard let copy = copies[index], room.take(bytes: copy.bytes, records: 1) else { break }
            photos.append(index)
            bytes += copy.bytes
        }
        let times = photos.compactMap { copies[$0]?.time }
        let dates = times.compactMap(FriendChapterPage.date)
        round = photos.isEmpty ? nil : Round(
            photos: photos, bytes: bytes,
            days: ChapterDays(start: nil, end: nil, photoDays: dates, calendar: FriendChapterPage.calendar), undated: times.count - dates.count
        )
    }

    // MARK: Sending

    /// The person saw what goes, and how much it takes.
    public func add() async {
        guard page == .confirm, !isWorking, let round else { return }
        await send(round)
    }

    private func send(_ round: Round) async {
        trouble = nil
        wasNever = true
        isCalledOff = false
        page = .sending
        await work.run {
            self.sent = []
            do {
                let outcome = try await self.writing.add(sending: { try await self.tools.lend(round.photos, $0) }, naming: { self.sent = $0 })
                // Called off: whether it got there is only looked at.
                if case .notKnown = outcome, Task.isCancelled, let found = await self.writing.lookAfterPhotos() {
                    self.took(found)
                } else {
                    self.took(outcome)
                }
            } catch is CancellationError {
                // Nothing was sent.
                self.page = .confirm
            } catch {
                self.trouble = FriendSendTrouble(error)
                if error is FriendNotSent { self.trouble = nil }
                self.page = .notAdded
                self.readAgain()
            }
        }
    }

    private func took(_ outcome: FriendPostOutcome) {
        // The page is gone. Whoever comes back is told there.
        guard !isDone else { return }
        switch outcome {
        case .added(let notThereNow):
            chapter?.landed(sent.filter { !notThereNow.contains($0.name) })
            first = (sent + [first].compactMap { $0 }).min()
            for index in round?.photos ?? [] { copies[index] = nil }
            hasLanded = true
            trouble = nil
            nextRound()
            page = .confirm
            readAgain()
            if round == nil { leave() }
        case .notThere(let wasNever, let why):
            self.wasNever = wasNever
            trouble = why == .stopped ? nil : why
            page = isCalledOff && wasNever ? .confirm : .notAdded
            readAgain()
        case .notKnown(_, let why):
            trouble = why == .stopped ? nil : why
            page = .notKnown
            readAgain()
        case .outdated: leave()
        }
        isCalledOff = false
    }

    /// Also tells whether the chapter is still open for this person.
    private func readAgain() {
        let chapter = chapter
        Task { await chapter?.refresh() }
    }

    /// The same photos once more, as the person asks.
    public func tryAgain() async {
        guard mayTryAgain else { return }
        if let round { await send(round) } else { await prepare() }
    }

    /// Looks what became of it. Sends none of the photos.
    public func check() async {
        guard page == .notKnown, !isWorking else { return }
        await work.run {
            if let outcome = await self.writing.lookAfterPhotos() { return self.took(outcome) }
            // Settled somewhere else meanwhile: then the chapter tells.
            guard let names = try? await self.writing.sender.read().reading.names else { return }
            let isThere = self.sent.contains { names.contains($0.name) }
            self.took(isThere
                ? .added(notThereNow: Set(self.sent.map(\.name)).subtracting(names)) : .notThere(wasNever: false, why: nil))
        }
    }

    // MARK: Leaving

    /// "Cancel" and "Not now". While something is sent it is called off, and
    /// the page then says what became of it. Whoever doesn't want to wait for
    /// that leaves with a second press, and finds it in the chapter.
    public func cancel() {
        if page == .sending, isWorking, !isCalledOff {
            isCalledOff = true
            work.cancel()
        } else {
            leave()
        }
    }

    private func leave() {
        guard !isDone else { return }
        close()
        chapter?.closeAdding(self)
    }

    /// The page went away. What was not sent yet is not sent any more.
    func close() {
        isDone = true
        copies = [:]
        work.close()
    }
}

// MARK: The chapter's side

/// Photos that somebody wanted in a chapter and that aren't in it, with no
/// page open that could have told them. In memory, for all pages.
struct FriendPhotosNotAdded: Equatable {
    var count: Int
    var wasNever: Bool
}

extension FriendAction {
    var photoNames: [String] { records.filter { FriendPhotoID(name: $0) != nil } }
}

extension MyWriting {
    /// What became of photos that no open page is waiting for.
    func remember(_ outcome: FriendPostOutcome, of note: FriendAction) {
        guard case .notThere(let wasNever, _) = outcome, note.kind == .post, !note.photoNames.isEmpty else { return }
        remember(photos: note.photoNames.count, wasNever: wasNever, in: note.zoneName)
    }

    func remember(photos count: Int, wasNever: Bool, in chapterID: String) {
        let before = photosNotAdded(in: chapterID)
        setPhotosNotAdded(.init(count: count + (before?.count ?? 0), wasNever: wasNever && before?.wasNever != false), in: chapterID)
    }
}

extension FriendWritingModel {
    /// What the chapter says about photos whose sending was interrupted.
    public struct PhotoNotice: Equatable, Sendable {
        public let count: Int
        public let state: Unsent.State
    }

    /// Nil while a page is open that tells it, or while it is being looked at
    /// for the first time.
    public var photoNotice: PhotoNotice? {
        guard let page, page.adding == nil, !page.isGone, !page.isForgotten else { return nil }
        if let openPhotos, openPhotos > 0 {
            return hasLooked || page.note != nil && !page.isReading ? PhotoNotice(count: openPhotos, state: .unanswered) : nil
        }
        return writing.photosNotAdded(in: sender.zone.zoneName).map { PhotoNotice(count: $0.count, state: $0.wasNever ? .notAdded : .notThere) }
    }

    /// "Hide this" on what wasn't added.
    public func hidePhotoNotice() { writing.setPhotosNotAdded(nil, in: sender.zone.zoneName) }

    /// While it isn't known whether earlier photos are there, more of them
    /// could be the same ones.
    public var mayAddPhotos: Bool { mayWrite && openPhotos == 0 && page?.adding == nil }

    /// Sends photos once, after whatever this page is sending. When it throws,
    /// nothing was sent.
    /// - Parameters:
    ///   - lend: has the files of the photos ready while the work runs.
    ///   - naming: the names they go under, before they go.
    func add(
        sending lend: @escaping (([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome,
        naming: @escaping ([FriendPhotoID]) -> Void
    ) async throws -> FriendPostOutcome {
        var result: Result<FriendPostOutcome, any Error> = .failure(CancellationError()), count = 0
        let task = run {
            do {
                try Task.checkCancellation()
                let sender = self.sender
                guard try !sender.notes().contains(where: { $0.kind == .post && !$0.photoNames.isEmpty }) else { throw FriendNotSent.sameTwice }
                try await self.finishBefore(nil)
                let seen = try await sender.read()
                guard let period = seen.reading.writers[sender.account]?.period else { throw FriendNotSent.notOpen }
                result = .success(try await lend { photos in
                    let post = try FriendStep(photos: photos).post(to: seen.reading, zoneName: sender.zone.zoneName, period: period)
                    naming(post.photos.map(\.id))
                    count = photos.count
                    return try await sender.post(post, seen: seen)
                })
                // Its page is gone: the chapter tells it.
                guard self.page?.adding == nil else { return }
                if case .notThere(let wasNever, _) = try result.get() {
                    self.writing.remember(photos: count, wasNever: wasNever, in: sender.zone.zoneName)
                }
                await self.page?.refresh()
            } catch { result = .failure(error) }
        }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        return try result.get()
    }

    /// What became of photos that are still open; nil if none are. It goes on
    /// if the page closes.
    func lookAfterPhotos() async -> FriendPostOutcome? {
        var last: FriendPostOutcome?
        await run(untilDone: true) {
            last = await self.finish((try? self.sender.notes().filter { !$0.photoNames.isEmpty }) ?? [])
            guard self.page?.adding == nil else { return }
            self.load()
            await self.page?.refresh()
        }.value
        return last
    }
}
