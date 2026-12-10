import Foundation
import MomentsCore
import Observation

/// One chapter as its card shows it, worked out from the built chapter
/// (`TimelineTrip`), so every page that lists chapters says the same.
struct ChapterCard: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let startDate: Date?
    let endDate: Date?
    /// Its days on the calendar, as every page counts them: a day without
    /// photos inside the chapter counts too (`TimelineTrip.chapterDays`).
    let dayCount: Int
    /// Cities in the order they were first visited.
    let cityNames: [String]
    /// Photos and videos, counted apart, as every page counts them.
    let photoCount: Int
    let videoCount: Int
    /// Memories with words in them, by whose they are.
    let ownMemoryCount: Int
    let partnerMemoryCount: Int
    /// Up to three photos for the stacked prints, first one on top.
    let coverPhotoIDs: [String]
    /// Shown with the "Shared" mark.
    let isShared: Bool

    init(chapter: TimelineTrip, isShared: Bool) {
        id = chapter.id
        name = chapter.name
        startDate = chapter.startDate
        endDate = chapter.endDate
        dayCount = chapter.chapterDays()?.count ?? 0
        cityNames = chapter.cityNames
        let media: MediaCounts = chapter.media
        photoCount = media.photos
        videoCount = media.videos
        let written: [TimelineMemorySnippet] = chapter.orderedItems.flatMap(\.memories).filter { (memory: TimelineMemorySnippet) -> Bool in
            !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        ownMemoryCount = written.filter(\.isOwn).count
        partnerMemoryCount = written.count - ownMemoryCount
        coverPhotoIDs = chapter.covers.map(\.id)
        self.isShared = isShared
    }
}

/// The chapters a page lists, newest first, built from the same shared
/// pieces as the Mac's Chapters page: the photos and their memories from the
/// photo replica's records (`ChaptersPhotoSource`), the chapters from its
/// table of trips, grouped by `TimelineBuilder` off the main thread. A page
/// reads `cards` and `chapter(id:)` and never the store.
///
/// The iPhone shows it in stage 1, where its library holds only shared
/// chapters, all of them trips. It needs the photo replica, which is on by
/// default there; while the replica cannot answer, the last build stays.
@MainActor
@Observable
final class ChapterShelf {
    /// Every chapter with photos, newest first.
    private(set) var cards: [ChapterCard] = []
    /// False until the first build is in.
    private(set) var isBuilt = false
    /// Incremented on every completed shelf rebuild so views calling
    /// `chapter(id:)` or `photo(id:)` stay reactive even while `chapters` and
    /// `photos` remain `@ObservationIgnored`.
    private(set) var revision = 0

    /// Whether the library may hold chapters: true until the first build
    /// says otherwise, so a page never flashes its empty state at launch.
    var mayHoldChapters: Bool { !isBuilt || !cards.isEmpty }

    /// Which chapters carry the "Shared" mark; nil marks every chapter
    /// (the iPhone's library holds shared chapters only).
    var sharedChapterIDs: Set<String>? {
        didSet { if oldValue != sharedChapterIDs { cards = cards.map { (card: ChapterCard) -> ChapterCard in remark(card) } } }
    }

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private var chapters: [String: TimelineTrip] = [:]
    /// Each photo on the shelf, with the chapter it is in.
    @ObservationIgnored private var photos: [String: (chapterID: String, photo: TimelineItemSnapshot)] = [:]
    @ObservationIgnored private var builtKey: Int?
    /// Counts the builds begun, so one that ends after a newer one began
    /// never overwrites it.
    @ObservationIgnored private var buildsBegun = 0
    @ObservationIgnored private let calendar: Calendar

    init(store: LibraryStore, calendar: Calendar = .autoupdatingCurrent) {
        self.store = store
        self.calendar = calendar
    }

    /// Moves whenever a build could come out different: a save to the
    /// photos, places, chapters or memories, or the replica reading them.
    /// A driver runs `refresh()` each time it moves.
    var buildKey: Int {
        var hasher = Hasher()
        hasher.combine(store.serial)
        hasher.combine(store.photoPlaceRevision)
        hasher.combine(store.chapterSourcesRevision)
        hasher.combine(store.photoReplica.isReady)
        hasher.combine(store.photoReplica.generation)
        return hasher.finalize()
    }

    /// One built chapter, for the page that opens it.
    func chapter(id: String) -> TimelineTrip? {
        _ = revision
        return chapters[id]
    }

    /// The chapter a photo is in, if any.
    func chapterID(containingPhoto photoID: String) -> String? {
        _ = revision
        return photos[photoID]?.chapterID
    }

    /// One photo on the shelf, with its memories, for the page that opens it.
    func photo(id: String) -> TimelineItemSnapshot? {
        _ = revision
        return photos[id]?.photo
    }

    /// The photo a memory is written on, from the replica's records; nil
    /// while they cannot answer or when the memory is not here.
    func photoID(ofMemory memoryID: String) -> String? {
        guard let snapshot: ReplicaSnapshot = store.photoReplica.photosSnapshot() else { return nil }
        return snapshot.tables.memoryByRow.values.first { (memory: MemoryRecord) -> Bool in memory.id == memoryID }?.photoID
    }

    /// Builds the shelf again when the library moved since the last build.
    /// Returns true when the shelf now matches the library.
    @discardableResult
    func refresh() async -> Bool {
        let key: Int = buildKey
        if key == builtKey { return true }
        buildsBegun += 1
        let build: Int = buildsBegun
        guard let photos: ChaptersPhotoSource.Photos = await ChaptersPhotoSource.photos(from: store),
              let trips: [String: TripRecord] = store.photoReplica.trips() else { return false }
        let sourceTrips: [TimelineSourceTrip] = trips.values
            .sorted { (lhs: TripRecord, rhs: TripRecord) -> Bool in lhs.id < rhs.id }
            .map { (trip: TripRecord) -> TimelineSourceTrip in
                TimelineSourceTrip(
                    id: trip.id,
                    name: trip.effectiveName,
                    itemIDs: photos.photoIDsByTrip[trip.id] ?? [],
                    startDate: trip.startDate,
                    endDate: trip.endDate
                )
            }
        let index: NearestPlaceIndex = NearestPlaceIndex(places: store.places)
        let calendar: Calendar = calendar
        let snapshots: [TimelineItemSnapshot] = photos.snapshots
        let document: TimelineDocument = await Task.detached(priority: .userInitiated) { () -> TimelineDocument in
            let hinted: [TimelineItemSnapshot] = snapshots.map { (snapshot: TimelineItemSnapshot) -> TimelineItemSnapshot in
                snapshot.withPlaceHint(snapshot.chapterPlaceHint(in: index))
            }
            return TimelineBuilder(calendar: calendar).build(items: hinted, trips: sourceTrips)
        }.value
        // A newer build began meanwhile: it has the newer library.
        guard build == buildsBegun else { return false }
        let shelved: [TimelineTrip] = Self.shelved(document)
        chapters = Dictionary(shelved.map { (chapter: TimelineTrip) -> (String, TimelineTrip) in (chapter.id, chapter) }, uniquingKeysWith: { (first: TimelineTrip, _: TimelineTrip) -> TimelineTrip in first })
        var byPhoto: [String: (chapterID: String, photo: TimelineItemSnapshot)] = [:]
        for chapter in shelved {
            for photo in chapter.orderedItems where byPhoto[photo.id] == nil {
                byPhoto[photo.id] = (chapter.id, photo)
            }
        }
        self.photos = byPhoto
        cards = shelved.map { (chapter: TimelineTrip) -> ChapterCard in
            ChapterCard(chapter: chapter, isShared: sharedChapterIDs?.contains(chapter.id) ?? true)
        }
        isBuilt = true
        revision &+= 1
        // A save during the build leaves the key moved: the next refresh
        // builds again.
        builtKey = key
        return key == buildKey
    }

    /// The chapters a shelf lists: every trip with photos (not the photos
    /// in none), newest first, then the undated.
    nonisolated static func shelved(_ document: TimelineDocument) -> [TimelineTrip] {
        let listed: [TimelineTrip] = document.trips.filter { (chapter: TimelineTrip) -> Bool in !chapter.isUnsorted && chapter.itemCount > 0 }
        let dated: [TimelineTrip] = listed.filter { (chapter: TimelineTrip) -> Bool in chapter.startDate != nil }
            .sorted { (lhs: TimelineTrip, rhs: TimelineTrip) -> Bool in
                (lhs.startDate ?? .distantPast, lhs.id) > (rhs.startDate ?? .distantPast, rhs.id)
            }
        let undated: [TimelineTrip] = listed.filter { (chapter: TimelineTrip) -> Bool in chapter.startDate == nil }
        return dated + undated
    }

    private func remark(_ card: ChapterCard) -> ChapterCard {
        guard let chapter = chapters[card.id] else { return card }
        return ChapterCard(chapter: chapter, isShared: sharedChapterIDs?.contains(card.id) ?? true)
    }
}

extension TimelineItemSnapshot {
    /// The place a chapter build labels this photo with: the nearest known
    /// place within 100 km of where it was taken, from its raw latitude and
    /// longitude, so it can run off the main actor. The same rule as
    /// `nearestPlaceName(for:)`; both apps' Chapters builds use it.
    func chapterPlaceHint(in index: NearestPlaceIndex) -> String? {
        guard let latitude, let longitude else { return nil }
        return index.nearestName(to: GeoPoint(latitude: latitude, longitude: longitude), within: 100_000)
    }
}
