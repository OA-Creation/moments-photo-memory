// high-risk: sharing: what a person's own library gives to a chapter with friends
import Foundation
import MomentsCore
import SwiftData

/// This person's library, for whoever was signed in when a page opened.
@MainActor
struct FriendOwnLibrary {
    let container: ModelContainer
    private let account: String
    private let root: URL
    private let sharing: SharingController

    init?(container: ModelContainer, account: String, sharing: SharingController?) {
        guard let sharing, let root = SharingController.stateRoot else { return nil }
        self.container = container
        self.account = account
        self.root = root
        self.sharing = sharing
    }

    /// Whether they have to say first whose words these are.
    var mustAsk: LibraryAccounts.Doubt? { LibraryAccounts.mustAsk(root: root, accountID: account, restoredAt: RecentlyDeleted.libraryRestoredAt()) }

    func keepAnswer(_ allMine: Bool) throws {
        try LibraryAccounts.keepAnswer(allMine, root: root, accountID: account, restoredAt: RecentlyDeleted.libraryRestoredAt())
    }

    func offer(_ chapterID: String, photoIDs: [String], isBringing: Bool = false) -> FriendWordsOffer {
        FriendWordsOffer(
            container: container, chapterID: chapterID, photoIDs: photoIDs, isBringing: isBringing,
            history: { [root, account] in LibraryAccounts.history(root: root, accountID: account, restoredAt: RecentlyDeleted.libraryRestoredAt()) },
            read: { [sharing] (keys: Set<SyncRecordKey>) async -> FriendWordsRead? in await sharing.readForFriendWords(keys) }
        )
    }

    /// By the name this person gave a chapter that somebody shares with them.
    fileprivate func title(_ chapter: FriendOwnChapters.Row) -> String {
        ChapterDisplayTitleResolver.displayTitle(
            for: ChapterTitleTarget(tripID: chapter.id, realTitle: chapter.name),
            viewer: sharing.canSetPrivateChapterName(for: chapter.id) ? .partner(sharing.privateChapterNameLedger()) : .owner
        )
    }
}

/// The chapters of the library, for the list.
enum FriendOwnChapters {
    struct Row: Sendable {
        let id: String
        let name: String
        let items: [FriendStartChoice.Item]
        let days: ChapterDays?
        /// The newest photo, or the chapter's own end.
        fileprivate let last: Date
    }

    /// Those with photos, the newest first. Also ones that somebody shares
    /// with this person: what is theirs there may go along.
    /// Not on the main thread: a library may be large.
    static func all(in container: ModelContainer) async -> [Row] {
        let context = ModelContext(container)
        let trips: [Trip] = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        let rows: [Row] = trips.compactMap { (trip: Trip) -> Row? in
            let photos: [MediaItem] = trip.orderedItems.filter { $0.deletedAt == nil }
            guard !photos.isEmpty else { return nil }
            let taken: [Date] = photos.compactMap { FriendChapterPage.date(FriendPhotoLooks.time(of: $0)) }
            return Row(
                id: trip.id, name: trip.effectiveName, items: photos.map { FriendStartChoice.Item(id: $0.id, isVideo: $0.kind != .photo) },
                days: ChapterDays(start: nil, end: nil, photoDays: taken, calendar: FriendChapterPage.calendar),
                last: photos.last?.captureDate ?? trip.endDate ?? .distantPast
            )
        }
        return rows.sorted { ($0.last, $0.id) > ($1.last, $1.id) }
    }

    /// The covers people know their chapters by.
    @MainActor
    static func listed(_ rows: [Row], title: (Row) -> String) -> [FriendBringTools.Chapter] {
        let chosen: [String: String] = TripCoverChoice.decode(TripAssignmentLocks.store.string(forKey: TripCoverChoice.defaultsKey) ?? "")
        let picked: [String: String] = ChapterCoverStore.picked()
        return rows.map { (row: Row) -> FriendBringTools.Chapter in
            let cover: String? = [chosen[row.id], picked[row.id]].compactMap { $0 }.first { (id: String) in row.items.contains { $0.id == id } }
            return FriendBringTools.Chapter(id: row.id, title: title(row), items: row.items, cover: cover ?? row.items.first?.id, days: row.days)
        }
    }
}

extension FriendBringTools {
    /// Everything that is the same for the real library and a made-up one.
    @MainActor
    static func make(
        for model: FriendReadingModel, container: ModelContainer, title: @escaping (FriendOwnChapters.Row) -> String,
        mustAsk: @escaping () -> LibraryAccounts.Doubt?, keepAnswer: @escaping (Bool) throws -> Void, words: @escaping (Chapter) -> FriendWordsOffer
    ) -> FriendBringTools {
        let copies = FriendStartCopies(container: container)
        return FriendBringTools(
            mustAsk: mustAsk,
            keepAnswer: keepAnswer,
            chapters: { () async -> [Chapter] in
                let rows: [FriendOwnChapters.Row] = await FriendOwnChapters.all(in: container)
                return FriendOwnChapters.listed(rows, title: title)
            },
            offer: { (chapter: Chapter) async -> FriendChapterWords? in await words(chapter).make() },
            isStill: { (chapter: Chapter, offer: FriendChapterWords) async -> Bool in
                await copies.isStill(offer, of: words(chapter))
            },
            own: { (ids: [String]) -> [FriendPhotoMatcher.Own] in (try? FriendPhotoLooks.own(ids, in: container)) ?? [] },
            looks: { [weak model] (photos: [FriendPhotoID]) async -> [FriendPhotoID: FriendPhotoMatcher.Look] in
                await FriendPhotoLooks.shared(photos) { [weak model] (photo: FriendPhotoID) async -> URL? in await model?.picture(of: photo) }
            },
            prepare: { (ids: [String], progress: @escaping @MainActor (Int) -> Void) async throws -> [String: Int] in
                try await copies.prepare(ids, progress: progress)
            },
            lend: { (ids: [String], work: ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome in
                try await FriendStepPictures.shared.lend(copies.made(of: ids), work)
            }
        )
    }
}

extension FriendChaptersHost {
    /// "Bring from my chapter…" for the open chapter. Nil if somebody else is
    /// signed in by now.
    func bringTools(for model: FriendReadingModel, container: ModelContainer) -> FriendBringTools? {
        #if DEBUG
        if let made = FriendBringDemo.tools(for: model, container: container) { return made }
        #endif
        guard isShown, let account = signedIn?.id, let library = FriendOwnLibrary(container: container, account: account, sharing: sharing) else { return nil }
        return .make(
            for: model, container: container, title: { library.title($0) }, mustAsk: { library.mustAsk },
            keepAnswer: { (allMine: Bool) in try library.keepAnswer(allMine) },
            words: { (chapter: FriendBringTools.Chapter) -> FriendWordsOffer in
                library.offer(chapter.id, photoIDs: chapter.items.map(\.id), isBringing: true)
            }
        )
    }
}
