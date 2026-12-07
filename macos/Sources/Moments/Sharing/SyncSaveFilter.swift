// high-risk: sharing: which saves can change what sharing sends
import Foundation
import SwiftData

/// Whether a save can change what sharing sends. Sharing reads the whole
/// library a moment after a save; a save of only faces, scan records or
/// other things that never leave this Mac changes nothing it sends, so it
/// needn't start that read. After an import the face scan saves every few
/// seconds for minutes, and none of it is shared.
enum SyncSaveFilter {
    /// The models `SyncModelCoding.allRecords(in:)` turns into records.
    static let syncedEntityNames: Set<String> = [
        String(describing: Place.self),
        String(describing: Tag.self),
        String(describing: UserGroup.self),
        String(describing: Trip.self),
        String(describing: MediaItem.self),
        String(describing: Memory.self),
        String(describing: MemoryRevision.self),
        String(describing: Comment.self),
        String(describing: MediaTag.self),
        String(describing: Favorite.self),
        String(describing: PlaceOverride.self),
        String(describing: UserGroupItem.self),
        String(describing: PhotoNote.self),
        String(describing: PlaceNote.self),
        String(describing: CollectionMemory.self)
    ]

    /// False only when the `didSave` notification lists what changed and
    /// none of it is synced. A notification that lists nothing it can read,
    /// or says everything changed, counts as touching the shared records.
    static func touchesSyncedRecords(_ userInfo: [AnyHashable: Any]?) -> Bool {
        var listedAny = false
        for (key, value) in userInfo ?? [:] {
            let name = String(describing: key).lowercased()
            if name.contains("invalidat") { return true }
            guard name.contains("insert") || name.contains("delete") || name.contains("update") else { continue }
            let ids: [PersistentIdentifier]
            if let array = value as? [PersistentIdentifier] { ids = array }
            else if let set = value as? Set<PersistentIdentifier> { ids = Array(set) }
            else { return true }
            listedAny = true
            if ids.contains(where: { syncedEntityNames.contains($0.entityName) }) { return true }
        }
        return !listedAny
    }

    /// The synced rows one `didSave` notification lists, for sharing's
    /// kept copy of the library (`SyncLibrarySnapshot`). A notification that
    /// lists nothing it can read, or says everything changed, comes back
    /// unknown: the next read is then a whole one.
    static func changes(in userInfo: [AnyHashable: Any]?) -> SyncLocalChanges {
        var changes = SyncLocalChanges()
        var listedAny = false
        for (key, value) in userInfo ?? [:] {
            let name = String(describing: key).lowercased()
            if name.contains("invalidat") { return .unknown }
            guard name.contains("insert") || name.contains("delete") || name.contains("update") else { continue }
            let ids: [PersistentIdentifier]
            if let array = value as? [PersistentIdentifier] { ids = array }
            else if let set = value as? Set<PersistentIdentifier> { ids = Array(set) }
            else { return .unknown }
            listedAny = true
            for id in ids where syncedEntityNames.contains(id.entityName) {
                if name.contains("delete") {
                    changes.deleted.insert(id)
                    changes.saved.remove(id)
                } else if !changes.deleted.contains(id) {
                    changes.saved.insert(id)
                }
            }
        }
        return listedAny ? changes : .unknown
    }

    /// Calls `handle` on the main actor after each save that can change what
    /// sharing sends, with the rows it lists and the context that saved.
    /// Registered with no queue, so the block runs on the saving thread: it
    /// reads the notification there and the save goes on at once. On the
    /// main queue the saving thread waited inside `save()` until the main
    /// thread had run the block, so a save in the background stood still,
    /// holding its context, for as long as the main thread was busy (for
    /// example, waiting on MapKit's render thread). The hop keeps the main
    /// thread's priority, as it had when it was made there: a task made on
    /// a background save's thread would take that thread's (utility for an
    /// import or the place-name backfill), and the sync it schedules with it.
    static func observeSaves(_ handle: @escaping @MainActor @Sendable (SyncLocalChanges, ObjectIdentifier?) -> Void) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { note in
            // Faces, scan records and the like never leave this Mac.
            guard Self.touchesSyncedRecords(note.userInfo) else { return }
            let listed: SyncLocalChanges = Self.changes(in: note.userInfo)
            let source: ObjectIdentifier? = note.object.map { ObjectIdentifier($0 as AnyObject) }
            Task(priority: .userInitiated) { @MainActor in handle(listed, source) }
        }
    }
}

/// Synced rows saved or deleted since sharing last read the library.
struct SyncLocalChanges: Sendable {
    var saved = Set<PersistentIdentifier>()
    var deleted = Set<PersistentIdentifier>()
    /// False once any save could not say what it changed.
    var isKnown = true

    static let unknown = SyncLocalChanges(isKnown: false)

    var isEmpty: Bool { isKnown && saved.isEmpty && deleted.isEmpty }

    /// A later save's changes added to these. A row deleted after it was
    /// saved counts as deleted; one saved again after a delete cannot be
    /// (SwiftData never reuses a row's identifier), but would count as saved.
    mutating func merge(_ later: SyncLocalChanges) {
        isKnown = isKnown && later.isKnown
        guard isKnown else {
            saved.removeAll()
            deleted.removeAll()
            return
        }
        saved.subtract(later.deleted)
        deleted.formUnion(later.deleted)
        deleted.subtract(later.saved)
        saved.formUnion(later.saved)
    }
}
