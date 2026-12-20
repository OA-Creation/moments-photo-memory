// not-high-risk: a copy of the store kept in memory; the launch snapshot it writes has its format in ReplicaSnapshotFile.swift (high-risk), and one that does not fit is dropped
import Foundation
import Observation
import QuartzCore
import SwiftData

/// Hands a value to a background task, which takes it out or lets it go,
/// so the last reference to it (a whole copy: tens of thousands of records)
/// is not dropped on the main thread, as a closure that captured the value
/// would drop it when its task ends there. Only the task touches it after
/// it is handed over.
private final class HandOff<Value>: @unchecked Sendable {
    private var value: Value?
    init(_ value: Value?) { self.value = value }
    func take() -> Value? {
        defer { value = nil }
        return value
    }
    func release() { value = nil }
}

/// Saves to the replica's container, noted on the thread that made them as
/// `ModelContext.didSave` is posted, before that save returns. The main
/// thread takes them out before it answers anything, so it never waits for
/// the main queue to reach another observer before it knows of a save.
private final class SaveInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [SavedChanges] = []

    func post(_ changes: SavedChanges) {
        lock.lock()
        pending.append(changes)
        lock.unlock()
    }

    func takeAll() -> [SavedChanges] {
        lock.lock()
        defer {
            pending = []
            lock.unlock()
        }
        return pending
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pending.isEmpty
    }
}

/// A dictionary kept in 64 smaller ones, chosen by the key's hash. A copy
/// shares them all, and a change then copies only the one it lands in: when
/// a page holds a snapshot of 50,000 records, a save of one photo copies
/// some 800 of them on the main thread, not all 50,000. Each shard keeps
/// its values in one dense array, so a large value takes no room in the
/// hash table's empty slots (a dictionary keeps a value's room in every
/// slot, used or not). Lookups cost one more hash.
struct ShardedTable<Key: Hashable & Sendable, Value: Sendable>: Sendable, Sequence {
    fileprivate struct Shard: Sendable {
        /// Where each key's value is in `values` (and the key in `keys`).
        var slots: [Key: Int] = [:]
        var keys: [Key] = []
        var values: [Value] = []
    }

    struct Iterator: IteratorProtocol {
        fileprivate let shards: [Shard]
        fileprivate var shard: Int = 0
        fileprivate var slot: Int = 0

        fileprivate init(_ shards: [Shard]) { self.shards = shards }

        mutating func next() -> (key: Key, value: Value)? {
            while shard < shards.count {
                if slot < shards[shard].keys.count {
                    defer { slot += 1 }
                    return (shards[shard].keys[slot], shards[shard].values[slot])
                }
                shard += 1
                slot = 0
            }
            return nil
        }
    }

    private static var shardCount: Int { 64 }
    private var shards: [Shard] = Array(repeating: Shard(), count: 64)
    private(set) var count: Int = 0

    // `hashValue` is the same for a key for as long as the app runs, which
    // is as long as a table lives.
    private static func shard(of key: Key) -> Int {
        Int(UInt(bitPattern: key.hashValue) % UInt(shardCount))
    }

    var isEmpty: Bool { count == 0 }

    subscript(key: Key) -> Value? {
        get {
            let shard: Int = Self.shard(of: key)
            guard let slot = shards[shard].slots[key] else { return nil }
            return shards[shard].values[slot]
        }
        set {
            guard let newValue else {
                removeValue(forKey: key)
                return
            }
            let shard: Int = Self.shard(of: key)
            if let slot = shards[shard].slots[key] {
                shards[shard].values[slot] = newValue
            } else {
                insert(newValue, for: key, in: shard)
            }
        }
    }

    /// Changes the value at `key` in place, starting from `defaultValue`
    /// when there is none.
    mutating func update(_ key: Key, default defaultValue: @autoclosure () -> Value, _ change: (inout Value) -> Void) {
        let shard: Int = Self.shard(of: key)
        if let slot = shards[shard].slots[key] {
            change(&shards[shard].values[slot])
        } else {
            var value: Value = defaultValue()
            change(&value)
            insert(value, for: key, in: shard)
        }
    }

    @discardableResult
    mutating func removeValue(forKey key: Key) -> Value? {
        let shard: Int = Self.shard(of: key)
        guard let slot = shards[shard].slots.removeValue(forKey: key) else { return nil }
        let removed: Value = shards[shard].values[slot]
        let last: Int = shards[shard].values.count - 1
        if slot != last {
            // The last value moves into the hole.
            let moved: Key = shards[shard].keys[last]
            shards[shard].keys[slot] = moved
            shards[shard].values[slot] = shards[shard].values[last]
            shards[shard].slots[moved] = slot
        }
        shards[shard].keys.removeLast()
        shards[shard].values.removeLast()
        count -= 1
        return removed
    }

    private mutating func insert(_ value: Value, for key: Key, in shard: Int) {
        shards[shard].slots[key] = shards[shard].values.count
        shards[shard].keys.append(key)
        shards[shard].values.append(value)
        count += 1
    }

    /// Room for about `capacity` values in the shards' arrays, so a full
    /// read does not grow them as it goes (the small key maps still grow).
    mutating func reserveCapacity(_ capacity: Int) {
        let each: Int = capacity / Self.shardCount + capacity / (Self.shardCount * 8) + 1
        for index in shards.indices {
            shards[index].keys.reserveCapacity(each)
            shards[index].values.reserveCapacity(each)
        }
    }

    func makeIterator() -> Iterator { Iterator(shards) }
}

/// The replica's tables and the lookups built from them: made in the
/// background by a full read, kept up to date on the main thread after it,
/// and handed to pages as a `ReplicaSnapshot` to build from off the main
/// thread. A value: a copy is never changed by later saves.
struct ReplicaTables: Sendable {
    // The tables as large as the library are kept in shards, so a save
    // while a page holds a snapshot copies a small part of them.

    /// Every photo row's record, deleted ones included.
    fileprivate(set) var recordByRow = ShardedTable<PersistentIdentifier, PhotoRecord>()
    fileprivate(set) var rowsByID = ShardedTable<String, Set<PersistentIdentifier>>()
    /// The photos at each place, by the place's row: a place deleted reads
    /// them again. (A renamed one does not: their names are in the place
    /// table.)
    fileprivate(set) var photosByPlaceRow: [PersistentIdentifier: Set<PersistentIdentifier>] = [:]
    /// The photos each override, favorite, tag link, tag or memory row was
    /// read into.
    fileprivate(set) var photosByRelatedRow: [PersistentIdentifier: Set<PersistentIdentifier>] = [:]
    /// Every memory row's record.
    fileprivate(set) var memoryByRow: [PersistentIdentifier: MemoryRecord] = [:]
    fileprivate(set) var memoryRowsByPhotoRow: [PersistentIdentifier: Set<PersistentIdentifier>] = [:]
    /// Every face row's record.
    fileprivate(set) var faceByRow = ShardedTable<PersistentIdentifier, FaceRecord>()
    /// The small tables, each read whole: every place, chapter and tag.
    fileprivate(set) var placeTable = PlaceTable()
    fileprivate(set) var tripByID: [String: TripRecord] = [:]
    fileprivate(set) var tagByID: [String: TagRecord] = [:]

    /// The record of the one live photo with this string id. Nil when none
    /// is live, or when two live rows share the id: then which one the
    /// store lists is its own choice.
    func record(for id: String) -> PhotoRecord? {
        liveRow(for: id).flatMap { (row: PersistentIdentifier) -> PhotoRecord? in recordByRow[row] }
    }

    /// The row of the one live photo with this string id, under the same
    /// rule as `record(for:)`.
    func liveRow(for id: String) -> PersistentIdentifier? {
        guard let rows = rowsByID[id] else { return nil }
        var found: PersistentIdentifier?
        for row in rows {
            guard let record = recordByRow[row], !record.isDeleted else { continue }
            if found != nil { return nil }
            found = row
        }
        return found
    }

    /// The photo's place names, from its override and the place table.
    func placeNames(of record: PhotoRecord) -> PhotoPlaceNames {
        PhotoPlaceNames(
            placeOverrideName: record.placeOverrideName,
            place: record.placeRow.flatMap { (row: PersistentIdentifier) -> PlaceRecord? in placeTable.byRow[row] }
        )
    }

    /// The memories the live photo with this id lists (`MediaItem.memories`),
    /// in no particular order.
    func memories(ofPhoto id: String) -> [MemoryRecord] {
        guard let row = liveRow(for: id) else { return [] }
        return memories(ofPhotoRow: row)
    }

    /// The memories the photo at this row lists, in no particular order.
    func memories(ofPhotoRow photoRow: PersistentIdentifier) -> [MemoryRecord] {
        guard let rows = memoryRowsByPhotoRow[photoRow] else { return [] }
        return rows.compactMap { (row: PersistentIdentifier) -> MemoryRecord? in memoryByRow[row] }
    }

    fileprivate mutating func set(_ record: PhotoRecord, at row: PersistentIdentifier) {
        if let old = recordByRow[row] {
            // Most saves change a field, not what the record links to: then
            // only its own table is touched (and, while a page holds a
            // snapshot, only that table is copied).
            if old.id == record.id && old.placeRow == record.placeRow && old.relatedRows == record.relatedRows {
                recordByRow[row] = record
                return
            }
            unlink(old, at: row)
        }
        recordByRow[row] = record
        rowsByID.update(record.id, default: []) { (rows: inout Set<PersistentIdentifier>) in _ = rows.insert(row) }
        if let place = record.placeRow { photosByPlaceRow[place, default: []].insert(row) }
        for related in record.relatedRows { photosByRelatedRow[related, default: []].insert(row) }
    }

    fileprivate mutating func remove(_ row: PersistentIdentifier) -> PhotoRecord? {
        guard let old = recordByRow.removeValue(forKey: row) else { return nil }
        unlink(old, at: row)
        return old
    }

    private mutating func unlink(_ record: PhotoRecord, at row: PersistentIdentifier) {
        Self.take(row, from: record.id, in: &rowsByID)
        if let place = record.placeRow { Self.take(row, from: place, in: &photosByPlaceRow) }
        for related in record.relatedRows { Self.take(row, from: related, in: &photosByRelatedRow) }
    }

    /// Sets a memory's record; returns the one it replaced.
    @discardableResult
    fileprivate mutating func setMemory(_ memory: MemoryRecord, at row: PersistentIdentifier) -> MemoryRecord? {
        let old: MemoryRecord? = removeMemory(row)
        memoryByRow[row] = memory
        if let photoRow = memory.photoRow { memoryRowsByPhotoRow[photoRow, default: []].insert(row) }
        return old
    }

    fileprivate mutating func removeMemory(_ row: PersistentIdentifier) -> MemoryRecord? {
        guard let old = memoryByRow.removeValue(forKey: row) else { return nil }
        if let photoRow = old.photoRow { Self.take(row, from: photoRow, in: &memoryRowsByPhotoRow) }
        return old
    }

    private static func take<Key: Hashable>(_ row: PersistentIdentifier, from key: Key, in map: inout [Key: Set<PersistentIdentifier>]) {
        map[key]?.remove(row)
        if map[key]?.isEmpty == true { map[key] = nil }
    }

    private static func take<Key: Hashable & Sendable>(_ row: PersistentIdentifier, from key: Key, in map: inout ShardedTable<Key, Set<PersistentIdentifier>>) {
        // Taken out first, so the set is not shared while it changes.
        guard var rows = map.removeValue(forKey: key) else { return }
        rows.remove(row)
        if !rows.isEmpty { map[key] = rows }
    }
}

/// Every table at one generation, for a page to build from off the main
/// thread. `PhotoReplica.changes(since:)` then says what changed after it.
struct ReplicaSnapshot: Sendable {
    let generation: Int
    let tables: ReplicaTables
}

/// What changed between two generations.
struct ReplicaChanges: Sendable, Equatable {
    /// Photos whose record or memories changed (new and gone ones too).
    var photoIDs: Set<String> = []
    /// Faces whose record changed (new and gone ones too).
    var faceIDs: Set<String> = []
    /// Whether the place, chapter or tag table changed. A renamed place
    /// changes no photo record: the names of every photo there (and under
    /// it) change with the place table.
    var placesChanged = false
    var tripsChanged = false
    var tagsChanged = false

    var isEmpty: Bool { photoIDs.isEmpty && faceIDs.isEmpty && !placesChanged && !tripsChanged && !tagsChanged }

    mutating func formUnion(_ other: ReplicaChanges) {
        photoIDs.formUnion(other.photoIDs)
        faceIDs.formUnion(other.faceIDs)
        placesChanged = placesChanged || other.placesChanged
        tripsChanged = tripsChanged || other.tripsChanged
        tagsChanged = tagsChanged || other.tagsChanged
    }
}

/// How many saves to each small table were noted, or are in the tables.
private struct SmallTableMarks: Equatable, Sendable {
    var places = 0
    var trips = 0
    var tags = 0
}

/// What a full read brought back.
private struct ReplicaFullRead: Sendable {
    let tables: ReplicaTables
    let rows: Int
    /// What differs from the tables before the read; nil when there were
    /// none to compare with.
    let changes: ReplicaChanges?
    let failed: Bool
    /// Prepared store hydration built off the main thread for the first read
    /// when `LibraryStore` deferred its startup load.
    let hydration: LibraryStore.InitialHydration?
}

/// What one background read brought back.
private struct ReplicaRowsRead: Sendable {
    let found: [PersistentIdentifier: PhotoRecord]
    let gone: [PersistentIdentifier]
    let memoriesFound: [PersistentIdentifier: MemoryRecord]
    let memoriesGone: [PersistentIdentifier]
    let facesFound: [PersistentIdentifier: FaceRecord]
    let facesGone: [PersistentIdentifier]
    /// A large face batch is patched into a copy off the main thread.
    let facePatch: (table: ShardedTable<PersistentIdentifier, FaceRecord>, ids: Set<String>)?
    let faceCount: Int
    /// A fetch failed: what it would have found is unknown.
    let failed: Bool
    /// The small tables asked for.
    let small: SmallTablesRead
}

/// A read-only copy of the library as plain records, kept up to date off
/// the main thread: one `PhotoRecord` per photo, one `MemoryRecord` per
/// memory, one `FaceRecord` per face, and small tables of every place,
/// chapter and tag. Each save's changed rows (and the photos of a changed
/// override, favorite, tag link or memory) are read again in the background
/// and swapped in on the main thread in one step; a small table with a save
/// is read again whole. A photo's place names come from the place table, so
/// renaming a place reads only that table.
///
/// It only ever answers for what it knows to be current: while a photo
/// waits to be read again, or anything waits that it cannot place yet (a
/// new row, or a memory, favorite, tag link or override that may have
/// moved), `record(for:)` says nil and `snapshot()` says nil (and a small
/// table with a save waiting says nil), and the caller reads
/// the models, as before. It follows saved state: an edit not saved yet
/// shows in the model first. A save is noted while it is being made, on
/// whichever thread makes it, so from the moment it returns the rows it
/// wrote are not answered until they are read again.
///
/// One owner: the pages only read it. A page that needs a field it does not
/// have asks for the field to be added here, so the records stay one
/// definition with one set of rules for when they go stale.
@MainActor
@Observable
final class PhotoReplica {
    /// The setting `isEnabled` reads (and the iPhone app registers as on).
    nonisolated static let defaultsKey = "MomentsPhotoReplica"

    /// On by default in both Debug and Release builds (except the unit-test
    /// host, where tests opt in); `-MomentsPhotoReplica NO` or `YES` switches
    /// it, so one build can measure both ways.
    static var isEnabled: Bool = {
        #if DEBUG
        if UnitTestHostDelegate.isUnitTestHost { return false }
        let byDefault: Bool = true
        #else
        let byDefault: Bool = true
        #endif
        // A launch argument arrives as the string "NO"; `bool(forKey:)` reads it.
        let defaults: UserDefaults = UserDefaults.standard
        return defaults.object(forKey: defaultsKey) == nil ? byDefault : defaults.bool(forKey: defaultsKey)
    }()

    /// More non-face rows than this to read at once: everything is read again
    /// instead, as swapping a full read in costs the main thread one
    /// assignment, and patching this many records in costs it far more.
    /// (A variable so tests can make it small.)
    static var fullReadThreshold = 5_000

    /// At most this many photo and face ids in the change log in all. A
    /// user asking further back is told anything may have changed, and
    /// reads everything again, which costs it about as much as this many.
    static var changeLogLimit = 20_000

    /// Whether the replica keeps its photo records in a file beside the
    /// store and starts from it at the next launch (`ReplicaSnapshotFile`).
    /// Off in the unit-test host except where a test turns it on.
    static var usesSnapshot: Bool = {
        #if DEBUG
        return !UnitTestHostDelegate.isUnitTestHost
        #else
        return true
        #endif
    }()
    /// A snapshot is written once no photo record changed for this long,
    /// and at most this often (writing one costs a fraction of a second
    /// off the main thread at 50,000 photos).
    static var snapshotQuietSeconds: Double = 10
    static var snapshotIntervalSeconds: Double = 60
    /// Started from a snapshot, everything (faces too) is read this much
    /// later to check it, out of the way of the launch.
    static var snapshotCheckDelaySeconds: Double = 5
    /// A snapshot is not written while the store's history holds a save
    /// that could change a photo record from less than this long before
    /// its tables were taken: that save's notice may not have reached the
    /// replica yet, and the snapshot would claim a save its tables lack.
    static var snapshotSettleSeconds: Double = 5
    /// More transactions than this since a snapshot was written, and the
    /// next launch writes it again even if no photo changed.
    static let snapshotHistoryLimit = 500

    #if DEBUG
    /// Tests save something at these moments, off the main thread: after
    /// the snapshot read at launch has listed the photo rows, and before a
    /// snapshot being written reads the history.
    nonisolated(unsafe) static var afterSnapshotRowsListed: (@Sendable (ModelContainer) -> Void)?
    nonisolated(unsafe) static var beforeSnapshotMade: (@Sendable (ModelContainer) -> Void)?
    #endif

    /// The build that runs (its version and when its executable was made)
    /// and the system it runs on. A snapshot written by another build, which
    /// may read photos differently, or under another system, which may list
    /// them in another order, is dropped.
    nonisolated static let buildStamp: String = {
        let info: [String: Any] = Bundle.main.infoDictionary ?? [:]
        let version: String = (info["CFBundleShortVersionString"] as? String ?? "?") + " (" + (info["CFBundleVersion"] as? String ?? "?") + ")"
        var made: String = "?"
        if let executable = Bundle.main.executableURL,
           let date = try? executable.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            made = String(Int(date.timeIntervalSince1970))
        }
        return version + " @" + made + " on " + ProcessInfo.processInfo.operatingSystemVersionString
    }()

    /// Beside the store: `<store file>.replica`. Nil for a store in memory.
    nonisolated static func snapshotURL(for container: ModelContainer) -> URL? {
        guard let configuration = container.configurations.first, !configuration.isStoredInMemoryOnly else { return nil }
        let store: URL = configuration.url
        guard store.isFileURL, store.path != "/dev/null" else { return nil }
        return store.deletingLastPathComponent().appending(path: store.lastPathComponent + ".replica")
    }

    /// Marks the rebuildable replica snapshot (and any companion WAL/SHM files)
    /// as excluded from Time Machine and device backups.
    nonisolated static func excludeSnapshotFromBackup(at url: URL) {
        let candidates: [URL] = [
            url,
            URL(fileURLWithPath: url.path + "-wal"),
            URL(fileURLWithPath: url.path + "-shm")
        ]
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
            var mutable = candidate
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutable.setResourceValues(values)
        }
    }

    /// Moves each time records are swapped in.
    private(set) var generation = 0
    /// True once the first full read is in.
    private(set) var isReady = false
    /// Told the photos the full read that checks a snapshot found different
    /// from what was answered from it. No save says they changed, so what
    /// was kept from those answers (the store's caches of photo facts)
    /// learns it here.
    @ObservationIgnored var onSnapshotCorrected: (@MainActor (Set<String>) -> Void)?
    /// When `LibraryStore` defers its startup load to the replica, the first
    /// snapshot or full read prepares the store's maps and sorted lanes off
    /// the main thread and hands them over here right when the tables swap in.
    @ObservationIgnored var preparesInitialHydration = false
    @ObservationIgnored var onInitialHydration: (@MainActor (LibraryStore.InitialHydration?) -> Void)?

    @ObservationIgnored private var container: ModelContainer?
    @ObservationIgnored private let inbox = SaveInbox()
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var tables = ReplicaTables()
    /// Photos (by row) to read again, and new rows to read.
    @ObservationIgnored private var dirtyRows: Set<PersistentIdentifier> = []
    /// The string ids of known photos that wait to be read again (noted or
    /// being read), answered with nil meanwhile.
    @ObservationIgnored private var dirtyIDs: Set<String> = []
    /// Memory and face rows to read again.
    @ObservationIgnored private var dirtyMemoryRows: Set<PersistentIdentifier> = []
    @ObservationIgnored private var dirtyFaceRows: Set<PersistentIdentifier> = []
    /// The face rows a rows read in flight is reading: their records are
    /// the old ones until it is in.
    @ObservationIgnored private var faceRowsInFlight: Set<PersistentIdentifier> = []
    /// Overrides, favorites, tag links and memories saved that no known
    /// photo was read with: their photo (or an override's place) is found
    /// in the background. Every photo is answered with nil meanwhile, as any
    /// could be the one.
    @ObservationIgnored private var unplacedRows: Set<PersistentIdentifier> = []
    /// Overrides, favorites and tag links saved that a known photo was read
    /// with: that photo is read again, and so is the photo each is under
    /// now, in case it moved. (A memory's photo is read with the memory
    /// itself.)
    @ObservationIgnored private var relatedToLocate: Set<PersistentIdentifier> = []
    /// The read in flight reads memories, favorites, overrides or tag links
    /// that may now be under a photo they were not read with: as while they
    /// wait, nothing is answered until it is in.
    @ObservationIgnored private var readLocatesRows = false
    /// The read in flight reads photos, memories or a small table, not only
    /// faces: it may bring a photo row not known yet.
    @ObservationIgnored private var readTouchesPhotos = false
    /// Saves to places (and place overrides), chapters and tags noted, and
    /// how many of them the small tables were read after: a table is
    /// answered only while the two agree.
    @ObservationIgnored private var smallNoted = SmallTableMarks()
    @ObservationIgnored private var smallRead = SmallTableMarks()
    /// Everything should be read again.
    @ObservationIgnored private var needsFullRead = false
    /// Any photo may have changed without the replica knowing which (a save
    /// that could not say what it touched, a read that failed, a row not
    /// placed yet when a full read started): nothing is answered until a
    /// full read that started after it is in. A full read started only
    /// because many known rows changed leaves the others answered.
    @ObservationIgnored private var everythingUncertain = false
    /// Moves with each such event, so a full read can tell whether one came
    /// while it ran.
    @ObservationIgnored private var uncertainEpoch = 0
    /// Places deleted and related rows saved while a read ran: the read may
    /// have made links to them the tables did not have when they were
    /// noted, so the photos they reach in the new tables are read again
    /// after it.
    @ObservationIgnored private var placesNotedDuringRead: Set<PersistentIdentifier> = []
    @ObservationIgnored private var relatedNotedDuringRead: Set<PersistentIdentifier> = []
    @ObservationIgnored private var reading: Task<Void, Never>?
    /// When the oldest change still waiting was noted.
    @ObservationIgnored private var oldestChangeAt: CFTimeInterval?
    /// What each recent generation changed, newest last.
    @ObservationIgnored private var changeLog: [(generation: Int, changes: ReplicaChanges)] = []
    /// `changes(since:)` can answer from this generation on.
    @ObservationIgnored private var logStart = 0
    /// The ids in the change log, counted.
    @ObservationIgnored private var changeLogCount = 0
    /// A scan can change more faces in one save than the whole log holds.
    /// Photo-only readers still need the much smaller photo delta. The sets
    /// share storage with the complete log while both keep a generation.
    @ObservationIgnored private var photoLog: [(generation: Int, ids: Set<String>)] = []
    @ObservationIgnored private var photoLogStart = 0
    @ObservationIgnored private var photoLogCount = 0

    /// Where the snapshot is written and read; nil when none is kept.
    @ObservationIgnored private var snapshotURL: URL?
    /// The newest history transaction the snapshot last written or read is
    /// current as of: the next one reads the history after it.
    @ObservationIgnored private var historyToken: DefaultHistoryToken?
    /// A snapshot is being read, or the tables came from one, and no full
    /// read is in since: which photo each override, favorite, tag link, tag
    /// and memory row was read into is not known, so a save to one could
    /// make any photo stale, and nothing is answered until a full read that
    /// started after it is in.
    @ObservationIgnored private var relatedRowsUnknown = false
    /// The tables came from a snapshot and no full read is in since: no
    /// face is read yet, so `isCurrent` is false.
    @ObservationIgnored private var facesUnread = false
    /// The next full read is wanted only to check a snapshot.
    @ObservationIgnored private var checkingSnapshot = false
    /// The read in flight reads everything.
    @ObservationIgnored private var readIsFull = false
    @ObservationIgnored private var snapshotWriting: Task<Void, Never>?
    /// True while `snapshotWriting` is sleeping on the long `snapshotIntervalSeconds`
    /// throttle (for metadata-only edits), so a subsequent photo insert/delete
    /// can wake it without cancelling an in-progress write.
    @ObservationIgnored private var snapshotWaitingForInterval = false
    /// Moves each time photo records change; a snapshot is due while it is
    /// not where it was when the last one was written (or read).
    @ObservationIgnored private var photoChanges = 0
    @ObservationIgnored private var photoChangesWritten = 0
    /// Number of photos in the snapshot currently on disk, if any.
    @ObservationIgnored private var photoCountWritten: Int?
    @ObservationIgnored private var lastPhotoChangeAt: CFTimeInterval = 0
    @ObservationIgnored private var lastSnapshotAttemptAt: CFTimeInterval?
    /// Counts saves noted that could change a photo record: a snapshot
    /// whose history position was read after one of them may be ahead of
    /// its tables, so it is not written.
    @ObservationIgnored private var photoSavesNoted = 0

    #if DEBUG
    /// For tests and the probe.
    @ObservationIgnored private(set) var fullReads = 0
    @ObservationIgnored private(set) var rowsRead = 0
    /// Main-thread time the last read of changed rows took to swap in.
    @ObservationIgnored private(set) var lastSwapInSeconds: Double = 0
    /// Tests hold a finished read here, before it is swapped in, to save
    /// something while it is in flight.
    @ObservationIgnored var holdsReads = false
    @ObservationIgnored private(set) var heldReads = 0
    @ObservationIgnored private(set) var snapshotsRead = 0
    @ObservationIgnored private(set) var snapshotsWritten = 0
    @ObservationIgnored private(set) var snapshotsDropped = 0
    @ObservationIgnored private(set) var lastSnapshotDropReason: String?
    /// The error behind the last drop, when one did; for tests only (it
    /// may name a path).
    @ObservationIgnored private(set) var lastSnapshotDropDetail: String?
    /// Why the last snapshot write did not happen; for tests.
    @ObservationIgnored private(set) var lastSnapshotWriteFailure: String?

    private func waitWhileHeld() async {
        guard holdsReads else { return }
        heldReads += 1
        while holdsReads { try? await Task.sleep(for: .milliseconds(10)) }
    }
    #endif

    // MARK: Answering

    /// The photo's record, or nil when it is not known to be current. Nil
    /// for every photo while a memory, favorite, tag link or override waits
    /// to be read: it may now belong to a photo it was not read with, and which
    /// one is known only once it is read.
    func record(for id: String) -> PhotoRecord? {
        guard answersRecords, !dirtyIDs.contains(id) else { return nil }
        return tables.record(for: id)
    }

    /// The record of this photo row, under the same rule as
    /// `record(for:)`. For a caller holding the model: when two rows share
    /// a string id (possible through sync, and briefly while a new row
    /// waits to be read), this is the record of the row it holds.
    func record(at row: PersistentIdentifier) -> PhotoRecord? {
        guard answersRecords, let record = tables.recordByRow[row], !record.isDeleted, !dirtyIDs.contains(record.id) else {
            return nil
        }
        return record
    }

    /// The record of this photo row, a photo in Recently Deleted included,
    /// or nil when it is not known to be current: the same rule as
    /// `record(at:)`. For `LibraryStore`, which lists the trash too and
    /// registers a row it has not seen from its record instead of fetching
    /// the row's values on the main thread.
    func currentRecord(at row: PersistentIdentifier) -> PhotoRecord? {
        guard answersRecords, let record = tables.recordByRow[row], !dirtyIDs.contains(record.id) else { return nil }
        return record
    }

    /// The record of this face row, or nil when it is not known to be
    /// current: before the faces are read (also after starting from a
    /// snapshot, which holds none), while a save to this face waits or is
    /// being read, and while a full read runs (it started from saves whose
    /// rows it no longer lists as waiting). For `LibraryStore`, which
    /// registers a face row it has not seen from its record instead of
    /// fetching the row on the main thread.
    func currentFaceRecord(at row: PersistentIdentifier) -> FaceRecord? {
        takeSaves()
        guard isReady, !everythingUncertain, !facesUnread, !readIsFull, !dirtyFaceRows.contains(row),
              !faceRowsInFlight.contains(row) else { return nil }
        return tables.faceByRow[row]
    }

    /// Whether `record(for:)` answers for the photos not waiting to be read
    /// themselves: false while it answers none (before the first read, or
    /// while a memory, favorite, tag link or override waits that any photo
    /// could be under). A caller reading many photos can ask this first to
    /// skip asking photo by photo while it is false; `record(for:)` still
    /// asks it for every photo, as a save can be noted between two photos.
    var answersRecords: Bool {
        takeSaves()
        return isReady && !everythingUncertain && !readLocatesRows && unplacedRows.isEmpty && relatedToLocate.isEmpty
            && dirtyMemoryRows.isEmpty
    }

    /// Every place by id, or nil while a save to a place or a place
    /// override waits to be read.
    func places() -> [String: PlaceRecord]? {
        guard placeTableIsCurrent else { return nil }
        return tables.placeTable.byID
    }

    /// The whole place table (by row and by id), or nil while a save to a
    /// place or a place override waits to be read.
    func placeTable() -> PlaceTable? {
        guard placeTableIsCurrent else { return nil }
        return tables.placeTable
    }

    /// A record's place names, or nil while a save to a place or a place
    /// override waits to be read.
    func placeNames(of record: PhotoRecord) -> PhotoPlaceNames? {
        guard placeTableIsCurrent else { return nil }
        return tables.placeNames(of: record)
    }

    private var placeTableIsCurrent: Bool {
        takeSaves()
        return isReady && !everythingUncertain && smallNoted.places == smallRead.places
    }

    /// Every chapter by id, or nil while a save to a chapter waits to be read.
    func trips() -> [String: TripRecord]? {
        takeSaves()
        guard isReady, !everythingUncertain, smallNoted.trips == smallRead.trips else { return nil }
        return tables.tripByID
    }

    /// Every tag by id, or nil while a save to a tag waits to be read.
    func tags() -> [String: TagRecord]? {
        takeSaves()
        guard isReady, !everythingUncertain, smallNoted.tags == smallRead.tags else { return nil }
        return tables.tagByID
    }

    /// True while every record the replica holds is current: nothing waits
    /// and no read is in flight (a read in flight may bring a new row).
    /// False after starting from a snapshot until the full read that
    /// follows it is in, as faces are not in a snapshot.
    var isCurrent: Bool {
        takeSaves()
        return isReady && reading == nil && !everythingUncertain && !needsFullRead && unplacedRows.isEmpty && relatedToLocate.isEmpty
            && dirtyRows.isEmpty && dirtyIDs.isEmpty && dirtyMemoryRows.isEmpty && dirtyFaceRows.isEmpty && smallNoted == smallRead
            && !facesUnread
    }

    /// True while every photo, memory and small-table record is current;
    /// faces may still wait (the face scan saves faces for minutes after an
    /// import, and touches no photo). A page that reads no face asks this
    /// rather than `isCurrent`.
    var photosAreCurrent: Bool {
        takeSaves()
        return isReady && !readTouchesPhotos && !everythingUncertain && !needsFullRead && unplacedRows.isEmpty
            && relatedToLocate.isEmpty && dirtyRows.isEmpty && dirtyIDs.isEmpty && dirtyMemoryRows.isEmpty && smallNoted == smallRead
    }

    /// The same as `snapshot()` while `photosAreCurrent`: its face table may
    /// be behind, so build nothing from faces with it. When the faces are
    /// read, the generation moves with only `faceIDs` in its changes.
    func photosSnapshot() -> ReplicaSnapshot? {
        guard photosAreCurrent else { return nil }
        return ReplicaSnapshot(generation: generation, tables: tables)
    }

    /// Every table as it is now, or nil unless every record is current.
    /// A value: later saves do not change it, so a page can build from it
    /// off the main thread. Build from it and let it go there, once built:
    /// while a page still holds it, a change copies what it patches on the
    /// main thread (one shard of a library-sized table, a whole smaller
    /// table), and the last copy let go is freed on the thread that lets it
    /// go.
    func snapshot() -> ReplicaSnapshot? {
        guard isCurrent else { return nil }
        return ReplicaSnapshot(generation: generation, tables: tables)
    }

    /// What changed since `generation`, or nil when that is no longer known
    /// (then anything may have changed). Only what was read: a save still
    /// waiting to be read is not in it, so a page also asks `isCurrent`.
    func changes(since from: Int) -> ReplicaChanges? {
        if from == generation { return ReplicaChanges() }
        guard from >= logStart, from < generation else { return nil }
        var changes = ReplicaChanges()
        for entry in changeLog where entry.generation > from { changes.formUnion(entry.changes) }
        return changes
    }

    /// The photos whose records or memories changed since `generation`, or
    /// nil when that is no longer known (then every photo may have changed).
    func changedIDs(since from: Int) -> Set<String>? {
        guard from >= photoLogStart, from <= generation else { return nil }
        var ids: Set<String> = []
        for entry in photoLog where entry.generation > from { ids.formUnion(entry.ids) }
        return ids
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: Following saves

    func start(container: ModelContainer) {
        guard Self.isEnabled, self.container == nil else { return }
        self.container = container
        // Every context in the process posts this (each test builds its own
        // container); only saves to this container count. `queue: nil` runs
        // it on the saving thread, inside the save.
        let inbox: SaveInbox = inbox
        observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { [weak self] notification in
            let saved: ModelContext? = notification.object as? ModelContext
            if let saved, saved.container !== container { return }
            var changes: SavedChanges = LibraryStore.changes(in: notification.userInfo)
            // No context to tell which store it saved to: anything may have changed.
            if saved == nil { changes.isKnown = false }
            inbox.post(changes)
            guard let replica = self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { replica.takeSaves() }
            } else {
                Task { @MainActor in replica.takeSaves() }
            }
        }
        needsFullRead = true
        noteUncertain()
        oldestChangeAt = CACurrentMediaTime()
        if Self.usesSnapshot, let url = Self.snapshotURL(for: container) {
            snapshotURL = url
            // The full read waits until the snapshot is in, or runs at once
            // when it is dropped.
            if FileManager.default.fileExists(atPath: url.path) {
                Task.detached(priority: .background) {
                    Self.excludeSnapshotFromBackup(at: url)
                }
                readSnapshot(at: url, container: container)
                return
            }
        }
        schedule()
    }

    /// The saves noted since the last call, in the order they were made.
    private func takeSaves() {
        guard container != nil, !inbox.isEmpty else { return }
        for changes in inbox.takeAll() { noteSave(changes) }
    }

    /// One save to this container, as `LibraryStore.changes(in:)` reads it:
    /// the rows the store lists, and the memories among the search's rows.
    /// (Tests call it to note a save by hand.)
    func noteSave(_ changes: SavedChanges) {
        guard container != nil else { return }
        guard changes.isKnown else {
            noteUnknownSave()
            return
        }
        let photoEntity: String = String(describing: MediaItem.self)
        let placeEntity: String = String(describing: Place.self)
        let overrideEntity: String = String(describing: PlaceOverride.self)
        let favoriteEntity: String = String(describing: Favorite.self)
        let memoryEntity: String = String(describing: Memory.self)
        let faceEntity: String = String(describing: FaceObservation.self)
        let linkEntity: String = String(describing: MediaTag.self)
        let tagEntity: String = String(describing: Tag.self)
        let tripEntity: String = String(describing: Trip.self)
        let listed: [PersistentIdentifier] = changes.inserted + changes.updated + changes.deleted
        // The store does not list these; the search's rows do.
        let followed: Set<String> = [memoryEntity, linkEntity, tagEntity, tripEntity]
        let searched: [PersistentIdentifier] = (changes.searchSourceSaved + changes.searchSourceDeleted).filter {
            (row: PersistentIdentifier) -> Bool in followed.contains(row.entityName)
        }
        let deleted: Set<PersistentIdentifier> = Set(changes.searchSourceDeleted + changes.deleted)
        var noted = false
        var touchesPhotos = false
        for row in listed + searched {
            switch row.entityName {
            case photoEntity:
                markDirty(row)
                touchesPhotos = true
            case placeEntity:
                smallNoted.places &+= 1
                // A rename changes only the place table; a place gone leaves
                // its photos without it.
                if deleted.contains(row) {
                    markDirty(tables.photosByPlaceRow[row] ?? [])
                    if reading != nil { placesNotedDuringRead.insert(row) }
                    touchesPhotos = true
                }
            case overrideEntity, favoriteEntity, linkEntity, memoryEntity:
                touchesPhotos = true
                // Which photo it was read into is not known yet (the tables
                // came from a snapshot): any photo could be stale.
                if relatedRowsUnknown { everythingWaitsForAFullRead() }
                if let photos = tables.photosByRelatedRow[row] {
                    markDirty(photos)
                    if row.entityName != memoryEntity { relatedToLocate.insert(row) }
                } else {
                    unplacedRows.insert(row)
                }
                if row.entityName == memoryEntity { dirtyMemoryRows.insert(row) }
                // A place's own override renames it: the place table.
                if row.entityName == overrideEntity { smallNoted.places &+= 1 }
                if reading != nil { relatedNotedDuringRead.insert(row) }
            case tagEntity:
                smallNoted.tags &+= 1
                // A rename changes only the tag table; a tag gone leaves its
                // photos without it.
                if deleted.contains(row) {
                    markDirty(tables.photosByRelatedRow[row] ?? [])
                    if reading != nil { relatedNotedDuringRead.insert(row) }
                    if relatedRowsUnknown { everythingWaitsForAFullRead() }
                    touchesPhotos = true
                }
            case tripEntity:
                smallNoted.trips &+= 1
                // A chapter gone leaves its photos without it.
                if deleted.contains(row) { touchesPhotos = true }
            case faceEntity:
                dirtyFaceRows.insert(row)
            default:
                continue
            }
            noted = true
        }
        if touchesPhotos { photoSavesNoted &+= 1 }
        guard noted else { return }
        if oldestChangeAt == nil { oldestChangeAt = CACurrentMediaTime() }
        // A full read already running can predate this save. Keep the rows
        // for the next pass even when the batch exceeds the normal limit.
        if !readIsFull && waitingRows > Self.fullReadThreshold { needsFullRead = true }
        schedule()
    }

    /// Nothing is answered until a full read that starts after now is in.
    private func everythingWaitsForAFullRead() {
        noteUncertain()
        needsFullRead = true
    }

    /// A save that could not say what it touched: everything is read again.
    func noteUnknownSave() {
        guard container != nil else { return }
        photoSavesNoted &+= 1
        needsFullRead = true
        noteUncertain()
        if oldestChangeAt == nil { oldestChangeAt = CACurrentMediaTime() }
        schedule()
    }

    /// Face rows are independent of photo fields. A large batch can swap
    /// just the face table without fetching unrelated photos.
    private var waitingRows: Int {
        dirtyRows.count + dirtyMemoryRows.count + unplacedRows.count + relatedToLocate.count
    }

    private func noteUncertain() {
        everythingUncertain = true
        uncertainEpoch &+= 1
    }

    private func markDirty(_ row: PersistentIdentifier) {
        dirtyRows.insert(row)
        if let id = tables.recordByRow[row]?.id { dirtyIDs.insert(id) }
    }

    private func markDirty(_ rows: Set<PersistentIdentifier>) {
        for row in rows { markDirty(row) }
    }

    // MARK: Reading in the background

    /// Starts a read unless one runs; a read that ends with more waiting
    /// starts the next.
    private func schedule() {
        guard reading == nil, let container else { return }
        if needsFullRead {
            needsFullRead = false
            // Only checking a snapshot that nothing since has put in doubt:
            // the photos are answered from it while this runs, and what the
            // read finds different comes in as a change.
            let onlyChecks: Bool = checkingSnapshot && !everythingUncertain && unplacedRows.isEmpty && relatedToLocate.isEmpty
                && dirtyRows.isEmpty && dirtyMemoryRows.isEmpty && smallNoted == smallRead
            checkingSnapshot = false
            // The tables came from a snapshot: what this read finds different
            // was answered from it.
            let checksSnapshot: Bool = facesUnread
            readIsFull = true
            // A row not placed yet could belong to any photo: until this read
            // is in, nothing is answered.
            if !unplacedRows.isEmpty { noteUncertain() }
            let epoch: Int = uncertainEpoch
            // Rows noted before now are part of this read; rows noted while it
            // runs are read once more after it. Their ids stay unanswered
            // until then; every other photo is still answered.
            readLocatesRows = !dirtyMemoryRows.isEmpty || !relatedToLocate.isEmpty
            readTouchesPhotos = !onlyChecks
            dirtyRows = []
            dirtyMemoryRows = []
            dirtyFaceRows = []
            unplacedRows = []
            relatedToLocate = []
            placesNotedDuringRead = []
            relatedNotedDuringRead = []
            let marks: SmallTableMarks = smallNoted
            // The tables as they are now, to tell which records the read
            // changes (no other read changes them while this one runs).
            let previous = HandOff<ReplicaTables>(isReady ? tables : nil)
            let preparesHydration: Bool = preparesInitialHydration && !isReady
            #if DEBUG
            PageProbe.event("replica: full read starts")
            #endif
            reading = Task { @MainActor [weak self] in
                let started: CFTimeInterval = CACurrentMediaTime()
                let priority: TaskPriority = preparesHydration ? .userInitiated : .utility
                let read: ReplicaFullRead = await Task.detached(priority: priority) { () -> ReplicaFullRead in
                    PhotoReplica.readAll(
                        container: container,
                        previous: previous.take(),
                        facesKnown: !checksSnapshot,
                        prepareHydration: preparesHydration
                    )
                }.value
                #if DEBUG
                await self?.waitWhileHeld()
                #endif
                self?.applyFull(
                    read, epoch: epoch, marks: marks, correctsSnapshot: checksSnapshot, readSeconds: CACurrentMediaTime() - started
                )
            }
            return
        }
        guard !dirtyRows.isEmpty || !unplacedRows.isEmpty || !relatedToLocate.isEmpty || !dirtyMemoryRows.isEmpty || !dirtyFaceRows.isEmpty
            || smallNoted != smallRead else { return }
        let rows: [PersistentIdentifier] = Array(dirtyRows)
        let unplaced: Set<PersistentIdentifier> = unplacedRows
        let related: [PersistentIdentifier] = Array(unplacedRows.union(relatedToLocate))
        readLocatesRows = !dirtyMemoryRows.isEmpty || !relatedToLocate.isEmpty
        relatedToLocate = []
        let memories: [PersistentIdentifier] = Array(dirtyMemoryRows)
        let faces: [PersistentIdentifier] = Array(dirtyFaceRows)
        // Only one read runs at a time. Later saves queue their rows without
        // mutating the table being copied, and are applied after this swap.
        let faceBase = faces.count > Self.fullReadThreshold ? tables.faceByRow : nil
        faceRowsInFlight = dirtyFaceRows
        dirtyRows = []
        dirtyMemoryRows = []
        dirtyFaceRows = []
        placesNotedDuringRead = []
        relatedNotedDuringRead = []
        let idsBeingRead: Set<String> = dirtyIDs
        // Each small table with a save noted since it was read is read whole,
        // and compared with the one held off the main thread.
        let marks: SmallTableMarks = smallNoted
        let held = HeldSmallTables(
            places: marks.places != smallRead.places ? tables.placeTable : nil,
            trips: marks.trips != smallRead.trips ? tables.tripByID : nil,
            tags: marks.tags != smallRead.tags ? tables.tagByID : nil
        )
        readTouchesPhotos = !rows.isEmpty || !related.isEmpty || !memories.isEmpty
            || held.places != nil || held.trips != nil || held.tags != nil
        reading = Task { @MainActor [weak self] in
            // The same priority as the full read: during an import the store
            // reads the same rows on the main thread, and this must not crowd it.
            let read: ReplicaRowsRead = await Task.detached(priority: .utility) { () -> ReplicaRowsRead in
                PhotoReplica.read(
                    rows: rows, related: related, memories: memories, faces: faces, faceBase: faceBase, held: held, container: container
                )
            }.value
            #if DEBUG
            await self?.waitWhileHeld()
            #endif
            self?.apply(read, idsRead: idsBeingRead, unplacedRead: unplaced, marks: marks)
        }
    }

    /// Every photo, memory and face, a chunk at a time, each chunk in a
    /// context of its own so the models it read can go; what each place
    /// gives is read once for the whole read. Off the main thread.
    /// `facesKnown` is false when the tables before came from a snapshot:
    /// they hold no face, and none was answered from them.
    nonisolated private static func readAll(
        container: ModelContainer,
        previous: ReplicaTables?,
        facesKnown: Bool,
        prepareHydration: Bool = false
    ) -> ReplicaFullRead {
        let listing = ModelContext(container)
        var failed = false
        var rows: [PersistentIdentifier] = []
        var memoryRows: [PersistentIdentifier] = []
        var faceRows: [PersistentIdentifier] = []
        do {
            rows = try listing.fetchIdentifiers(FetchDescriptor<MediaItem>())
            memoryRows = try listing.fetchIdentifiers(FetchDescriptor<Memory>())
            faceRows = try listing.fetchIdentifiers(FetchDescriptor<FaceObservation>())
        } catch {
            failed = true
        }
        var tables = ReplicaTables()
        tables.recordByRow.reserveCapacity(rows.count)
        var strings = ReplicaStrings()
        for start in stride(from: 0, to: rows.count, by: 2_000) {
            let chunk: [PersistentIdentifier] = Array(rows[start..<min(start + 2_000, rows.count)])
            autoreleasepool {
                let context = ModelContext(container)
                let read: (records: [PersistentIdentifier: PhotoRecord], failed: Bool) = records(chunk, in: context, strings: &strings)
                if read.failed { failed = true }
                for (row, record) in read.records { tables.set(record, at: row) }
            }
        }
        for start in stride(from: 0, to: memoryRows.count, by: 2_000) {
            let chunk: [PersistentIdentifier] = Array(memoryRows[start..<min(start + 2_000, memoryRows.count)])
            autoreleasepool {
                let read: (records: [PersistentIdentifier: MemoryRecord], failed: Bool) = memoryRecords(chunk, in: ModelContext(container))
                if read.failed { failed = true }
                for (row, memory) in read.records { tables.setMemory(memory, at: row) }
            }
        }
        tables.faceByRow.reserveCapacity(faceRows.count)
        for start in stride(from: 0, to: faceRows.count, by: 2_000) {
            let chunk: [PersistentIdentifier] = Array(faceRows[start..<min(start + 2_000, faceRows.count)])
            autoreleasepool {
                let read: (records: [PersistentIdentifier: FaceRecord], failed: Bool) = faceRecords(chunk, in: ModelContext(container))
                if read.failed { failed = true }
                for (row, face) in read.records { tables.faceByRow[row] = face }
            }
        }
        let small: SmallTablesRead = autoreleasepool { () -> SmallTablesRead in
            smallTables(places: true, trips: true, tags: true, in: ModelContext(container))
        }
        if small.failed { failed = true }
        tables.placeTable = small.places ?? PlaceTable()
        tables.tripByID = small.trips ?? [:]
        tables.tagByID = small.tags ?? [:]
        let changes: ReplicaChanges? = previous.map { (old: ReplicaTables) -> ReplicaChanges in
            Self.difference(from: old, to: tables, facesKnown: facesKnown)
        }
        let hydration: LibraryStore.InitialHydration? = (prepareHydration && !failed)
            ? LibraryStore.InitialHydration(tables: tables, faceRecords: nil, changedPhotoRows: [], fromSnapshot: false)
            : nil
        return ReplicaFullRead(
            tables: tables,
            rows: rows.count + memoryRows.count + faceRows.count,
            changes: changes,
            failed: failed,
            hydration: hydration
        )
    }

    /// Reads every `FaceObservation` row's lightweight metadata off the main
    /// thread (never the crop or feature embedding bytes), used in parallel
    /// with the launch snapshot so `LibraryStore` starts with faces ready.
    nonisolated static func readAllFaceRecords(container: ModelContainer) -> (records: [PersistentIdentifier: FaceRecord], failed: Bool) {
        let listing = ModelContext(container)
        let faceRows: [PersistentIdentifier]
        do {
            faceRows = try listing.fetchIdentifiers(FetchDescriptor<FaceObservation>())
        } catch {
            return ([:], true)
        }
        var result: [PersistentIdentifier: FaceRecord] = [:]
        result.reserveCapacity(faceRows.count)
        var failed = false
        for start in stride(from: 0, to: faceRows.count, by: 2_000) {
            let chunk: [PersistentIdentifier] = Array(faceRows[start..<min(start + 2_000, faceRows.count)])
            autoreleasepool {
                let read: (records: [PersistentIdentifier: FaceRecord], failed: Bool) = faceRecords(chunk, in: ModelContext(container))
                if read.failed { failed = true }
                for (row, face) in read.records { result[row] = face }
            }
        }
        return (result, failed)
    }

    /// Which photos (their records or memories) and faces differ between
    /// two sets of tables. Without `facesKnown` the faces are left out: the
    /// old tables came from a snapshot, which holds none, and `isCurrent`
    /// was false until now, so no one holds faces from them; listing every
    /// face would only overflow the change log.
    nonisolated private static func difference(from old: ReplicaTables, to new: ReplicaTables, facesKnown: Bool) -> ReplicaChanges {
        var changes = ReplicaChanges()
        // By the values pages read: the rows a record was read with are not
        // shown, and a record from a snapshot has none.
        for (row, record) in new.recordByRow {
            guard let previous = old.recordByRow[row] else {
                changes.photoIDs.insert(record.id)
                continue
            }
            guard !previous.sameValues(as: record) else { continue }
            changes.photoIDs.insert(record.id)
            if previous.id != record.id { changes.photoIDs.insert(previous.id) }
        }
        for (row, record) in old.recordByRow where new.recordByRow[row] == nil { changes.photoIDs.insert(record.id) }
        for (row, memory) in new.memoryByRow where old.memoryByRow[row] != memory {
            if let photoID = memory.photoID { changes.photoIDs.insert(photoID) }
            if let photoID = old.memoryByRow[row]?.photoID { changes.photoIDs.insert(photoID) }
        }
        for (row, memory) in old.memoryByRow where new.memoryByRow[row] == nil {
            if let photoID = memory.photoID { changes.photoIDs.insert(photoID) }
        }
        if facesKnown {
            for (row, face) in new.faceByRow where old.faceByRow[row] != face {
                changes.faceIDs.insert(face.id)
                if let previous = old.faceByRow[row], previous.id != face.id { changes.faceIDs.insert(previous.id) }
            }
            for (row, face) in old.faceByRow where new.faceByRow[row] == nil { changes.faceIDs.insert(face.id) }
        }
        changes.placesChanged = old.placeTable != new.placeTable
        changes.tripsChanged = old.tripByID != new.tripByID
        changes.tagsChanged = old.tagByID != new.tagByID
        return changes
    }

    /// The given photos, memories and faces, the photos the given
    /// overrides, favorites and tag links belong to now (read too), and the
    /// small tables asked for. A row that is gone is reported as gone. Off
    /// the main thread.
    nonisolated private static func read(
        rows: [PersistentIdentifier],
        related: [PersistentIdentifier],
        memories: [PersistentIdentifier],
        faces: [PersistentIdentifier],
        faceBase: ShardedTable<PersistentIdentifier, FaceRecord>?,
        held: HeldSmallTables,
        container: ModelContainer
    ) -> ReplicaRowsRead {
        let context = ModelContext(container)
        var wanted: Set<PersistentIdentifier> = Set(rows)
        var failed = false
        var named: [String] = []
        let overrideRows: [PersistentIdentifier] = related.filter { (row: PersistentIdentifier) -> Bool in
            row.entityName == String(describing: PlaceOverride.self)
        }
        if !overrideRows.isEmpty {
            let descriptor = FetchDescriptor<PlaceOverride>(
                predicate: #Predicate<PlaceOverride> { overrideRows.contains($0.persistentModelID) }
            )
            do {
                // A place's own override (no photo) renames the place: the
                // place table, read with this save, has it.
                for row in try context.fetch(descriptor) {
                    if let mediaID = row.mediaItem?.id ?? row.mediaID { named.append(mediaID) }
                }
            } catch {
                failed = true
            }
        }
        let favoriteRows: [PersistentIdentifier] = related.filter { (row: PersistentIdentifier) -> Bool in
            row.entityName == String(describing: Favorite.self)
        }
        if !favoriteRows.isEmpty {
            let descriptor = FetchDescriptor<Favorite>(
                predicate: #Predicate<Favorite> { favoriteRows.contains($0.persistentModelID) }
            )
            do {
                for row in try context.fetch(descriptor) {
                    if let mediaID = row.mediaItem?.id ?? row.mediaID { named.append(mediaID) }
                }
            } catch {
                failed = true
            }
        }
        let linkRows: [PersistentIdentifier] = related.filter { (row: PersistentIdentifier) -> Bool in
            row.entityName == String(describing: MediaTag.self)
        }
        if !linkRows.isEmpty {
            let descriptor = FetchDescriptor<MediaTag>(
                predicate: #Predicate<MediaTag> { linkRows.contains($0.persistentModelID) }
            )
            do {
                for row in try context.fetch(descriptor) {
                    if let mediaID = row.mediaItem?.id ?? row.mediaID { named.append(mediaID) }
                }
            } catch {
                failed = true
            }
        }
        // Every memory noted is read for its own table, and the photo it is
        // under now is read with it (its old photo, if it moved, was noted
        // through the rows that photo was read with).
        let memoryRead: (records: [PersistentIdentifier: MemoryRecord], failed: Bool) = memoryRecords(memories, in: context)
        if memoryRead.failed { failed = true }
        for memory in memoryRead.records.values {
            if let photoID = memory.photoID { named.append(photoID) }
        }
        let mediaIDs: [String] = named
        if !mediaIDs.isEmpty {
            let photos = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { mediaIDs.contains($0.id) })
            do { wanted.formUnion(try context.fetchIdentifiers(photos)) } catch { failed = true }
        }
        var strings = ReplicaStrings()
        let read: (records: [PersistentIdentifier: PhotoRecord], failed: Bool) = records(Array(wanted), in: context, strings: &strings)
        let gone: [PersistentIdentifier] = wanted.filter { (row: PersistentIdentifier) -> Bool in read.records[row] == nil }
        let memoriesGone: [PersistentIdentifier] = memories.filter { (row: PersistentIdentifier) -> Bool in memoryRead.records[row] == nil }
        var facePatch: (table: ShardedTable<PersistentIdentifier, FaceRecord>, ids: Set<String>)?
        var facesFound: [PersistentIdentifier: FaceRecord] = [:]
        var facesGone: [PersistentIdentifier] = []
        var faceCount = 0
        if var table = faceBase {
            var ids: Set<String> = []
            for start in stride(from: 0, to: faces.count, by: 2_000) {
                let chunk = Array(faces[start..<min(start + 2_000, faces.count)])
                let batch = autoreleasepool { faceRecords(chunk, in: ModelContext(container)) }
                if batch.failed { failed = true; break }
                faceCount += batch.records.count
                for row in chunk {
                    let old = table[row]
                    let new = batch.records[row]
                    guard old != new else { continue }
                    if let old { ids.insert(old.id) }
                    if let new {
                        ids.insert(new.id)
                        table[row] = new
                    } else {
                        _ = table.removeValue(forKey: row)
                    }
                }
            }
            if !failed { facePatch = (table, ids) }
        } else {
            let batch = faceRecords(faces, in: context)
            if batch.failed { failed = true }
            facesFound = batch.records
            faceCount = facesFound.count
            facesGone = faces.filter { facesFound[$0] == nil }
        }
        var small: SmallTablesRead = smallTables(
            places: held.places != nil, trips: held.trips != nil, tags: held.tags != nil, in: context
        )
        small.leaveOutSame(as: held)
        return ReplicaRowsRead(
            found: read.records,
            gone: gone,
            memoriesFound: memoryRead.records,
            memoriesGone: memoriesGone,
            facesFound: facesFound,
            facesGone: facesGone,
            facePatch: facePatch,
            faceCount: faceCount,
            failed: failed || read.failed || small.failed,
            small: small
        )
    }

    /// The small tables asked for, each whole. Off the main thread.
    nonisolated private static func smallTables(places: Bool, trips: Bool, tags: Bool, in context: ModelContext) -> SmallTablesRead {
        var read = SmallTablesRead()
        if places {
            do {
                // This person's renames of places (`Place.correctedName`),
                // in one fetch rather than one per place.
                let localID: String = MomentsAccount.localID
                let renames = FetchDescriptor<PlaceOverride>(
                    predicate: #Predicate<PlaceOverride> { $0.mediaID == nil && $0.accountID == localID }
                )
                var corrected: [PersistentIdentifier: String] = [:]
                var seen: Set<PersistentIdentifier> = []
                for row in try context.fetch(renames) {
                    guard let place = row.place, seen.insert(place.persistentModelID).inserted else { continue }
                    if let name = place.correctedName { corrected[place.persistentModelID] = name }
                }
                var descriptor = FetchDescriptor<Place>()
                descriptor.relationshipKeyPathsForPrefetching = [\.parent]
                read.places = PlaceRecord.placeTable(try context.fetch(descriptor), correctedNames: corrected)
            } catch {
                read.failed = true
            }
        }
        if trips {
            do {
                var table: [String: TripRecord] = [:]
                for trip in try context.fetch(FetchDescriptor<Trip>()) { table[trip.id] = TripRecord(trip) }
                read.trips = table
            } catch {
                read.failed = true
            }
        }
        if tags {
            do {
                var table: [String: TagRecord] = [:]
                for tag in try context.fetch(FetchDescriptor<Tag>()) { table[tag.id] = TagRecord(tag) }
                read.tags = table
            } catch {
                read.failed = true
            }
        }
        return read
    }

    nonisolated private static func records(
        _ rows: [PersistentIdentifier],
        in context: ModelContext,
        strings: inout ReplicaStrings
    ) -> (records: [PersistentIdentifier: PhotoRecord], failed: Bool) {
        var result: [PersistentIdentifier: PhotoRecord] = [:]
        var failed = false
        for start in stride(from: 0, to: rows.count, by: 500) {
            let chunk: [PersistentIdentifier] = Array(rows[start..<min(start + 500, rows.count)])
            var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { chunk.contains($0.persistentModelID) })
            descriptor.relationshipKeyPathsForPrefetching = [\.place, \.placeOverrides, \.favorites, \.memories, \.mediaTags, \.trip]
            do {
                let models: [MediaItem] = try context.fetch(descriptor)
                for model in models { result[model.persistentModelID] = PhotoRecord(model, strings: &strings) }
            } catch {
                failed = true
            }
        }
        return (records: result, failed: failed)
    }

    nonisolated private static func memoryRecords(
        _ rows: [PersistentIdentifier],
        in context: ModelContext
    ) -> (records: [PersistentIdentifier: MemoryRecord], failed: Bool) {
        var result: [PersistentIdentifier: MemoryRecord] = [:]
        var failed = false
        for start in stride(from: 0, to: rows.count, by: 500) {
            let chunk: [PersistentIdentifier] = Array(rows[start..<min(start + 500, rows.count)])
            var descriptor = FetchDescriptor<Memory>(predicate: #Predicate<Memory> { chunk.contains($0.persistentModelID) })
            descriptor.relationshipKeyPathsForPrefetching = [\.mediaItem]
            do {
                for model in try context.fetch(descriptor) { result[model.persistentModelID] = MemoryRecord(model) }
            } catch {
                failed = true
            }
        }
        return (records: result, failed: failed)
    }

    nonisolated private static func faceRecords(
        _ rows: [PersistentIdentifier],
        in context: ModelContext
    ) -> (records: [PersistentIdentifier: FaceRecord], failed: Bool) {
        var result: [PersistentIdentifier: FaceRecord] = [:]
        var failed = false
        for start in stride(from: 0, to: rows.count, by: 500) {
            let chunk: [PersistentIdentifier] = Array(rows[start..<min(start + 500, rows.count)])
            var descriptor = FetchDescriptor<FaceObservation>(
                predicate: #Predicate<FaceObservation> { chunk.contains($0.persistentModelID) }
            )
            // Never the crop or the features: most of a face row's bytes.
            descriptor.propertiesToFetch = [
                \.id, \.mediaID, \.rectX, \.rectY, \.rectWidth, \.rectHeight, \.quality, \.personID, \.clusterID,
                \.confirmed, \.rejectedPersonIDs, \.assignmentSource, \.createdAt, \.updatedAt
            ]
            do {
                for model in try context.fetch(descriptor) { result[model.persistentModelID] = FaceRecord(model) }
            } catch {
                failed = true
            }
        }
        return (records: result, failed: failed)
    }

    // MARK: Swapping in

    private func applyFull(_ read: ReplicaFullRead, epoch: Int, marks: SmallTableMarks, correctsSnapshot: Bool, readSeconds: Double) {
        reading = nil
        readIsFull = false
        readLocatesRows = false
        readTouchesPhotos = false
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        #endif
        // The old tables are let go off the main thread: freeing 50,000
        // records took up to 95 ms of it. Nothing on the main thread holds
        // them after the swap, so the task's release is the last one.
        let old = HandOff(tables)
        tables = read.tables
        Task.detached(priority: .background) { () -> Void in old.release() }
        // Rows noted while everything was read may have been read before
        // their save landed: they stay dirty and are read once more.
        dirtyIDs = Set(dirtyRows.compactMap { (row: PersistentIdentifier) -> String? in tables.recordByRow[row]?.id })
        markNotedDuringRead(requireFullReadForLargeChange: false)
        generation &+= 1
        var corrected: Set<String> = []
        if let changes = read.changes {
            // What the read changed is known: pages update only that.
            logChange(changes)
            if !changes.photoIDs.isEmpty { notePhotosChanged() }
            if correctsSnapshot { corrected = changes.photoIDs }
        } else {
            notePhotosChanged()
            resetChangeLogs()
        }
        isReady = true
        if read.failed {
            // What the failed fetches would have found is unknown. Read again
            // with the next save rather than at once, so a store that keeps
            // failing does not keep the replica reading.
            noteUncertain()
            needsFullRead = true
        } else {
            // Saves noted while it ran wait for the next read.
            smallRead = marks
            if uncertainEpoch == epoch { everythingUncertain = false }
            relatedRowsUnknown = false
            facesUnread = false
        }
        #if DEBUG
        fullReads += 1
        rowsRead += read.rows
        PageProbe.tally("replica: full read (off main)", seconds: readSeconds)
        PageProbe.event(String(format: "replica: full read in (%.0f ms)", readSeconds * 1000))
        PageProbe.job("replica: swap in everything", since: probeStarted)
        if !corrected.isEmpty { PageProbe.event("replica: the check found \(corrected.count) photos different from the snapshot") }
        #endif
        if !corrected.isEmpty { onSnapshotCorrected?(corrected) }
        if let callback = onInitialHydration {
            onInitialHydration = nil
            preparesInitialHydration = false
            callback(read.failed ? nil : read.hydration)
        }
        noteApplied()
        if !read.failed { schedule() }
    }

    private func resetChangeLogs() {
        logStart = generation
        changeLog = []
        changeLogCount = 0
        photoLogStart = generation
        photoLog = []
        photoLogCount = 0
    }

    /// Notes what one generation changed, keeping the last 64 generations
    /// and at most `changeLogLimit` ids.
    private func logChange(_ changes: ReplicaChanges) {
        photoLog.append((generation: generation, ids: changes.photoIDs))
        photoLogCount += changes.photoIDs.count
        while !photoLog.isEmpty && (photoLog.count > 64 || photoLogCount > Self.changeLogLimit) {
            let dropped = photoLog.removeFirst()
            photoLogCount -= dropped.ids.count
            photoLogStart = dropped.generation
        }
        changeLog.append((generation: generation, changes: changes))
        changeLogCount += changes.photoIDs.count + changes.faceIDs.count
        while !changeLog.isEmpty && (changeLog.count > 64 || changeLogCount > Self.changeLogLimit) {
            let dropped: (generation: Int, changes: ReplicaChanges) = changeLog.removeFirst()
            changeLogCount -= dropped.changes.photoIDs.count + dropped.changes.faceIDs.count
            // Every generation has its entry: from this one on is still known.
            logStart = dropped.generation
        }
    }

    private func apply(_ read: ReplicaRowsRead, idsRead: Set<String>, unplacedRead: Set<PersistentIdentifier>, marks: SmallTableMarks) {
        reading = nil
        faceRowsInFlight = []
        readLocatesRows = false
        readTouchesPhotos = false
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        #endif
        var changes = ReplicaChanges()
        // A memory linked to no photo changes a table and names no photo:
        // the generation still moves.
        var tablesChanged = false
        for (row, record) in read.found {
            let old: PhotoRecord? = tables.recordByRow[row]
            guard old != record else { continue }
            tables.set(record, at: row)
            tablesChanged = true
            changes.photoIDs.insert(record.id)
            if let old, old.id != record.id { changes.photoIDs.insert(old.id) }
        }
        for row in read.gone {
            if let old = tables.remove(row) {
                tablesChanged = true
                changes.photoIDs.insert(old.id)
            }
        }
        for (row, memory) in read.memoriesFound {
            guard tables.memoryByRow[row] != memory else { continue }
            let old: MemoryRecord? = tables.setMemory(memory, at: row)
            tablesChanged = true
            if let photoID = memory.photoID { changes.photoIDs.insert(photoID) }
            if let photoID = old?.photoID { changes.photoIDs.insert(photoID) }
        }
        for row in read.memoriesGone {
            guard let old = tables.removeMemory(row) else { continue }
            tablesChanged = true
            if let photoID = old.photoID { changes.photoIDs.insert(photoID) }
        }
        if let patch = read.facePatch, !patch.ids.isEmpty {
            let old = HandOff(tables.faceByRow)
            tables.faceByRow = patch.table
            Task.detached(priority: .background) { old.release() }
            changes.faceIDs = patch.ids
            tablesChanged = true
        }
        for (row, face) in read.facesFound {
            let old: FaceRecord? = tables.faceByRow[row]
            guard old != face else { continue }
            tables.faceByRow[row] = face
            tablesChanged = true
            changes.faceIDs.insert(face.id)
            if let old, old.id != face.id { changes.faceIDs.insert(old.id) }
        }
        for row in read.facesGone {
            if let old = tables.faceByRow.removeValue(forKey: row) {
                tablesChanged = true
                changes.faceIDs.insert(old.id)
            }
        }
        // A small table read is current as of the saves noted when the read
        // started.
        if read.small.placesSame { smallRead.places = marks.places }
        if let places = read.small.places {
            smallRead.places = marks.places
            tables.placeTable = places
            changes.placesChanged = true
            tablesChanged = true
        }
        if read.small.tripsSame { smallRead.trips = marks.trips }
        if let trips = read.small.trips {
            smallRead.trips = marks.trips
            tables.tripByID = trips
            changes.tripsChanged = true
            tablesChanged = true
        }
        if read.small.tagsSame { smallRead.tags = marks.tags }
        if let tags = read.small.tags {
            smallRead.tags = marks.tags
            tables.tagByID = tags
            changes.tagsChanged = true
            tablesChanged = true
        }
        if read.failed {
            // What a failed fetch would have found is unknown: everything again.
            needsFullRead = true
            noteUncertain()
        }
        // A row saved again while it was being placed stays unplaced.
        unplacedRows.subtract(unplacedRead.subtracting(relatedNotedDuringRead))
        markNotedDuringRead()
        // Only what was read is current now; anything noted meanwhile waits.
        dirtyIDs.subtract(idsRead)
        for row in dirtyRows { if let id = tables.recordByRow[row]?.id { dirtyIDs.insert(id) } }
        if tablesChanged {
            generation &+= 1
            logChange(changes)
        }
        if !changes.photoIDs.isEmpty { notePhotosChanged() }
        #if DEBUG
        rowsRead += read.found.count + read.memoriesFound.count + read.faceCount
        lastSwapInSeconds = CACurrentMediaTime() - probeStarted
        PageProbe.job("replica: swap in changed photos", since: probeStarted)
        #endif
        noteApplied()
        schedule()
    }

    /// Places deleted and related rows saved while the read that just ended ran:
    /// the photos they reach in the tables as they are now are read again.
    private func markNotedDuringRead(requireFullReadForLargeChange: Bool = true) {
        for place in placesNotedDuringRead { markDirty(tables.photosByPlaceRow[place] ?? []) }
        for related in relatedNotedDuringRead { markDirty(tables.photosByRelatedRow[related] ?? []) }
        placesNotedDuringRead = []
        relatedNotedDuringRead = []
        if requireFullReadForLargeChange && waitingRows > Self.fullReadThreshold { needsFullRead = true }
    }

    /// The time from the oldest change noted to its records being in.
    private func noteApplied() {
        scheduleSnapshotWrite()
        guard isCurrent, let since = oldestChangeAt else { return }
        oldestChangeAt = nil
        #if DEBUG
        PageProbe.tally("replica: save to records in", seconds: CACurrentMediaTime() - since)
        #endif
    }
}

// MARK: - Launch snapshot

/// What reading a snapshot brought back: the tables, or why it was dropped.
private struct ReplicaSnapshotRead: Sendable {
    var tables: ReplicaTables?
    /// Photos saved since it was written, to read again.
    var changedRows: Set<PersistentIdentifier> = []
    /// The newest history transaction it is now current as of.
    var token: DefaultHistoryToken?
    /// How many transactions the history held since it was written.
    var transactionsSince = 0
    var dropped: String?
    /// The error behind it, for tests.
    var detail: String?
    /// Prepared store hydration built off the main thread alongside the snapshot.
    var hydration: LibraryStore.InitialHydration?

    static func drop(_ reason: String, detail: String? = nil) -> ReplicaSnapshotRead {
        var read = ReplicaSnapshotRead()
        read.dropped = reason
        read.detail = detail
        return read
    }
}

/// What one change in the history since a snapshot does to it.
private enum SnapshotEffect {
    /// Nothing the snapshot holds: a face, a place, chapter or tag read
    /// again whole, or a row the replica does not read.
    case unaffected
    /// A photo changed: it is read again.
    case photoChanged(PersistentIdentifier)
    /// The snapshot cannot be fitted to the store any more.
    case drops(String)
}

/// A snapshot ready to write, and the history position it is current as of.
private struct SnapshotMade: Sendable {
    let data: Data
    let token: DefaultHistoryToken
}

/// A snapshot made, or why none could be.
private enum SnapshotAttempt: Sendable {
    case made(SnapshotMade)
    case notNow(String)
}

extension PhotoReplica {
    #if DEBUG
    /// Writes the snapshot now, without waiting for the photos to stay
    /// unchanged; true when written. For tests.
    func writeSnapshotNow() async -> Bool {
        await writeSnapshot()
    }
    #endif

    /// Reads the snapshot in the background; the full read waits for it.
    fileprivate func readSnapshot(at url: URL, container: ModelContainer) {
        relatedRowsUnknown = true
        readTouchesPhotos = true
        let epoch: Int = uncertainEpoch
        let marks: SmallTableMarks = smallNoted
        let build: String = Self.buildStamp
        let preparesHydration: Bool = preparesInitialHydration
        #if DEBUG
        PageProbe.event("replica: snapshot read starts")
        #endif
        reading = Task { @MainActor [weak self] in
            let started: CFTimeInterval = CACurrentMediaTime()
            // On the way to the first screen: ahead of the background work.
            let read: ReplicaSnapshotRead = await Task.detached(priority: .userInitiated) { () -> ReplicaSnapshotRead in
                let faceTask: Task<(records: [PersistentIdentifier: FaceRecord], failed: Bool), Never>? = preparesHydration
                    ? Task.detached(priority: .userInitiated) { () -> (records: [PersistentIdentifier: FaceRecord], failed: Bool) in
                        PhotoReplica.readAllFaceRecords(container: container)
                    }
                    : nil
                var read: ReplicaSnapshotRead = PhotoReplica.loadSnapshot(at: url, container: container, build: build)
                // Gone before the full read that follows starts, so it can
                // never remove a snapshot written after it.
                if let loaded = read.tables {
                    if let faceTask {
                        let faces = await faceTask.value
                        if !faces.failed {
                            read.hydration = LibraryStore.InitialHydration(
                                tables: loaded,
                                faceRecords: faces.records,
                                changedPhotoRows: read.changedRows,
                                fromSnapshot: true
                            )
                        }
                    }
                } else {
                    faceTask?.cancel()
                    try? FileManager.default.removeItem(at: url)
                }
                return read
            }.value
            #if DEBUG
            await self?.waitWhileHeld()
            #endif
            self?.applySnapshot(read, epoch: epoch, marks: marks, readSeconds: CACurrentMediaTime() - started)
        }
    }

    private func applySnapshot(_ read: ReplicaSnapshotRead, epoch: Int, marks: SmallTableMarks, readSeconds: Double) {
        reading = nil
        readTouchesPhotos = false
        guard let loaded = read.tables else {
            // As without one: everything is read, and saves during the read
            // are followed as the full read follows them.
            relatedRowsUnknown = false
            #if DEBUG
            snapshotsDropped += 1
            lastSnapshotDropReason = read.dropped
            lastSnapshotDropDetail = read.detail
            PageProbe.event("replica: snapshot dropped (\(read.dropped ?? "no reason"))")
            #endif
            schedule()
            return
        }
        let old = HandOff(tables)
        tables = loaded
        Task.detached(priority: .background) { () -> Void in old.release() }
        historyToken = read.token
        facesUnread = true
        // Photos saved while it was read, and since it was written, are read
        // again; their ids wait meanwhile.
        dirtyIDs = Set(dirtyRows.compactMap { (row: PersistentIdentifier) -> String? in tables.recordByRow[row]?.id })
        markDirty(read.changedRows)
        markNotedDuringRead()
        generation &+= 1
        resetChangeLogs()
        isReady = true
        smallRead = marks
        if uncertainEpoch == epoch { everythingUncertain = false }
        needsFullRead = uncertainEpoch != epoch || waitingRows > Self.fullReadThreshold
        // As the file has them. Photos saved since it was written leave it
        // due: once checked, the next one is current as of a newer save. So
        // do many saves of anything else (a face scan), so the history read
        // at the next launch stays short.
        photoChangesWritten = photoChanges
        photoCountWritten = loaded.recordByRow.count
        if !read.changedRows.isEmpty || read.transactionsSince > Self.snapshotHistoryLimit { notePhotosChanged() }
        #if DEBUG
        snapshotsRead += 1
        rowsRead += loaded.recordByRow.count + loaded.memoryByRow.count
        PageProbe.tally("replica: snapshot read (off main)", seconds: readSeconds)
        PageProbe.event(String(format: "replica: snapshot in (%.0f ms)", readSeconds * 1000))
        #endif
        if let callback = onInitialHydration {
            onInitialHydration = nil
            preparesInitialHydration = false
            callback(read.hydration)
        }
        noteApplied()
        schedule()
        // Everything, faces too, is read a little later, out of the launch's
        // way: until then `isCurrent` is false, and what the read finds
        // different from the snapshot comes in as a change. A full read
        // already in flight (a save asked for one) checks it as well.
        let delay: Double = Self.snapshotCheckDelaySeconds
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.facesUnread, !self.readIsFull else { return }
            self.checkingSnapshot = true
            self.needsFullRead = true
            self.schedule()
        }
    }

    /// Reads the snapshot and fits it to the store as it is now, or says
    /// why it does not fit. Off the main thread.
    nonisolated fileprivate static func loadSnapshot(at url: URL, container: ModelContainer, build: String) -> ReplicaSnapshotRead {
        let file: ReplicaSnapshotFile
        do {
            file = try JSONDecoder().decode(ReplicaSnapshotFile.self, from: Data(contentsOf: url))
        } catch {
            return .drop("unreadable", detail: "\(error)")
        }
        guard file.format == ReplicaSnapshotFile.formatVersion, file.build == build else { return .drop("written by another build") }
        let context = ModelContext(container)

        // Each photo's row, by position: the store lists its rows by id in
        // the order they were written. Listed before the history is read,
        // so a photo added or removed before the listing is in the history.
        let rows: [PersistentIdentifier]
        do {
            rows = try photoRowsByID(in: context)
        } catch {
            return .drop("the photos could not be listed", detail: "\(error)")
        }
        guard !rows.isEmpty, rows.count == file.photos.count else { return .drop("the number of photos differs") }
        guard rows[0].storeIdentifier == file.store else { return .drop("written for another store") }
        #if DEBUG
        afterSnapshotRowsListed?(container)
        #endif

        // What was saved since it was written. A photo changed is read
        // again; a photo added or removed moves the rows' order.
        var changed: Set<PersistentIdentifier> = []
        var newest: DefaultHistoryToken = file.token
        var transactionsSince = 0
        do {
            let token: DefaultHistoryToken = file.token
            // The save it was written at must still be in the history. A store
            // put back from an older backup, or one whose history was deleted,
            // may not hold it, and then saves made since may be missing from
            // what is read below. macOS 26 throws `historyTokenExpired` for
            // such a read, but nothing says every system does, so the save is
            // looked up by itself. Only predicates compare the tokens: on macOS
            // 15 an in-memory `>` between a decoded token and a live one was
            // wrong in 60 of 60 tries, while `==`, `>` and `>=` predicates were
            // right every time (PR #351). A doubtful answer here can only drop
            // a good snapshot (a full read follows), never keep a stale one.
            var itsSave = HistoryDescriptor<DefaultHistoryTransaction>()
            itsSave.predicate = #Predicate<DefaultHistoryTransaction> { (transaction: DefaultHistoryTransaction) -> Bool in
                transaction.token == token
            }
            let found: Bool = try context.fetchHistory(itsSave).contains { (transaction: DefaultHistoryTransaction) -> Bool in
                transaction.token == token
            }
            guard found else { return .drop("its history position is gone") }
            var since = HistoryDescriptor<DefaultHistoryTransaction>()
            since.predicate = #Predicate<DefaultHistoryTransaction> { (transaction: DefaultHistoryTransaction) -> Bool in
                transaction.token > token
            }
            for transaction in try context.fetchHistory(since) {
                transactionsSince += 1
                newest = max(newest, transaction.token)
                for change in transaction.changes {
                    switch snapshotEffect(of: change) {
                    case .unaffected:
                        continue
                    case .photoChanged(let row):
                        changed.insert(row)
                    case .drops(let reason):
                        return .drop(reason)
                    }
                }
            }
        } catch {
            // `historyTokenExpired` when the history it was written at is
            // gone.
            return .drop("its history position cannot be read", detail: "\(error)")
        }
        if let mismatch = rowsMismatch(rows, file.photos, changed: changed, in: context) { return .drop(mismatch) }

        // The small tables and the memories are read again whole.
        let small: SmallTablesRead = autoreleasepool { () -> SmallTablesRead in
            smallTables(places: true, trips: true, tags: true, in: ModelContext(container))
        }
        guard !small.failed, let places = small.places else { return .drop("the places, chapters or tags could not be read") }
        let memoryRows: [PersistentIdentifier]
        do {
            memoryRows = try context.fetchIdentifiers(FetchDescriptor<Memory>())
        } catch {
            return .drop("the memories could not be listed", detail: "\(error)")
        }

        var tables = ReplicaTables()
        // A photo's place row by the place's id; an id two places share
        // cannot say which one a photo had.
        var placeRowByID: [String: PersistentIdentifier] = [:]
        var sharedPlaceIDs: Set<String> = []
        for (row, place) in places.byRow {
            if placeRowByID[place.id] != nil { sharedPlaceIDs.insert(place.id) }
            placeRowByID[place.id] = row
        }
        tables.recordByRow.reserveCapacity(rows.count)
        var strings = ReplicaStrings()
        for (row, stored) in zip(rows, file.photos) {
            var placeRow: PersistentIdentifier?
            if let placeID = stored.placeID {
                guard !sharedPlaceIDs.contains(placeID), let found = placeRowByID[placeID] else {
                    return .drop("a photo's place is not one the store lists once")
                }
                placeRow = found
            }
            tables.set(PhotoRecord(stored, placeRow: placeRow, strings: &strings), at: row)
        }
        var memoriesFailed = false
        for start in stride(from: 0, to: memoryRows.count, by: 2_000) {
            let chunk: [PersistentIdentifier] = Array(memoryRows[start..<min(start + 2_000, memoryRows.count)])
            autoreleasepool {
                let read: (records: [PersistentIdentifier: MemoryRecord], failed: Bool) = memoryRecords(chunk, in: ModelContext(container))
                if read.failed { memoriesFailed = true }
                for (row, memory) in read.records { tables.setMemory(memory, at: row) }
            }
        }
        guard !memoriesFailed else { return .drop("the memories could not be read") }
        tables.placeTable = places
        tables.tripByID = small.trips ?? [:]
        tables.tagByID = small.tags ?? [:]

        var read = ReplicaSnapshotRead()
        read.tables = tables
        read.changedRows = changed
        read.token = newest
        read.transactionsSince = transactionsSince
        return read
    }

    /// Every photo row, in the order of the photos' ids: the one listing a
    /// snapshot is written in and read back by.
    nonisolated private static func photoRowsByID(in context: ModelContext) throws -> [PersistentIdentifier] {
        var descriptor = FetchDescriptor<MediaItem>(sortBy: [SortDescriptor(\MediaItem.id, comparator: .lexical)])
        // Identifiers can be sorted only without the context's unsaved
        // changes (else SwiftData throws `sortingPendingChangesWithIdentifiers`);
        // the context is new and holds none.
        descriptor.includePendingChanges = false
        return try context.fetchIdentifiers(descriptor)
    }

    /// What a change in the history since a snapshot does to it.
    nonisolated private static func snapshotEffect(of change: HistoryChange) -> SnapshotEffect {
        let row: PersistentIdentifier
        let isUpdate: Bool
        let isDelete: Bool
        switch change {
        case .insert(let insert):
            row = insert.changedPersistentIdentifier
            isUpdate = false
            isDelete = false
        case .update(let update):
            row = update.changedPersistentIdentifier
            isUpdate = true
            isDelete = false
        case .delete(let delete):
            row = delete.changedPersistentIdentifier
            isUpdate = false
            isDelete = true
        @unknown default:
            return .drops("a change of a kind not known")
        }
        switch row.entityName {
        case String(describing: MediaItem.self):
            return isUpdate ? .photoChanged(row) : .drops("a photo was added or removed since")
        case String(describing: Place.self), String(describing: Trip.self), String(describing: Tag.self):
            // Read again whole. One renamed or added changes no photo's
            // record; one removed leaves photos without it.
            return isDelete ? .drops("a place, chapter or tag was removed since") : .unaffected
        case String(describing: PlaceOverride.self), String(describing: Favorite.self), String(describing: MediaTag.self),
             String(describing: Memory.self):
            // Which photo it was under before is not in the snapshot.
            return .drops("an override, favorite, tag link or memory was saved since")
        default:
            // Faces wait for the full read; other rows are not read here.
            return .unaffected
        }
    }

    /// Why the photos at about 256 positions (both ends and evenly between)
    /// do not fit the snapshot, or nil when they do. The history says no
    /// photo was added or removed: this checks that the order is the one it
    /// was written in, and that a photo not saved since still has the dates
    /// it was written with (a store put back from an older copy would not).
    nonisolated private static func rowsMismatch(
        _ rows: [PersistentIdentifier],
        _ photos: [StoredPhoto],
        changed: Set<PersistentIdentifier>,
        in context: ModelContext
    ) -> String? {
        var positions: Set<Int> = [0, rows.count - 1]
        let step: Int = max(1, rows.count / 254)
        for position in stride(from: 0, to: rows.count, by: step) { positions.insert(position) }
        let sample: [PersistentIdentifier] = positions.map { (position: Int) -> PersistentIdentifier in rows[position] }
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { sample.contains($0.persistentModelID) })
        guard let models = try? context.fetch(descriptor) else { return "the photos could not be read" }
        var modelByRow: [PersistentIdentifier: MediaItem] = [:]
        for model in models { modelByRow[model.persistentModelID] = model }
        for position in positions {
            let row: PersistentIdentifier = rows[position]
            let stored: StoredPhoto = photos[position]
            guard let model = modelByRow[row], model.id == stored.id else { return "its photos are not in the store's order" }
            guard changed.contains(row) || (model.updatedAt == stored.updatedAt && model.deletedAt == stored.deletedAt) else {
                return "a photo is not as it was written, and the history does not say why"
            }
        }
        return nil
    }

    /// The snapshot of these tables with the newest history position, or
    /// why it cannot be written now: no history, a save that could
    /// change a photo record from less than `settle` seconds before the
    /// tables were taken (`takenAt`) or after, a photo row the tables do
    /// not hold, or two rows sharing an id (their order by id would be the
    /// store's own choice). Off the main thread.
    nonisolated private static func makeSnapshot(
        of tables: ReplicaTables,
        after previous: DefaultHistoryToken?,
        container: ModelContainer,
        build: String,
        takenAt: Date,
        settle: Double
    ) -> SnapshotAttempt {
        let context = ModelContext(container)
        // The newest transaction: after the last one known when there is
        // one, else from the start (once, at 50,000 photos well under a
        // second).
        let settledBefore: Date = takenAt.addingTimeInterval(-settle)
        // A clock the history does not share (a time well after now) says
        // nothing about when a save was made: only the notices count then.
        let clockLimit: Date = Date().addingTimeInterval(60)
        var newest: DefaultHistoryToken?
        var unsettled: Date?
        var clockUnusable = false
        func note(_ transactions: [DefaultHistoryTransaction]) {
            for transaction in transactions {
                newest = newest.map { (known: DefaultHistoryToken) -> DefaultHistoryToken in max(known, transaction.token) } ?? transaction.token
                let at: Date = transaction.timestamp
                if at > clockLimit { clockUnusable = true }
                guard unsettled == nil, at > settledBefore else { continue }
                for change in transaction.changes {
                    if case .unaffected = snapshotEffect(of: change) { continue }
                    unsettled = at
                    break
                }
            }
        }
        do {
            var after = HistoryDescriptor<DefaultHistoryTransaction>()
            if let previous {
                after.predicate = #Predicate<DefaultHistoryTransaction> { (transaction: DefaultHistoryTransaction) -> Bool in
                    transaction.token > previous
                }
            }
            let transactions: [DefaultHistoryTransaction] = try context.fetchHistory(after)
            newest = previous
            note(transactions)
        } catch {
            guard previous != nil else { return .notNow("the history could not be read: \(error)") }
            newest = nil
            do {
                note(try context.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>()))
            } catch {
                return .notNow("the history could not be read again: \(error)")
            }
        }
        guard let token = newest else { return .notNow("the store has no history") }
        if let unsettled, !clockUnusable {
            return .notNow("a save that could change a photo was made at \(unsettled.timeIntervalSince1970), tables taken at \(takenAt.timeIntervalSince1970)")
        }
        let rows: [PersistentIdentifier]
        do {
            rows = try photoRowsByID(in: context)
        } catch {
            return .notNow("the photos could not be listed: \(error)")
        }
        guard let store = rows.first?.storeIdentifier else { return .notNow("no photo, or no store identifier") }
        guard rows.count == tables.recordByRow.count else {
            return .notNow("the store lists \(rows.count) photos, the tables hold \(tables.recordByRow.count)")
        }
        var photos: [StoredPhoto] = []
        photos.reserveCapacity(rows.count)
        for row in rows {
            guard let record = tables.recordByRow[row] else { return .notNow("a photo row the tables do not hold") }
            guard tables.rowsByID[record.id]?.count == 1 else { return .notNow("two photo rows share an id") }
            photos.append(StoredPhoto(record))
        }
        let file = ReplicaSnapshotFile(format: ReplicaSnapshotFile.formatVersion, build: build, store: store, token: token, photos: photos)
        do {
            return .made(SnapshotMade(data: try JSONEncoder().encode(file), token: token))
        } catch {
            return .notNow("it could not be encoded: \(error)")
        }
    }

    fileprivate func notePhotosChanged() {
        photoChanges &+= 1
        lastPhotoChangeAt = CACurrentMediaTime()
    }

    /// Whether a snapshot can be written from the tables now: every photo
    /// record current, and read from the store since launch (not only from
    /// a snapshot the check has not read over yet).
    private var snapshotCanBeWritten: Bool {
        photosAreCurrent && !facesUnread && !relatedRowsUnknown
    }

    /// Writes a snapshot once photos are current and none changed for a
    /// while (see `snapshotQuietSeconds`).
    fileprivate func scheduleSnapshotWrite() {
        guard snapshotURL != nil, photoChanges != photoChangesWritten, snapshotCanBeWritten else { return }
        if snapshotWriting != nil {
            // If the task is only sleeping on the long edit interval and the
            // photo count now differs from the file on disk (which would be
            // dropped on next launch), cancel the sleep and reschedule.
            if snapshotWaitingForInterval, photoCountWritten != tables.recordByRow.count {
                snapshotWriting?.cancel()
                snapshotWriting = nil
                snapshotWaitingForInterval = false
            } else {
                return
            }
        }
        snapshotWriting = Task { @MainActor [weak self] in
            // The replica is not held while it waits.
            while let self, !Task.isCancelled {
                let wait: Double = self.snapshotWait()
                guard wait > 0 else { break }
                self.snapshotWaitingForInterval = self.photoCountWritten == self.tables.recordByRow.count
                try? await Task.sleep(for: .seconds(wait))
                self.snapshotWaitingForInterval = false
            }
            guard !Task.isCancelled else { return }
            await self?.writeSnapshotIfChanged()
        }
    }

    /// Seconds until a snapshot is due: photos unchanged for
    /// `snapshotQuietSeconds`, and `snapshotIntervalSeconds` since the last
    /// try (shortened to `snapshotQuietSeconds` when the photo count changed,
    /// because the on-disk snapshot is already unusable on next launch).
    private func snapshotWait() -> Double {
        var due: CFTimeInterval = lastPhotoChangeAt + Self.snapshotQuietSeconds
        if let last = lastSnapshotAttemptAt {
            let cooldown: Double = photoCountWritten == tables.recordByRow.count
                ? Self.snapshotIntervalSeconds
                : Self.snapshotQuietSeconds
            due = max(due, last + cooldown)
        }
        return due - CACurrentMediaTime()
    }

    private func writeSnapshotIfChanged() async {
        if photoChanges != photoChangesWritten { await writeSnapshot() }
        snapshotWriting = nil
        // Photos that changed meanwhile wait for the next one.
        scheduleSnapshotWrite()
    }

    /// Writes the snapshot if the photos are current; true when written.
    @discardableResult
    private func writeSnapshot() async -> Bool {
        guard let container, let url = snapshotURL, snapshotCanBeWritten else {
            #if DEBUG
            lastSnapshotWriteFailure = "the photos are not current, or not read from the store yet"
            #endif
            return false
        }
        lastSnapshotAttemptAt = CACurrentMediaTime()
        let saves: Int = photoSavesNoted
        // Photo records changed while it is written keep the next one due.
        let changes: Int = photoChanges
        let count: Int = tables.recordByRow.count
        let previous: DefaultHistoryToken? = historyToken
        let build: String = Self.buildStamp
        let settle: Double = Self.snapshotSettleSeconds
        // Taken here and let go off the main thread.
        let held = HandOff(tables)
        let takenAt: Date = Date()
        let started: CFTimeInterval = CACurrentMediaTime()
        let attempt: SnapshotAttempt = await Task.detached(priority: .background) { () -> SnapshotAttempt in
            guard let tables = held.take() else { return .notNow("the tables were let go") }
            #if DEBUG
            PhotoReplica.beforeSnapshotMade?(container)
            #endif
            return PhotoReplica.makeSnapshot(of: tables, after: previous, container: container, build: build, takenAt: takenAt, settle: settle)
        }.value
        let made: SnapshotMade
        switch attempt {
        case .made(let snapshot):
            made = snapshot
        case .notNow(let why):
            #if DEBUG
            lastSnapshotWriteFailure = why
            #endif
            return false
        }
        // A save that changes photos may have landed after the tables were
        // taken and before the history was read: its notice gets a moment
        // to arrive, and the snapshot is written only if none did.
        try? await Task.sleep(for: .milliseconds(300))
        takeSaves()
        guard photoSavesNoted == saves else {
            #if DEBUG
            lastSnapshotWriteFailure = "a save that could change a photo was noted meanwhile"
            #endif
            return false
        }
        let data: Data = made.data
        let written: Bool = await Task.detached(priority: .background) { () -> Bool in
            guard (try? data.write(to: url, options: .atomic)) != nil else { return false }
            Self.excludeSnapshotFromBackup(at: url)
            return true
        }.value
        guard written else {
            #if DEBUG
            lastSnapshotWriteFailure = "the file could not be written"
            #endif
            return false
        }
        historyToken = made.token
        photoChangesWritten = changes
        photoCountWritten = count
        #if DEBUG
        lastSnapshotWriteFailure = nil
        snapshotsWritten += 1
        PageProbe.tally("replica: snapshot write (off main)", seconds: CACurrentMediaTime() - started)
        #endif
        return true
    }
}
