// high-risk: sharing: what the page of a chapter with friends shows when it can't be read whole
import Foundation
import Observation

/// Where one page gets its chapter from: iCloud, or a made-up one for tests.
@MainActor
public struct FriendReadingTools {
    /// The whole chapter, without its pictures. Throws `FriendReadFailure`.
    public var read: () async throws -> FriendChapterReading
    /// What iCloud calls whoever is in, by account. Empty if it doesn't say.
    public var names: () async -> [String: String]
    /// The picture of one photo, on this device; nil if it can't be had now.
    public var picture: (FriendPhotoID) async -> URL?
    /// After a whole read: the pictures of all other photos may go.
    public var keepOnly: (Set<FriendPhotoID>) -> Void
    /// The page is gone: nothing that still arrives may be kept.
    public var close: () -> Void
    /// The chapter's one sender; nil if nothing can be written.
    public var sender: (any FriendContributing)?
    /// The chapter's people; nil unless this person started it.
    public var people: FriendPeopleModel?
    /// Nil if this person started it.
    public var stay: FriendStayModel?
    /// Only on the Mac, for whoever started it.
    public var stop: FriendStopModel?
    /// Who is in the share. Nil if it can't be had.
    public var list: () async -> FriendList? = { nil }

    public init(
        read: @escaping () async throws -> FriendChapterReading,
        names: @escaping () async -> [String: String],
        picture: @escaping (FriendPhotoID) async -> URL?,
        keepOnly: @escaping (Set<FriendPhotoID>) -> Void,
        close: @escaping () -> Void,
        sender: (any FriendContributing)? = nil,
        people: FriendPeopleModel? = nil,
        stay: FriendStayModel? = nil,
        stop: FriendStopModel? = nil,
        list: @escaping () async -> FriendList? = { nil }
    ) {
        self.read = read
        self.names = names
        self.picture = picture
        self.keepOnly = keepOnly
        self.close = close
        self.sender = sender
        self.people = people
        self.stay = stay
        self.stop = stop
        self.list = list
    }
}

/// A page as it was last read whole. Only in memory, never stored.
public struct FriendSeenChapter: Equatable, Sendable {
    public let page: FriendChapterPage
    let reading: FriendChapterReading
    public let seenAt: Date
    public let names: [String: String]
}

/// One open page of a chapter with friends, for both apps. It reads; what the
/// person writes and takes out there is `writing`.
@MainActor
@Observable
public final class FriendReadingModel {
    /// What the page says above the photos.
    public enum Note: Equatable, Sendable {
        case missing
        case newerVersion
        /// This is how it looked today at that time.
        case offlineSince(Date)
        /// Not read today: no time is said.
        case offline
    }

    public let card: FriendShelfCard
    public let writing: FriendWritingModel?
    public let people: FriendPeopleModel?
    public let stay: FriendStayModel?
    public let stop: FriendStopModel?
    /// Who is in, for whoever can't see `people`. Nil until it was loaded.
    public var list: [FriendPeopleModel.Person]? {
        guard let told, let reading, let me = writing?.account else { return nil }
        return told.people(in: reading, me: me)
    }
    private var told: FriendList?
    /// The last try to load it got no answer.
    public private(set) var listFailed = false
    public private(set) var seen: FriendSeenChapter?
    public private(set) var isReading = false
    /// Stopped, or this person is no longer in it. iCloud says the same for
    /// both, and nothing is shown any more.
    public private(set) var isGone = false
    /// Because this person left or stopped it here: they know why.
    public private(set) var isEndedHere = false
    /// Of an account that isn't signed in any more: show not even the card.
    public private(set) var isForgotten = false
    /// Goes up when pictures that failed are worth another try.
    public private(set) var attempt = 0
    /// "Add photos…" while its page is open.
    public private(set) var adding: FriendAddFlow?
    /// "Bring from my chapter…" while its page is open.
    public private(set) var bringing: FriendBringFlow?
    /// One of the two is open: they tell themselves what becomes of theirs.
    var isAdding: Bool { adding != nil || bringing != nil }
    /// The first of the photos that were just added, to show it.
    public private(set) var arrived: FriendPhotoID?
    private var failed: Set<FriendPhotoID> = []
    private var trouble: Note?
    @ObservationIgnored private var gone: Set<String> = []

    public var page: FriendChapterPage? { seen?.page }
    /// The heading, or the card's title while that isn't known.
    public var title: String { page?.title ?? card.title }

    public var note: Note? {
        if let trouble { return trouble }
        switch page?.missing {
        case .partly: return .missing
        case .newerVersion: return failed.isEmpty ? .newerVersion : .missing
        case .nothing, nil: return failed.isEmpty ? nil : .missing
        }
    }

    @ObservationIgnored private let tools: FriendReadingTools
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private var isOpen = true
    @ObservationIgnored private var newest = 0
    @ObservationIgnored private var naming: Task<[String: String], Never>?
    /// What the person wants to go on with, until the chapter was read.
    @ObservationIgnored private var wish: MyWordsModel.Row?

    /// - Parameter earlier: what this page showed when it was last open.
    public init(
        card: FriendShelfCard, tools: FriendReadingTools, earlier: FriendSeenChapter? = nil,
        calendar: Calendar = .current, now: @escaping () -> Date = Date.init
    ) {
        self.card = card
        self.tools = tools
        self.calendar = calendar
        self.now = now
        seen = earlier
        writing = tools.sender.map(FriendWritingModel.init)
        people = tools.people
        stay = tools.stay
        stop = tools.stop
        writing?.page = self
        writing?.show(earlier?.reading)
        people?.show(on: self)
        stay?.show(on: self)
        stop?.show(on: self)
    }

    /// The page closed. `forgetting` if somebody else is signed in now: then
    /// it also shows nothing more while it goes away.
    public func close(forgetting: Bool = false) {
        if forgetting {
            isForgotten = true
            seen = nil
            told = nil
            failed = []
        }
        guard isOpen else { return }
        let flow = adding
        adding = nil
        flow?.close()
        let other = bringing
        bringing = nil
        other?.close()
        writing?.close()
        isOpen = false
        isReading = false
        naming?.cancel()
        tools.close()
    }

    /// The newest read wins. What was shown stays until another whole read.
    public func refresh() async {
        guard isOpen, !isGone else { return }
        // The disk may have refused words before.
        writing?.writing.save()
        newest += 1
        let mine = newest
        isReading = true
        // Beside the read: a name that comes late or not at all holds up nothing else.
        self.naming?.cancel()
        var told: [String: String]?
        let naming = Task { [tools] in
            let names = await tools.names()
            told = names
            return names
        }
        self.naming = naming
        let answer: Result<FriendChapterReading, any Error>
        do { answer = .success(try await tools.read()) } catch { answer = .failure(error); naming.cancel() }
        guard isOpen, mine == newest else { return }
        isReading = false
        switch answer {
        case .success(let reading):
            show(reading, names: told ?? [:], at: now())
            writing?.read(reading)
            grantWish()
            guard let page else { return }
            trouble = nil
            let there = Set(page.days.flatMap(\.photos).filter { $0.look != .removed }.compactMap(\.photo))
            failed.formIntersection(there)
            tools.keepOnly(there)
            if !failed.isEmpty { attempt += 1 }
            guard told == nil, let at = seen?.seenAt else { return }
            // The read is over; the names may still take long.
            Task { [weak self] in
                let names = await naming.value
                guard let self, self.isOpen, mine == self.newest, !names.isEmpty else { return }
                self.show(self.seen?.reading ?? reading, names: names, at: at)
            }
        case .failure(let error):
            // Left the page meanwhile: that says nothing about the chapter.
            if Task.isCancelled || error is CancellationError { return }
            switch error as? FriendReadFailure {
            case .outdated: return
            case .notThere:
                if await stay?.endsLeaving() == true { return }
                if await stop?.endsStopping() == true { return }
                guard isOpen, !isGone else { return }
                forget()
                return
            case .wait:
                if let at = seen?.seenAt, calendar.isDate(at, inSameDayAs: now()) { trouble = .offlineSince(at) } else { trouble = .offline }
            case .wrongAccount, .tokenExpired, .stuck, .nothingThere, .other, nil:
                trouble = .missing
            }
            grantWish()
            if !failed.isEmpty { attempt += 1 }
        }
    }

    /// "Continue" beside words on the page of all that the person wrote. The
    /// field opens once the chapter was read, if they can write in it then.
    /// Else its page shows what there is.
    public func goOn(with row: MyWordsModel.Row) {
        guard isOpen, !isGone else { return }
        wish = row
        if !isReading, page != nil || trouble != nil { grantWish() }
    }

    private func grantWish() {
        guard let row = wish else { return }
        wish = nil
        writing?.goOn(with: row.text, in: row.entryID)
    }

    private func forget() {
        wish = nil
        seen = nil
        told = nil
        trouble = nil
        failed = []
        tools.keepOnly([])
        isGone = true
    }

    /// iCloud confirmed that this person left or stopped it.
    func end() {
        guard isOpen, !isGone else { return }
        isEndedHere = true
        forget()
    }

    /// The people as this person may see them, when the page or its list
    /// opens, and when the app comes back.
    public func loadPeople() async {
        guard let people else { return await loadList() }
        if !people.needsNewerSystem { await people.refresh() }
        if people.needsNewerSystem { await loadList() }
    }

    /// Who is in, as the share tells everybody.
    public func loadList() async {
        guard isOpen, !isGone else { return }
        listFailed = false
        let answer = await tools.list()
        guard isOpen, !isGone else { return }
        listFailed = answer == nil
        // What was told before stays.
        if let answer { told = answer }
    }

    /// A name that was told once stays.
    private func show(_ reading: FriendChapterReading, names: [String: String], at date: Date) {
        let known = (seen?.names ?? [:]).merging(names) { (_: String, new: String) in new }
        let reading = reading.without(gone)
        let page = FriendChapterPage(reading, names: known, keeping: writing?.photosWithUnsent ?? [])
        seen = FriendSeenChapter(page: page, reading: reading, seenAt: date, names: known)
    }

    /// Deleted by this person, also if an older read still comes.
    func hide(_ names: Set<String>) {
        gone.formUnion(names)
        showAgain()
    }

    /// The person's unsent words changed, or iCloud confirmed something of
    /// theirs: shown at once, and the next read decides.
    func showAgain(_ change: (FriendChapterReading) -> FriendChapterReading = { $0 }) {
        guard isOpen, let seen else { return }
        show(change(seen.reading), names: [:], at: seen.seenAt)
    }

    var reading: FriendChapterReading? { seen?.reading }

    // MARK: Adding photos

    /// The person picked this many photos. Their copies are made at once;
    /// nothing is sent before they say so.
    public func startAdding(_ count: Int, tools: FriendAddTools) {
        guard isOpen, !isGone, !isAdding, count > 0, let writing else { return }
        let flow = FriendAddFlow(count: count, tools: tools, chapter: self, writing: writing)
        adding = flow
        Task { await flow.prepare() }
    }

    /// The page of `flow` went away, however that came.
    public func closeAdding(_ flow: FriendAddFlow) {
        flow.close()
        if flow.page == .notAdded { flow.wasTold() }
        guard adding === flow else { return }
        adding = nil
        if let first = flow.first { arrived = first }
        writing?.load()
    }

    /// "Bring from my chapter…". Nothing is sent before they say so.
    public func startBringing(_ tools: FriendBringTools) {
        guard isOpen, !isGone, !isAdding, let writing else { return }
        let flow = FriendBringFlow(tools: tools, chapter: self, writing: writing)
        bringing = flow
        flow.begin()
    }

    /// The page of `flow` went away, however that came.
    public func closeBringing(_ flow: FriendBringFlow) {
        flow.close()
        if flow.page == .notAdded { flow.wasTold() }
        guard bringing === flow else { return }
        bringing = nil
        if let first = flow.first { arrived = first }
        writing?.load()
    }

    /// iCloud confirmed them: shown at once, and the next read decides.
    func landed(_ photos: [FriendPhotoID]) {
        showAgain { reading in photos.reduce(reading) { $0.with(photo: $1) } }
    }

    /// The person's own unsent words while the chapter can't be read and
    /// wasn't since the app began, so there is no place to show them at.
    public var wordsWithoutPage: [FriendWritingModel.Unsent] {
        page == nil && trouble != nil && !isGone && !isForgotten ? writing?.unsent ?? [] : []
    }

    public func picture(of photo: FriendPhotoID) async -> URL? {
        guard isOpen else { return nil }
        let file = await tools.picture(photo)
        guard isOpen, !Task.isCancelled else { return nil }
        if file == nil {
            failed.insert(photo)
        } else if failed.contains(photo) {
            failed.remove(photo)
        }
        return file
    }

    /// Its file is here but is no picture.
    public func cannotDecode(_ photo: FriendPhotoID) {
        if isOpen { failed.insert(photo) }
    }

    public func isFailed(_ photo: FriendPhotoID) -> Bool { failed.contains(photo) }
}
