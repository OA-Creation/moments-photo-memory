// high-risk: sharing: which saves can change what sharing sends
import Foundation
import MomentsCore
import SwiftData

/// Whether a save can change what sharing sends. Sharing reads the whole
/// library a moment after a save; a save of only faces, scan records or
/// other things that never leave this Mac changes nothing the shared zone
/// sends, so it needn't start that read. Own-zone callers opt into
/// ``ownOnlyEntityNames`` via the space-aware overloads.
enum SyncSaveFilter {
    /// The library models shared between `.shared` and `.own`
    /// (`SyncModelCoding.allRecords(in:)` turns these into records; never
    /// includes people, faces, daily circles or local decisions).
    static let sharedLibraryEntityNames: Set<String> = [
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
        String(describing: CollectionMemory.self),
        String(describing: MemoryStamp.self),
        String(describing: TimeCapsule.self),
        String(describing: MilestoneDate.self),
        String(describing: WishlistPlace.self),
        String(describing: VoiceMemory.self)
    ]

    /// Daily-stream models synced in `.shared` (couple) and `.circle`
    /// (friends/group), never in `.own`.
    static let dailySharedEntityNames: Set<String> = [
        String(describing: DailyMoment.self),
        String(describing: DailyReply.self),
        String(describing: DailyReaction.self)
    ]

    /// Circle-only metadata model synced only in `.circle` (never `.shared` or
    /// `.own`).
    static let circleOnlyEntityNames: Set<String> = [
        String(describing: DailyCircle.self)
    ]

    /// All shared-zone models `SyncModelCoding.allRecords(in:)` turns into
    /// `.shared` records (never includes people, faces, `DailyCircle` or local
    /// decisions).
    static let syncedEntityNames: Set<String> = sharedLibraryEntityNames.union(dailySharedEntityNames)

    /// Own-zone-only models whose saves affect `.own` sync records (`Person`,
    /// `FaceObservation` and `LocalDecision` for relations, key faces, people
    /// groups and known places). Never includes `FaceScanRecord`.
    static let ownOnlyEntityNames: Set<String> = [
        String(describing: Person.self),
        String(describing: FaceObservation.self),
        String(describing: LocalDecision.self)
    ]

    static func entityNames(for spaces: Set<SyncSpace>) -> Set<String> {
        var names = Set<String>()
        if spaces.contains(.shared) {
            names.formUnion(syncedEntityNames)
        }
        if spaces.contains(.own) {
            names.formUnion(sharedLibraryEntityNames)
            names.formUnion(ownOnlyEntityNames)
        }
        if spaces.contains(.circle) {
            names.formUnion(dailySharedEntityNames)
            names.formUnion(circleOnlyEntityNames)
        }
        return names
    }

    /// False only when the `didSave` notification lists what changed and
    /// none of it is synced for the shared zone.
    static func touchesSyncedRecords(_ userInfo: [AnyHashable: Any]?) -> Bool {
        touchesSyncedRecords(userInfo, spaces: [.shared])
    }

    /// Space-aware variant of ``touchesSyncedRecords(_:)``.
    static func touchesSyncedRecords(_ userInfo: [AnyHashable: Any]?, spaces: Set<SyncSpace>) -> Bool {
        let allowed = entityNames(for: spaces)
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
            if ids.contains(where: { allowed.contains($0.entityName) }) { return true }
        }
        return !listedAny
    }

    /// The synced rows one `didSave` notification lists for the shared zone.
    ///
    /// Note that `.shared`-only excludes `LocalDecision` (which also stores
    /// `TripCoverChoice` / `TripCoverFocusChoice`); callers feeding
    /// ``SyncLibrarySnapshot`` should pass `spaces: [.shared, .own]` so trip
    /// cover decisions refresh incrementally.
    static func changes(in userInfo: [AnyHashable: Any]?) -> SyncLocalChanges {
        changes(in: userInfo, spaces: [.shared])
    }

    /// Space-aware variant of ``changes(in:)``.
    static func changes(in userInfo: [AnyHashable: Any]?, spaces: Set<SyncSpace>) -> SyncLocalChanges {
        let allowed = entityNames(for: spaces)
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
            for id in ids where allowed.contains(id.entityName) {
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
    /// the shared zone sends, with the rows it lists and the context that saved.
    static func observeSaves(_ handle: @escaping @MainActor @Sendable (SyncLocalChanges, ObjectIdentifier?) -> Void) -> NSObjectProtocol {
        observeSaves(spaces: [.shared], handle)
    }

    /// Space-aware variant of ``observeSaves(_:)`` so own-zone controllers can
    /// react to `Person`, `FaceObservation` and `LocalDecision` saves without
    /// waking shared-zone-only observers.
    static func observeSaves(
        spaces: Set<SyncSpace>,
        _ handle: @escaping @MainActor @Sendable (SyncLocalChanges, ObjectIdentifier?) -> Void
    ) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { note in
            guard Self.touchesSyncedRecords(note.userInfo, spaces: spaces) else { return }
            let listed: SyncLocalChanges = Self.changes(in: note.userInfo, spaces: spaces)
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

    /// Adds another save's changes to these. SwiftData never reuses a deleted
    /// row's persistent identifier, so once an identifier is deleted it stays
    /// deleted even if an earlier debounced save notification arrives later.
    mutating func merge(_ other: SyncLocalChanges) {
        isKnown = isKnown && other.isKnown
        guard isKnown else {
            saved.removeAll()
            deleted.removeAll()
            return
        }
        deleted.formUnion(other.deleted)
        saved.formUnion(other.saved)
        saved.subtract(deleted)
    }
}
