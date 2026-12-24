import Foundation
import MomentsCore
import Observation
import SwiftData
import QuartzCore

/// What one save changed, read from the `ModelContext.didSave` notification.
/// Small and `Sendable`, so it can leave the saving thread before the main
/// actor applies it.
struct SavedChanges: Sendable {
    var inserted: [PersistentIdentifier] = []
    var updated: [PersistentIdentifier] = []
    var deleted: [PersistentIdentifier] = []
    /// False when the notification did not list identifiers; then the store
    /// fetches everything again, as before.
    var isKnown = false
    /// True when the save touched something the sidebar's group counts read,
    /// even if the `trackedEntityNames` filter then drops that identifier.
    var touchesGroupSources = false
    /// True when the save touched something people wrote that search reads
    /// (memories, comments, notes, trip and person names).
    var touchesWrittenText = false
    /// Which of `searchSourceEntityNames` the save touched, so the search
    /// index reads again only those kinds of record.
    var touchedSearchSources: Set<String> = []
    /// Every entity the save touched, tracked by this store or not.
    var touchedEntities: Set<String> = []
    /// The rows of `searchSourceEntityNames` the save inserted or updated,
    /// and the ones it deleted, so the search reads only those rows again.
    var searchSourceSaved: [PersistentIdentifier] = []
    var searchSourceDeleted: [PersistentIdentifier] = []

    var isEmpty: Bool { inserted.isEmpty && updated.isEmpty && deleted.isEmpty }
    var identifierCount: Int { inserted.count + updated.count + deleted.count }

    /// One save's changes added to another's. A merged batch is only known
    /// when every save in it was.
    mutating func merge(_ other: SavedChanges) {
        inserted += other.inserted
        updated += other.updated
        deleted += other.deleted
        isKnown = isKnown && other.isKnown
        touchesGroupSources = touchesGroupSources || other.touchesGroupSources
        touchesWrittenText = touchesWrittenText || other.touchesWrittenText
        touchedSearchSources.formUnion(other.touchedSearchSources)
        touchedEntities.formUnion(other.touchedEntities)
        searchSourceSaved += other.searchSourceSaved
        searchSourceDeleted += other.searchSourceDeleted
    }
}

/// The entities this store lists. A save of anything else changes nothing
/// here, so its notification is dropped.
private let trackedEntityNames: Set<String> = [
    String(describing: MediaItem.self),
    String(describing: Favorite.self),
    String(describing: PlaceOverride.self),
    String(describing: FaceObservation.self),
    String(describing: Place.self)
]

/// The entities the sidebar's group counts read besides the photos and faces
/// above: the groups and their memberships, memories, media tags, the tags
/// those media tags name and place overrides. A save of any of these can
/// change a count, so it moves `groupSourcesRevision` even though the store
/// itself lists none of them. Tags belong here because a smart group's tag
/// rule matches a photo's tags by id, `normalizedName` or `displayName`, so
/// renaming a tag can change a count without touching a photo or membership.
private let groupSourceEntityNames: Set<String> = [
    String(describing: UserGroup.self),
    String(describing: UserGroupItem.self),
    String(describing: Memory.self),
    String(describing: MediaTag.self),
    String(describing: Tag.self),
    String(describing: PlaceOverride.self)
]

/// What people wrote that the Library's search finds photos by, besides the
/// photos' own fields: memories and the comments under them, a note's
/// original words, day and trip memories, place notes, and the names of
/// trips and people. A save of any of these moves `writtenTextRevision`.
private let writtenTextEntityNames: Set<String> = [
    String(describing: Memory.self),
    String(describing: Comment.self),
    String(describing: PhotoNote.self),
    String(describing: VoiceMemory.self),
    String(describing: CollectionMemory.self),
    String(describing: PlaceNote.self),
    String(describing: Trip.self),
    String(describing: Person.self)
]

/// Every kind of record the Library's search index reads besides the photos
/// and places: what people wrote, tags, and chapters with their members.
/// A save moves the revision of each it touched.
let searchSourceEntityNames: Set<String> = writtenTextEntityNames.union([
    String(describing: MediaTag.self),
    String(describing: Tag.self),
    String(describing: UserGroup.self),
    String(describing: UserGroupItem.self)
])

/// What the Library's regroup reads besides the photos, faces, places and
/// trips: memories and place overrides. Trips stay out: moving a photo to a
/// trip lists the trip as updated, and the Library keys on trip names itself
/// (there are few), so such an edit can still be patched in.
let libraryRowEntityNames: Set<String> = [
    String(describing: Memory.self),
    String(describing: PlaceOverride.self)
]

/// What the Chapters page builds from besides the photos and places:
/// memories, trips, chapter groups and their memberships.
let chapterSourceEntityNames: Set<String> = [
    String(describing: Memory.self),
    String(describing: Trip.self),
    String(describing: UserGroup.self),
    String(describing: UserGroupItem.self)
]

/// Which context saved, and to which container, as identities only: the
/// context itself stays on its own thread. Built on the saving thread, inside
/// `save()` (it reads `context.container`). The store compares them only
/// with its own context and container, which are alive, so an identity is
/// never one reused by another object.
struct LibrarySaveSource: Sendable {
    let context: ObjectIdentifier
    let container: ObjectIdentifier

    init(_ context: ModelContext) {
        self.context = ObjectIdentifier(context)
        self.container = ObjectIdentifier(context.container)
    }
}

/// The store's photos by id as `LibraryStore.liveItem(id:)` answers them at
/// one moment, for a background task to look photos up in: only the map is
/// read there, never a property of a model. `generation` is the store's
/// `liveItemsGeneration` then; what was looked up holds while it is the same.
/// It holds the models themselves, which must not be freed off the main
/// thread: let go of it there (`LibraryView` lends it through a box it
/// empties on the main thread).
struct LibraryLiveItems: @unchecked Sendable {
    fileprivate let byID: [String: MediaItem]
    fileprivate let removed: Set<String>
    let generation: Int

    func item(id: String) -> MediaItem? {
        removed.contains(id) ? nil : byID[id]
    }
}

/// The library's photos, faces and places, fetched once for every page
/// instead of once per page. Pages read these lists and use `revision` in
/// their rebuild keys, so switching pages fetches nothing and hashes nothing.
/// SwiftData stays the source of truth; cells keep reading their models, so
/// an edit shows in its cell at once.
///
/// After the first fetch a save no longer fetches the whole library. The
/// `didSave` notification names what changed; the store reads those few
/// models, fixes their per-object hash and rebuilds a public list only when
/// its members or their order changed. That is what keeps an import or a
/// face scan from re-reading 20,000 photos on the main thread every few
/// hundred milliseconds.
@MainActor
@Observable
final class LibraryStore {
    /// Live photos (not in Recently Deleted), by capture date.
    private(set) var items: [MediaItem] = []
    private(set) var regularItems: [MediaItem] = []
    private(set) var screenshotItems: [MediaItem] = []
    private(set) var itemsByID: [String: MediaItem] = [:]
    /// The string ids of `items`, `regularItems` and `screenshotItems`, in
    /// the same order, so a page can walk the photos without reading a model.
    @ObservationIgnored private(set) var itemIDs: [String] = []
    @ObservationIgnored private(set) var regularIDs: [String] = []
    @ObservationIgnored private(set) var screenshotIDs: [String] = []
    /// The persistent ids of `regularItems` and `screenshotItems`, in the
    /// same order, so off-main readers can look up each photo's replica record
    /// directly by row without touching its SwiftData model.
    var regularItemPIDs: [PersistentIdentifier] { regularPIDs }
    var screenshotItemPIDs: [PersistentIdentifier] { photoLanes.screenshots.pids }
    /// True while a large library's initial launch hydration is running off
    /// the main thread through `PhotoReplica`; pages wait instead of flashing
    /// an empty-library state.
    private(set) var isInitialLoadInProgress = false
    /// Libraries with more photos than this defer their initial load off the
    /// main thread when `PhotoReplica.isEnabled` and `takesNewRowsFromRecords`
    /// are on. Small libraries (and unit tests) stay synchronous.
    static var asyncLaunchPhotoThreshold = 500
    /// Photos in Recently Deleted, most recently deleted first.
    private(set) var deletedItems: [MediaItem] = []
    /// Every face, by id.
    private(set) var faces: [FaceObservation] = []
    /// Every place, by id.
    private(set) var places: [Place] = []
    /// Changes when something a page groups or filters by has changed:
    /// photos added, removed or moved in time or place, faces assigned,
    /// places renamed. Not bumped by saves that change none of that.
    private(set) var revision = 0
    /// Moves when a favorite is set or cleared. `revision` does not move for a
    /// save that changed nothing but favorites.
    private(set) var favoriteRevision = 0
    /// Moves with `revision` when photos or faces moved. A save that changed
    /// only places (a name resolved in the background) leaves it alone.
    private(set) var photoFaceRevision = 0
    /// Moves with `revision` when places moved (added, removed or renamed).
    private(set) var placeRevision = 0
    /// Moves with `revision` when photos or places moved, but not when a save
    /// changed faces alone. Pages that group photos, places, trips, memories
    /// and groups, and never read faces, follow it instead of `revision`, so a
    /// background face-analysis batch does not rebuild them.
    private(set) var photoPlaceRevision = 0
    /// Moves when a save touched groups, memberships, memories, media tags or
    /// place overrides, or could not say what it touched. The sidebar's group
    /// counts follow it instead of querying those five entities themselves.
    private(set) var groupSourcesRevision = 0
    /// Moves when a save touched something people wrote (see
    /// `writtenTextEntityNames`), or could not say what it touched. The
    /// search index follows it, so a new day memory or comment is found
    /// without re-reading anything while nothing was written.
    private(set) var writtenTextRevision = 0
    /// Moves when a save touched a `Person` row (for example synced person
    /// renames, hides, relations or avatar updates from Mac), or could not
    /// say what it touched, without firing on memory/comment typing autosaves.
    private(set) var personRevision = 0
    /// Moves when a save touched a `DailyMoment`, also one that a circle's
    /// zone brought, or could not say what it touched.
    private(set) var dailyMomentRevision = 0
    /// Optional sink for pushing visible `Person` names into
    /// `TranslationSyncBridge` (injected in tests; defaults to
    /// `TranslationSyncBridge.shared` outside test hosts).
    @ObservationIgnored var onProtectedGlossaryChanged: ((TranslationGlossary) -> Void)?
    /// Moves when a save touched memories, trips, groups or memberships
    /// (`chapterSourceEntityNames`), or could not say what it touched. The
    /// Chapters page keys its build on it and `photoPlaceRevision` instead of
    /// reading every one of those rows each time its body runs; every edit to
    /// them is saved right away.
    private(set) var chapterSourcesRevision = 0
    /// Tells stores apart in keys built only from revisions, which start
    /// at 0 in every store (each test builds its own; the app has one).
    let serial: Int = LibraryStore.takeSerial()
    private static var lastSerial = 0
    private static func takeSerial() -> Int {
        lastSerial &+= 1
        return lastSerial
    }
    /// Moves when a save touched memories or place overrides
    /// (`libraryRowEntityNames`), or could not say what it touched. The
    /// Library's regroup key follows it instead of reading each of those rows
    /// every time the page's body runs, and the regroup fetches those rows
    /// again when it moved, so another context's save is read as saved.
    private(set) var libraryRowsRevision = 0
    /// The part of `libraryRowsRevision` that place overrides move (or a
    /// save that could not say what it touched). Overrides rename places, so
    /// the Library regroups on it; memories alone change a grouping only
    /// through the memory filter, so the regroup key reads `libraryRowsRevision`
    /// itself only while that filter is on.
    private(set) var placeOverrideRowsRevision = 0
    /// Every photo as plain values, read off the main thread (2-0). The
    /// search reads a photo from it when it is current.
    let photoReplica = PhotoReplica()
    /// One revision per entity in `searchSourceEntityNames`, moved by a save
    /// that touched it. Read through `searchSourceRevision(of:)`.
    @ObservationIgnored private var searchSourceRevisions: [String: Int] = [:]
    /// Moves when a save could not say what it touched; then every search
    /// source counts as changed.
    @ObservationIgnored private var unknownSaveRevision = 0
    /// The rows of search sources each recent save changed, newest last,
    /// numbered by `searchSourceSerial`. Read through `searchSourceChanges`.
    @ObservationIgnored private var searchSourceLog: [(serial: Int, saved: Set<PersistentIdentifier>, deleted: Set<PersistentIdentifier>)] = []
    @ObservationIgnored private var searchSourceSerial = 0
    /// How many saves the log keeps, and how many rows at most.
    static let searchSourceLogLength = 64
    static let searchSourceLogMaximumIDs = 4_000
    /// Moves when someone picks the face that stands for a person. That
    /// choice is a library decision, not a save, so nothing else moves.
    private(set) var keyFaceRevision = 0
    /// The photos each recent `photoFaceRevision` bump changed, newest last.
    /// An entry with nil ids means the bump could not be described as "these
    /// existing photos changed" (a photo added, removed, trashed or restored,
    /// a face moved, a full fetch), and a page must rebuild in full.
    @ObservationIgnored private var photoChangeLog: [(revision: Int, ids: Set<String>?)] = []
    /// What the batch being applied changed, handed to the bump that follows.
    @ObservationIgnored private var pendingPhotoChange: Set<String>?
    /// How many bumps the log keeps, and how many photo ids at most.
    static let photoChangeLogLength = 16
    static let photoChangeLogMaximumIDs = 2_000
    /// As `photoChangeLog`, for a reader that keeps photos by id and takes
    /// photos added or removed one at a time (the search index): every photo
    /// each bump added, removed, trashed, restored or changed, by string id
    /// (a removed or renamed photo by its old id). A face moving changes no
    /// photo here. Nil ids: not known (a full fetch, too many photos).
    @ObservationIgnored private var photoFieldChangeLog: [(revision: Int, ids: Set<String>?)] = []
    /// What the batch being applied changed, handed to the bump that follows.
    @ObservationIgnored private var pendingPhotoFieldChange: Set<String>?

    /// Where saves of one kind of record stand (an entity in
    /// `searchSourceEntityNames`, by its type's name). Moves when a save
    /// touched that entity or could not say what it touched.
    func searchSourceRevision(of entityName: String) -> Int {
        var hasher = Hasher()
        hasher.combine(searchSourceRevisions[entityName] ?? 0)
        hasher.combine(unknownSaveRevision)
        return hasher.finalize()
    }

    /// Where the saves of search sources stand, to ask later what changed.
    struct SearchSourceMark: Equatable {
        fileprivate let serial: Int
        fileprivate let unknown: Int
    }

    var searchSourceMark: SearchSourceMark {
        SearchSourceMark(serial: searchSourceSerial, unknown: unknownSaveRevision)
    }

    /// The rows of the entities named in `entityNames` saved and deleted
    /// since `mark`; a deleted row is in `deleted` only. Nil when that is not
    /// known: a save that could not say what it touched, or more saves than
    /// the log keeps. Then every row has to be read again.
    func searchSourceChanges(
        of entityNames: Set<String>,
        since mark: SearchSourceMark
    ) -> (saved: Set<PersistentIdentifier>, deleted: Set<PersistentIdentifier>)? {
        guard mark.unknown == unknownSaveRevision, mark.serial <= searchSourceSerial else { return nil }
        if mark.serial == searchSourceSerial { return ([], []) }
        guard let first = searchSourceLog.first, first.serial <= mark.serial + 1 else { return nil }
        var saved = Set<PersistentIdentifier>()
        var deleted = Set<PersistentIdentifier>()
        for entry in searchSourceLog where entry.serial > mark.serial {
            for id in entry.saved where entityNames.contains(id.entityName) { saved.insert(id) }
            for id in entry.deleted where entityNames.contains(id.entityName) { deleted.insert(id) }
        }
        saved.subtract(deleted)
        return (saved, deleted)
    }

    /// Notes one save's search-source rows in the log.
    private func logSearchSources(_ changes: SavedChanges) {
        searchSourceSerial &+= 1
        searchSourceLog.append((searchSourceSerial, Set(changes.searchSourceSaved), Set(changes.searchSourceDeleted)))
        var total: Int = searchSourceLog.reduce(0) { $0 + $1.saved.count + $1.deleted.count }
        while searchSourceLog.count > Self.searchSourceLogLength
            || (searchSourceLog.count > 1 && total > Self.searchSourceLogMaximumIDs) {
            let dropped = searchSourceLog.removeFirst()
            total -= dropped.saved.count + dropped.deleted.count
        }
        if total > Self.searchSourceLogMaximumIDs {
            // One save too big to list: ask for everything again.
            searchSourceLog.removeAll()
        }
    }

    /// The string ids of the photos that changed between `photoFaceRevision`
    /// `from` and the current one, when every bump in between only changed
    /// photos that already existed (their dates, places, trips or other
    /// fields), with none added, removed, trashed or restored and no face
    /// moved. Nil when that is not known: the caller rebuilds in full. An
    /// empty set when `from` is the current revision.
    func changedPhotoIDs(sincePhotoFaceRevision from: Int) -> Set<String>? {
        Self.ids(in: photoChangeLog, since: from, current: photoFaceRevision)
    }

    /// The photos added, removed, trashed, restored or changed in their own
    /// fields between `photoFaceRevision` `from` and the current one, by
    /// string id (a removed or renamed photo by its old id too). A face that
    /// moved adds none: who is in a photo comes from `personIDsByPhoto`.
    /// Nil when that is not known: the caller reads every photo again. An
    /// empty set when `from` is the current revision.
    func photoFieldChanges(sincePhotoFaceRevision from: Int) -> Set<String>? {
        Self.ids(in: photoFieldChangeLog, since: from, current: photoFaceRevision)
    }

    private static func ids(in log: [(revision: Int, ids: Set<String>?)], since from: Int, current: Int) -> Set<String>? {
        if from == current { return [] }
        guard from < current else { return nil }
        var result = Set<String>()
        var expected = from &+ 1
        for entry in log where entry.revision > from {
            // A gap means an entry fell out of the log.
            guard entry.revision == expected, let ids = entry.ids else { return nil }
            result.formUnion(ids)
            expected &+= 1
        }
        guard expected == current &+ 1 else { return nil }
        return result
    }
    /// Where the log of edited photos stands: a cache of photo fields keeps
    /// one and later asks `photosEdited(since:)` what to read again.
    struct PhotoEditMark: Equatable, Sendable {
        let generation: Int
        let position: Int
    }

    /// Every photo whose fields (`hash(of:)`) changed or that was removed,
    /// oldest first, whatever the revisions did. A full fetch starts a new
    /// generation; a long log drops its oldest half.
    @ObservationIgnored private var photoEditLog: [String] = []
    @ObservationIgnored private var photoEditLogStart = 0
    @ObservationIgnored private var photoEditGeneration = 0
    static let photoEditLogLimit = 120_000

    /// Photos removed in a batch whose lists are not rebuilt yet: a large
    /// batch removes its photos in its first slice and rebuilds the lists in
    /// its last, and `itemsByID` still holds the removed models in between.
    @ObservationIgnored private var removedSinceRebuild: Set<String> = []

    /// Moves whenever `liveItem(id:)` could answer differently: the id map
    /// set again, or a photo taken out ahead of a rebuild. A page that looked
    /// photos up in a `LibraryLiveItems` snapshot off the main thread checks
    /// it is unchanged before using what it found.
    @ObservationIgnored private(set) var liveItemsGeneration = 0

    /// `liveItem(id:)` over the id map as it is now, for a background task.
    func liveItems() -> LibraryLiveItems {
        LibraryLiveItems(byID: itemsByID, removed: removedSinceRebuild, generation: liveItemsGeneration)
    }

    /// The live photo with this id, never one a batch has removed even
    /// while `itemsByID` still holds it; safe to read.
    func liveItem(id: String) -> MediaItem? {
        !removedSinceRebuild.isEmpty && removedSinceRebuild.contains(id) ? nil : itemsByID[id]
    }

    /// True for a photo that a batch removed and the lists still name.
    func isRemovedPendingRebuild(_ id: String) -> Bool {
        // Asked for every photo in a pass: the set is almost always empty.
        !removedSinceRebuild.isEmpty && removedSinceRebuild.contains(id)
    }

    /// The photos a batch removed that the lists still name.
    var removedPendingRebuildIDs: Set<String> { removedSinceRebuild }

    /// The main context holds an edit not saved yet: its models show it and
    /// the photo replica (which holds saved values) does not, yet.
    var hasUnsavedEdits: Bool { context?.hasChanges ?? false }

    var photoEditMark: PhotoEditMark {
        PhotoEditMark(generation: photoEditGeneration, position: photoEditLogStart + photoEditLog.count)
    }

    /// The string ids of the photos edited or removed since `mark`. Nil when
    /// that is no longer known (a full fetch, or the log dropped that part):
    /// the caller reads every photo again.
    func photosEdited(since mark: PhotoEditMark) -> Set<String>? {
        guard mark.generation == photoEditGeneration, mark.position >= photoEditLogStart else { return nil }
        let end: Int = photoEditLogStart + photoEditLog.count
        guard mark.position <= end else { return nil }
        return Set(photoEditLog[(mark.position - photoEditLogStart)...])
    }

    /// The photo replica started from its launch snapshot, and the full read
    /// that checks it found these photos different from what it answered
    /// meanwhile. No save says they changed, so the photo facts and filter
    /// options built from those answers would keep them: the edit log and
    /// the revisions move here, as after a save that changed these photos.
    private func noteReplicaCorrected(_ ids: Set<String>) {
        if hydratedFromSnapshot {
            let pids: [PersistentIdentifier] = ids.compactMap { (id: String) -> PersistentIdentifier? in pidByPhotoID[id] }
            if !pids.isEmpty {
                var changes = SavedChanges()
                changes.updated = pids
                changes.isKnown = true
                saved(changes, fromOwnContext: true)
            }
        }
        for id in ids { notePhotoEdited(id) }
        photoFaceRevision &+= 1
        let described: Set<String>? = ids.count <= Self.photoChangeLogMaximumIDs ? ids : nil
        photoChangeLog.append((revision: photoFaceRevision, ids: described))
        if photoChangeLog.count > Self.photoChangeLogLength {
            photoChangeLog.removeFirst(photoChangeLog.count - Self.photoChangeLogLength)
        }
        photoFieldChangeLog.append((revision: photoFaceRevision, ids: described))
        if photoFieldChangeLog.count > Self.photoChangeLogLength {
            photoFieldChangeLog.removeFirst(photoFieldChangeLog.count - Self.photoChangeLogLength)
        }
        photoPlaceRevision &+= 1
        revision &+= 1
        #if DEBUG
        PageProbe.event("store: revision \(revision) (photos corrected by the replica's check: \(ids.count))")
        #endif
    }

    private func notePhotoEdited(_ id: String) {
        photoEditLog.append(id)
        if photoEditLog.count > Self.photoEditLogLimit {
            let dropped: Int = photoEditLog.count / 2
            photoEditLog.removeFirst(dropped)
            photoEditLogStart += dropped
        }
    }

    /// How many batches were applied and how many full fetches ran; for tests
    /// and the page probe. A batch applied from its own changes counts here
    /// but not in `fullFetchCount`.
    private(set) var refreshCount = 0

    /// Makes `faceID` the face that stands for the person everywhere.
    func setKeyFace(_ faceID: String, for personID: String) {
        PeopleStoreActions.setKeyFace(faceID, for: personID)
        keyFaceRevision &+= 1
    }

    /// Moves when someone's relation ("me", the sweetheart, a friend…)
    /// changes. A relation is a library decision, not a save, so nothing
    /// else moves.
    private(set) var relationRevision = 0

    /// Everyone's relations, read so a change redraws the reader.
    var relations: PersonRelations {
        _ = relationRevision
        return PeopleRelationStore.relations()
    }

    /// Sets (or with nil clears) one person's relation.
    func setRelation(_ relation: PersonRelation?, for personID: String) {
        PeopleRelationStore.set(relation, for: personID)
        relationRevision &+= 1
    }

    /// A person just got this name; a relation word ("我", "妈妈") becomes
    /// their relation when they have none.
    func noteNamed(personID: String, name: String?) {
        if PeopleRelationStore.noteNamed(personID: personID, name: name) { relationRevision &+= 1 }
    }

    /// Something other than this store changed the relations.
    func relationsChanged() {
        relationRevision &+= 1
    }

    /// Each named person's face centre and photo count, worked out once
    /// after faces move, when the viewer's face menus ask (from a task,
    /// never while drawing).
    @ObservationIgnored private var personFaceIndexCache: (revision: Int, index: PersonFaceIndex)?

    struct PersonFaceIndex {
        /// Person ID → the unit mean of a sample of their faces.
        var centres: [String: [Double]] = [:]
        /// Person ID → how many photos (not screenshots) they are in, as the
        /// row of faces counts them.
        var photoCounts: [String: Int] = [:]
    }

    /// How many faces of each person go into their centre: the ones the
    /// owner named first, then the machine's.
    static let faceSampleSize = 24

    func personFaceIndex() -> PersonFaceIndex {
        if let cached = personFaceIndexCache, cached.revision == photoFaceRevision { return cached.index }
        var photos: [String: Set<String>] = [:]
        var confirmed: [String: [PersistentIdentifier]] = [:]
        var automatic: [String: [PersistentIdentifier]] = [:]
        let limit: Int = Self.faceSampleSize
        // Walked as values, in the order of `faces`; only the sampled faces'
        // models are read, for their features.
        let shown: Set<String> = shownPhotoIDSet
        for row in currentFaceRows(where: { (facts: FaceFacts, _: Set<String>) -> Bool in facts.personID != nil }) {
            let facts: FaceFacts = row.facts
            guard let personID = facts.personID else { continue }
            let mediaID: String = facts.mediaID
            guard shown.contains(mediaID) else { continue }
            photos[personID, default: []].insert(mediaID)
            if facts.assignmentSource == "user" {
                if confirmed[personID, default: []].count < limit { confirmed[personID, default: []].append(row.pid) }
            } else if automatic[personID, default: []].count < limit {
                automatic[personID, default: []].append(row.pid)
            }
        }
        var index = PersonFaceIndex()
        for (personID, mediaIDs) in photos {
            index.photoCounts[personID] = mediaIDs.count
            let sample: [PersistentIdentifier] = Array(((confirmed[personID] ?? []) + (automatic[personID] ?? [])).prefix(limit))
            let embeddings: [[Float]] = sample.compactMap { (pid: PersistentIdentifier) -> [Float]? in
                faceByPID[pid].flatMap { (face: FaceObservation) -> [Float]? in Self.embedding(of: face) }
            }
            let centre: [Double] = FaceSuggestions.centre(of: embeddings)
            if !centre.isEmpty { index.centres[personID] = centre }
        }
        personFaceIndexCache = (photoFaceRevision, index)
        return index
    }

    /// The people `face` most looks like, closest first, leaving out the
    /// person it is now and anyone it was said not to be.
    func likelyPeople(for face: FaceObservation, among personIDs: Set<String>, limit: Int = 3) -> [String] {
        guard let embedding = Self.embedding(of: face) else { return [] }
        let centres: [String: [Double]] = personFaceIndex().centres.filter { (entry: (key: String, value: [Double])) -> Bool in
            personIDs.contains(entry.key)
        }
        var excluded: Set<String> = face.rejectedPersonIDSet
        if let current = face.personID { excluded.insert(current) }
        return FaceSuggestions.closest(to: embedding, centres: centres, excluding: excluded, limit: limit)
    }

    private static func embedding(of face: FaceObservation) -> [Float]? {
        let data: Data = face.embedding
        guard !data.isEmpty, data.count % MemoryLayout<Float>.size == 0 else { return nil }
        return data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> [Float] in Array(buffer.bindMemory(to: Float.self)) }
    }

    /// How many times the whole library was fetched again from scratch. Only
    /// `refreshNow()` bumps it, so a test can tell an applied batch from a
    /// full fetch.
    private(set) var fullFetchCount = 0
    /// How many place-only saves refreshed just their changed places instead
    /// of fetching the whole place list; for tests and the page probe.
    private(set) var placeQuickRefreshCount = 0
    /// How many times the whole place list was fetched again (an insert or
    /// delete, a full fetch, or a save that named no place); for tests and the
    /// page probe.
    private(set) var placeListFetchCount = 0

    @ObservationIgnored private var context: ModelContext?
    /// Held here, not read from `context` on every save: a context does not
    /// keep its container alive.
    @ObservationIgnored private var container: ModelContainer?
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var pendingTask: Task<Void, Never>?
    /// Applies one big known batch's slices, with the main thread free
    /// between them. Nil when no slicing runs.
    @ObservationIgnored private var sliceTask: Task<Void, Never>?
    /// What the slices applied so far touched. The lists and `revision` are
    /// rebuilt once, after the last slice.
    @ObservationIgnored private var sliceTouched: Touched?
    /// Saves not applied yet, merged into one batch.
    @ObservationIgnored private var pendingChanges: SavedChanges?
    @ObservationIgnored private var firstPendingSave: Date?
    /// Saves that arrived before an async launch hydration completed, applied
    /// right after the initial tables land.
    @ObservationIgnored private var deferredInitialChanges: SavedChanges?
    /// True when the store hydrated from the replica's launch snapshot, so
    /// any photo corrected by the background full read is refreshed here too.
    @ObservationIgnored private var hydratedFromSnapshot = false
    /// True while `pendingTask` will apply on the next main-actor turn because
    /// a person made the edit.
    @ObservationIgnored private var pendingImmediately = false

    /// Every photo the store knows: live and in Recently Deleted.
    @ObservationIgnored private var itemByPID: [PersistentIdentifier: MediaItem] = [:]
    /// Per-photo hash of everything pages group by, so one changed photo
    /// fixes the total without walking the library.
    @ObservationIgnored private var itemHash: [PersistentIdentifier: Int] = [:]
    @ObservationIgnored private var itemSum = 0
    /// The same per-photo hash without `updatedAt`: what a page actually
    /// groups by. A save that moved only `updatedAt` (a favorite, a rename)
    /// leaves this sum alone, which is how such a save skips the full bump.
    @ObservationIgnored private var layoutHash: [PersistentIdentifier: Int] = [:]
    @ObservationIgnored private var layoutSum = 0
    /// Per-photo hash of the fields the stack model folds photos by. The
    /// stacks read `perceptualHash`, which no other sum covers, so a page can
    /// ask whether folding has to be looked at again without hashing every
    /// photo itself. A favorite or a rename leaves it alone.
    @ObservationIgnored private var stackHash: [PersistentIdentifier: Int] = [:]
    @ObservationIgnored private var stackSum = 0
    /// What the stacks fold each photo by, read together with its stack hash;
    /// a video or a screenshot has no entry. `PhotoStackModel` takes the live
    /// ones from here (`liveStackPhotos()`) instead of reading every model on
    /// the main thread each time the photos key moves during an import.
    @ObservationIgnored private var stackPhotoByPID: [PersistentIdentifier: StackPhoto] = [:]
    /// The persistent ids of `items`, in the same order.
    @ObservationIgnored private var itemPIDs: [PersistentIdentifier] = []
    /// The persistent ids of `regularItems`, in the same order.
    @ObservationIgnored private var regularPIDs: [PersistentIdentifier] = [] {
        didSet { regularDatesMemo = nil }
    }
    /// Each photo's effective capture date (a corrected date wins), read
    /// together with its stack fields, so a page can test dates across the
    /// library without reading a model.
    @ObservationIgnored private var effectiveDateByPID: [PersistentIdentifier: Date] = [:] {
        didSet { regularDatesMemo = nil }
    }
    /// `regularEffectiveDates()` as last built; dropped whenever a date or
    /// the regular list moves.
    @ObservationIgnored private var regularDatesMemo: [Date?]?
    /// The same sum over the live photos only, which is exactly the set a page
    /// hands `PhotoStackModel`. `stackSum` also covers Recently Deleted, so it
    /// cannot answer for a page's photo list.
    @ObservationIgnored private var stackLiveSum = 0
    @ObservationIgnored private var stackLiveCount = 0
    /// Sort keys kept beside each photo, so rebuilding a list never reads a
    /// SwiftData property inside a comparator.
    @ObservationIgnored private var itemKeys: [PersistentIdentifier: PhotoKeys] = [:]
    /// The persistent id of each photo by its string id, kept with `itemKeys`,
    /// so a favorite or an override that names its photo by string id finds
    /// the row without a query (`MediaItem.id` has no index: a query by it
    /// reads the whole table). Two rows that share a string id keep the last
    /// one written; a lookup that misses falls back to the query.
    @ObservationIgnored private var pidByPhotoID: [String: PersistentIdentifier] = [:]
    #if DEBUG
    /// Queries this store ran that looked rows up by their string id, which
    /// reads the whole table (no index on it), for tests: none on macOS 15
    /// and later when the store already knows the rows. Per store, so
    /// another store alive in the test host does not count.
    @ObservationIgnored private(set) var stringIDFetches = 0
    #endif

    /// The new photo rows of the batch being applied that the photo
    /// replica had already read, with their records: `upsertPhoto` takes
    /// their values from these, and the store holds only a placeholder
    /// model for each (`model(for:)`, nothing read), instead of fetching
    /// every new row's values on the main thread. Emptied after each apply.
    @ObservationIgnored private var batchRecords: [PersistentIdentifier: PhotoRecord] = [:]
    /// The new face rows of the batch being applied that the replica had
    /// already read, with their records, as `batchRecords` for photos:
    /// `upsertFace` takes their facts from these and the store holds a
    /// placeholder, so a face's crop and features are read only when shown
    /// or compared. Emptied after each apply.
    @ObservationIgnored private var batchFaceRecords: [PersistentIdentifier: FaceRecord] = [:]
    /// The faces held as placeholders (registered from a record) whose
    /// values no fetch has loaded since. A walk that has to read some of
    /// them from their models (`currentFaceRows`) loads them in one fetch
    /// first, instead of one store read each.
    @ObservationIgnored private var placeholderFaces: Set<PersistentIdentifier> = []
    /// Lightweight face records preloaded off the main thread for a large
    /// sliced apply when `PhotoReplica` is mid full-read or placeholder faces
    /// are batch-updated (such as face clustering after import). Cleared when
    /// the sliced apply finishes or is cancelled, and invalidated per-row if a
    /// newer save touches those faces while slicing.
    @ObservationIgnored private var preloadedFaceRecords: [PersistentIdentifier: FaceRecord] = [:]
    /// Minimum face rows in a sliced batch to preload off the main thread.
    static let facePreloadThreshold = 64
    /// Whether new photo and face rows are taken from the replica's records
    /// when it has them (on by default); `-MomentsHubRecords NO` turns it off, so
    /// one build can measure both ways.
    static var takesNewRowsFromRecords: Bool = {
        let defaults: UserDefaults = UserDefaults.standard
        return defaults.object(forKey: "MomentsHubRecords") == nil ? true : defaults.bool(forKey: "MomentsHubRecords")
    }()
    #if DEBUG
    /// New photo rows taken from a record, for tests.
    @ObservationIgnored private(set) var photosFromRecords = 0
    /// Tests: each photo registered from a record is also read from its
    /// model, and a difference is counted here (the model's values win).
    static var checksRecordReads: Bool = UnitTestHostDelegate.isUnitTestHost
    @ObservationIgnored private(set) var recordReadMismatches = 0
    /// New face rows taken from a record, and face records that differed
    /// from their model, as for photos.
    @ObservationIgnored private(set) var facesFromRecords = 0
    @ObservationIgnored private(set) var faceRecordMismatches = 0
    /// New face rows taken from the records a big sliced apply read off
    /// the main thread (`preloadFaceRecords`), for tests.
    @ObservationIgnored private(set) var facesFromPreloadedRecords = 0
    /// How many walks loaded placeholder faces in one fetch, for tests.
    @ObservationIgnored private(set) var placeholderFaceLoads = 0
    /// Tests: while true, saves wait to be applied; set back to false, what
    /// waits is applied at once.
    @ObservationIgnored var holdsApplies = false {
        didSet { if oldValue, !holdsApplies { applyPending() } }
    }
    #endif

    @ObservationIgnored private var faceByPID: [PersistentIdentifier: FaceObservation] = [:]
    @ObservationIgnored private var faceHash: [PersistentIdentifier: Int] = [:]
    @ObservationIgnored private var faceSum = 0
    /// Face string ids, so the list sorts by `id` without reading a model.
    @ObservationIgnored private var faceIDs: [PersistentIdentifier: String] = [:]
    /// What the people surfaces need from each face, read once when the face
    /// is fetched or saved, so `peopleIndex()` never reads a model.
    @ObservationIgnored private var faceFacts: [PersistentIdentifier: FaceFacts] = [:]
    /// Faces by string id, for the few faces that stand for someone.
    @ObservationIgnored private var faceByFaceID: [String: FaceObservation] = [:]
    /// Moves whenever any face's facts may have changed.
    @ObservationIgnored private var faceFactsGeneration = 0
    /// Exposed for caches (such as `LibrarySearchIndex`) that track people-in-photo
    /// assignments so photo-only edits do not re-diff every photo's people.
    var faceFactsRevision: Int { faceFactsGeneration }
    /// The people each face was said not to be, for the faces that have any
    /// (few), read with the face's facts, so a merge finds them without
    /// reading every face.
    @ObservationIgnored private var faceRejections: [PersistentIdentifier: Set<String>] = [:]
    /// Faces saved since the last applied batch, and faces deleted since.
    /// Until the batch is applied `faceFacts` still holds their old values,
    /// while the models already say what was saved (a name given this turn);
    /// the face walks below read these few faces from their models instead.
    @ObservationIgnored private var unappliedFaces: Set<PersistentIdentifier> = []
    @ObservationIgnored private var unappliedGoneFaces: Set<PersistentIdentifier> = []
    /// A save that could not say what it touched is waiting: every face is
    /// read from its model until the full fetch, as before.
    @ObservationIgnored private var unappliedFacesUnknown = false
    /// The person ids in each photo, maintained incrementally on every face
    /// upsert/remove so `personIDsByPhoto()` is O(1) when settled instead of
    /// scanning every face in the library after a single face edit.
    @ObservationIgnored private var settledPersonIDsByPhoto: [String: Set<String>] = [:]
    /// The live photos that are not screen images, as a set, built when
    /// first asked after the photo lists were rebuilt.
    @ObservationIgnored private var shownPhotoIDSetCache: Set<String>?
    /// Each photo's faces, so a photo's info column finds them without a
    /// fetch over every face of the library.
    @ObservationIgnored private var facePIDsByPhoto: [String: Set<PersistentIdentifier>] = [:]
    /// The people index for one state of the faces and the shown photos.
    private struct PeopleIndexKey: Equatable {
        let faces: Int
        let photos: Int
    }
    @ObservationIgnored private var peopleIndexCache: (key: PeopleIndexKey, index: PeopleFaceIndex)?
    @ObservationIgnored private var peopleIndexBuild: (key: PeopleIndexKey, task: Task<PeopleFaceIndex, Never>)?

    @ObservationIgnored private var placeSum = 0
    /// Per-place hash, like `itemHash`: a place that changes fixes the total
    /// without every place being hashed again.
    @ObservationIgnored private var placeHash: [PersistentIdentifier: Int] = [:]
    /// The places of `places` by persistent id, kept in step with it, so a
    /// save can look up the few places it changed instead of the whole list.
    @ObservationIgnored private var placeByPID: [PersistentIdentifier: Place] = [:]

    /// Each place's hash (`PlaceRead.hash`), by persistent id, as of the last
    /// applied batch: a place a batch fetched without naming it (a save not
    /// applied yet changed or added it) may have an old hash or none until
    /// that save is applied. A cache built from the places reads again only
    /// those whose hash here differs from the one it read
    /// (`LibraryPhotoFactsCache.places`).
    var placeHashes: [PersistentIdentifier: Int] { placeHash }

    /// The place with this persistent id, from `places`.
    func place(for pid: PersistentIdentifier) -> Place? { placeByPID[pid] }
    /// What the last applied batch (or the last fetch) looked like;
    /// `revision` moves when one of these values differs.
    @ObservationIgnored private var applied: Measures?
    /// `layoutSum` at the moment `applied` was recorded. A save that changed
    /// nothing but `updatedAt` moves the full item sum and leaves this alone,
    /// which is what lets a favorite save skip the bump.
    @ObservationIgnored private var appliedLayoutSum = 0

    /// Quiet time after the last save before applying what changed.
    static let settleSeconds: TimeInterval = 0.25
    static let settleDelay: Duration = .milliseconds(250)
    /// While saves keep coming (an import), apply at least this often.
    static let maximumDelay: TimeInterval = 1
    /// A batch larger than this is applied in slices, the main thread free
    /// between them; the lists and `revision` still move once, after the
    /// last slice.
    static let maximumBatchSize = 500
    /// How long one slice may take: its row count is set from how long the
    /// slice before it took (`SliceSizer`).
    static let sliceSizer = SliceSizer(budget: 0.025, first: 250, minimum: 50, maximum: 2_000)

    /// Call once with the main context, from the app's init.
    func start(context: ModelContext) {
        guard self.context == nil else { return }
        self.context = context
        self.container = context.container
        photoReplica.onSnapshotCorrected = { [weak self] (ids: Set<String>) in self?.noteReplicaCorrected(ids) }
        // No queue: with one (`.main`), a save on another thread waited
        // inside `save()` until the main thread had run this, so a main
        // thread held up (by a long job, or for example by MapKit waiting on
        // its own render queue) held up every background save too, and an
        // import, face scan or place-name save stood still while holding its
        // context. Now the saving thread only reads what changed and goes on;
        // the main thread takes it in when it is free, in the order the saves
        // were posted (a save on the main thread at once, as before).
        observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { [weak self] notification in
            // Read what changed, and who saved, on the saving thread.
            let changes: SavedChanges = LibraryStore.changes(in: notification.userInfo)
            let source: LibrarySaveSource? = (notification.object as? ModelContext).map(LibrarySaveSource.init)
            let take: @Sendable () -> Void = {
                MainActor.assumeIsolated {
                    self?.received(changes, from: source)
                }
            }
            if Thread.isMainThread { take() } else { DispatchQueue.main.async(execute: take) }
        }
        let isOnDisk: Bool = !(context.container.configurations.first?.isStoredInMemoryOnly ?? true)
        let photoCount: Int = (isOnDisk && PhotoReplica.isEnabled && Self.takesNewRowsFromRecords)
            ? ((try? context.fetchCount(FetchDescriptor<MediaItem>())) ?? 0)
            : 0
        if isOnDisk && PhotoReplica.isEnabled && Self.takesNewRowsFromRecords && photoCount > Self.asyncLaunchPhotoThreshold {
            isInitialLoadInProgress = true
            photoReplica.preparesInitialHydration = true
            photoReplica.onInitialHydration = { [weak self] (hydration: InitialHydration?) in
                self?.applyInitialHydration(hydration)
            }
            photoReplica.start(container: context.container)
            return
        }
        refreshNow()
        photoReplica.start(container: context.container)
    }

    /// Builds the protected person-name glossary from visible named people,
    /// matching `PhotoInfoPanel` and `PhoneTranslationGlossary.make` so
    /// `TranslationSyncBridge` shares the exact L0 cache key with views.
    static func protectedGlossary(for people: [Person]) -> TranslationGlossary {
        let names: [String] = people.compactMap { person -> String? in
            guard !person.hidden else { return nil }
            let trimmed = (person.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return TranslationGlossary(personNames: names)
    }

    /// Pushes current visible `Person` names to `TranslationSyncBridge.shared`
    /// (or the injected test sink) so sync pre-warm and notification
    /// translation protect names and share L0 cache keys with reading views.
    func syncProtectedTranslationGlossary() {
        guard let context else { return }
        let sink: ((TranslationGlossary) -> Void)?
        if let onProtectedGlossaryChanged {
            sink = onProtectedGlossaryChanged
        } else if !TranslationSearchFeeder.skipsSharedCacheInTests {
            sink = { TranslationSyncBridge.shared.updateProtectedGlossary($0) }
        } else {
            sink = nil
        }
        guard let sink else { return }
        let fetched: [Person] = (try? context.fetch(FetchDescriptor<Person>())) ?? []
        sink(Self.protectedGlossary(for: fetched))
    }

    /// Prepared startup state built off the main thread from `PhotoReplica`'s
    /// tables (launch snapshot + parallel lightweight face read, or initial
    /// full read), so installing a 50,000-photo library on the main actor only
    /// registers lightweight placeholder faults instead of fetching every row.
    struct InitialHydration: Sendable {
        struct PreparedLane: Sendable {
            let pids: [PersistentIdentifier]
            let ids: [String]
            let times: [Double]
        }

        let itemHash: [PersistentIdentifier: Int]
        let layoutHash: [PersistentIdentifier: Int]
        let stackHash: [PersistentIdentifier: Int]
        let stackPhotoByPID: [PersistentIdentifier: StackPhoto]
        let effectiveDateByPID: [PersistentIdentifier: Date]
        let itemKeys: [PersistentIdentifier: PhotoKeys]
        let pidByPhotoID: [String: PersistentIdentifier]
        let itemSum: Int
        let layoutSum: Int
        let stackSum: Int
        let stackLiveSum: Int
        let stackLiveCount: Int
        let live: PreparedLane
        let regular: PreparedLane
        let screenshots: PreparedLane
        let gone: PreparedLane
        let totalPhotoCount: Int

        let faceHash: [PersistentIdentifier: Int]
        let faceSum: Int
        let faceIDs: [PersistentIdentifier: String]
        let faceFacts: [PersistentIdentifier: FaceFacts]
        let facePIDsByPhoto: [String: Set<PersistentIdentifier>]
        let faceRejections: [PersistentIdentifier: Set<String>]
        let settledPersonIDsByPhoto: [String: Set<String>]
        let sortedFacePIDs: [PersistentIdentifier]
        let sortedFaceIDs: [String]

        let placePIDs: [PersistentIdentifier]
        let placeHash: [PersistentIdentifier: Int]
        let placeSum: Int

        let changedPhotoRows: Set<PersistentIdentifier>
        let fromSnapshot: Bool

        nonisolated init(
            tables: ReplicaTables,
            faceRecords: [PersistentIdentifier: FaceRecord]?,
            changedPhotoRows: Set<PersistentIdentifier>,
            fromSnapshot: Bool
        ) {
            let photoCount: Int = tables.recordByRow.count
            var itemHash: [PersistentIdentifier: Int] = [:]
            var layoutHash: [PersistentIdentifier: Int] = [:]
            var stackHash: [PersistentIdentifier: Int] = [:]
            var stackPhotoByPID: [PersistentIdentifier: StackPhoto] = [:]
            var effectiveDateByPID: [PersistentIdentifier: Date] = [:]
            var itemKeys: [PersistentIdentifier: PhotoKeys] = [:]
            var pidByPhotoID: [String: PersistentIdentifier] = [:]
            itemHash.reserveCapacity(photoCount)
            layoutHash.reserveCapacity(photoCount)
            stackHash.reserveCapacity(photoCount)
            stackPhotoByPID.reserveCapacity(photoCount)
            effectiveDateByPID.reserveCapacity(photoCount)
            itemKeys.reserveCapacity(photoCount)
            pidByPhotoID.reserveCapacity(photoCount)

            var itemSum = 0
            var layoutSum = 0
            var stackSum = 0
            var stackLiveSum = 0
            var stackLiveCount = 0

            var liveKeys: [PhotoKeys] = []
            var livePIDs: [PersistentIdentifier] = []
            var goneKeys: [PhotoKeys] = []
            var gonePIDs: [PersistentIdentifier] = []
            liveKeys.reserveCapacity(photoCount)
            livePIDs.reserveCapacity(photoCount)
            var screenshotCount = 0

            for (pid, record) in tables.recordByRow {
                let read = PhotoRead(record: record)
                let hash: Int = read.hash
                let layout: Int = read.layoutHash
                let fields: StackFields = read.stackFields
                let stack: Int = fields.hash
                let keys: PhotoKeys = read.keys
                itemHash[pid] = hash
                layoutHash[pid] = layout
                stackHash[pid] = stack
                stackPhotoByPID[pid] = fields.photo
                effectiveDateByPID[pid] = fields.captureDate
                itemKeys[pid] = keys
                itemSum &+= hash
                layoutSum &+= layout
                stackSum &+= stack
                if read.deletedAt == nil {
                    pidByPhotoID[read.id] = pid
                    stackLiveSum &+= stack
                    stackLiveCount += 1
                    liveKeys.append(keys)
                    livePIDs.append(pid)
                    if keys.isScreenshot { screenshotCount += 1 }
                } else {
                    if pidByPhotoID[read.id] == nil { pidByPhotoID[read.id] = pid }
                    goneKeys.append(keys)
                    gonePIDs.append(pid)
                }
            }

            let liveTimes: [Double] = liveKeys.map { (keys: PhotoKeys) -> Double in LibraryStore.listTime(of: keys) }
            let liveOrder: [Int] = LibraryStore.order(times: liveTimes, keys: liveKeys, newestFirst: false)
            let goneTimes: [Double] = goneKeys.map { (keys: PhotoKeys) -> Double in LibraryStore.listTime(of: keys) }
            let goneOrder: [Int] = LibraryStore.order(times: goneTimes, keys: goneKeys, newestFirst: true)

            var orderedLivePIDs: [PersistentIdentifier] = []
            var orderedLiveIDs: [String] = []
            var orderedLiveTimes: [Double] = []
            orderedLivePIDs.reserveCapacity(liveOrder.count)
            orderedLiveIDs.reserveCapacity(liveOrder.count)
            orderedLiveTimes.reserveCapacity(liveOrder.count)

            var orderedRegularPIDs: [PersistentIdentifier] = []
            var orderedRegularIDs: [String] = []
            var orderedRegularTimes: [Double] = []
            orderedRegularPIDs.reserveCapacity(liveOrder.count - screenshotCount)
            orderedRegularIDs.reserveCapacity(liveOrder.count - screenshotCount)
            orderedRegularTimes.reserveCapacity(liveOrder.count - screenshotCount)

            var orderedScreenPIDs: [PersistentIdentifier] = []
            var orderedScreenIDs: [String] = []
            var orderedScreenTimes: [Double] = []
            orderedScreenPIDs.reserveCapacity(screenshotCount)
            orderedScreenIDs.reserveCapacity(screenshotCount)
            orderedScreenTimes.reserveCapacity(screenshotCount)

            for index in liveOrder {
                let keys: PhotoKeys = liveKeys[index]
                let pid: PersistentIdentifier = livePIDs[index]
                let time: Double = liveTimes[index]
                orderedLivePIDs.append(pid)
                orderedLiveIDs.append(keys.id)
                orderedLiveTimes.append(time)
                if keys.isScreenshot {
                    orderedScreenPIDs.append(pid)
                    orderedScreenIDs.append(keys.id)
                    orderedScreenTimes.append(time)
                } else {
                    orderedRegularPIDs.append(pid)
                    orderedRegularIDs.append(keys.id)
                    orderedRegularTimes.append(time)
                }
            }

            var orderedGonePIDs: [PersistentIdentifier] = []
            var orderedGoneIDs: [String] = []
            var orderedGoneTimes: [Double] = []
            orderedGonePIDs.reserveCapacity(goneOrder.count)
            orderedGoneIDs.reserveCapacity(goneOrder.count)
            orderedGoneTimes.reserveCapacity(goneOrder.count)
            for index in goneOrder {
                orderedGonePIDs.append(gonePIDs[index])
                orderedGoneIDs.append(goneKeys[index].id)
                orderedGoneTimes.append(goneTimes[index])
            }

            // Faces: either from the parallel face read (snapshot path) or from `tables.faceByRow` (full read).
            let faceCount: Int = faceRecords?.count ?? tables.faceByRow.count
            var faceHash: [PersistentIdentifier: Int] = [:]
            var faceIDs: [PersistentIdentifier: String] = [:]
            var faceFacts: [PersistentIdentifier: FaceFacts] = [:]
            var facePIDsByPhoto: [String: Set<PersistentIdentifier>] = [:]
            var faceRejections: [PersistentIdentifier: Set<String>] = [:]
            var settledPersonIDsByPhoto: [String: Set<String>] = [:]
            var keyedFaces: [(id: String, pid: PersistentIdentifier)] = []
            faceHash.reserveCapacity(faceCount)
            faceIDs.reserveCapacity(faceCount)
            faceFacts.reserveCapacity(faceCount)
            keyedFaces.reserveCapacity(faceCount)
            var faceSum = 0

            func recordFace(_ pid: PersistentIdentifier, _ record: FaceRecord) {
                let facts: FaceFacts = record.facts
                let hash: Int = LibraryStore.hash(of: facts)
                let rejected: Set<String> = LibraryStore.personIDSet(record.rejectedPersonIDs)
                if !rejected.isEmpty { faceRejections[pid] = rejected }
                faceIDs[pid] = facts.id
                faceFacts[pid] = facts
                facePIDsByPhoto[facts.mediaID, default: []].insert(pid)
                if let personID = facts.personID {
                    settledPersonIDsByPhoto[facts.mediaID, default: []].insert(personID)
                }
                faceHash[pid] = hash
                faceSum &+= hash
                keyedFaces.append((id: facts.id, pid: pid))
            }
            if let faceRecords {
                for (pid, record) in faceRecords { recordFace(pid, record) }
            } else {
                for (pid, record) in tables.faceByRow { recordFace(pid, record) }
            }
            keyedFaces.sort { (lhs: (id: String, pid: PersistentIdentifier), rhs: (id: String, pid: PersistentIdentifier)) -> Bool in
                if lhs.id != rhs.id { return lhs.id < rhs.id }
                return lhs.pid < rhs.pid
            }
            let sortedFacePIDs: [PersistentIdentifier] = keyedFaces.map(\.pid)
            let sortedFaceIDs: [String] = keyedFaces.map(\.id)

            // Places: sorted by `id` matching `SortDescriptor(\Place.id)`.
            var keyedPlaces: [(id: String, pid: PersistentIdentifier, hash: Int)] = []
            keyedPlaces.reserveCapacity(tables.placeTable.byRow.count)
            var placeHash: [PersistentIdentifier: Int] = [:]
            placeHash.reserveCapacity(tables.placeTable.byRow.count)
            var placeSum = 0
            for (pid, record) in tables.placeTable.byRow {
                let hash: Int = PlaceRead(record: record).hash
                placeHash[pid] = hash
                placeSum &+= hash
                keyedPlaces.append((id: record.id, pid: pid, hash: hash))
            }
            keyedPlaces.sort { (lhs: (id: String, pid: PersistentIdentifier, hash: Int), rhs: (id: String, pid: PersistentIdentifier, hash: Int)) -> Bool in
                if lhs.id != rhs.id { return lhs.id < rhs.id }
                return lhs.pid < rhs.pid
            }

            self.itemHash = itemHash
            self.layoutHash = layoutHash
            self.stackHash = stackHash
            self.stackPhotoByPID = stackPhotoByPID
            self.effectiveDateByPID = effectiveDateByPID
            self.itemKeys = itemKeys
            self.pidByPhotoID = pidByPhotoID
            self.itemSum = itemSum
            self.layoutSum = layoutSum
            self.stackSum = stackSum
            self.stackLiveSum = stackLiveSum
            self.stackLiveCount = stackLiveCount
            self.live = PreparedLane(pids: orderedLivePIDs, ids: orderedLiveIDs, times: orderedLiveTimes)
            self.regular = PreparedLane(pids: orderedRegularPIDs, ids: orderedRegularIDs, times: orderedRegularTimes)
            self.screenshots = PreparedLane(pids: orderedScreenPIDs, ids: orderedScreenIDs, times: orderedScreenTimes)
            self.gone = PreparedLane(pids: orderedGonePIDs, ids: orderedGoneIDs, times: orderedGoneTimes)
            self.totalPhotoCount = photoCount
            self.faceHash = faceHash
            self.faceSum = faceSum
            self.faceIDs = faceIDs
            self.faceFacts = faceFacts
            self.facePIDsByPhoto = facePIDsByPhoto
            self.faceRejections = faceRejections
            self.settledPersonIDsByPhoto = settledPersonIDsByPhoto
            self.sortedFacePIDs = sortedFacePIDs
            self.sortedFaceIDs = sortedFaceIDs
            self.placePIDs = keyedPlaces.map(\.pid)
            self.placeHash = placeHash
            self.placeSum = placeSum
            self.changedPhotoRows = changedPhotoRows
            self.fromSnapshot = fromSnapshot
        }
    }

    /// Installs the launch hydration prepared off the main thread, registering
    /// lightweight placeholder models via `context.model(for:)` instead of
    /// fetching every row synchronously. Falls back to `refreshNow()` if the
    /// background read failed or any placeholder could not be resolved.
    private func applyInitialHydration(_ hydration: InitialHydration?) {
        guard isInitialLoadInProgress, let context else { return }
        guard let hydration else {
            refreshNow()
            return
        }
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        PageProbe.memoryStep("store: before reading")
        #endif

        // Resolve lightweight placeholder models for live and trashed photos.
        var byPID: [PersistentIdentifier: MediaItem] = [:]
        byPID.reserveCapacity(hydration.totalPhotoCount)

        var liveLane = PhotoLane()
        liveLane.reserve(Self.withHeadroom(hydration.live.pids.count))
        var regularLane = PhotoLane()
        regularLane.reserve(Self.withHeadroom(hydration.regular.pids.count))
        var screenshotLane = PhotoLane()
        screenshotLane.reserve(Self.withHeadroom(hydration.screenshots.pids.count))
        var goneLane = PhotoLane()
        goneLane.reserve(Self.withHeadroom(hydration.gone.pids.count))

        for index in hydration.live.pids.indices {
            let pid: PersistentIdentifier = hydration.live.pids[index]
            guard let model = context.model(for: pid) as? MediaItem else {
                refreshNow()
                return
            }
            byPID[pid] = model
            let id: String = hydration.live.ids[index]
            let time: Double = hydration.live.times[index]
            liveLane.append(model, id: id, pid: pid, time: time)
            if hydration.itemKeys[pid]?.isScreenshot == true {
                screenshotLane.append(model, id: id, pid: pid, time: time)
            } else {
                regularLane.append(model, id: id, pid: pid, time: time)
            }
        }
        for index in hydration.gone.pids.indices {
            let pid: PersistentIdentifier = hydration.gone.pids[index]
            guard let model = context.model(for: pid) as? MediaItem else {
                refreshNow()
                return
            }
            byPID[pid] = model
            goneLane.append(model, id: hydration.gone.ids[index], pid: pid, time: hydration.gone.times[index])
        }
        #if DEBUG
        PageProbe.memoryStep("store: photo rows read (\(hydration.totalPhotoCount))")
        #endif

        var resolvedFaces: [FaceObservation] = []
        resolvedFaces.reserveCapacity(hydration.sortedFacePIDs.count)
        var faceMapByPID: [PersistentIdentifier: FaceObservation] = [:]
        faceMapByPID.reserveCapacity(hydration.sortedFacePIDs.count)
        var faceMapByID: [String: FaceObservation] = [:]
        faceMapByID.reserveCapacity(hydration.sortedFacePIDs.count)
        var placeholders: Set<PersistentIdentifier> = []
        placeholders.reserveCapacity(hydration.sortedFacePIDs.count)
        for index in hydration.sortedFacePIDs.indices {
            let pid: PersistentIdentifier = hydration.sortedFacePIDs[index]
            guard let model = context.model(for: pid) as? FaceObservation else {
                refreshNow()
                return
            }
            resolvedFaces.append(model)
            faceMapByPID[pid] = model
            faceMapByID[hydration.sortedFaceIDs[index]] = model
            placeholders.insert(pid)
        }
        #if DEBUG
        PageProbe.memoryStep("store: face rows read (\(resolvedFaces.count))")
        #endif

        var resolvedPlaces: [Place] = []
        resolvedPlaces.reserveCapacity(hydration.placePIDs.count)
        var placeMapByPID: [PersistentIdentifier: Place] = [:]
        placeMapByPID.reserveCapacity(hydration.placePIDs.count)
        for pid in hydration.placePIDs {
            guard let model = context.model(for: pid) as? Place else {
                refreshNow()
                return
            }
            resolvedPlaces.append(model)
            placeMapByPID[pid] = model
        }

        // Install all maps and lists atomically.
        photoEditGeneration &+= 1
        photoEditLog = []
        photoEditLogStart = 0

        itemByPID = byPID
        itemHash = hydration.itemHash
        layoutHash = hydration.layoutHash
        stackHash = hydration.stackHash
        stackPhotoByPID = hydration.stackPhotoByPID
        effectiveDateByPID = hydration.effectiveDateByPID
        itemKeys = hydration.itemKeys
        pidByPhotoID = hydration.pidByPhotoID
        itemSum = hydration.itemSum
        layoutSum = hydration.layoutSum
        stackSum = hydration.stackSum
        stackLiveSum = hydration.stackLiveSum
        stackLiveCount = hydration.stackLiveCount

        faceByPID = faceMapByPID
        faceHash = hydration.faceHash
        faceSum = hydration.faceSum
        faceIDs = hydration.faceIDs
        faceFacts = hydration.faceFacts
        faceByFaceID = faceMapByID
        facePIDsByPhoto = hydration.facePIDsByPhoto
        faceRejections = hydration.faceRejections
        settledPersonIDsByPhoto = hydration.settledPersonIDsByPhoto
        placeholderFaces = placeholders
        faceFactsGeneration &+= 1
        unappliedFaces = []
        unappliedGoneFaces = []
        unappliedFacesUnknown = false

        places = resolvedPlaces
        placeByPID = placeMapByPID
        placeHash = hydration.placeHash
        placeSum = hydration.placeSum

        #if DEBUG
        PageProbe.memoryStep("store: photo and face maps filled")
        #endif

        let lanes = PhotoLanes(live: liveLane, regular: regularLane, screenshots: screenshotLane, gone: goneLane)
        var byID: [String: MediaItem] = [:]
        byID.reserveCapacity(Self.withHeadroom(lanes.live.ids.count))
        for (index, id) in lanes.live.ids.enumerated() where byID[id] == nil {
            byID[id] = lanes.live.models[index]
        }
        show(lanes, byID: byID, touched: nil)
        photoLanesBuilt = true
        faces = resolvedFaces

        #if DEBUG
        PageProbe.memoryStep("store: lists built")
        PageProbe.job("store: hydrate from replica", since: probeStarted)
        #endif

        hydratedFromSnapshot = hydration.fromSnapshot
        isInitialLoadInProgress = false
        refreshCount += 1
        favoriteRevision &+= 1
        bumpRevisionIfNeeded()

        var followUp: SavedChanges? = deferredInitialChanges
        deferredInitialChanges = nil
        if !hydration.changedPhotoRows.isEmpty {
            var changed = SavedChanges()
            changed.updated = Array(hydration.changedPhotoRows)
            changed.isKnown = true
            if var existing = followUp {
                existing.merge(changed)
                followUp = existing
            } else {
                followUp = changed
            }
        }
        if let followUp {
            mergePending(followUp)
            applyPending()
        }
        syncProtectedTranslationGlossary()
    }

    /// Every context in the process posts `didSave`, including contexts of
    /// other containers (each test builds its own). Their identifiers name
    /// rows this store's context cannot read, and reading one is a crash,
    /// so only saves to this store's own container count.
    private func received(_ changes: SavedChanges, from source: LibrarySaveSource?) {
        guard let context, let container else { return }
        // No context to tell which store it saved to: counted as this one.
        let ours: Bool = source.map { (source: LibrarySaveSource) -> Bool in source.container == ObjectIdentifier(container) } ?? true
        #if DEBUG
        if PageProbe.isEnabled, ours {
            let names: String = changes.touchedEntities.sorted().joined(separator: ",")
            let count: Int = changes.inserted.count + changes.updated.count + changes.deleted.count
            PageProbe.event("store: save seen, \(count) listed rows, \(changes.isKnown ? "" : "unknown, ")[\(names)]")
        }
        #endif
        // The sidebar reads groups, memberships, memories, tags and overrides
        // it is not told about by its own revisions, so any save that touched
        // one of them (or could not say what it touched) moves theirs.
        if changes.touchesGroupSources || !changes.isKnown {
            if ours {
                groupSourcesRevision &+= 1
            }
        }
        if changes.touchesWrittenText || !changes.isKnown {
            if ours {
                writtenTextRevision &+= 1
            }
        }
        if !changes.isKnown || changes.touchedEntities.contains(String(describing: Person.self)) {
            if ours {
                personRevision &+= 1
                syncProtectedTranslationGlossary()
            }
        }
        if !changes.isKnown || changes.touchedEntities.contains(String(describing: DailyMoment.self)) {
            if ours {
                dailyMomentRevision &+= 1
            }
        }
        if !changes.isKnown || !changes.touchedEntities.isDisjoint(with: chapterSourceEntityNames) {
            if ours {
                chapterSourcesRevision &+= 1
            }
        }
        if !changes.isKnown || !changes.touchedEntities.isDisjoint(with: libraryRowEntityNames) {
            if ours {
                libraryRowsRevision &+= 1
            }
        }
        if !changes.isKnown || changes.touchedEntities.contains(String(describing: PlaceOverride.self)) {
            if ours {
                placeOverrideRowsRevision &+= 1
            }
        }
        if !changes.touchedSearchSources.isEmpty || !changes.isKnown {
            if ours {
                if !changes.isKnown { unknownSaveRevision &+= 1 }
                for name in changes.touchedSearchSources { searchSourceRevisions[name, default: 0] &+= 1 }
                if changes.isKnown { logSearchSources(changes) }
            }
        }
        // Autosave fires often with nothing this store lists. (The photo
        // replica follows saves itself, as they are made.)
        if changes.isKnown && changes.isEmpty { return }
        guard let source else {
            // No context to check: fetch again from this store's own context.
            scheduleRefresh()
            return
        }
        guard ours else { return }
        saved(changes, fromOwnContext: source.context == ObjectIdentifier(context))
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        pendingTask?.cancel()
        sliceTask?.cancel()
    }

    /// Saves from any context (import, face scan, place names, bursts, edits)
    /// used to arrive here. Kept for callers that only know "something
    /// saved": that means a full fetch, coalesced as before.
    func scheduleRefresh() {
        mergePending(SavedChanges())
        scheduleSettledApply(own: false)
    }

    /// Fetches everything again and refills every map, hash and sum from
    /// scratch. Called at start and when a save could not say what changed.
    func refreshNow() {
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("store: full fetch", since: probeStarted) }
        #endif
        pendingTask?.cancel()
        pendingTask = nil
        pendingImmediately = false
        pendingChanges = nil
        firstPendingSave = nil
        // A full fetch covers everything the slices would have applied.
        sliceTask?.cancel()
        sliceTask = nil
        sliceTouched = nil
        isInitialLoadInProgress = false
        hydratedFromSnapshot = false
        deferredInitialChanges = nil
        photoReplica.onInitialHydration = nil
        photoReplica.preparesInitialHydration = false
        guard let context else { return }
        // Every photo is read again, so caches of photo fields start over.
        photoEditGeneration &+= 1
        photoEditLog = []
        photoEditLogStart = 0

        // A typed descriptor and a typed result per fetch: the CI compilers
        // time out on a long one-line `fetch(FetchDescriptor(…))`.
        let liveDescriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { $0.deletedAt == nil }
        )
        #if DEBUG
        // The launch's memory by part ("open a large library").
        PageProbe.memoryStep("store: before reading")
        #endif
        let live: [MediaItem] = (try? context.fetch(liveDescriptor)) ?? []
        let deletedDescriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { $0.deletedAt != nil }
        )
        let deleted: [MediaItem] = (try? context.fetch(deletedDescriptor)) ?? []
        #if DEBUG
        PageProbe.memoryStep("store: photo rows read (\(live.count + deleted.count))")
        #endif
        let facesDescriptor = FetchDescriptor<FaceObservation>()
        let allFaces: [FaceObservation] = (try? context.fetch(facesDescriptor)) ?? []
        #if DEBUG
        PageProbe.memoryStep("store: face rows read (\(allFaces.count))")
        #endif

        itemByPID = [:]
        itemHash = [:]
        layoutHash = [:]
        stackHash = [:]
        stackPhotoByPID = [:]
        effectiveDateByPID = [:]
        itemKeys = [:]
        pidByPhotoID = [:]
        itemSum = 0
        layoutSum = 0
        stackSum = 0
        stackLiveSum = 0
        stackLiveCount = 0
        // Trashed photos first, so a live photo that shares a string id with
        // one wins `pidByPhotoID`.
        for item in deleted + live {
            let id = item.persistentModelID
            // Every field once: each read of a model property has a cost of
            // its own, and the hashes below share most fields.
            let read = PhotoRead(item)
            let hash: Int = read.hash
            let layout: Int = read.layoutHash
            let fields: StackFields = read.stackFields
            let stack: Int = fields.hash
            itemByPID[id] = item
            itemHash[id] = hash
            layoutHash[id] = layout
            stackHash[id] = stack
            stackPhotoByPID[id] = fields.photo
            effectiveDateByPID[id] = fields.captureDate
            itemKeys[id] = read.keys
            pidByPhotoID[read.id] = id
            itemSum &+= hash
            layoutSum &+= layout
            stackSum &+= stack
            if read.deletedAt == nil {
                stackLiveSum &+= stack
                stackLiveCount += 1
            }
        }

        faceByPID = [:]
        faceHash = [:]
        faceIDs = [:]
        faceFacts = [:]
        faceByFaceID = [:]
        facePIDsByPhoto = [:]
        faceRejections = [:]
        settledPersonIDsByPhoto = [:]
        placeholderFaces = []
        preloadedFaceRecords = [:]
        faceSum = 0
        faceFactsGeneration &+= 1
        // Every face is read below: nothing waits to be applied any more.
        unappliedFaces = []
        unappliedGoneFaces = []
        unappliedFacesUnknown = false
        for face in allFaces {
            let id = face.persistentModelID
            let facts = Self.facts(of: face)
            let hash = Self.hash(of: facts)
            let rejected: Set<String> = face.rejectedPersonIDSet
            if !rejected.isEmpty { faceRejections[id] = rejected }
            faceByPID[id] = face
            faceIDs[id] = facts.id
            faceFacts[id] = facts
            faceByFaceID[facts.id] = face
            facePIDsByPhoto[facts.mediaID, default: []].insert(id)
            if let personID = facts.personID {
                settledPersonIDsByPhoto[facts.mediaID, default: []].insert(personID)
            }
            faceHash[id] = hash
            faceSum &+= hash
        }

        #if DEBUG
        PageProbe.memoryStep("store: photo and face maps filled")
        #endif
        rebuildPhotos()
        rebuildFaces()
        refetchPlaces()
        #if DEBUG
        PageProbe.memoryStep("store: lists built")
        #endif
        refreshCount += 1
        fullFetchCount += 1
        // A full fetch reads every favorite too, so pages that filter by
        // favorites are told to look again, whatever `revision` did.
        favoriteRevision &+= 1
        bumpRevisionIfNeeded()
        syncProtectedTranslationGlossary()
    }

    // MARK: - Reading a save

    /// The identifiers one `didSave` notification lists. Keys are
    /// `ModelContext.NotificationKey` values; their names say whether the
    /// identifiers were inserted, updated or deleted.
    nonisolated static func changes(in userInfo: [AnyHashable: Any]?) -> SavedChanges {
        var changes = SavedChanges()
        var invalidatedAll = false
        for (key, value) in userInfo ?? [:] {
            let name = String(describing: key).lowercased()
            if name.contains("invalidat") { invalidatedAll = true; continue }
            guard name.contains("insert") || name.contains("delete") || name.contains("update") else { continue }
            let ids: [PersistentIdentifier]
            if let array = value as? [PersistentIdentifier] { ids = array }
            else if let set = value as? Set<PersistentIdentifier> { ids = Array(set) }
            else { continue }
            for id in ids { changes.touchedEntities.insert(id.entityName) }
            // Before the filter: a membership, memory, tag, override or group
            // is not listed by the store, yet the sidebar counts it.
            if ids.contains(where: { groupSourceEntityNames.contains($0.entityName) }) {
                changes.touchesGroupSources = true
            }
            if ids.contains(where: { writtenTextEntityNames.contains($0.entityName) }) {
                changes.touchesWrittenText = true
            }
            for id in ids where searchSourceEntityNames.contains(id.entityName) {
                changes.touchedSearchSources.insert(id.entityName)
                if name.contains("delete") { changes.searchSourceDeleted.append(id) }
                else { changes.searchSourceSaved.append(id) }
            }
            let tracked = ids.filter { trackedEntityNames.contains($0.entityName) }
            if name.contains("insert") { changes.inserted += tracked; changes.isKnown = true }
            else if name.contains("delete") { changes.deleted += tracked; changes.isKnown = true }
            else { changes.updated += tracked; changes.isKnown = true }
        }
        // "Every identifier changed" cannot be applied as a list of changes.
        if invalidatedAll { changes.isKnown = false }
        return changes
    }

    private func saved(_ changes: SavedChanges, fromOwnContext own: Bool) {
        // A save of something the store does not list changes nothing here.
        // (Autosave fires often with nothing changed.)
        if changes.isKnown && changes.isEmpty { return }
        if isInitialLoadInProgress {
            if var deferred = deferredInitialChanges {
                deferred.merge(changes)
                deferredInitialChanges = deferred
            } else {
                deferredInitialChanges = changes
            }
            return
        }
        mergePending(changes)
        scheduleSettledApply(own: own)
    }

    private func mergePending(_ changes: SavedChanges) {
        noteUnappliedFaces(changes)
        invalidatePreloadedFaces(for: changes)
        if var pending = pendingChanges {
            pending.merge(changes)
            pendingChanges = pending
        } else {
            pendingChanges = changes
        }
    }

    /// Drops any preloaded face records touched by a save that arrived while
    /// a sliced apply was running, so stale values are never applied.
    private func invalidatePreloadedFaces(for changes: SavedChanges) {
        guard !preloadedFaceRecords.isEmpty else { return }
        guard changes.isKnown else {
            preloadedFaceRecords = [:]
            return
        }
        let faceEntity: String = String(describing: FaceObservation.self)
        for id in changes.inserted where id.entityName == faceEntity { preloadedFaceRecords[id] = nil }
        for id in changes.updated where id.entityName == faceEntity { preloadedFaceRecords[id] = nil }
        for id in changes.deleted where id.entityName == faceEntity { preloadedFaceRecords[id] = nil }
    }

    /// A person's edit (`own`) is applied on the next main-actor turn, so a
    /// run of saves in one turn still becomes one batch. Another context's
    /// saves wait for the quiet time, but never longer than `maximumDelay`.
    private func scheduleSettledApply(own: Bool) {
        // An immediate apply already waiting does this work sooner, so a
        // background save arriving right after an edit joins it.
        if !own && pendingImmediately && pendingTask != nil { return }
        let now = Date()
        if firstPendingSave == nil { firstPendingSave = now }
        let deadline = (firstPendingSave ?? now).addingTimeInterval(Self.maximumDelay)
        pendingTask?.cancel()
        pendingImmediately = own
        pendingTask = Task { [weak self] in
            if own {
                await Task.yield()
            } else {
                let wait = min(Self.settleSeconds, max(0, deadline.timeIntervalSince(now)))
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            }
            guard !Task.isCancelled else { return }
            self?.applyPending()
        }
    }

    private func applyPending() {
        pendingTask?.cancel()
        pendingTask = nil
        pendingImmediately = false
        firstPendingSave = nil
        #if DEBUG
        if holdsApplies { return }
        #endif
        // A running slice task applies its own batch. Saves that arrived
        // meanwhile stay pending and are applied right after the last slice.
        if sliceTask != nil || isInitialLoadInProgress { return }
        guard let changes = pendingChanges else { return }
        pendingChanges = nil
        guard changes.isKnown else {
            // The notification could not say what changed: fetch everything.
            refreshNow()
            return
        }
        if changes.identifierCount > Self.maximumBatchSize {
            applyInSlices(changes)
            return
        }
        apply(changes)
    }

    /// A known batch too big for one apply becomes slices: the first holds
    /// every deletion, the rest the inserted and updated rows, as many as fit
    /// in `sliceSizer`'s budget judged by how long the slice before took. The
    /// main thread is free between slices, so a first import or a big face
    /// save draws frames instead of freezing; the lists and `revision` are
    /// rebuilt once, after the last slice.
    private func applyInSlices(_ changes: SavedChanges) {
        var removed = Set<PersistentIdentifier>()
        removed.reserveCapacity(changes.deleted.count)
        var deleted: [PersistentIdentifier] = []
        deleted.reserveCapacity(changes.deleted.count)
        for id in changes.deleted where removed.insert(id).inserted {
            deleted.append(id)
        }
        // A row deleted in this same batch is never read, so it is left out
        // of the slices that carry inserted and updated rows. Photos go first:
        // a favorite or an override in a later slice then finds its photo
        // among the rows the store knows, by persistent id.
        let inserted: [PersistentIdentifier] = Self.photosFirst(changes.inserted.filter { !removed.contains($0) })
        let updated: [PersistentIdentifier] = Self.photosFirst(changes.updated.filter { !removed.contains($0) })
        guard !deleted.isEmpty || !inserted.isEmpty || !updated.isEmpty else { return }
        #if DEBUG
        PageProbe.event("store: slices begin, \(deleted.count + inserted.count + updated.count) rows")
        #endif

        sliceTask = Task { [weak self] in
            guard let self else { return }
            defer { self.preloadedFaceRecords = [:] }
            // When a large sliced batch carries many new or placeholder faces
            // (for example, face scanning or clustering after import while
            // `PhotoReplica` is running a full read), read their lightweight
            // scalar fields off the main thread once so `refreshedFaceModels`
            // never stalls the main thread faulting tens of thousands of
            // `FaceObservation` rows (and their crop/embedding blobs).
            if Self.takesNewRowsFromRecords, let context = self.context, let container = self.container, !context.hasChanges {
                let faceEntity: String = String(describing: FaceObservation.self)
                let replica: PhotoReplica? = self.photoReplica.isReady ? self.photoReplica : nil
                var faceRowsToPreload: [PersistentIdentifier] = []
                var seenFaces = Set<PersistentIdentifier>()
                for id in inserted + updated where id.entityName == faceEntity && seenFaces.insert(id).inserted {
                    if self.faceIDs[id] != nil {
                        if self.placeholderFaces.contains(id) {
                            faceRowsToPreload.append(id)
                        }
                    } else if Self.isUnregisteredFace(id, in: context), replica?.currentFaceRecord(at: id) == nil {
                        faceRowsToPreload.append(id)
                    }
                }
                if faceRowsToPreload.count >= Self.facePreloadThreshold {
                    let preloaded: [PersistentIdentifier: FaceRecord] = await Task.detached(priority: .utility) { () -> [PersistentIdentifier: FaceRecord] in
                        Self.preloadFaceRecords(faceRowsToPreload, container: container)
                    }.value
                    if Task.isCancelled { return }
                    self.preloadedFaceRecords = preloaded
                    if let pending = self.pendingChanges {
                        self.invalidatePreloadedFaces(for: pending)
                    }
                }
            }
            var insertedAt = 0
            var updatedAt = 0
            var size: Int = Self.sliceSizer.first
            // The pass may already be spent by other jobs: the first slice
            // waits for budget like every later one.
            var left: Double = await MainThreadTurns.waitForBudget()
            if !deleted.isEmpty {
                // A full fetch since has applied these already.
                if Task.isCancelled { return }
                var slice = SavedChanges()
                slice.deleted = deleted
                slice.isKnown = true
                let isLast: Bool = inserted.isEmpty && updated.isEmpty
                self.apply(slice, finish: isLast)
                if !isLast { left = await Self.nextPass() }
            }
            while insertedAt < inserted.count || updatedAt < updated.count {
                if Task.isCancelled {
                    #if DEBUG
                    PageProbe.event("store: slices cancelled")
                    #endif
                    return
                }
                var slice = SavedChanges()
                slice.isKnown = true
                // Sized for the slice budget, and cut down to what the main
                // thread's other jobs left of this pass.
                let rows: Int = Self.sliceSizer.rows(size, left: left)
                let fromInserted: Int = min(rows, inserted.count - insertedAt)
                if fromInserted > 0 {
                    slice.inserted = Array(inserted[insertedAt..<(insertedAt + fromInserted)])
                    insertedAt += fromInserted
                }
                let fromUpdated: Int = min(rows - fromInserted, updated.count - updatedAt)
                if fromUpdated > 0 {
                    slice.updated = Array(updated[updatedAt..<(updatedAt + fromUpdated)])
                    updatedAt += fromUpdated
                }
                let isLastSlice: Bool = insertedAt == inserted.count && updatedAt == updated.count
                let current: SavedChanges = self.sliceAfterRemovals(slice)
                let started: CFTimeInterval = CACurrentMediaTime()
                self.apply(current, finish: isLastSlice)
                guard !isLastSlice else { break }
                // A slice cut down to the pass's remainder can only shrink the
                // size (rows got costlier), never grow it.
                size = Self.sliceSizer.next(after: fromInserted + fromUpdated, took: CACurrentMediaTime() - started, plannedSize: size)
                // Let the run loop draw a frame between slices.
                left = await Self.nextPass()
            }
            guard !Task.isCancelled else {
                #if DEBUG
                PageProbe.event("store: slices cancelled")
                #endif
                return
            }
            #if DEBUG
            PageProbe.event("store: slices end")
            #endif
            self.sliceTask = nil
            if self.pendingChanges != nil { self.applyPending() }
        }
    }

    /// Waits for a later pass of the run loop, so a frame is drawn between
    /// two slices, then for budget the main thread's other jobs left in it
    /// (`MainThreadTurns`). Returns the seconds left. In unit tests, where
    /// the budget is not started, a 1 ms sleep and a yield.
    private static func nextPass() async -> Double {
        try? await Task.sleep(for: .milliseconds(1))
        return await MainThreadTurns.waitForBudget()
    }

    /// `ids` with the photos ahead of every other row, each group in its
    /// original order.
    private static func photosFirst(_ ids: [PersistentIdentifier]) -> [PersistentIdentifier] {
        let photoEntity: String = String(describing: MediaItem.self)
        var photos: [PersistentIdentifier] = []
        var others: [PersistentIdentifier] = []
        for id in ids {
            if id.entityName == photoEntity { photos.append(id) } else { others.append(id) }
        }
        return photos + others
    }

    /// The slice without any id another save deleted meanwhile: a row that is
    /// gone from the store must never be read.
    private func sliceAfterRemovals(_ slice: SavedChanges) -> SavedChanges {
        guard let deleted = pendingChanges?.deleted, !deleted.isEmpty else { return slice }
        let gone = Set(deleted)
        var result = slice
        result.inserted = slice.inserted.filter { !gone.contains($0) }
        result.updated = slice.updated.filter { !gone.contains($0) }
        result.isKnown = true
        return result
    }

    // MARK: - Applying a batch

    /// Which public list or signature a batch touched.
    private struct Touched {
        var photoLists = false
        /// String ids of the photos whose hash changed.
        var changedPhotoIDs: Set<String> = []
        /// A photo was added, removed, trashed, restored or turned into a
        /// screenshot or back: the change cannot be applied photo by photo.
        var photoMembershipChanged = false
        /// String ids no row has any more: removed photos, and the old id of
        /// a photo whose id changed.
        var retiredPhotoIDs: Set<String> = []
        /// The photos that move in the lists, with where they were listed
        /// before the batch (its first slice's view), so the lists can be
        /// patched instead of sorted again.
        var listedBefore: [PersistentIdentifier: ListedBefore] = [:]
        var faces = false
        var places = false
        /// Every place has to be hashed again: a deleted override cannot say
        /// which place it was on.
        var allPlaces = false
        /// A place was inserted or deleted, so the list itself has to be
        /// fetched again. A place that was only renamed keeps the list.
        var placeListChanged = false
        /// The places that changed themselves (inserted or updated).
        var changedPlacePIDs: Set<PersistentIdentifier> = []
        /// The places named by a changed place-wide override, by string id.
        var changedPlaceIDs: Set<String> = []
        /// A `Favorite` row was among the batch's rows. Carried across the
        /// slices of one batch: only the last slice reaches the revision rule,
        /// and a big batch's favorite row may sit in an earlier slice.
        var hadFavoriteRow = false
        /// A row of any other listed entity (faces, places, overrides) was
        /// among them. Also carried across slices, for the same reason.
        var hadOtherEntityRow = false

        /// Everything one slice touched added to everything the slices
        /// before it did. Flags are OR'd, sets are unioned.
        mutating func merge(_ other: Touched) {
            photoLists = photoLists || other.photoLists
            changedPhotoIDs.formUnion(other.changedPhotoIDs)
            photoMembershipChanged = photoMembershipChanged || other.photoMembershipChanged
            retiredPhotoIDs.formUnion(other.retiredPhotoIDs)
            for (pid, before) in other.listedBefore where listedBefore[pid] == nil {
                listedBefore[pid] = before
            }
            faces = faces || other.faces
            places = places || other.places
            allPlaces = allPlaces || other.allPlaces
            placeListChanged = placeListChanged || other.placeListChanged
            changedPlacePIDs.formUnion(other.changedPlacePIDs)
            changedPlaceIDs.formUnion(other.changedPlaceIDs)
            hadFavoriteRow = hadFavoriteRow || other.hadFavoriteRow
            hadOtherEntityRow = hadOtherEntityRow || other.hadOtherEntityRow
        }
    }

    /// Applies one batch's changes. With `finish` false (one slice of a big
    /// batch) what it touched is kept in `sliceTouched` and the public lists,
    /// `refreshCount` and `revision` wait for the last slice.
    private func apply(_ changes: SavedChanges, finish: Bool = true) {
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job(finish ? "store: apply" : "store: apply slice", since: probeStarted) }
        #endif
        guard let context else { return }
        // The records of this batch's new photos are for this batch only.
        defer {
            batchRecords = [:]
            batchFaceRecords = [:]
        }
        // What earlier slices of this batch touched joins this slice's; the
        // last slice rebuilds the lists and bumps `revision` once for all.
        // Taken over rather than merged into an empty one, so a batch of
        // many slices does not copy everything before it on every slice.
        var touched: Touched = sliceTouched ?? Touched()
        sliceTouched = nil

        // A favorite alone changes what the Favorites filter and the sidebar
        // smart groups show, not how a page groups its photos; the batch's
        // own contents decide whether `revision` has to move at all. The flags
        // are set on `touched`, which already carries the earlier slices', so
        // the last slice judges the whole batch.
        let mediaEntityName = String(describing: MediaItem.self)
        let favoriteEntityName = String(describing: Favorite.self)
        for id in changes.inserted + changes.updated + changes.deleted {
            if id.entityName == favoriteEntityName {
                touched.hadFavoriteRow = true
            } else if id.entityName != mediaEntityName {
                touched.hadOtherEntityRow = true
            }
        }

        // Removals first: a model that is gone from the store must never be
        // read (SwiftData traps on the invalidated instance), and a save
        // lists a removed row as deleted, not as updated.
        var removed = Set<PersistentIdentifier>()
        removed.reserveCapacity(changes.deleted.count)
        for id in changes.deleted where removed.insert(id).inserted {
            switch id.entityName {
            case String(describing: MediaItem.self):
                removePhoto(id, touched: &touched)
            case String(describing: FaceObservation.self):
                removeFace(id, touched: &touched)
            case String(describing: Place.self):
                // A removed place leaves the list; the refetch below drops its
                // hash and sum.
                touched.places = true
                touched.placeListChanged = true
            case String(describing: PlaceOverride.self):
                // A removed override may have been a place-wide rename, and it
                // no longer says which place that was: hash every place.
                touched.places = true
                touched.allPlaces = true
            default:
                break
            }
        }

        // Only ids whose row still exists may be refreshed. A deleted id is
        // never handed to `model(for:)` and never read, so a photo that another
        // context removed in this same batch cannot come back.
        var updatedIDs: [PersistentIdentifier] = []
        updatedIDs.reserveCapacity(changes.inserted.count + changes.updated.count)
        for id in changes.inserted + changes.updated where !removed.contains(id) {
            updatedIDs.append(id)
        }

        // A place this batch inserted gains the list a row, so the list itself
        // has to be fetched again. Inserted and updated ids share the loop
        // below, so the inserted place ids are collected first.
        let placeEntityName = String(describing: Place.self)
        var insertedPlaces = Set<PersistentIdentifier>()
        insertedPlaces.reserveCapacity(changes.inserted.count)
        for id in changes.inserted where id.entityName == placeEntityName {
            insertedPlaces.insert(id)
        }

        // `model(for:)` hands back a model this context already holds, with the
        // values it read before another context saved. A small fetch by
        // identifier both refreshes those values and leaves the same object
        // in place, so the lists can keep their elements.
        var photos = refreshedPhotoModels(for: updatedIDs, in: context)
        let favorites = favoriteModels(for: updatedIDs, in: context)
        let overrides = placeOverrideModels(for: updatedIDs, in: context)
        // Favorites and overrides name their photo by string id. Most of
        // those photos are in this batch (setFavorite and a rename touch the
        // photo too); the others (a slice of a big batch can split a favorite
        // from its photo) are fetched together here, by the persistent ids the
        // store knows, instead of one query by string id each.
        let namedPhotos: [PersistentIdentifier] = photoPIDs(namedBy: favorites, overrides: overrides, besides: photos, removed: removed)
        if !namedPhotos.isEmpty {
            for (id, model) in refreshedPhotoModels(for: namedPhotos, in: context) { photos[id] = model }
        }
        var photosByID: [String: MediaItem] = [:]
        photosByID.reserveCapacity(photos.count)
        for (id, model) in photos {
            // The recorded id, so no field is read again for it (and a
            // placeholder taken with its record is not read at all).
            photosByID[itemKeys[id]?.id ?? batchRecords[id]?.id ?? model.id] = model
        }
        let faces = refreshedFaceModels(for: updatedIDs, in: context)

        var seen = Set<PersistentIdentifier>()
        seen.reserveCapacity(updatedIDs.count)
        for id in updatedIDs {
            guard !removed.contains(id), seen.insert(id).inserted else { continue }
            switch id.entityName {
            case String(describing: MediaItem.self):
                guard let model = photos[id] else { removePhoto(id, touched: &touched); continue }
                upsertPhoto(id, model: model, touched: &touched)
            case String(describing: FaceObservation.self):
                guard let model = faces[id] else { removeFace(id, touched: &touched); continue }
                upsertFace(id, model: model, touched: &touched)
            case String(describing: Favorite.self):
                applyFavoriteChange(
                    id,
                    favorite: favorites[id],
                    photos: photos,
                    photosByID: photosByID,
                    removed: removed,
                    context: context,
                    touched: &touched
                )
            case String(describing: PlaceOverride.self):
                applyPlaceOverrideChange(
                    id,
                    override: overrides[id],
                    photos: photos,
                    photosByID: photosByID,
                    removed: removed,
                    context: context,
                    touched: &touched
                )
            case String(describing: Place.self):
                touched.places = true
                touched.changedPlacePIDs.insert(id)
                if insertedPlaces.contains(id) { touched.placeListChanged = true }
            default:
                break
            }
        }

        // A slice keeps what it touched for the last slice, which rebuilds
        // the lists and bumps `revision` once, for every slice together.
        guard finish else {
            sliceTouched = touched
            return
        }
        // Every save noted so far is in this batch or applied before it,
        // except the saves already waiting again (`applyPending` empties
        // `pendingChanges` before a batch starts): only their faces stay.
        if let waiting = pendingChanges {
            if waiting.isKnown {
                unappliedFaces = []
                unappliedGoneFaces = []
                noteUnappliedFaces(waiting)
            }
        } else {
            unappliedFaces = []
            unappliedGoneFaces = []
        }

        // The place list is a few thousand rows and must stay right, so any
        // place change refetches it; only the places a batch can have changed
        // are hashed again.
        if touched.places { refetchPlaces(rehash: touched) }
        if touched.photoLists, !patchPhotos(touched.listedBefore) { rebuildPhotos() }
        if touched.faces { rebuildFaces() }
        refreshCount += 1
        let describable: Bool = !touched.photoMembershipChanged
            && touched.changedPhotoIDs.count <= Self.photoChangeLogMaximumIDs
        pendingPhotoChange = describable ? touched.changedPhotoIDs : nil
        // A big import names more photos than the log keeps: not joined.
        if touched.changedPhotoIDs.count + touched.retiredPhotoIDs.count <= 2 * Self.photoChangeLogMaximumIDs {
            let fieldChange: Set<String> = touched.changedPhotoIDs.union(touched.retiredPhotoIDs)
            pendingPhotoFieldChange = fieldChange.count <= Self.photoChangeLogMaximumIDs ? fieldChange : nil
        } else {
            pendingPhotoFieldChange = nil
        }
        appliedRevisionRule(
            hadFavoriteRow: touched.hadFavoriteRow,
            hadOnlyPhotosAndFavorites: !touched.hadOtherEntityRow
        )
        pendingPhotoChange = nil
        pendingPhotoFieldChange = nil
    }

    /// What one applied batch does to `revision` and `favoriteRevision`.
    ///
    /// A favorite is not something a page groups its photos by; only the
    /// Favorites filter and the sidebar smart groups read it. So a batch of
    /// favorites and their photos, whose layout did not move, must not make
    /// every page rebuild its groups. It still records the new measures, so
    /// the next batch compares against them.
    ///
    /// Only a batch that carries a `Favorite` row may take that path; every
    /// other save keeps the old rule, even one that moved only `updatedAt`.
    private func appliedRevisionRule(hadFavoriteRow: Bool, hadOnlyPhotosAndFavorites: Bool) {
        if hadFavoriteRow { favoriteRevision &+= 1 }
        guard hadFavoriteRow, hadOnlyPhotosAndFavorites, let previous = applied else {
            bumpRevisionIfNeeded()
            return
        }
        let next = measures
        let sameCounts = next.itemCount == previous.itemCount
            && next.faceCount == previous.faceCount
            && next.placeCount == previous.placeCount
        let sameFacesAndPlaces = next.faceSum == previous.faceSum
            && next.placeSum == previous.placeSum
        let sameLayout = layoutSum == appliedLayoutSum
        guard sameCounts, sameFacesAndPlaces, sameLayout else {
            bumpRevisionIfNeeded()
            return
        }
        // Only `updatedAt` (the full item sum) moved: nothing pages group or
        // filter their photos by changed, so `revision` stays. The batch's
        // new measures are recorded, so the next batch compares against them.
        applied = next
        appliedLayoutSum = layoutSum
    }

    private func upsertPhoto(_ id: PersistentIdentifier, model: MediaItem, touched: inout Touched) {
        let oldHash: Int? = itemHash[id]
        if let oldHash { itemSum &-= oldHash }
        let oldLayout: Int? = layoutHash[id]
        if let oldLayout { layoutSum &-= oldLayout }
        // `itemKeys` still holds the keys before this save, so it says whether
        // the photo was live before; the model itself may already be trashed.
        let wasLive: Bool = itemKeys[id]?.deletedAt == nil
        if let old = stackHash[id] {
            stackSum &-= old
            if wasLive {
                stackLiveSum &-= old
                stackLiveCount -= 1
            }
        }
        // Every field once: the hashes, the stack fields and the sort keys
        // share most of them. A new row the replica had read comes from its
        // record: its model is a placeholder nothing has read.
        let read: PhotoRead = photoRead(id, model: model)
        let hash: Int = read.hash
        let layout: Int = read.layoutHash
        let fields: StackFields = read.stackFields
        let stack: Int = fields.hash
        itemHash[id] = hash
        layoutHash[id] = layout
        stackHash[id] = stack
        stackPhotoByPID[id] = fields.photo
        effectiveDateByPID[id] = fields.captureDate
        #if DEBUG
        // How many existing photos a batch really moved in a page's layout:
        // the size a page would have to patch instead of rebuilding.
        if let oldLayout, oldLayout != layout { PageProbe.tally("photos with moved layout") }
        #endif
        itemSum &+= hash
        layoutSum &+= layout
        stackSum &+= stack
        if read.deletedAt == nil {
            stackLiveSum &+= stack
            stackLiveCount += 1
        }
        if oldHash != hash {
            touched.changedPhotoIDs.insert(read.id)
            notePhotoEdited(read.id)
        }

        let existed = itemByPID[id] != nil
        if let oldKeys = itemKeys[id], existed {
            let liveMoved: Bool = (oldKeys.deletedAt == nil) != (read.deletedAt == nil)
            if liveMoved || oldKeys.isScreenshot != read.isScreenshot || oldKeys.id != read.id {
                touched.photoMembershipChanged = true
            }
            if oldKeys.id != read.id { touched.retiredPhotoIDs.insert(oldKeys.id) }
        } else {
            touched.photoMembershipChanged = true
        }
        itemByPID[id] = model
        let keys: PhotoKeys = read.keys
        if let oldID = itemKeys[id]?.id, oldID != keys.id, pidByPhotoID[oldID] == id { pidByPhotoID[oldID] = nil }
        pidByPhotoID[keys.id] = id
        // Past the limit the lists are sorted in full anyway: one more
        // entry says so, and no more are kept.
        if itemKeys[id] != keys || !existed, touched.listedBefore.count <= Self.photoListPatchLimit, touched.listedBefore[id] == nil {
            touched.listedBefore[id] = ListedBefore(keys: existed ? itemKeys[id] : nil)
        }
        if itemKeys[id] != keys {
            itemKeys[id] = keys
            // New photo, restored or trashed, screenshot flag or date moved.
            touched.photoLists = true
        }
        if !existed { touched.photoLists = true }
    }

    /// The photo's fields from this batch's record of it, else from its model.
    private func photoRead(_ id: PersistentIdentifier, model: MediaItem) -> PhotoRead {
        guard let record = batchRecords[id] else { return PhotoRead(model) }
        let read = PhotoRead(record: record)
        #if DEBUG
        if Self.checksRecordReads {
            let fromModel = PhotoRead(model)
            if fromModel != read {
                recordReadMismatches += 1
                return fromModel
            }
        }
        #endif
        return read
    }

    private func removePhoto(_ id: PersistentIdentifier, touched: inout Touched) {
        // The recorded id: a removed model must not be read.
        if let photoID = itemKeys[id]?.id {
            notePhotoEdited(photoID)
            removedSinceRebuild.insert(photoID)
            liveItemsGeneration &+= 1
            touched.retiredPhotoIDs.insert(photoID)
            if pidByPhotoID[photoID] == id { pidByPhotoID[photoID] = nil }
        }
        if let old = itemHash.removeValue(forKey: id) { itemSum &-= old }
        if let old = layoutHash.removeValue(forKey: id) { layoutSum &-= old }
        let wasLive: Bool = itemKeys[id]?.deletedAt == nil
        if let old = stackHash.removeValue(forKey: id) {
            stackSum &-= old
            if wasLive {
                stackLiveSum &-= old
                stackLiveCount -= 1
            }
        }
        if itemByPID[id] != nil, touched.listedBefore.count <= Self.photoListPatchLimit, touched.listedBefore[id] == nil {
            touched.listedBefore[id] = ListedBefore(keys: itemKeys[id])
        }
        itemKeys[id] = nil
        stackPhotoByPID[id] = nil
        effectiveDateByPID[id] = nil
        if itemByPID.removeValue(forKey: id) != nil {
            touched.photoLists = true
            touched.photoMembershipChanged = true
        }
    }

    private func upsertFace(_ id: PersistentIdentifier, model: FaceObservation, touched: inout Touched) {
        if let old = faceHash[id] { faceSum &-= old }
        // A new face the replica had read comes from its record: its model
        // is a placeholder nothing has read.
        let (facts, rejected): (FaceFacts, Set<String>) = faceRead(id, model: model)
        let hash = Self.hash(of: facts)
        faceHash[id] = hash
        faceSum &+= hash
        let existed = faceByPID[id] != nil
        faceByPID[id] = model
        faceRejections[id] = rejected.isEmpty ? nil : rejected
        if let oldID = faceIDs[id], oldID != facts.id, faceByFaceID[oldID] === model { faceByFaceID[oldID] = nil }
        faceIDs[id] = facts.id
        faceByFaceID[facts.id] = model
        // A save that touched the face without changing what the people
        // surfaces read keeps the index.
        let oldFacts: FaceFacts? = faceFacts[id]
        let oldPhotoID: String? = oldFacts?.mediaID
        if oldPhotoID != facts.mediaID {
            // A face's photo is set when it is made and never changes; the
            // lookup stays right even if one did, though an open info column
            // would only show it with the next change to the faces list.
            if let oldPhotoID { forgetFace(id, inPhoto: oldPhotoID) }
            facePIDsByPhoto[facts.mediaID, default: []].insert(id)
        }
        if oldFacts != facts {
            faceFacts[id] = facts
            faceFactsGeneration &+= 1
            if let oldPhotoID, oldPhotoID != facts.mediaID {
                refreshSettledPersonIDs(forPhoto: oldPhotoID)
            }
            if oldPhotoID != facts.mediaID || oldFacts?.personID != facts.personID {
                refreshSettledPersonIDs(forPhoto: facts.mediaID)
            }
        }
        if !existed { touched.faces = true }
    }

    /// A face's facts and rejected people from this batch's record of it,
    /// else from its model.
    private func faceRead(_ id: PersistentIdentifier, model: FaceObservation) -> (FaceFacts, Set<String>) {
        guard let record = batchFaceRecords[id] else { return (Self.facts(of: model), model.rejectedPersonIDSet) }
        let rejected: Set<String> = Self.personIDSet(record.rejectedPersonIDs)
        #if DEBUG
        if Self.checksRecordReads {
            placeholderFaces.remove(id)
            let facts: FaceFacts = Self.facts(of: model)
            let modelRejected: Set<String> = model.rejectedPersonIDSet
            if facts != record.facts || modelRejected != rejected {
                faceRecordMismatches += 1
                return (facts, modelRejected)
            }
        }
        #endif
        return (record.facts, rejected)
    }

    /// `FaceObservation.rejectedPersonIDSet` for the stored string.
    nonisolated private static func personIDSet(_ stored: String) -> Set<String> {
        Set(stored.split(separator: ",").map(String.init).filter { (id: String) -> Bool in !id.isEmpty })
    }

    private func removeFace(_ id: PersistentIdentifier, touched: inout Touched) {
        if let old = faceHash.removeValue(forKey: id) { faceSum &-= old }
        let model: FaceObservation? = faceByPID.removeValue(forKey: id)
        faceRejections[id] = nil
        placeholderFaces.remove(id)
        if let oldID = faceIDs.removeValue(forKey: id), let model, faceByFaceID[oldID] === model { faceByFaceID[oldID] = nil }
        if let facts = faceFacts.removeValue(forKey: id) {
            forgetFace(id, inPhoto: facts.mediaID)
            if facts.personID != nil { refreshSettledPersonIDs(forPhoto: facts.mediaID) }
            faceFactsGeneration &+= 1
        }
        if model != nil { touched.faces = true }
    }

    /// Recomputes `settledPersonIDsByPhoto[photoID]` from that single photo's
    /// faces (typically 1–5 faces), keeping the whole map O(1) incremental.
    private func refreshSettledPersonIDs(forPhoto photoID: String) {
        guard let pids = facePIDsByPhoto[photoID], !pids.isEmpty else {
            settledPersonIDsByPhoto[photoID] = nil
            return
        }
        var people: Set<String> = []
        for pid in pids {
            if let personID = faceFacts[pid]?.personID { people.insert(personID) }
        }
        settledPersonIDsByPhoto[photoID] = people.isEmpty ? nil : people
    }

    private func forgetFace(_ id: PersistentIdentifier, inPhoto photoID: String) {
        guard var ids = facePIDsByPhoto[photoID] else { return }
        ids.remove(id)
        facePIDsByPhoto[photoID] = ids.isEmpty ? nil : ids
    }

    /// The faces found in one photo, left to right, as the store lists them.
    /// Reading it makes a view follow the faces list, so a face added to or
    /// removed from the photo shows; a face's own changes (a name) show
    /// through the model itself.
    func faces(inPhoto photoID: String) -> [FaceObservation] {
        _ = faces
        let found: [FaceObservation] = (facePIDsByPhoto[photoID] ?? []).compactMap { (id: PersistentIdentifier) -> FaceObservation? in
            placeholderFaces.remove(id)
            return faceByPID[id]
        }
        return found.sorted { (left: FaceObservation, right: FaceObservation) -> Bool in
            if left.rectX != right.rectX { return left.rectX < right.rectX }
            return left.id < right.id
        }
    }

    // MARK: - People index

    /// The face with this string id, while the store lists it.
    func face(id: String) -> FaceObservation? {
        guard let face = faceByFaceID[id] else { return nil }
        placeholderFaces.remove(face.persistentModelID)
        return face
    }

    // MARK: - Faces as values

    /// Notes the faces a save touched, until the batch is applied.
    private func noteUnappliedFaces(_ changes: SavedChanges) {
        guard changes.isKnown else {
            unappliedFacesUnknown = true
            return
        }
        let faceEntity: String = String(describing: FaceObservation.self)
        for id in changes.inserted where id.entityName == faceEntity { unappliedFaces.insert(id) }
        for id in changes.updated where id.entityName == faceEntity { unappliedFaces.insert(id) }
        for id in changes.deleted where id.entityName == faceEntity { unappliedGoneFaces.insert(id) }
    }

    /// One face as the walks below see it.
    private struct FaceRow {
        let pid: PersistentIdentifier
        let facts: FaceFacts
        let rejected: Set<String>
    }

    /// Every face the store lists whose facts (and the people it was said
    /// not to be) pass `include`, as they are now; in the order of `faces`
    /// (string id, then row) when `sorted`. Read from the facts kept beside
    /// each face, so no model is read, except the few faces saved since the
    /// last applied batch: those come from their models, which already hold
    /// what was saved, the same values a walk over `faces` read before. A
    /// face deleted by such a save is skipped (the old walk still read the
    /// deleted model). Between the slices of a big batch a face an earlier
    /// slice added is walked though `faces` lists it only after the last
    /// slice. Reads `photoFaceRevision`, so a view that walks the faces
    /// follows them.
    private func currentFaceRows(sorted: Bool = true, where include: (FaceFacts, Set<String>) -> Bool) -> [FaceRow] {
        _ = photoFaceRevision
        var rows: [FaceRow] = []
        let changed: Set<PersistentIdentifier> = unappliedFaces
        let gone: Set<PersistentIdentifier> = unappliedGoneFaces
        if unappliedFacesUnknown {
            // A full fetch is coming; until then read every model, as before,
            // but never one a known save deleted.
            loadPlaceholderFaces(placeholderFaces.subtracting(gone))
            for (pid, model) in faceByPID where !gone.contains(pid) {
                let facts: FaceFacts = Self.facts(of: model)
                let rejected: Set<String> = model.rejectedPersonIDSet
                guard include(facts, rejected) else { continue }
                rows.append(FaceRow(pid: pid, facts: facts, rejected: rejected))
            }
        } else {
            let fresh: Bool = changed.isEmpty && gone.isEmpty
            for (pid, facts) in faceFacts {
                if !fresh, changed.contains(pid) || gone.contains(pid) { continue }
                let rejected: Set<String> = faceRejections[pid] ?? []
                guard include(facts, rejected) else { continue }
                rows.append(FaceRow(pid: pid, facts: facts, rejected: rejected))
            }
            if !fresh {
                loadPlaceholderFaces(changed.intersection(placeholderFaces).subtracting(gone))
                for pid in changed where !gone.contains(pid) {
                    // A face not fetched yet is not walked, as before.
                    guard let model = faceByPID[pid] else { continue }
                    let facts: FaceFacts = Self.facts(of: model)
                    let rejected: Set<String> = model.rejectedPersonIDSet
                    guard include(facts, rejected) else { continue }
                    rows.append(FaceRow(pid: pid, facts: facts, rejected: rejected))
                }
            }
        }
        if sorted {
            rows.sort { (left: FaceRow, right: FaceRow) -> Bool in
                if left.facts.id != right.facts.id { return left.facts.id < right.facts.id }
                return left.pid < right.pid
            }
        }
        return rows
    }

    /// Loads these placeholder faces' values with one fetch per chunk, so a
    /// walk that reads their models does not read the store once per face.
    /// A face a save deleted meanwhile is not returned, and stays unread.
    private func loadPlaceholderFaces(_ ids: Set<PersistentIdentifier>) {
        guard !ids.isEmpty, let context else { return }
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("store: load placeholder faces", since: probeStarted) }
        placeholderFaceLoads += 1
        #endif
        for chunk in Array(ids).chunked(every: Self.fetchChunkSize) {
            let descriptor = FetchDescriptor<FaceObservation>(predicate: #Predicate<FaceObservation> { chunk.contains($0.persistentModelID) })
            let found: [FaceObservation] = (try? context.fetch(descriptor)) ?? []
            for model in found { placeholderFaces.remove(model.persistentModelID) }
        }
    }

    /// The live photos that are not screen images (`regularIDs`), as a set.
    private var shownPhotoIDSet: Set<String> {
        if let cached = shownPhotoIDSetCache { return cached }
        let set = Set(regularIDs)
        shownPhotoIDSetCache = set
        return set
    }

    /// The faces whose facts pass `include`, in the order of `faces`; with
    /// `inShownPhotos`, only faces in live photos that are not screen
    /// images. Only the matching faces' models are touched.
    func faces(where include: (FaceFacts) -> Bool, inShownPhotos: Bool = false) -> [FaceObservation] {
        let shown: Set<String>? = inShownPhotos ? shownPhotoIDSet : nil
        let rows: [FaceRow] = currentFaceRows { (facts: FaceFacts, _: Set<String>) -> Bool in
            if let shown, !shown.contains(facts.mediaID) { return false }
            return include(facts)
        }
        return rows.compactMap { (row: FaceRow) -> FaceObservation? in faceByPID[row.pid] }
    }

    /// The live photos, not screen images, with a face that passes `include`.
    func shownPhotoIDs(withFacesWhere include: (FaceFacts) -> Bool) -> Set<String> {
        let shown: Set<String> = shownPhotoIDSet
        var ids = Set<String>()
        let rows: [FaceRow] = currentFaceRows(sorted: false) { (facts: FaceFacts, _: Set<String>) -> Bool in
            shown.contains(facts.mediaID) && include(facts)
        }
        for row in rows {
            ids.insert(row.facts.mediaID)
        }
        return ids
    }

    /// The faces a merge of `personID` into someone else changes: that
    /// person's own faces and every face said not to be them.
    func faces(mergingFrom personID: String) -> [FaceObservation] {
        let rows: [FaceRow] = currentFaceRows { (facts: FaceFacts, rejected: Set<String>) -> Bool in
            facts.personID == personID || rejected.contains(personID)
        }
        return rows.compactMap { (row: FaceRow) -> FaceObservation? in faceByPID[row.pid] }
    }

    /// The people in each photo, over every face the store lists (each
    /// face's person under its photo), without reading a model.
    /// `cached` false builds it again, for timing.
    func personIDsByPhoto(cached: Bool = true) -> [String: Set<String>] {
        if cached, !unappliedFacesUnknown {
            _ = photoFaceRevision
            if unappliedFaces.isEmpty && unappliedGoneFaces.isEmpty {
                return settledPersonIDsByPhoto
            }
            // Only a few faces saved this turn: patch just their photos in a
            // copy-on-write snapshot instead of scanning every face in the store.
            let changed: Set<PersistentIdentifier> = unappliedFaces
            let gone: Set<PersistentIdentifier> = unappliedGoneFaces
            if changed.count + gone.count <= 64 {
                loadPlaceholderFaces(changed.intersection(placeholderFaces).subtracting(gone))
                var affectedPhotos: Set<String> = []
                var unappliedModelByPID: [PersistentIdentifier: (mediaID: String, personID: String?)] = [:]
                for pid in gone {
                    if let facts = faceFacts[pid] { affectedPhotos.insert(facts.mediaID) }
                }
                for pid in changed where !gone.contains(pid) {
                    if let facts = faceFacts[pid] { affectedPhotos.insert(facts.mediaID) }
                    if let model = faceByPID[pid] {
                        let mediaID: String = model.mediaID
                        affectedPhotos.insert(mediaID)
                        unappliedModelByPID[pid] = (mediaID: mediaID, personID: model.personID)
                    }
                }
                var patched: [String: Set<String>] = settledPersonIDsByPhoto
                for photoID in affectedPhotos {
                    var people: Set<String> = []
                    for pid in facePIDsByPhoto[photoID] ?? [] {
                        if gone.contains(pid) { continue }
                        if let live = unappliedModelByPID[pid] {
                            if live.mediaID == photoID, let personID = live.personID { people.insert(personID) }
                        } else if !changed.contains(pid), let personID = faceFacts[pid]?.personID {
                            people.insert(personID)
                        }
                    }
                    // A face moved onto `photoID` in the unapplied save.
                    for (pid, live) in unappliedModelByPID where live.mediaID == photoID && !(facePIDsByPhoto[photoID]?.contains(pid) ?? false) {
                        if let personID = live.personID { people.insert(personID) }
                    }
                    patched[photoID] = people.isEmpty ? nil : people
                }
                return patched
            }
        }
        var index: [String: Set<String>] = [:]
        for row in currentFaceRows(sorted: false, where: { (facts: FaceFacts, _: Set<String>) -> Bool in facts.personID != nil }) {
            if let personID = row.facts.personID { index[row.facts.mediaID, default: []].insert(personID) }
        }
        return index
    }

    // MARK: - Screen images by their keys

    /// Whether the photo is live and a screen image, from the keys the store
    /// keeps beside it (no model read). Reads `screenshotItems`, which is
    /// reassigned only when the live screen images or their order change, so
    /// a face batch does not redraw the sidebar.
    func isLiveScreenImage(_ id: String) -> Bool {
        _ = screenshotItems
        guard let pid = pidByPhotoID[id], let keys = itemKeys[pid] else { return false }
        return keys.deletedAt == nil && keys.isScreenshot && itemByPID[pid] != nil
    }

    /// The photos among `ids` that are live screen images, newest first
    /// (then by id), sorted by their keys, not their models.
    func liveScreenImages(among ids: some Sequence<String>) -> [MediaItem] {
        _ = screenshotItems
        var found: [(time: Double, id: String, item: MediaItem)] = []
        for id in ids {
            guard let pid = pidByPhotoID[id], let keys = itemKeys[pid], keys.deletedAt == nil, keys.isScreenshot,
                  let item = itemsByID[id] else { continue }
            found.append((time: keys.captureDate?.timeIntervalSinceReferenceDate ?? -Double.infinity, id: id, item: item))
        }
        found.sort { (left: (time: Double, id: String, item: MediaItem), right: (time: Double, id: String, item: MediaItem)) -> Bool in
            left.time != right.time ? left.time > right.time : left.id < right.id
        }
        return found.map { (entry: (time: Double, id: String, item: MediaItem)) -> MediaItem in entry.item }
    }

    private var peopleIndexKey: PeopleIndexKey {
        PeopleIndexKey(faces: faceFactsGeneration, photos: photoFaceRevision)
    }

    /// The people index for the faces and photos as they are now, if it has
    /// been built; else `nil` (call `peopleIndex()`). Also `nil` while saves
    /// wait to be applied (a merge or a name saved this turn): the models
    /// already say more than any index.
    var currentPeopleIndex: PeopleFaceIndex? {
        guard pendingChanges == nil, sliceTask == nil else { return nil }
        guard let cached = peopleIndexCache, cached.key == peopleIndexKey else { return nil }
        return cached.index
    }

    /// Every face grouped by person and unnamed group, over the shown photos
    /// (live, not screen images). Built off the main thread from the facts
    /// read when each face was saved, once per change; callers asking during
    /// a build share it.
    func peopleIndex() async -> PeopleFaceIndex {
        let key: PeopleIndexKey = peopleIndexKey
        if let cached = peopleIndexCache, cached.key == key { return cached.index }
        if let build = peopleIndexBuild, build.key == key { return await build.task.value }
        // During import the photo list grows before the first face arrives.
        // No choice of shown photos can change an empty face index.
        if faceFacts.isEmpty {
            let empty = PeopleFaceIndex()
            peopleIndexCache = (key, empty)
            return empty
        }
        let facts: [PersistentIdentifier: FaceFacts] = faceFacts
        let shown: [String] = regularIDs
        #if DEBUG
        let probeStarted: TimeInterval = ProcessInfo.processInfo.systemUptime
        #endif
        let task = Task.detached(priority: .userInitiated) { () -> PeopleFaceIndex in
            // In the order of `faces`, so a tie for the best face goes the
            // same way on every surface.
            var list: [FaceFacts] = Array(facts.values)
            list.sort { (left: FaceFacts, right: FaceFacts) -> Bool in left.id < right.id }
            return PeopleFaceIndex(faces: list, shownPhotoIDs: Set(shown))
        }
        peopleIndexBuild = (key, task)
        let index: PeopleFaceIndex = await task.value
        if peopleIndexBuild?.key == key { peopleIndexBuild = nil }
        if peopleIndexKey == key {
            let previous = peopleIndexCache?.index
            peopleIndexCache = (key, index)
            if let previous {
                Task.detached(priority: .background) { () -> Void in _ = previous }
            }
        }
        #if DEBUG
        PageProbe.tally("people index built (off main)", seconds: ProcessInfo.processInfo.systemUptime - probeStarted)
        #endif
        return index
    }

    private func applyFavoriteChange(
        _ id: PersistentIdentifier,
        favorite: Favorite?,
        photos: [PersistentIdentifier: MediaItem],
        photosByID: [String: MediaItem],
        removed: Set<PersistentIdentifier>,
        context: ModelContext,
        touched: inout Touched
    ) {
        // A removed favorite needs nothing: `setFavorite` also changes the
        // photo's `updatedAt`, so the photo is in the same save.
        guard let favorite else { return }
        // The stored string id first: the relationship may point at a photo
        // this same save removed, and reading that is what brings a deleted
        // photo back (or traps).
        let mediaID = favorite.mediaID
        let linked = mediaID == nil ? favorite.mediaItem : nil
        if let linked, removed.contains(linked.persistentModelID) { return }
        guard let photo = photoModel(for: linked, mediaID: mediaID, photos: photos, photosByID: photosByID, context: context) else { return }
        guard !removed.contains(photo.persistentModelID) else { return }
        upsertPhoto(photo.persistentModelID, model: photo, touched: &touched)
    }

    private func applyPlaceOverrideChange(
        _ id: PersistentIdentifier,
        override: PlaceOverride?,
        photos: [PersistentIdentifier: MediaItem],
        photosByID: [String: MediaItem],
        removed: Set<PersistentIdentifier>,
        context: ModelContext,
        touched: inout Touched
    ) {
        guard let override else {
            // Its removal may have dropped a place-wide rename, and nothing
            // says which place it was on.
            touched.places = true
            touched.allPlaces = true
            return
        }
        // The stored ids first; a relationship may point at a photo this save
        // removed, and reading that is what brings a deleted photo back.
        let mediaID = override.mediaID
        let linked = mediaID == nil ? override.mediaItem : nil
        if let linked, removed.contains(linked.persistentModelID) { return }
        if mediaID != nil || linked != nil {
            // A photo's own place name: only that photo is affected.
            guard let photo = photoModel(for: linked, mediaID: mediaID, photos: photos, photosByID: photosByID, context: context) else { return }
            guard !removed.contains(photo.persistentModelID) else { return }
            upsertPhoto(photo.persistentModelID, model: photo, touched: &touched)
        } else {
            // A place-wide rename changes `Place.correctedName` of one place:
            // `override.place`, or the place whose `id` is `override.placeID`.
            touched.places = true
            if let pid = override.place?.persistentModelID {
                touched.changedPlacePIDs.insert(pid)
            } else if let placeID = override.placeID {
                touched.changedPlaceIDs.insert(placeID)
            } else {
                // Nothing says which place it was on.
                touched.allPlaces = true
            }
        }
    }

    /// The refreshed photo an override or favorite points at. The batch's own
    /// fetch is used first, so its values are the ones just saved.
    ///
    /// A fetch by string id that finds no row returns nil: the photo was
    /// removed, and a removed row must never be read or put back into
    /// `itemByPID`. Falling back to the model the store still holds would do
    /// exactly that.
    private func photoModel(
        for item: MediaItem?,
        mediaID: String?,
        photos: [PersistentIdentifier: MediaItem],
        photosByID: [String: MediaItem],
        context: ModelContext
    ) -> MediaItem? {
        if let item, let fresh = photos[item.persistentModelID] { return fresh }
        // A linked photo's id comes from what the store recorded, not from the
        // model: one removed in an earlier batch must not be read.
        let linkedID: String? = item.flatMap { itemKeys[$0.persistentModelID]?.id }
        guard let id = mediaID ?? linkedID else { return nil }
        if let fresh = photosByID[id] { return fresh }
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("store: find one photo by string id", since: probeStarted) }
        #endif
        #if DEBUG
        stringIDFetches += 1
        #endif
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == id })
        let found: [MediaItem] = (try? context.fetch(descriptor)) ?? []
        return found.first
    }

    /// The photos the batch's favorites and photo overrides name that the
    /// batch itself did not list, by the persistent ids the store recorded.
    /// A photo the store does not know yet, or one this save removed, is left
    /// to `photoModel`, as before.
    private func photoPIDs(
        namedBy favorites: [PersistentIdentifier: Favorite],
        overrides: [PersistentIdentifier: PlaceOverride],
        besides photos: [PersistentIdentifier: MediaItem],
        removed: Set<PersistentIdentifier>
    ) -> [PersistentIdentifier] {
        var wanted = Set<PersistentIdentifier>()
        let want = { (mediaID: String?, linked: MediaItem?) -> Void in
            // The stored string id first; the relationship only when there is
            // none, as `applyFavoriteChange` reads them.
            let byID: PersistentIdentifier? = mediaID.flatMap { (id: String) -> PersistentIdentifier? in self.pidByPhotoID[id] }
            let pid: PersistentIdentifier? = byID ?? linked?.persistentModelID
            guard let pid, photos[pid] == nil, !removed.contains(pid), self.itemKeys[pid] != nil else { return }
            wanted.insert(pid)
        }
        for favorite in favorites.values {
            let mediaID: String? = favorite.mediaID
            want(mediaID, mediaID == nil ? favorite.mediaItem : nil)
        }
        for override in overrides.values {
            let mediaID: String? = override.mediaID
            let linked: MediaItem? = mediaID == nil ? override.mediaItem : nil
            // A place-wide rename names no photo.
            guard mediaID != nil || linked != nil else { continue }
            want(mediaID, linked)
        }
        return Array(wanted)
    }

    // MARK: - Reading the changed models

    /// How many ids one fetch asks for; a query with a few hundred string
    /// parameters stays well under a millisecond.
    private static let fetchChunkSize = 200

    /// Fetches just the photos a batch named, so their values are the ones
    /// the other context saved. `model(for:)` alone would hand back a model
    /// this context already holds with the values it read earlier.
    ///
    /// A photo this store has never seen is new. When the photo replica has
    /// read it since its save and this context holds no model of it
    /// (`isUnregistered`), its values come from the record and `model(for:)`
    /// gives a placeholder; otherwise it is fetched in chunks (`newModels`).
    ///
    /// `MediaItem.id` is not unique in the schema, so one string id can name
    /// several rows. The fetch asks once per distinct string id and then
    /// keeps each model under its own persistent id, so two photos that share
    /// an id keep their own models instead of one taking the other's.
    private func refreshedPhotoModels(for ids: [PersistentIdentifier], in context: ModelContext) -> [PersistentIdentifier: MediaItem] {
        var result: [PersistentIdentifier: MediaItem] = [:]
        var wantedIDs = Set<String>()
        var wantedPIDs = Set<PersistentIdentifier>()
        var newPIDs: [PersistentIdentifier] = []
        // The replica answers for the new rows it has read since their save;
        // asked once, as it answers for none while a related row waits.
        let replica: PhotoReplica? = Self.takesNewRowsFromRecords && photoReplica.answersRecords ? photoReplica : nil
        #if DEBUG
        var fromRecords = 0
        #endif
        for id in ids where id.entityName == String(describing: MediaItem.self) {
            if let known = itemKeys[id]?.id ?? itemByPID[id]?.id {
                wantedIDs.insert(known)
                wantedPIDs.insert(id)
            } else if let replica, Self.isUnregistered(id, in: context), let record = replica.currentRecord(at: id),
                      let placeholder = context.model(for: id) as? MediaItem {
                // A new row whose values the replica read off the main
                // thread: a placeholder, its values from the record. A page
                // that shows it reads that one row when it does. A row this
                // context already holds is fetched instead: its model may
                // hold values read before the save, which only a fetch
                // replaces.
                batchRecords[id] = record
                result[id] = placeholder
                #if DEBUG
                fromRecords += 1
                #endif
            } else {
                newPIDs.append(id)
            }
        }
        #if DEBUG
        photosFromRecords += fromRecords
        if fromRecords > 0 { PageProbe.event("store: \(fromRecords) new photos from the replica's records") }
        #endif
        let newPhotos: [PersistentIdentifier: MediaItem] = Self.newModels(newPIDs, in: context) { (chunk: [PersistentIdentifier]) throws -> [MediaItem] in
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { chunk.contains($0.persistentModelID) })
            let found: [MediaItem] = try context.fetch(descriptor)
            return found
        }
        for (id, model) in newPhotos { result[id] = model }
        guard !wantedIDs.isEmpty else { return result }
        result.reserveCapacity(result.count + wantedPIDs.count)
        // By row: the persistent ids the store already holds, one indexed
        // lookup each. Only a chunk that fails, or finds none of its rows,
        // asks again by string id below.
        var unresolved: Set<PersistentIdentifier> = wantedPIDs
        #if DEBUG
        let rowStarted: CFTimeInterval = CACurrentMediaTime()
        #endif
        for chunk in Array(wantedPIDs).chunked(every: Self.fetchChunkSize) {
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { chunk.contains($0.persistentModelID) })
            guard let found: [MediaItem] = try? context.fetch(descriptor), !found.isEmpty else { continue }
            for model in found where wantedPIDs.contains(model.persistentModelID) {
                result[model.persistentModelID] = model
            }
            // A row the fetch did not return is gone: applied as removed.
            for id in chunk { unresolved.remove(id) }
        }
        #if DEBUG
        PageProbe.job("store: refetch known photos by row", since: rowStarted)
        #endif
        guard !unresolved.isEmpty else { return result }
        var unresolvedIDs = Set<String>()
        for id in unresolved {
            if let known = itemKeys[id]?.id ?? itemByPID[id]?.id { unresolvedIDs.insert(known) }
        }
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("store: refetch known photos by string id", since: probeStarted) }
        #endif
        for chunk in Array(unresolvedIDs).chunked(every: Self.fetchChunkSize) {
            #if DEBUG
            stringIDFetches += 1
            #endif
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { chunk.contains($0.id) })
            let found: [MediaItem] = (try? context.fetch(descriptor)) ?? []
            for model in found where unresolved.contains(model.persistentModelID) {
                result[model.persistentModelID] = model
            }
        }
        return result
    }

    /// Whether `context` holds no model for this row yet, so `model(for:)`
    /// gives a placeholder with nothing read, not a model with old values.
    private static func isUnregistered(_ id: PersistentIdentifier, in context: ModelContext) -> Bool {
        let held: MediaItem? = context.registeredModel(for: id)
        return held == nil
    }

    /// The same for a face row.
    private static func isUnregisteredFace(_ id: PersistentIdentifier, in context: ModelContext) -> Bool {
        let held: FaceObservation? = context.registeredModel(for: id)
        return held == nil
    }

    /// Rows the store does not list yet (an import's or a face scan's), by
    /// persistent id: fetched a chunk at a time, so their values arrive with
    /// one query per chunk. One `model(for:)` each handed back faults whose
    /// values were then read row by row, and every such read waited for the
    /// store while the background work was saving: seconds of the freeze
    /// after a big import. `fetch` runs one chunk; each caller writes its
    /// own concrete predicate. If a fetch fails or finds none of its rows,
    /// its ids are asked for one by one, as before; an id a fetch that found
    /// the others did not return is a row a later save removed, and is left
    /// out (then applied as removed).
    private static func newModels<Model: PersistentModel>(
        _ ids: [PersistentIdentifier],
        in context: ModelContext,
        fetch: ([PersistentIdentifier]) throws -> [Model]
    ) -> [PersistentIdentifier: Model] {
        var result: [PersistentIdentifier: Model] = [:]
        guard !ids.isEmpty else { return result }
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("store: fetch new rows", since: probeStarted) }
        #endif
        result.reserveCapacity(ids.count)
        for chunk in ids.chunked(every: fetchChunkSize) {
            // Nothing back for a chunk of rows just saved means the fetch did
            // not work, not that every row went away again: ask one by one.
            if let found = try? fetch(chunk), !found.isEmpty {
                for model in found { result[model.persistentModelID] = model }
                #if DEBUG
                newModelsFetched += found.count
                #endif
            } else {
                for id in chunk {
                    if let model = context.model(for: id) as? Model { result[id] = model }
                }
            }
        }
        return result
    }

    #if DEBUG
    /// New rows `newModels` found with a chunked fetch, for tests.
    static var newModelsFetched = 0
    #endif

    /// Reads lightweight `FaceRecord` values (skipping crop and embedding
    /// blobs) off the main thread in chunked contexts, so large sliced face
    /// applies never stall the main thread.
    nonisolated private static func preloadFaceRecords(
        _ rows: [PersistentIdentifier],
        container: ModelContainer
    ) -> [PersistentIdentifier: FaceRecord] {
        var result: [PersistentIdentifier: FaceRecord] = [:]
        result.reserveCapacity(rows.count)
        for batchStart in stride(from: 0, to: rows.count, by: 2_000) {
            let batchEnd: Int = min(batchStart + 2_000, rows.count)
            autoreleasepool {
                let bgContext = ModelContext(container)
                for chunkStart in stride(from: batchStart, to: batchEnd, by: fetchChunkSize) {
                    let chunk: [PersistentIdentifier] = Array(rows[chunkStart..<min(chunkStart + fetchChunkSize, batchEnd)])
                    var descriptor = FetchDescriptor<FaceObservation>(
                        predicate: #Predicate<FaceObservation> { chunk.contains($0.persistentModelID) }
                    )
                    descriptor.propertiesToFetch = [
                        \.id, \.mediaID, \.rectX, \.rectY, \.rectWidth, \.rectHeight, \.quality, \.personID, \.clusterID,
                        \.confirmed, \.rejectedPersonIDs, \.assignmentSource, \.createdAt, \.updatedAt
                    ]
                    guard let found: [FaceObservation] = try? bgContext.fetch(descriptor) else { continue }
                    for model in found { result[model.persistentModelID] = FaceRecord(model) }
                }
            }
        }
        return result
    }

    private func refreshedFaceModels(for ids: [PersistentIdentifier], in context: ModelContext) -> [PersistentIdentifier: FaceObservation] {
        var result: [PersistentIdentifier: FaceObservation] = [:]
        var wantedIDs = Set<String>()
        var wantedPIDs = Set<PersistentIdentifier>()
        var newPIDs: [PersistentIdentifier] = []
        let replica: PhotoReplica? = Self.takesNewRowsFromRecords && photoReplica.isReady ? photoReplica : nil
        #if DEBUG
        var fromRecords = 0
        #endif
        for id in ids where id.entityName == String(describing: FaceObservation.self) {
            if let known = faceIDs[id] {
                if Self.takesNewRowsFromRecords, placeholderFaces.contains(id), let model = faceByPID[id],
                   let record = preloadedFaceRecords[id] ?? replica?.currentFaceRecord(at: id) {
                    // Placeholder face never materialized on the main context:
                    // update in-memory `faceFacts` and hashes from the plain
                    // record without faulting `FaceObservation` on main.
                    batchFaceRecords[id] = record
                    result[id] = model
                } else {
                    wantedIDs.insert(known)
                    wantedPIDs.insert(id)
                }
            } else if let replica, Self.isUnregisteredFace(id, in: context), let record = replica.currentFaceRecord(at: id),
                      let placeholder = context.model(for: id) as? FaceObservation {
                // As for a new photo: the record the replica read off the
                // main thread, and a placeholder; a face this context holds
                // already is fetched, as its model may hold older values.
                batchFaceRecords[id] = record
                placeholderFaces.insert(id)
                result[id] = placeholder
                #if DEBUG
                fromRecords += 1
                #endif
            } else if Self.takesNewRowsFromRecords, Self.isUnregisteredFace(id, in: context),
                      let record = preloadedFaceRecords[id],
                      let placeholder = context.model(for: id) as? FaceObservation {
                // Preloaded off the main thread for this sliced apply while
                // the replica was mid full-read.
                batchFaceRecords[id] = record
                placeholderFaces.insert(id)
                result[id] = placeholder
                #if DEBUG
                facesFromPreloadedRecords += 1
                #endif
            } else {
                newPIDs.append(id)
            }
        }
        #if DEBUG
        facesFromRecords += fromRecords
        if fromRecords > 0 { PageProbe.event("store: \(fromRecords) new faces from the replica's records") }
        #endif
        let newFaces: [PersistentIdentifier: FaceObservation] = Self.newModels(newPIDs, in: context) { (chunk: [PersistentIdentifier]) throws -> [FaceObservation] in
            let descriptor = FetchDescriptor<FaceObservation>(predicate: #Predicate<FaceObservation> { chunk.contains($0.persistentModelID) })
            let found: [FaceObservation] = try context.fetch(descriptor)
            return found
        }
        for (id, model) in newFaces { result[id] = model }
        guard !wantedIDs.isEmpty else { return result }
        result.reserveCapacity(result.count + wantedPIDs.count)
        // By row first, as for photos.
        var unresolved: Set<PersistentIdentifier> = wantedPIDs
        #if DEBUG
        let rowStarted: CFTimeInterval = CACurrentMediaTime()
        #endif
        for chunk in Array(wantedPIDs).chunked(every: Self.fetchChunkSize) {
            let descriptor = FetchDescriptor<FaceObservation>(predicate: #Predicate<FaceObservation> { chunk.contains($0.persistentModelID) })
            guard let found: [FaceObservation] = try? context.fetch(descriptor), !found.isEmpty else { continue }
            for model in found where wantedPIDs.contains(model.persistentModelID) {
                result[model.persistentModelID] = model
                placeholderFaces.remove(model.persistentModelID)
            }
            for id in chunk { unresolved.remove(id) }
        }
        #if DEBUG
        PageProbe.job("store: refetch known faces by row", since: rowStarted)
        #endif
        guard !unresolved.isEmpty else { return result }
        var unresolvedIDs = Set<String>()
        for id in unresolved {
            if let known = faceIDs[id] { unresolvedIDs.insert(known) }
        }
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("store: refetch known faces by string id", since: probeStarted) }
        #endif
        for chunk in Array(unresolvedIDs).chunked(every: Self.fetchChunkSize) {
            #if DEBUG
            stringIDFetches += 1
            #endif
            let descriptor = FetchDescriptor<FaceObservation>(predicate: #Predicate<FaceObservation> { chunk.contains($0.id) })
            let found: [FaceObservation] = (try? context.fetch(descriptor)) ?? []
            for model in found where unresolved.contains(model.persistentModelID) {
                result[model.persistentModelID] = model
                placeholderFaces.remove(model.persistentModelID)
            }
        }
        return result
    }

    /// The store never keeps favorites or overrides, so nothing stale is
    /// held here for them; deleted ids were skipped before this point, so no
    /// invalidated object is read either.
    private func favoriteModels(for ids: [PersistentIdentifier], in context: ModelContext) -> [PersistentIdentifier: Favorite] {
        var result: [PersistentIdentifier: Favorite] = [:]
        for id in ids where id.entityName == String(describing: Favorite.self) {
            if let model = context.model(for: id) as? Favorite { result[id] = model }
        }
        return result
    }

    private func placeOverrideModels(for ids: [PersistentIdentifier], in context: ModelContext) -> [PersistentIdentifier: PlaceOverride] {
        var result: [PersistentIdentifier: PlaceOverride] = [:]
        for id in ids where id.entityName == String(describing: PlaceOverride.self) {
            if let model = context.model(for: id) as? PlaceOverride { result[id] = model }
        }
        return result
    }

    // MARK: - Rebuilding the public lists

    struct PhotoKeys: Equatable, Sendable {
        let id: String
        let captureDate: Date?
        let deletedAt: Date?
        let isScreenshot: Bool

        nonisolated init(id: String, captureDate: Date?, deletedAt: Date?, isScreenshot: Bool) {
            self.id = id
            self.captureDate = captureDate
            self.deletedAt = deletedAt
            self.isScreenshot = isScreenshot
        }
    }

    /// One photo list as parallel arrays in list order: each photo's model,
    /// string id, persistent id and the time it is sorted by.
    private struct PhotoLane {
        var models: [MediaItem] = []
        var ids: [String] = []
        var pids: [PersistentIdentifier] = []
        var times: [Double] = []

        mutating func reserve(_ count: Int) {
            models.reserveCapacity(count)
            ids.reserveCapacity(count)
            pids.reserveCapacity(count)
            times.reserveCapacity(count)
        }

        mutating func append(_ model: MediaItem, id: String, pid: PersistentIdentifier, time: Double) {
            models.append(model)
            ids.append(id)
            pids.append(pid)
            times.append(time)
        }

        /// The rows of `lane` in `range`, in one copy per list rather than
        /// row by row.
        mutating func append(rowsOf lane: PhotoLane, in range: Range<Int>) {
            guard !range.isEmpty else { return }
            models.append(contentsOf: lane.models[range])
            ids.append(contentsOf: lane.ids[range])
            pids.append(contentsOf: lane.pids[range])
            times.append(contentsOf: lane.times[range])
        }

        func same(as other: PhotoLane) -> Bool {
            ids == other.ids && pids == other.pids && times == other.times
                && models.elementsEqual(other.models, by: { (left: MediaItem, right: MediaItem) -> Bool in left === right })
        }
    }

    /// The live photos (and their regular and screen-image parts), oldest
    /// first, and the trash, most recently deleted first.
    private struct PhotoLanes {
        var live = PhotoLane()
        var regular = PhotoLane()
        var screenshots = PhotoLane()
        var gone = PhotoLane()

        func same(as other: PhotoLanes) -> Bool {
            live.same(as: other.live) && regular.same(as: other.regular)
                && screenshots.same(as: other.screenshots) && gone.same(as: other.gone)
        }
    }

    /// Where a batch found a photo in the lists before it: the keys it was
    /// listed under, or nil when it was in none (a new row).
    private struct ListedBefore {
        let keys: PhotoKeys?
    }

    /// One photo to put into a lane.
    private struct LaneEntry {
        let model: MediaItem
        let id: String
        let pid: PersistentIdentifier
        let time: Double
    }

    /// The lists as last shown, with persistent ids and sort times beside
    /// them, so a batch that moved a few photos patches them in place.
    @ObservationIgnored private var photoLanes = PhotoLanes()
    /// The lists have been built once from every photo.
    @ObservationIgnored private var photoLanesBuilt = false
    /// A batch moving more photos than this sorts every photo again.
    static let photoListPatchLimit = 2_000
    #if DEBUG
    /// Tests: each patch is checked against a full sort of every photo,
    /// and a patch that differs is counted (and the full sort shown).
    static var checksPhotoListPatches: Bool = UnitTestHostDelegate.isUnitTestHost
    @ObservationIgnored private(set) var photoListPatchCount = 0
    /// The patches among those that edited the lists where they are.
    @ObservationIgnored private(set) var photoListInPlaceCount = 0
    @ObservationIgnored private(set) var photoListPatchMismatches = 0
    #endif

    private func rebuildPhotos() {
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("store: rebuild photo lists", since: probeStarted) }
        #endif
        let lanes: PhotoLanes = builtPhotoLanes()
        // The first of two rows with one id wins, in list order.
        var byID: [String: MediaItem] = [:]
        byID.reserveCapacity(Self.withHeadroom(lanes.live.ids.count))
        for (index, id) in lanes.live.ids.enumerated() where byID[id] == nil {
            byID[id] = lanes.live.models[index]
        }
        let byIDChanged: Bool = byID.count != itemsByID.count
            || byID.contains(where: { (entry: (key: String, value: MediaItem)) -> Bool in itemsByID[entry.key] !== entry.value })
        show(lanes, byID: byIDChanged ? byID : nil, touched: nil)
        photoLanesBuilt = true
    }

    /// Every list sorted from the keys the store keeps (no model is read).
    /// The keys are read once into plain arrays and only positions are
    /// sorted. A comparator over (keys, item) pairs copied a string, two
    /// dates and a model reference on every comparison, which took about a
    /// second on the main thread for 50,000 photos.
    private func builtPhotoLanes() -> PhotoLanes {
        var liveKeys: [PhotoKeys] = []
        var liveModels: [MediaItem] = []
        var livePIDs: [PersistentIdentifier] = []
        var goneKeys: [PhotoKeys] = []
        var goneModels: [MediaItem] = []
        var gonePIDs: [PersistentIdentifier] = []
        liveKeys.reserveCapacity(itemByPID.count)
        liveModels.reserveCapacity(itemByPID.count)
        livePIDs.reserveCapacity(itemByPID.count)
        var screenshotCount = 0
        for (id, item) in itemByPID {
            guard let keys = itemKeys[id] else { continue }
            if keys.deletedAt == nil {
                liveKeys.append(keys)
                liveModels.append(item)
                livePIDs.append(id)
                if keys.isScreenshot { screenshotCount += 1 }
            } else {
                goneKeys.append(keys)
                goneModels.append(item)
                gonePIDs.append(id)
            }
        }
        // A nil capture date sorts first, as SwiftData sorts it today; the
        // string id breaks ties so the order never depends on storage order.
        let liveTimes: [Double] = liveKeys.map { (keys: PhotoKeys) -> Double in Self.listTime(of: keys) }
        let liveOrder: [Int] = Self.order(times: liveTimes, keys: liveKeys, newestFirst: false)
        // The trash: most recently deleted first.
        let goneTimes: [Double] = goneKeys.map { (keys: PhotoKeys) -> Double in Self.listTime(of: keys) }
        let goneOrder: [Int] = Self.order(times: goneTimes, keys: goneKeys, newestFirst: true)

        // Room for the photos the next batches add, so a list edited in
        // place (`editPhotoListsInPlace`) is not moved to a larger buffer.
        var lanes = PhotoLanes()
        lanes.live.reserve(Self.withHeadroom(liveOrder.count))
        lanes.regular.reserve(Self.withHeadroom(liveOrder.count - screenshotCount))
        lanes.screenshots.reserve(Self.withHeadroom(screenshotCount))
        lanes.gone.reserve(Self.withHeadroom(goneOrder.count))
        for index in liveOrder {
            let keys: PhotoKeys = liveKeys[index]
            let item: MediaItem = liveModels[index]
            let pid: PersistentIdentifier = livePIDs[index]
            let time: Double = liveTimes[index]
            lanes.live.append(item, id: keys.id, pid: pid, time: time)
            if keys.isScreenshot {
                lanes.screenshots.append(item, id: keys.id, pid: pid, time: time)
            } else {
                lanes.regular.append(item, id: keys.id, pid: pid, time: time)
            }
        }
        for index in goneOrder {
            lanes.gone.append(goneModels[index], id: goneKeys[index].id, pid: gonePIDs[index], time: goneTimes[index])
        }
        return lanes
    }

    /// The time a photo is sorted by in its list: when it was taken (a live
    /// photo), when it was deleted (one in the trash).
    nonisolated private static func listTime(of keys: PhotoKeys) -> Double {
        let date: Date? = keys.deletedAt == nil ? keys.captureDate : keys.deletedAt
        return (date ?? .distantPast).timeIntervalSinceReferenceDate
    }

    /// Shows `lanes` in the public lists. `byID` is the new id map, or nil
    /// when it stays. `touched` names the lanes that can differ (a patch
    /// knows; nil: any). Each of those is compared with the list shown (the
    /// same models in the same order) before it is set, so an unchanged list
    /// never notifies the views that read it.
    private func show(_ lanes: PhotoLanes, byID: [String: MediaItem]?, touched: (live: Bool, regular: Bool, screenshots: Bool, gone: Bool)?) {
        if byID != nil || !removedSinceRebuild.isEmpty { liveItemsGeneration &+= 1 }
        removedSinceRebuild = []
        shownPhotoIDSetCache = nil
        if touched?.live ?? true, !Self.sameModels(items, lanes.live.models) { items = lanes.live.models }
        if touched?.regular ?? true, !Self.sameModels(regularItems, lanes.regular.models) { regularItems = lanes.regular.models }
        if touched?.screenshots ?? true, !Self.sameModels(screenshotItems, lanes.screenshots.models) {
            screenshotItems = lanes.screenshots.models
        }
        if touched?.gone ?? true, !Self.sameModels(deletedItems, lanes.gone.models) { deletedItems = lanes.gone.models }
        itemIDs = lanes.live.ids
        itemPIDs = lanes.live.pids
        regularIDs = lanes.regular.ids
        regularPIDs = lanes.regular.pids
        screenshotIDs = lanes.screenshots.ids
        if let byID { itemsByID = byID }
        photoLanes = lanes
    }

    /// True when both lists hold the same models in the same order. The
    /// references are compared as the bytes they are stored as: walking the
    /// models retained and released each of them, which for 50,000 photos
    /// (whose reference counts live in side tables) took tens of
    /// milliseconds.
    private static func sameModels(_ left: [MediaItem], _ right: [MediaItem]) -> Bool {
        guard left.count == right.count else { return false }
        return left.withUnsafeBytes { (leftBytes: UnsafeRawBufferPointer) -> Bool in
            right.withUnsafeBytes { (rightBytes: UnsafeRawBufferPointer) -> Bool in
                guard let leftBase = leftBytes.baseAddress, let rightBase = rightBytes.baseAddress else { return true }
                return leftBase == rightBase || memcmp(leftBase, rightBase, leftBytes.count) == 0
            }
        }
    }

    /// `count` and room for a few batches more.
    private static func withHeadroom(_ count: Int) -> Int {
        count + max(1_024, count / 16)
    }

    /// A batch adding or removing at most this many rows in each list edits
    /// the lists where they are; a larger one builds them again around its
    /// rows.
    static let photoListInPlaceLimit = 64

    /// Moves the photos a batch changed within the lists instead of sorting
    /// every photo again: each one is taken out where it was listed and
    /// merged in where it belongs now. False when that cannot be done (too
    /// many photos, two rows with one id, the lists not built yet); the
    /// caller then rebuilds them in full.
    private func patchPhotos(_ listedBefore: [PersistentIdentifier: ListedBefore]) -> Bool {
        guard photoLanesBuilt, !listedBefore.isEmpty, listedBefore.count <= Self.photoListPatchLimit else { return false }
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("store: patch photo lists", since: probeStarted) }
        #endif
        // What leaves each lane (by string id, with how many rows), and what
        // joins it.
        var leaving: (live: Set<String>, regular: Set<String>, screenshots: Set<String>, gone: Set<String>) = ([], [], [], [])
        var leavingCount: (live: Int, regular: Int, screenshots: Int, gone: Int) = (0, 0, 0, 0)
        var joining: (live: [LaneEntry], regular: [LaneEntry], screenshots: [LaneEntry], gone: [LaneEntry]) = ([], [], [], [])
        for before in listedBefore.values {
            guard let old = before.keys else { continue }
            if old.deletedAt == nil {
                leaving.live.insert(old.id)
                leavingCount.live += 1
                if old.isScreenshot {
                    leaving.screenshots.insert(old.id)
                    leavingCount.screenshots += 1
                } else {
                    leaving.regular.insert(old.id)
                    leavingCount.regular += 1
                }
            } else {
                leaving.gone.insert(old.id)
                leavingCount.gone += 1
            }
        }
        // Then what joins, once everything leaving is known.
        for pid in listedBefore.keys {
            guard let model = itemByPID[pid], let keys = itemKeys[pid] else { continue }
            let entry = LaneEntry(model: model, id: keys.id, pid: pid, time: Self.listTime(of: keys))
            if keys.deletedAt == nil {
                // A second live row with this id: which one the id map
                // keeps depends on the order; sort everything.
                if itemsByID[keys.id] != nil, !leaving.live.contains(keys.id) { return false }
                joining.live.append(entry)
                if keys.isScreenshot { joining.screenshots.append(entry) } else { joining.regular.append(entry) }
            } else {
                joining.gone.append(entry)
            }
        }
        // Two leaving rows with one id are counted once in the sets.
        if leaving.live.count != leavingCount.live || leaving.regular.count != leavingCount.regular
            || leaving.screenshots.count != leavingCount.screenshots || leaving.gone.count != leavingCount.gone {
            return false
        }
        // Two joining rows with one id: their order is the sort's to decide.
        for lane in [joining.live, joining.gone] {
            var ids: Set<String> = []
            for entry in lane {
                if !ids.insert(entry.id).inserted { return false }
            }
        }

        guard let live = Self.edits(of: photoLanes.live, removing: leaving.live, adding: joining.live, newestFirst: false),
              let regular = Self.edits(of: photoLanes.regular, removing: leaving.regular, adding: joining.regular, newestFirst: false),
              let screenshots = Self.edits(of: photoLanes.screenshots, removing: leaving.screenshots, adding: joining.screenshots, newestFirst: false),
              let gone = Self.edits(of: photoLanes.gone, removing: leaving.gone, adding: joining.gone, newestFirst: true)
        else { return false }

        // The id map changes only when a model under one of its ids
        // changes: a date or screen-image edit keeps every one.
        var mapped: [String: MediaItem?] = [:]
        for id in leaving.live { mapped[id] = .some(nil) }
        for entry in joining.live { mapped[entry.id] = entry.model }
        let mapChanges: Bool = mapped.contains(where: { (entry: (key: String, value: MediaItem?)) -> Bool in itemsByID[entry.key] !== entry.value })

        // Only rows joining or only rows leaving a list: it changes, and is
        // edited where it is. A row that leaves and joins one list again (a
        // date edited) can end where it was, and that list must then not be
        // set at all (`show` compares it first), so such a batch is copied.
        let lanesEdited: [LaneEdits] = [live, regular, screenshots, gone]
        let inPlace: Bool = lanesEdited.allSatisfy { (edits: LaneEdits) -> Bool in
            edits.count <= Self.photoListInPlaceLimit && (edits.leavingAt.isEmpty || edits.joining.isEmpty)
        }
        if inPlace {
            editPhotoListsInPlace(live: live, regular: regular, screenshots: screenshots, gone: gone, mapped: mapChanges ? mapped : nil)
            #if DEBUG
            photoListPatchCount += 1
            photoListInPlaceCount += 1
            PageProbe.tally("store: photo lists edited in place")
            if Self.checksPhotoListPatches, !photoLanes.same(as: builtPhotoLanes()) {
                photoListPatchMismatches += 1
                return false
            }
            #endif
            return true
        }

        let lanes = PhotoLanes(
            live: Self.patched(photoLanes.live, edits: live),
            regular: Self.patched(photoLanes.regular, edits: regular),
            screenshots: Self.patched(photoLanes.screenshots, edits: screenshots),
            gone: Self.patched(photoLanes.gone, edits: gone)
        )
        var byID: [String: MediaItem]?
        if mapChanges {
            var next: [String: MediaItem] = itemsByID
            for (id, model) in mapped { next[id] = model }
            byID = next
        }

        #if DEBUG
        photoListPatchCount += 1
        if Self.checksPhotoListPatches {
            let full: PhotoLanes = builtPhotoLanes()
            if !lanes.same(as: full) {
                photoListPatchMismatches += 1
                return false
            }
        }
        #endif
        let touched: (live: Bool, regular: Bool, screenshots: Bool, gone: Bool) = (
            live: !live.isEmpty,
            regular: !regular.isEmpty,
            screenshots: !screenshots.isEmpty,
            gone: !gone.isEmpty
        )
        show(lanes, byID: byID, touched: touched)
        return true
    }

    /// Makes a small batch's edits in the public lists themselves. Each list
    /// shares its storage with `photoLanes`, so the lane lets go of its copy
    /// first; then the list is held once (unless a page still holds it) and
    /// only the rows after each edit move, without a model being retained or
    /// released but the ones leaving and joining. Copying every list around
    /// the edits, and releasing the old ones, took about 0.1 s on the main
    /// thread for 50,000 photos. `mapped` is what the id map changes, or nil.
    private func editPhotoListsInPlace(live: LaneEdits, regular: LaneEdits, screenshots: LaneEdits, gone: LaneEdits, mapped: [String: MediaItem?]?) {
        if mapped != nil || !removedSinceRebuild.isEmpty { liveItemsGeneration &+= 1 }
        removedSinceRebuild = []
        shownPhotoIDSetCache = nil
        if !live.isEmpty {
            photoLanes.live.models = []
            photoLanes.live.ids = []
            photoLanes.live.pids = []
            Self.editInPlace(&items, live) { (entry: LaneEntry) -> MediaItem in entry.model }
            Self.editInPlace(&itemIDs, live) { (entry: LaneEntry) -> String in entry.id }
            Self.editInPlace(&itemPIDs, live) { (entry: LaneEntry) -> PersistentIdentifier in entry.pid }
            Self.editInPlace(&photoLanes.live.times, live) { (entry: LaneEntry) -> Double in entry.time }
            photoLanes.live.models = items
            photoLanes.live.ids = itemIDs
            photoLanes.live.pids = itemPIDs
        }
        if !regular.isEmpty {
            photoLanes.regular.models = []
            photoLanes.regular.ids = []
            photoLanes.regular.pids = []
            Self.editInPlace(&regularItems, regular) { (entry: LaneEntry) -> MediaItem in entry.model }
            Self.editInPlace(&regularIDs, regular) { (entry: LaneEntry) -> String in entry.id }
            Self.editInPlace(&regularPIDs, regular) { (entry: LaneEntry) -> PersistentIdentifier in entry.pid }
            Self.editInPlace(&photoLanes.regular.times, regular) { (entry: LaneEntry) -> Double in entry.time }
            photoLanes.regular.models = regularItems
            photoLanes.regular.ids = regularIDs
            photoLanes.regular.pids = regularPIDs
        }
        if !screenshots.isEmpty {
            photoLanes.screenshots.models = []
            photoLanes.screenshots.ids = []
            Self.editInPlace(&screenshotItems, screenshots) { (entry: LaneEntry) -> MediaItem in entry.model }
            Self.editInPlace(&screenshotIDs, screenshots) { (entry: LaneEntry) -> String in entry.id }
            Self.editInPlace(&photoLanes.screenshots.pids, screenshots) { (entry: LaneEntry) -> PersistentIdentifier in entry.pid }
            Self.editInPlace(&photoLanes.screenshots.times, screenshots) { (entry: LaneEntry) -> Double in entry.time }
            photoLanes.screenshots.models = screenshotItems
            photoLanes.screenshots.ids = screenshotIDs
        }
        if !gone.isEmpty {
            photoLanes.gone.models = []
            Self.editInPlace(&deletedItems, gone) { (entry: LaneEntry) -> MediaItem in entry.model }
            Self.editInPlace(&photoLanes.gone.ids, gone) { (entry: LaneEntry) -> String in entry.id }
            Self.editInPlace(&photoLanes.gone.pids, gone) { (entry: LaneEntry) -> PersistentIdentifier in entry.pid }
            Self.editInPlace(&photoLanes.gone.times, gone) { (entry: LaneEntry) -> Double in entry.time }
            photoLanes.gone.models = deletedItems
        }
        if let mapped { Self.write(mapped, into: &itemsByID) }
    }

    /// The id map with each id in `mapped` set to its model, or taken out
    /// for nil; one change to the map (not one per id), made in place when
    /// no snapshot of it is out (`liveItems()`).
    private static func write(_ mapped: [String: MediaItem?], into map: inout [String: MediaItem]) {
        for (id, model) in mapped { map[id] = model }
    }

    /// Where rows leave a lane and rows join it, as positions in the lane
    /// before the batch (ascending; a row joins before the row at its
    /// position, whether that one stays or leaves).
    private struct LaneEdits {
        var leavingAt: [Int] = []
        var joining: [LaneEntry] = []
        var joiningAt: [Int] = []
        var isEmpty: Bool { leavingAt.isEmpty && joining.isEmpty }
        var count: Int { leavingAt.count + joining.count }
    }

    /// `array`, one of a lane's parallel arrays, with `edits` made where it
    /// is, from the last position back so the positions before stay right.
    private static func editInPlace<Element>(_ array: inout [Element], _ edits: LaneEdits, _ value: (LaneEntry) -> Element) {
        var leave: Int = edits.leavingAt.count - 1
        var join: Int = edits.joining.count - 1
        while leave >= 0 || join >= 0 {
            let leaveAt: Int = leave >= 0 ? edits.leavingAt[leave] : -1
            let joinAt: Int = join >= 0 ? edits.joiningAt[join] : -1
            let at: Int = max(leaveAt, joinAt)
            if leaveAt == at {
                array.remove(at: at)
                leave -= 1
            }
            if joinAt == at {
                var first: Int = join
                while first > 0, edits.joiningAt[first - 1] == at { first -= 1 }
                array.insert(contentsOf: edits.joining[first...join].map(value), at: at)
                join = first - 1
            }
        }
    }

    /// Where the rows whose id is in `removing` leave `lane` and `adding`
    /// joins it; nil when that is not one row per id (a row joining ties one
    /// already there, or an id taken out names no row or two). A joining
    /// row's place is found by a binary search (the lane is in `sortsBefore`
    /// order); rows leave by a pass over the ids only when some do.
    private static func edits(of lane: PhotoLane, removing: Set<String>, adding: [LaneEntry], newestFirst: Bool) -> LaneEdits? {
        if removing.isEmpty && adding.isEmpty { return LaneEdits() }
        let count: Int = lane.ids.count
        let joining: [LaneEntry] = adding.sorted { (left: LaneEntry, right: LaneEntry) -> Bool in
            sortsBefore(left.time, left.id, right.time, right.id, newestFirst: newestFirst)
        }
        // Where rows leave, in order.
        var leavingAt: [Int] = []
        if !removing.isEmpty {
            leavingAt.reserveCapacity(removing.count)
            for index in 0..<count where removing.contains(lane.ids[index]) { leavingAt.append(index) }
            guard leavingAt.count == removing.count else { return nil }
        }
        // Where each joining row goes: before the first row it sorts before.
        // A row that stays with the same time and id is a tie.
        var joiningAt: [Int] = []
        joiningAt.reserveCapacity(joining.count)
        for entry in joining {
            let place: Int = insertionIndex(of: entry, in: lane, newestFirst: newestFirst)
            var before: Int = place - 1
            while before >= 0, lane.times[before] == entry.time, lane.ids[before] == entry.id {
                // Only a row that stays ties it; one with that id leaves.
                if !removing.contains(entry.id) { return nil }
                before -= 1
            }
            joiningAt.append(place)
        }
        return LaneEdits(leavingAt: leavingAt, joining: joining, joiningAt: joiningAt)
    }

    /// `lane` with `edits` made, in a new lane: the rows that stay are copied
    /// in runs between the places where something leaves or joins, not one
    /// by one (a few new photos were about 0.15 s of the main thread row by
    /// row on a 50,000-photo library).
    private static func patched(_ lane: PhotoLane, edits: LaneEdits) -> PhotoLane {
        if edits.isEmpty { return lane }
        let count: Int = lane.ids.count
        let leavingAt: [Int] = edits.leavingAt
        let joining: [LaneEntry] = edits.joining
        let joiningAt: [Int] = edits.joiningAt
        var next = PhotoLane()
        next.reserve(withHeadroom(count - leavingAt.count + joining.count))
        var copied = 0
        var nextLeaving = 0
        var nextJoining = 0
        while copied < count || nextJoining < joining.count {
            let leaveStop: Int = nextLeaving < leavingAt.count ? leavingAt[nextLeaving] : count
            let joinStop: Int = nextJoining < joining.count ? joiningAt[nextJoining] : count
            let stop: Int = min(leaveStop, joinStop)
            next.append(rowsOf: lane, in: copied..<stop)
            copied = stop
            // Rows joining here go before the row at `stop`, whether it
            // stays or leaves.
            while nextJoining < joining.count, joiningAt[nextJoining] == stop {
                let entry: LaneEntry = joining[nextJoining]
                next.append(entry.model, id: entry.id, pid: entry.pid, time: entry.time)
                nextJoining += 1
            }
            if nextLeaving < leavingAt.count, leavingAt[nextLeaving] == stop {
                copied = stop + 1
                nextLeaving += 1
            } else if stop == count {
                // Everything is copied; only rows joining at the end remained.
                break
            }
        }
        return next
    }

    /// The first position in `lane` whose row `entry` sorts before: where it
    /// joins.
    private static func insertionIndex(of entry: LaneEntry, in lane: PhotoLane, newestFirst: Bool) -> Int {
        var low = 0
        var high: Int = lane.ids.count
        while low < high {
            let middle: Int = low + (high - low) / 2
            if sortsBefore(entry.time, entry.id, lane.times[middle], lane.ids[middle], newestFirst: newestFirst) {
                high = middle
            } else {
                low = middle + 1
            }
        }
        return low
    }

    /// The order every photo list keeps: by time, then by string id.
    private static func sortsBefore(_ leftTime: Double, _ leftID: String, _ rightTime: Double, _ rightID: String, newestFirst: Bool) -> Bool {
        if leftTime != rightTime { return newestFirst ? leftTime > rightTime : leftTime < rightTime }
        return leftID < rightID
    }

    /// Positions of `keys` sorted by `times` (oldest first, or newest first),
    /// then by string id. Only integers move; the comparator reads the times
    /// and ids in place.
    nonisolated private static func order(times: [Double], keys: [PhotoKeys], newestFirst: Bool) -> [Int] {
        var order: [Int] = Array(times.indices)
        let ids: [String] = keys.map { (keys: PhotoKeys) -> String in keys.id }
        times.withUnsafeBufferPointer { (times: UnsafeBufferPointer<Double>) -> Void in
            ids.withUnsafeBufferPointer { (ids: UnsafeBufferPointer<String>) -> Void in
                order.sort { (left: Int, right: Int) -> Bool in
                    let leftTime: Double = times[left]
                    let rightTime: Double = times[right]
                    if leftTime != rightTime { return newestFirst ? leftTime > rightTime : leftTime < rightTime }
                    return ids[left] < ids[right]
                }
            }
        }
        return order
    }

    /// Sorts by face string id, then persistent id. The keys are read into one
    /// array first; read from a comparator they would be looked up again on
    /// every comparison.
    private func rebuildFaces() {
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("store: rebuild faces", since: probeStarted) }
        #endif
        var keyed: [(id: String, pid: PersistentIdentifier, face: FaceObservation)] = []
        keyed.reserveCapacity(faceByPID.count)
        for (pid, face) in faceByPID {
            keyed.append((id: faceIDs[pid] ?? "", pid: pid, face: face))
        }
        keyed.sort { lhs, rhs in
            if lhs.id != rhs.id { return lhs.id < rhs.id }
            return lhs.pid < rhs.pid
        }
        let sorted = keyed.map(\.face)
        if !faces.elementsEqual(sorted, by: { $0 === $1 }) { faces = sorted }
    }

    /// Refetches the place list itself (a few thousand rows, sorted by id) and
    /// keeps `placeHash`/`placeSum` incremental. With `rehash` given, only the
    /// places the applied batch can have changed are hashed again; without it
    /// (a full refresh) every place is.
    ///
    /// A save that only renamed places the store already lists takes the quick
    /// path: no place was inserted or deleted, so the list itself cannot have
    /// changed, and only the changed places are fetched by id and hashed again.
    private func refetchPlaces(rehash touched: Touched? = nil) {
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("store: refetch places", since: probeStarted) }
        #endif
        guard let context else { return }
        if let touched, canRefreshOnlyChangedPlaces(touched) {
            refreshOnlyChangedPlaces(touched, in: context)
            return
        }
        let descriptor = FetchDescriptor<Place>(sortBy: [SortDescriptor(\Place.id)])
        let next: [Place] = (try? context.fetch(descriptor)) ?? []
        placeListFetchCount += 1
        if !places.elementsEqual(next, by: { $0 === $1 }) { places = next }
        var byPID: [PersistentIdentifier: Place] = [:]
        byPID.reserveCapacity(next.count)
        for place in next { byPID[place.persistentModelID] = place }
        placeByPID = byPID

        var known = Set<PersistentIdentifier>()
        known.reserveCapacity(next.count)
        for place in next { known.insert(place.persistentModelID) }
        // A place that left the list leaves the hash and the sum, so a removed
        // place still moves the signature.
        for pid in placeHash.keys where !known.contains(pid) {
            if let old = placeHash.removeValue(forKey: pid) { placeSum &-= old }
        }

        if let touched {
            guard touched.places else { return }
            // A deleted place is already gone from `next` above; with no
            // place named and no override removed there is nothing to rehash.
            let rehashAll = touched.allPlaces
            for place in next {
                let pid = place.persistentModelID
                if !rehashAll,
                   !touched.changedPlacePIDs.contains(pid),
                   !touched.changedPlaceIDs.contains(place.id) { continue }
                if let old = placeHash[pid] { placeSum &-= old }
                let hash = Self.hash(of: place)
                placeHash[pid] = hash
                placeSum &+= hash
            }
        } else {
            placeHash = [:]
            placeSum = 0
            for place in next {
                let hash = Self.hash(of: place)
                placeHash[place.persistentModelID] = hash
                placeSum &+= hash
            }
        }
    }

    /// True when a batch changed only places the store already lists: no place
    /// was inserted or deleted (so the list itself cannot have changed), no
    /// place has to be hashed again because an override went away, and every
    /// changed place is in `placeByPID`.
    private func canRefreshOnlyChangedPlaces(_ touched: Touched) -> Bool {
        guard touched.places, !touched.placeListChanged, !touched.allPlaces else { return false }
        for pid in touched.changedPlacePIDs where placeByPID[pid] == nil { return false }
        return true
    }

    /// The quick path: fetches just the changed places themselves (by row)
    /// and the places a changed place-wide override
    /// named, by string id, in chunks of `fetchChunkSize`. The fetch refreshes
    /// the values of the objects the store already holds, so `places` is not
    /// reassigned and only those places are hashed again. A named place that
    /// is not found is skipped, as the full path also only rehashes places it
    /// has.
    private func refreshOnlyChangedPlaces(_ touched: Touched, in context: ModelContext) {
        placeQuickRefreshCount += 1
        // The changed places themselves by row; a chunk that fails or finds
        // none of its rows is asked for by string id.
        var byRowLeft: Set<PersistentIdentifier> = touched.changedPlacePIDs
        for chunk in Array(touched.changedPlacePIDs).chunked(every: Self.fetchChunkSize) {
            let descriptor = FetchDescriptor<Place>(predicate: #Predicate<Place> { chunk.contains($0.persistentModelID) })
            guard let found: [Place] = try? context.fetch(descriptor), !found.isEmpty else { continue }
            for place in found { rehashPlace(place) }
            for id in chunk { byRowLeft.remove(id) }
        }
        let changedIDs: [String] = byRowLeft.compactMap { (pid: PersistentIdentifier) -> String? in
            placeByPID[pid]?.id
        }
        var wantedIDs = Set(changedIDs)
        wantedIDs.formUnion(touched.changedPlaceIDs)
        guard !wantedIDs.isEmpty else { return }
        for chunk in Array(wantedIDs).chunked(every: Self.fetchChunkSize) {
            #if DEBUG
            stringIDFetches += 1
            #endif
            let descriptor = FetchDescriptor<Place>(predicate: #Predicate<Place> { chunk.contains($0.id) })
            let found: [Place] = (try? context.fetch(descriptor)) ?? []
            for place in found { rehashPlace(place) }
        }
    }

    /// One fetched place's hash, if the store lists it.
    private func rehashPlace(_ place: Place) {
        let pid = place.persistentModelID
        guard placeHash[pid] != nil || placeByPID[pid] != nil else { return }
        if let old = placeHash[pid] { placeSum &-= old }
        let hash = Self.hash(of: place)
        placeHash[pid] = hash
        placeSum &+= hash
        // The list holds this same object, so its values are the ones just
        // fetched; keeping the map in step costs nothing.
        placeByPID[pid] = place
    }

    // MARK: - Revision

    /// The per-list sums and counts `revision` is computed from. Not private:
    /// tests compare two stores' signatures, because `revision` values cannot
    /// be compared across stores (each counts its own bumps).
    struct Measures: Equatable {
        var itemSum = 0
        var itemCount = 0
        var faceSum = 0
        var faceCount = 0
        var placeSum = 0
        var placeCount = 0
    }

    /// The signature the store reports right now. The only reader outside the
    /// store is the test suite.
    var measures: Measures {
        Measures(
            itemSum: itemSum,
            itemCount: itemByPID.count,
            faceSum: faceSum,
            faceCount: faceByPID.count,
            placeSum: placeSum,
            placeCount: places.count
        )
    }

    /// What `PhotoStackModel.key(of:)` would return for `items`: the count of
    /// the live photos plus the running per-photo sum over exactly the fields
    /// that key combines. A page hands this to
    /// `PhotoStackModel.update(items:decisions:photosKey:photoCount:)`, so the
    /// first visit does not hash every photo on the main thread.
    var stackFieldsKey: Int {
        var key: Int = stackLiveCount
        key &+= stackLiveSum
        return key
    }

    /// The effective capture date of each of `regularItems`, in the same
    /// order, without reading a model. A page that reads `regularItems` in
    /// the same pass can zip the two; it checks the counts first.
    func regularEffectiveDates() -> [Date?] {
        if let regularDatesMemo { return regularDatesMemo }
        let dates: [Date?] = regularPIDs.map { (id: PersistentIdentifier) -> Date? in effectiveDateByPID[id] }
        regularDatesMemo = dates
        return dates
    }

    /// The live photos that can stack (no videos, no screenshots), in `items`
    /// order, as the store last read them: the list `PhotoStackModel` would
    /// read from `items` itself, for the same `stackFieldsKey`.
    func liveStackPhotos() -> [StackPhoto] {
        Self.stackPhotos(pids: itemPIDs, byPID: stackPhotoByPID)
    }

    /// `liveStackPhotos()` for a background task to put together: the
    /// closure holds the store's two values as they are now (shared, not
    /// copied) and builds the list when called. On a 50,000-photo library
    /// the list cost about 35 ms of the main thread after each import. While
    /// a closure is held (by the stack model until the detection that puts
    /// the list together ends), the store's next write to its stack-photo
    /// map copies that map once, a few milliseconds at 50,000.
    func liveStackPhotoList() -> @Sendable () -> [StackPhoto] {
        let pids: [PersistentIdentifier] = itemPIDs
        let byPID: [PersistentIdentifier: StackPhoto] = stackPhotoByPID
        return { () -> [StackPhoto] in LibraryStore.stackPhotos(pids: pids, byPID: byPID) }
    }

    nonisolated private static func stackPhotos(pids: [PersistentIdentifier], byPID: [PersistentIdentifier: StackPhoto]) -> [StackPhoto] {
        var result: [StackPhoto] = []
        result.reserveCapacity(pids.count)
        for id in pids {
            if let photo = byPID[id] { result.append(photo) }
        }
        return result
    }

    private func bumpRevisionIfNeeded() {
        let next = measures
        let layout = layoutSum
        if next != applied {
            #if DEBUG
            let parts: [String] = Self.revisionParts(
                next: next,
                applied: applied,
                layout: layout,
                appliedLayout: appliedLayoutSum
            )
            PageProbe.tally("store revision: " + parts.joined(separator: " + "))
            #endif
            let previous: Measures? = applied
            let photosMoved: Bool = next.itemSum != previous?.itemSum || next.itemCount != previous?.itemCount
            let facesMoved: Bool = next.faceSum != previous?.faceSum || next.faceCount != previous?.faceCount
            let placesMoved: Bool = next.placeSum != previous?.placeSum || next.placeCount != previous?.placeCount
            if previous == nil || photosMoved || facesMoved {
                photoFaceRevision &+= 1
                let ids: Set<String>? = (previous == nil || facesMoved) ? nil : pendingPhotoChange
                photoChangeLog.append((revision: photoFaceRevision, ids: ids))
                if photoChangeLog.count > Self.photoChangeLogLength {
                    photoChangeLog.removeFirst(photoChangeLog.count - Self.photoChangeLogLength)
                }
                photoFieldChangeLog.append((revision: photoFaceRevision, ids: previous == nil ? nil : pendingPhotoFieldChange))
                if photoFieldChangeLog.count > Self.photoChangeLogLength {
                    photoFieldChangeLog.removeFirst(photoFieldChangeLog.count - Self.photoChangeLogLength)
                }
            }
            if previous == nil || placesMoved { placeRevision &+= 1 }
            if previous == nil || photosMoved || placesMoved { photoPlaceRevision &+= 1 }
            applied = next
            revision &+= 1
            #if DEBUG
            PageProbe.event("store: revision \(revision) (photos \(photosMoved ? "moved" : "same"), faces \(facesMoved ? "moved" : "same"), places \(placesMoved ? "moved" : "same"))")
            #endif
        }
        // Kept beside `applied`: a batch that only moved `updatedAt` records
        // its measures without a bump, and the next batch must compare
        // against that same layout sum.
        appliedLayoutSum = layout
    }

    #if DEBUG
    /// Debug-only: which inputs of the store's signature moved compared with
    /// the last applied one, for the page probe's tally.
    private static func revisionParts(
        next: Measures,
        applied: Measures?,
        layout: Int,
        appliedLayout: Int
    ) -> [String] {
        guard let applied else { return ["first"] }
        var parts: [String] = []
        let photoLayoutMoved: Bool = layout != appliedLayout
        let photoFieldsMoved: Bool = next.itemSum != applied.itemSum
        let photoCountMoved: Bool = next.itemCount != applied.itemCount
        let facesMoved: Bool = next.faceSum != applied.faceSum || next.faceCount != applied.faceCount
        let placesMoved: Bool = next.placeSum != applied.placeSum || next.placeCount != applied.placeCount
        if photoLayoutMoved { parts.append("photo layout") }
        if photoFieldsMoved && !photoLayoutMoved { parts.append("photo other fields") }
        if photoCountMoved { parts.append("photo count") }
        if facesMoved { parts.append("faces") }
        if placesMoved { parts.append("places") }
        return parts
    }

    #endif
    // MARK: - Per-object hashes

    /// A photo's fields the store hashes and sorts by, each read from the
    /// model once. Reading a model property has a cost of its own (a lock and
    /// a snapshot lookup), and the hashes below share most fields.
    private struct PhotoRead: Equatable {
        let id: String
        let captureDate: Date?
        let effectiveCaptureDate: Date?
        let localDayKey: String?
        let latitude: Double?
        let longitude: Double?
        let tripID: String?
        let placeID: String?
        let kindRaw: String
        let isScreenshot: Bool
        let updatedAt: Date
        let deletedAt: Date?
        let perceptualHash: String?
        let sourceRaw: String

        init(_ item: MediaItem) {
            id = item.id
            captureDate = item.captureDate
            effectiveCaptureDate = item.effectiveCaptureDate
            localDayKey = item.localDayKey
            latitude = item.latitude
            longitude = item.longitude
            tripID = item.tripID
            placeID = item.place?.id
            kindRaw = item.kindRaw
            isScreenshot = item.isScreenshot
            updatedAt = item.updatedAt
            deletedAt = item.deletedAt
            perceptualHash = item.perceptualHash
            sourceRaw = item.sourceRaw
        }

        /// The same fields from the photo replica's record, which reads each
        /// as the model property it is named after.
        nonisolated init(record: PhotoRecord) {
            id = record.id
            captureDate = record.captureDate
            effectiveCaptureDate = record.effectiveCaptureDate
            localDayKey = record.localDayKey
            latitude = record.latitude
            longitude = record.longitude
            tripID = record.tripID
            placeID = record.placeID
            kindRaw = record.kindRaw
            isScreenshot = record.isScreenshot
            updatedAt = record.updatedAt
            deletedAt = record.deletedAt
            perceptualHash = record.perceptualHash
            sourceRaw = record.sourceRaw
        }

        /// Everything pages group or filter by for one photo. `isFavorite` is
        /// left out on purpose: it walks a relation for every photo, and
        /// `setFavorite` already changes `updatedAt`. `sourceRaw` is in: an
        /// import that claims a synced photo changes it, and gives the photo
        /// its title, without changing `updatedAt`.
        nonisolated var hash: Int {
            var hasher = Hasher()
            hasher.combine(id)
            hasher.combine(effectiveCaptureDate)
            hasher.combine(localDayKey)
            hasher.combine(latitude)
            hasher.combine(longitude)
            hasher.combine(tripID)
            hasher.combine(placeID)
            hasher.combine(kindRaw)
            hasher.combine(isScreenshot)
            hasher.combine(updatedAt)
            hasher.combine(deletedAt)
            hasher.combine(sourceRaw)
            return hasher.finalize()
        }

        /// The same fields as `hash` without `updatedAt` and `sourceRaw`: the
        /// layout a page groups by, and nothing that a favorite or a rename
        /// moves.
        nonisolated var layoutHash: Int {
            var hasher = Hasher()
            hasher.combine(id)
            hasher.combine(effectiveCaptureDate)
            hasher.combine(localDayKey)
            hasher.combine(latitude)
            hasher.combine(longitude)
            hasher.combine(tripID)
            hasher.combine(placeID)
            hasher.combine(kindRaw)
            hasher.combine(isScreenshot)
            hasher.combine(deletedAt)
            return hasher.finalize()
        }

        /// What `LibraryStore.stackFields(of:)` gives for the same model.
        nonisolated var stackFields: StackFields {
            LibraryStore.stackFields(
                id: id,
                captureDate: effectiveCaptureDate,
                perceptualHash: perceptualHash,
                kindRaw: kindRaw,
                isScreenshot: isScreenshot,
                deletedAt: deletedAt,
                wantsPhoto: true
            )
        }

        nonisolated var keys: PhotoKeys {
            PhotoKeys(id: id, captureDate: captureDate, deletedAt: deletedAt, isScreenshot: isScreenshot)
        }
    }

    /// The fields `PhotoStackModel.key(of:)` combines, so a page can tell
    /// whether the stacks would detect the same thing without walking the
    /// library. `perceptualHash` is the field no other sum here covers: it
    /// arrives after import, and a burst only folds once it is there.
    nonisolated static func stackFieldsHash(of item: MediaItem) -> Int {
        stackFields(of: item, wantsPhoto: false).hash
    }

    /// A photo's stack hash and what the stacks fold it by, from one read of
    /// its fields; `photo` is nil for a video or a screenshot (and when not
    /// wanted).
    struct StackFields {
        let hash: Int
        let photo: StackPhoto?
        /// The photo's effective capture date, read with the other fields.
        let captureDate: Date?
    }

    nonisolated static func stackFields(of item: MediaItem, wantsPhoto: Bool = true) -> StackFields {
        stackFields(
            id: item.id,
            captureDate: item.effectiveCaptureDate,
            perceptualHash: item.perceptualHash,
            kindRaw: item.kindRaw,
            isScreenshot: item.isScreenshot,
            deletedAt: item.deletedAt,
            wantsPhoto: wantsPhoto
        )
    }

    /// The same from fields already read.
    nonisolated static func stackFields(
        id: String,
        captureDate: Date?,
        perceptualHash: String?,
        kindRaw: String,
        isScreenshot: Bool,
        deletedAt: Date?,
        wantsPhoto: Bool
    ) -> StackFields {
        var hasher = Hasher()
        hasher.combine(id)
        hasher.combine(captureDate)
        hasher.combine(perceptualHash)
        hasher.combine(kindRaw)
        hasher.combine(isScreenshot)
        hasher.combine(deletedAt)
        let hash: Int = hasher.finalize()
        // The same rule as `PhotoStackModel`: no videos, no screenshots.
        let kind: MediaKind = MediaKind(rawValue: kindRaw) ?? .photo
        guard wantsPhoto, kind != .video, !isScreenshot else {
            return StackFields(hash: hash, photo: nil, captureDate: captureDate)
        }
        let photo = StackPhoto(
            id: id,
            captureDate: captureDate,
            perceptualHash: StackPhoto.hash(fromHex: perceptualHash)
        )
        return StackFields(hash: hash, photo: photo, captureDate: captureDate)
    }

    /// The face's fields the people surfaces read, each read once.
    private static func facts(of face: FaceObservation) -> FaceFacts {
        FaceFacts(
            id: face.id,
            mediaID: face.mediaID,
            personID: face.personID,
            clusterID: face.clusterID,
            confirmed: face.confirmed,
            assignmentSource: face.assignmentSource,
            quality: face.quality
        )
    }

    nonisolated private static func hash(of face: FaceFacts) -> Int {
        var hasher = Hasher()
        hasher.combine(face.id)
        hasher.combine(face.mediaID)
        hasher.combine(face.personID)
        hasher.combine(face.clusterID)
        hasher.combine(face.confirmed)
        hasher.combine(face.assignmentSource)
        return hasher.finalize()
    }

    private static func hash(of place: Place) -> Int {
        PlaceRead(place).hash
    }

    /// A place's fields as the store hashes them, read once. The photo facts
    /// cache builds a place's `LibraryPlaceFacts` from the same read and
    /// keeps its hash beside them, so a place whose hash here differs from
    /// that one is read again: a field `facts` reads is a field `hash` covers.
    struct PlaceRead {
        let id: String
        let name: String
        let correctedName: String?
        let latitude: Double?
        let longitude: Double?
        let parentID: String?
        let updatedAt: Date

        @MainActor
        init(_ place: Place) {
            id = place.id
            name = place.name
            correctedName = place.correctedName
            latitude = place.latitude
            longitude = place.longitude
            parentID = place.parent?.id
            updatedAt = place.updatedAt
        }

        nonisolated init(record: PlaceRecord) {
            id = record.id
            name = record.name
            correctedName = record.correctedName
            latitude = record.latitude
            longitude = record.longitude
            parentID = record.parentID
            updatedAt = record.updatedAt
        }

        nonisolated var hash: Int {
            var hasher = Hasher()
            hasher.combine(id)
            hasher.combine(name)
            hasher.combine(correctedName)
            hasher.combine(latitude)
            hasher.combine(longitude)
            hasher.combine(parentID)
            hasher.combine(updatedAt)
            return hasher.finalize()
        }

        /// `LibraryPlaceFacts(place:)`, from this read.
        var facts: LibraryPlaceFacts {
            LibraryPlaceFacts(
                name: name,
                ownName: PlaceDisplayName.ownName(name: name, placeID: id, correctedName: correctedName),
                parentID: parentID
            )
        }
    }
}

private extension Array {
    func chunked(every size: Int) -> [[Element]] {
        guard size > 0, count > size else { return isEmpty ? [] : [self] }
        var chunks: [[Element]] = []
        chunks.reserveCapacity((count + size - 1) / size)
        var start = 0
        while start < count {
            chunks.append(Array(self[start..<Swift.min(start + size, count)]))
            start += size
        }
        return chunks
    }
}
