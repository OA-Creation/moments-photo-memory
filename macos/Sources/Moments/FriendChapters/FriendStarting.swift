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
    /// Too narrow for words in the toolbar.
    var isNarrow = false
    /// The photos of the chapter that is being started, for the page.
    @ObservationIgnored private(set) var items: [String: MediaItem] = [:]
    /// A made-up iCloud for UI tests, for a chapter of the library.
    @ObservationIgnored var madeUp: ((_ chapterID: String, _ container: ModelContainer) -> FriendStartTools)?

    @ObservationIgnored private let host: FriendChaptersHost
    @ObservationIgnored private var writing: MyWriting?
    @ObservationIgnored private var chapters: [FriendChapterZone: Chapter] = [:]

    init(host: FriendChaptersHost) {
        self.host = host
        host.accountChanged = { [weak self] in self?.followAccount() }
        if host.signedIn != nil { followAccount() }
    }

    /// Needs macOS 26 (requests to join) and the switch.
    var isOffered: Bool { host.isShown && host.model.canAsk }

    private func followAccount() {
        start = nil
        chapters = [:]
        writing?.close()
        writing = host.signedIn.map {
            MyWriting(root: MyWriting.root(besideLibrary: MomentsPersistence.defaultStoreFolder()), accountID: $0.id)
        }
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
            items: photos.map { FriendStartChoice.Item(id: $0.id, isVideo: $0.kind != .photo) }, name: name, tools: made
        )
        start = flow
        Task { await flow.begin() }
    }

    private func tools(
        _ chapterID: String, photoIDs: [String], container: ModelContainer, sharing: SharingController?
    ) -> FriendStartTools? {
        guard let account = host.signedIn?.id, let sharing, let root = SharingController.stateRoot else { return nil }
        let words = FriendWordsOffer(
            container: container, chapterID: chapterID, photoIDs: photoIDs,
            history: { LibraryAccounts.history(root: root, accountID: account, restoredAt: RecentlyDeleted.libraryRestoredAt()) },
            read: { (keys: Set<SyncRecordKey>) async -> FriendWordsRead? in await sharing.readForFriendWords(keys) }
        )
        let copies = FriendStartCopies(container: container)
        return FriendStartTools(
            mustAsk: { LibraryAccounts.mustAsk(root: root, accountID: account, restoredAt: RecentlyDeleted.libraryRestoredAt()) },
            keepAnswer: { (allMine: Bool) in
                try LibraryAccounts.keepAnswer(allMine, root: root, accountID: account, restoredAt: RecentlyDeleted.libraryRestoredAt())
            },
            offer: { (_: [String]) async -> FriendChapterWords? in await words.make() },
            isStill: { (offer: FriendChapterWords) async -> Bool in await words.isStill(offer) },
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
        guard let account = host.signedIn, let writing else { return nil }
        let container = account.container, id = account.id
        let shelf = FriendShelfCloudKit(container: container)
        let chapter = Chapter(
            zone: zone, account: id, journal: account.journal, writing: writing,
            source: { (zone: FriendChapterZone) -> FriendChapterCloud in shelf.source(of: zone) },
            host: { (zone: FriendChapterZone) -> FriendChapterCloudHost in
                FriendChapterCloudHost(container: container, zone: zone, account: id)
            },
            sink: { (zone: FriendChapterZone) -> FriendChapterCloudSink in
                FriendChapterCloudSink(container: container, zone: zone, account: id) { (picture: SyncAssetRef) -> URL? in
                    FriendStepPictures.shared.file(for: picture)
                }
            },
            link: { (zone: FriendChapterZone) async -> URL? in try? await shelf.share(of: zone).link?.url }
        )
        if let chapter { chapters[chapter.zone] = chapter }
        return chapter
    }

    // MARK: Starts whose end isn't known

    func showInterrupted() {
        interrupted = host.signedIn.map { FriendInterruptedStart.all(in: $0.journal) } ?? []
    }

    /// Finds out what became of it. Nothing goes on by itself.
    func check(_ start: FriendInterruptedStart) async {
        guard let chapter = chapter(start.zone) else { return }
        if start.isEmpty { _ = await chapter.look() } else { _ = await chapter.finish() }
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

/// The clean copies of one round, in memory only, until the page closes.
@MainActor
final class FriendStartCopies {
    /// What is needed to load a photo, taken from the library at once.
    struct Pick: Sendable {
        let id: String
        let photosID: String?
        let photosCloudID: String?
        let bookmark: Data?
        let takenAt: ChapterPictureTime?
    }

    private let container: ModelContainer
    private var copies: [String: ChapterPictureCopies.Copy] = [:]

    init(container: ModelContainer) { self.container = container }

    /// The bytes of each copy. One that is missing couldn't be loaded.
    func prepare(_ ids: [String], progress: @escaping @MainActor (Int) -> Void) async throws -> [String: Int] {
        copies = [:]
        let picks: [Pick] = try self.picks(ids)
        let prepared: ChapterPictureCopies.Prepared = try await ChapterPictureCopies.prepare(
            picks,
            progress: { (step: ChapterPictureCopies.Progress) in Task { @MainActor in progress(step.done) } },
            load: { (pick: Pick) async throws -> ChapterPictureCopies.Loaded in try await Self.load(pick) }
        )
        let failed: Set<Int> = Set(prepared.failed)
        let made: [Pick] = picks.enumerated().filter { !failed.contains($0.offset) }.map(\.element)
        copies = Dictionary(uniqueKeysWithValues: zip(made.map(\.id), prepared.copies))
        return copies.mapValues(\.jpeg.count)
    }

    func made(of ids: [String]) -> [(libraryID: String?, copy: ChapterPictureCopies.Copy)] {
        ids.compactMap { (id: String) -> (libraryID: String?, copy: ChapterPictureCopies.Copy)? in
            copies[id].map { (libraryID: id, copy: $0) }
        }
    }

    /// In the order asked, without what is gone or no photo.
    private func picks(_ ids: [String]) throws -> [Pick] {
        let context = ModelContext(container)
        let wanted: Set<String> = Set(ids)
        let rows: [MediaItem] = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { wanted.contains($0.id) }))
        let byID: [String: MediaItem] = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { (id: String) -> Pick? in
            guard let photo = byID[id], photo.kind == .photo, photo.deletedAt == nil else { return nil }
            return Pick(
                id: id, photosID: photo.photosLocalIdentifier, photosCloudID: photo.photosCloudIdentifier,
                bookmark: photo.originalBookmarkData, takenAt: Self.time(of: photo)
            )
        }
    }

    /// As `FriendPhotoLooks.time` tells it. The date of a file is not when the
    /// photo was taken, and then the photo goes without one.
    static func time(of photo: MediaItem) -> ChapterPictureTime? {
        guard case .taken = FriendPhotoLooks.time(of: photo), let date = photo.effectiveCaptureDate else { return nil }
        return ChapterPictureTime(date: date, offsetMinutes: photo.captureTimeZone.secondsFromGMT(for: date) / 60)
    }

    /// As Apple Photos shows it, with its edits: never the file behind an
    /// edited photo. It may be downloaded, because the person chose it and the
    /// page says so.
    private nonisolated static func load(_ pick: Pick) async throws -> ChapterPictureCopies.Loaded {
        let size: Int = SharedPreview.maxPixelSize
        var image: CGImage?
        if pick.photosID != nil || pick.photosCloudID != nil {
            if let id = pick.photosID { image = await photosImage(id, size) }
            try Task.checkCancellation()
            if image == nil, let cloudID = pick.photosCloudID,
               let id = await PhotoKitAssetSource.shared.localIdentifiers(forCloudIdentifiers: [cloudID])[cloudID], id != pick.photosID {
                image = await photosImage(id, size)
            }
        } else if let bookmark = pick.bookmark {
            let url: URL = try OriginalMediaBookmark.resolve(bookmark).url
            let scoped: Bool = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            image = ImageDecoding.thumbnail(at: url, maxPixelSize: size)
        }
        guard let image, let data = MemoryBookImages.jpeg(image, maxPixelSize: size, quality: 1) else { throw CocoaError(.fileReadUnknown) }
        return ChapterPictureCopies.Loaded(content: .data(data), takenAt: pick.takenAt)
    }

    private nonisolated static func photosImage(_ id: String, _ size: Int) async -> CGImage? {
        await PhotoKitAssetSource.shared.thumbnailImage(
            forLocalIdentifier: id, targetSize: CGSize(width: size, height: size), networkAccessAllowed: true
        )
    }
}
