// high-risk: sharing: the library as sync records, kept between reconciles
import Foundation
import MomentsCore
import SwiftData

/// The library as sync records, kept between reconciles.
///
/// Sharing compares the whole library with what the server holds a moment
/// after every save. It used to read all fifteen kinds of record again each
/// time, so one memory written with sharing on read every photo, place and
/// memory in the library. This copy is read whole once (at start, and
/// whenever it cannot be sure it is current) and afterwards re-reads only the
/// rows a save named.
///
/// It reads whole again when:
/// - it was never read, or ``invalidate()`` was called (sync itself wrote to
///   the library, for example while applying the other person's changes);
/// - a save could not say what it changed;
/// - a save deleted a place or a trip: other rows that pointed at it may lose
///   that link without being named;
/// - a query for named rows found none of them (the fetch did not work).
///
/// Records come back kind by kind, in the order `SyncModelCoding.allRecords(in:)`
/// uses, and by id within a kind.
final class SyncLibrarySnapshot {
    /// What one read gave back.
    struct Read {
        var records: [SyncRecord]
        /// True when every row was read.
        var wasWhole: Bool
        /// Photo ids whose rows were re-read or removed by a partial read.
        var touchedMediaIDs: Set<String>
    }

    /// Kinds in the order of a whole read.
    static let typeOrder: [SyncRecordType] = [
        .place, .tag, .userGroup, .trip, .mediaItem, .memory, .memoryRevision, .comment,
        .mediaTag, .favorite, .placeOverride, .userGroupItem, .photoNote, .placeNote, .collectionMemory
    ]

    /// Deleting one of these can change rows a save does not name (a photo's
    /// place, a place's parent), so it means a whole read.
    static let deletionsReadWhole: Set<String> = [
        String(describing: Place.self),
        String(describing: Trip.self)
    ]

    private var rows: [SyncRecordType: [PersistentIdentifier: SyncRecord]] = [:]
    private var isLoaded = false
    private var pending = SyncLocalChanges()

    /// Whole reads and rows re-read, for tests and the page probe.
    private(set) var wholeReads = 0
    private(set) var rowsReread = 0

    /// The next read is a whole one.
    func invalidate() {
        isLoaded = false
        pending = SyncLocalChanges()
    }

    /// Rows saved or deleted since the last read. Dropped while there is no
    /// copy yet: the next read is a whole one anyway.
    func note(_ changes: SyncLocalChanges) {
        guard isLoaded else { return }
        pending.merge(changes)
    }

    func read(in context: ModelContext) throws -> Read {
        let changes = pending
        pending = SyncLocalChanges()
        if !isLoaded || !changes.isKnown || changes.deleted.contains(where: { Self.deletionsReadWhole.contains($0.entityName) }) {
            return try readWhole(in: context)
        }
        var touched = Set<String>()
        if !changes.isEmpty {
            orderedMemo = nil
            do {
                guard try reread(changes, in: context, touched: &touched) else { return try readWhole(in: context) }
            } catch {
                // Half re-read: the copy is no longer known to be right.
                isLoaded = false
                throw error
            }
        }
        return Read(records: ordered(), wasWhole: false, touchedMediaIDs: touched)
    }

    // MARK: Whole read

    private func readWhole(in context: ModelContext) throws -> Read {
        isLoaded = false
        var fresh: [SyncRecordType: [PersistentIdentifier: SyncRecord]] = [:]
        func add<M: PersistentModel>(_ type: SyncRecordType, _ models: [M], _ encode: (M) -> SyncRecord) {
            var byRow: [PersistentIdentifier: SyncRecord] = [:]
            byRow.reserveCapacity(models.count)
            for model in models { byRow[model.persistentModelID] = encode(model) }
            fresh[type] = byRow
        }
        add(.place, try context.fetch(FetchDescriptor<Place>())) { SyncModelCoding.record($0) }
        add(.tag, try context.fetch(FetchDescriptor<Tag>())) { SyncModelCoding.record($0) }
        add(.userGroup, try context.fetch(FetchDescriptor<UserGroup>())) { SyncModelCoding.record($0) }
        add(.trip, try context.fetch(FetchDescriptor<Trip>())) { SyncModelCoding.record($0) }
        add(.mediaItem, try context.fetch(FetchDescriptor<MediaItem>())) { SyncModelCoding.record($0) }
        add(.memory, try context.fetch(FetchDescriptor<Memory>())) { SyncModelCoding.record($0) }
        add(.memoryRevision, try context.fetch(FetchDescriptor<MemoryRevision>())) { SyncModelCoding.record($0) }
        add(.comment, try context.fetch(FetchDescriptor<Comment>())) { SyncModelCoding.record($0) }
        add(.mediaTag, try context.fetch(FetchDescriptor<MediaTag>())) { SyncModelCoding.record($0) }
        add(.favorite, try context.fetch(FetchDescriptor<Favorite>())) { SyncModelCoding.record($0) }
        add(.placeOverride, try context.fetch(FetchDescriptor<PlaceOverride>())) { SyncModelCoding.record($0) }
        add(.userGroupItem, try context.fetch(FetchDescriptor<UserGroupItem>())) { SyncModelCoding.record($0) }
        add(.photoNote, try context.fetch(FetchDescriptor<PhotoNote>())) { SyncModelCoding.record($0) }
        add(.placeNote, try context.fetch(FetchDescriptor<PlaceNote>())) { SyncModelCoding.record($0) }
        add(.collectionMemory, try context.fetch(FetchDescriptor<CollectionMemory>())) { SyncModelCoding.record($0) }
        rows = fresh
        orderedMemo = nil
        isLoaded = true
        wholeReads += 1
        return Read(records: ordered(), wasWhole: true, touchedMediaIDs: [])
    }

    /// Kind by kind, and within a kind by id (then by content, for two rows
    /// that share an id), so the order is the same from pass to pass: the
    /// scope keeps the first of two places with one id, and must keep the
    /// same one each time. Built again only after rows changed.
    private var orderedMemo: [SyncRecord]?

    private func ordered() -> [SyncRecord] {
        if let orderedMemo { return orderedMemo }
        var records: [SyncRecord] = []
        records.reserveCapacity(rows.values.reduce(0) { $0 + $1.count })
        for type in Self.typeOrder {
            guard let byRow = rows[type] else { continue }
            let sorted: [SyncRecord] = byRow.values.sorted { (left: SyncRecord, right: SyncRecord) -> Bool in
                left.id != right.id ? left.id < right.id : left.digest < right.digest
            }
            records.append(contentsOf: sorted)
        }
        orderedMemo = records
        return records
    }

    // MARK: Re-reading named rows

    /// False when the rows could not be read (the caller reads whole).
    private func reread(_ changes: SyncLocalChanges, in context: ModelContext, touched: inout Set<String>) throws -> Bool {
        for id in changes.deleted {
            guard let type = Self.recordType(of: id.entityName) else { continue }
            if let removed = rows[type]?.removeValue(forKey: id), type == .mediaItem { touched.insert(removed.id) }
        }
        let byEntity = Dictionary(grouping: changes.saved, by: \.entityName)
        for (entity, ids) in byEntity {
            let found: Bool
            switch entity {
            case String(describing: Place.self): found = try reread(Place.self, .place, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: Tag.self): found = try reread(Tag.self, .tag, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: UserGroup.self): found = try reread(UserGroup.self, .userGroup, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: Trip.self): found = try reread(Trip.self, .trip, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: MediaItem.self): found = try reread(MediaItem.self, .mediaItem, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: Memory.self): found = try reread(Memory.self, .memory, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: MemoryRevision.self): found = try reread(MemoryRevision.self, .memoryRevision, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: Comment.self): found = try reread(Comment.self, .comment, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: MediaTag.self): found = try reread(MediaTag.self, .mediaTag, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: Favorite.self): found = try reread(Favorite.self, .favorite, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: PlaceOverride.self): found = try reread(PlaceOverride.self, .placeOverride, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: UserGroupItem.self): found = try reread(UserGroupItem.self, .userGroupItem, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: PhotoNote.self): found = try reread(PhotoNote.self, .photoNote, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: PlaceNote.self): found = try reread(PlaceNote.self, .placeNote, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: CollectionMemory.self): found = try reread(CollectionMemory.self, .collectionMemory, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            default: found = true
            }
            if !found { return false }
        }
        return true
    }

    /// The named rows by persistent id, a chunk to a query. A fetch gives
    /// the values another context saved; `model(for:)` alone could hand
    /// back a model this context read earlier, with its old values. A row a
    /// query that found others did not return was deleted since: removed.
    private func reread<M: PersistentModel>(
        _ model: M.Type,
        _ type: SyncRecordType,
        _ ids: [PersistentIdentifier],
        in context: ModelContext,
        touched: inout Set<String>,
        encode: (M) -> SyncRecord
    ) throws -> Bool {
        for start in stride(from: 0, to: ids.count, by: 200) {
            let chunk: [PersistentIdentifier] = Array(ids[start..<min(start + 200, ids.count)])
            let descriptor = FetchDescriptor<M>(predicate: #Predicate<M> { chunk.contains($0.persistentModelID) })
            let found: [M] = try context.fetch(descriptor)
            // Nothing back for rows just saved means the fetch did not work.
            if found.isEmpty { return false }
            var missing = Set(chunk)
            for row in found {
                let id = row.persistentModelID
                missing.remove(id)
                let record = encode(row)
                rows[type, default: [:]][id] = record
                if type == .mediaItem { touched.insert(record.id) }
            }
            for id in missing {
                if let removed = rows[type]?.removeValue(forKey: id), type == .mediaItem { touched.insert(removed.id) }
            }
            rowsReread += found.count
        }
        return true
    }

    static func recordType(of entityName: String) -> SyncRecordType? {
        SyncRecordType(rawValue: entityName)
    }
}
