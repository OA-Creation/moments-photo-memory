// high-risk: sharing: starts chapters with friends on the Mac, from the library and into iCloud
import CloudKit
import MomentsCore
import Observation
import SwiftData

/// Starting a chapter with friends, on the Mac only. One in the whole app: a
/// chapter has one sender. With the switch off it offers nothing.
@MainActor
@Observable
final class FriendStarting {
    typealias Chapter = FriendOwnChapter<FriendChapterCloud, FriendChapterCloudHost, FriendChapterCloudSink>

    static let shared = FriendStarting(host: .shared)

    /// The start page while it is open. However it goes away, what it had not
    /// sent yet is not sent any more.
    var start: FriendStartFlow? {
        didSet {
            guard oldValue !== start else { return }
            oldValue?.close()
            if start == nil { Task { await refresh() } }
        }
    }
    /// Starts whose end isn't known, for the list of chapters.
    private(set) var interrupted: [FriendInterruptedStart] = []
    /// Some of the notes about them can't be read.
    private(set) var mayMissSome = false
    /// Too narrow for words in the toolbar.
    var isNarrow = false
    /// The photos of the chapter that is being started, for the page.
    @ObservationIgnored private(set) var items: [String: MediaItem] = [:]
    /// A made-up iCloud for UI tests, for a chapter of the library.
    @ObservationIgnored var madeUp: ((_ chapterID: String, _ container: ModelContainer) -> FriendStartTools)?
    /// Beside the chapter's own photos, only for UI tests.
    @ObservationIgnored var madeUpItems: [FriendStartChoice.Item] = []

    /// Starts whose end isn't known, only for UI tests.
    @ObservationIgnored var madeUpInterrupted: [FriendInterruptedStart]?

    @ObservationIgnored private let host: FriendChaptersHost
    @ObservationIgnored private var chapters: [FriendChapterZone: Chapter] = [:]

    init(host: FriendChaptersHost) {
        self.host = host
        host.accountChanged = { [weak self] in self?.followAccount() }
        host.stopDoor = { [weak self] (zone: FriendChapterZone) -> (any FriendStopDoor)? in self?.chapter(zone) }
        if host.signedIn != nil { followAccount() }
    }

    /// Needs macOS 26 (requests to join) and the switch.
    var isOffered: Bool { host.isShown && host.model.canAsk }

    private func followAccount() {
        start = nil
        // Nothing of the account before stays on screen.
        interrupted = []
        chapters = [:]
        showInterrupted()
    }

    /// - Parameter photos: the chapter's, in its order, also those that can't
    ///   go along.
    func open(_ chapterID: String, name: String, photos: [MediaItem], container: ModelContainer, sharing: SharingController?) {
        guard isOffered, start == nil else { return }
        let made: FriendStartTools? = madeUp?(chapterID, container)
            ?? tools(chapterID, photoIDs: photos.map(\.id), container: container, sharing: sharing)
        guard let made else { return }
        items = Dictionary(photos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let flow = FriendStartFlow(
            items: photos.map { FriendStartChoice.Item(id: $0.id, isVideo: $0.kind != .photo) } + madeUpItems, name: name, tools: made
        )
        start = flow
        Task { await flow.begin() }
    }

    private func tools(
        _ chapterID: String, photoIDs: [String], container: ModelContainer, sharing: SharingController?
    ) -> FriendStartTools? {
        guard let account = host.signedIn?.id, let library = FriendOwnLibrary(container: container, account: account, sharing: sharing) else { return nil }
        let words: FriendWordsOffer = library.offer(chapterID, photoIDs: photoIDs)
        let copies = FriendStartCopies(container: container)
        return FriendStartTools(
            mustAsk: { library.mustAsk },
            keepAnswer: { (allMine: Bool) in try library.keepAnswer(allMine) },
            offer: { (_: [String]) async -> FriendChapterWords? in await words.make() },
            isStill: { (offer: FriendChapterWords) async -> Bool in await copies.isStill(offer, of: words) },
            prepare: { (ids: [String], progress: @escaping @MainActor (Int) -> Void) async throws -> [String: Int] in
                try await copies.prepare(ids, progress: progress)
            },
            lend: { (ids: [String], work: ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome in
                try await FriendStepPictures.shared.lend(copies.made(of: ids), work)
            },
            newChapter: { [weak self] () -> (any FriendStartChapter)? in
                // Whoever opened the page, not whoever is signed in by now.
                guard let self, self.host.signedIn?.id == account else { return nil }
                return self.chapter(nil)
            }
        )
    }

    /// - Parameter zone: nil for a new one.
    private func chapter(_ zone: FriendChapterZone?) -> Chapter? {
        if let zone, let known = chapters[zone] { return known }
        guard let account = host.signedIn else { return nil }
        let container = account.container, id = account.id
        let shelf = FriendShelfCloudKit(container: container)
        let chapter = Chapter(
            zone: zone, account: id, journal: account.journal,
            source: { (zone: FriendChapterZone) -> FriendChapterCloud in shelf.source(of: zone) },
            host: { (zone: FriendChapterZone) -> FriendChapterCloudHost in
                FriendChapterCloudHost(container: container, zone: zone, account: id)
            },
            sender: { (zone: FriendChapterZone) -> FriendChaptersHost.Sender? in self.host.sender(of: zone, for: account) },
            link: { (zone: FriendChapterZone) async -> URL? in try? await shelf.share(of: zone).link?.url }
        )
        if let chapter { chapters[chapter.zone] = chapter }
        return chapter
    }

    // MARK: Starts whose end isn't known

    func showInterrupted() {
        if let madeUpInterrupted {
            interrupted = madeUpInterrupted
            return
        }
        guard let account = host.signedIn else {
            interrupted = []
            mayMissSome = false
            return
        }
        let notes: FriendJournal.Contents? = try? account.journal.contents()
        // What was shown stays, rather than claim that nothing is open.
        if let notes { interrupted = FriendInterruptedStart.all(in: notes) }
        mayMissSome = notes.map { $0.unreadable > 0 } ?? true
    }

    /// Finds out what became of it. Nothing goes on by itself.
    func check(_ start: FriendInterruptedStart) async {
        guard let chapter = chapter(start.zone) else { return }
        if start.isEmpty { _ = await chapter.look() } else { await chapter.finishInterrupted() }
        await refresh()
    }

    /// Takes the empty chapter away.
    func remove(_ start: FriendInterruptedStart) async {
        guard start.isEmpty, let chapter = chapter(start.zone) else { return }
        _ = await chapter.remove()
        await refresh()
    }

    private func refresh() async {
        showInterrupted()
        await host.model.refresh()
    }
}
