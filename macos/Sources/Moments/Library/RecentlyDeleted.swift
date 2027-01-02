import Foundation
import MomentsCore
import SwiftData

/// Serializes scan commits with trashing and purge so a late detector result
/// cannot recreate face data after a photo has left the live library.
enum PeopleScanWriteBarrier {
    private static let lock = NSRecursiveLock()

    static func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// Taking photos out of Moments, the way Photos does it: they go to Recently
/// Deleted first, wait there for 30 days and are then purged. Only the
/// Moments record goes (its notes, faces and group places with it); the
/// original file on disk and the Apple Photos asset are never touched.
///
/// Each person deletes only the photos they added (`ownerAccountID`); a
/// partner's photos are left as they are.
enum RecentlyDeleted {
    static let retentionDays = 30
    static let retention: TimeInterval = TimeInterval(retentionDays) * 86_400

    // A failed purge stays in the editing context for Try Again or autosave.
    // Match saved row identifiers so rollback and unrelated saves cannot clean it.
    private struct PendingCleanup {
        let photos: Set<PersistentIdentifier>
        var deleted: Set<PersistentIdentifier>
        let finish: @MainActor () -> Void
    }

    @MainActor private static var pending: [PendingCleanup] = []
    @MainActor private static let saveObserver = NotificationCenter.default.addObserver(
        forName: ModelContext.didSave, object: nil, queue: nil
    ) { note in
        let key = ModelContext.NotificationKey.deletedIdentifiers
        let value = note.userInfo?[key] ?? note.userInfo?[key.rawValue]
        let deleted = value as? Set<PersistentIdentifier> ?? Set(value as? [PersistentIdentifier] ?? [])
        guard !deleted.isEmpty else { return }
        if Thread.isMainThread { MainActor.assumeIsolated { didSave(deleted) } }
        else { Task { @MainActor in didSave(deleted) } }
    }

    @MainActor
    private static func didSave(_ deleted: Set<PersistentIdentifier>) {
        var completed: [@MainActor () -> Void] = []
        for index in pending.indices.reversed() {
            pending[index].deleted.formUnion(deleted.intersection(pending[index].photos))
            if pending[index].photos.isSubset(of: pending[index].deleted) {
                completed.append(pending.remove(at: index).finish)
            }
        }
        completed.forEach { $0() }
    }

    /// Whether `accountID` added this photo and so may delete it.
    static func canDelete(_ item: MediaItem, accountID: String = MomentsAccount.localID) -> Bool {
        (item.ownerAccountID ?? MomentsAccount.localID) == accountID
    }

    /// Moves the photos `accountID` may delete to Recently Deleted and
    /// returns their ids. Others' photos and ones already there are skipped.
    @discardableResult
    static func moveToTrash(_ items: [MediaItem], accountID: String = MomentsAccount.localID, now: Date = .now, context: ModelContext) -> [String] {
        PeopleScanWriteBarrier.withLock { moveToTrashLocked(items, accountID: accountID, now: now, context: context) }
    }

    private static func moveToTrashLocked(_ items: [MediaItem], accountID: String, now: Date, context: ModelContext) -> [String] {
        let moving = items.filter { $0.deletedAt == nil && canDelete($0, accountID: accountID) }
        for item in moving {
            item.deletedAt = now
            item.deletedBy = accountID
            item.updatedAt = now
            item.updatedBy = accountID
        }
        // Deleted by hand now: restoring it in Photos never brings it back.
        PhotosDeletedWithPhotos.remove(moving.compactMap(\.photosLocalIdentifier))
        if !moving.isEmpty { context.saveOrReport() }
        return moving.map(\.id)
    }

    /// Puts photos back from Recently Deleted, in their trips, groups and
    /// chapters as before. Returns the ids that came back.
    @discardableResult
    static func recover(_ items: [MediaItem], accountID: String = MomentsAccount.localID, now: Date = .now, context: ModelContext) -> [String] {
        let back = items.filter { $0.deletedAt != nil && canDelete($0, accountID: accountID) }
        for item in back {
            item.deletedAt = nil
            item.deletedBy = nil
            item.updatedAt = now
            item.updatedBy = accountID
        }
        // Brought back by hand: Photos no longer decides about it.
        PhotosDeletedWithPhotos.remove(back.compactMap(\.photosLocalIdentifier))
        if !back.isEmpty, context.saveOrReport() {
            NotificationCenter.default.post(name: .photosPutBack, object: nil)
        }
        return back.map(\.id)
    }

    /// When a backup last replaced this library. Kept in user defaults, as it
    /// is about this device's copy and never syncs.
    static let libraryRestoredAtKey = "moments.recentlyDeleted.libraryRestoredAt"

    static func libraryRestoredAt(_ defaults: UserDefaults = .standard) -> Date? {
        defaults.object(forKey: libraryRestoredAtKey) as? Date
    }

    /// When the 30 days begin: at the deletion or, for a photo that came back
    /// in Recently Deleted with a backup, at the restore. Otherwise an old
    /// backup's deleted photos would be purged the moment it opens. The
    /// photo's own date stays as it is, because it syncs.
    private static func waitBegan(_ item: MediaItem, restoredAt: Date?) -> Date? {
        item.deletedAt.map { (deletedAt: Date) -> Date in max(deletedAt, restoredAt ?? deletedAt) }
    }

    /// Whole days before a photo in Recently Deleted is purged, as Photos
    /// counts them: a photo deleted today has 30 days left.
    static func daysLeft(_ item: MediaItem, now: Date = .now, restoredAt: Date? = RecentlyDeleted.libraryRestoredAt()) -> Int {
        guard let began = waitBegan(item, restoredAt: restoredAt) else { return retentionDays }
        let remaining = began.addingTimeInterval(retention).timeIntervalSince(now)
        return max(0, Int((remaining / 86_400).rounded(.up)))
    }

    static func isExpired(_ item: MediaItem, now: Date = .now, restoredAt: Date? = RecentlyDeleted.libraryRestoredAt()) -> Bool {
        guard let began = waitBegan(item, restoredAt: restoredAt) else { return false }
        return now.timeIntervalSince(began) >= retention
    }

    static func trashedItems(context: ModelContext) -> [MediaItem] {
        (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.deletedAt != nil }))) ?? []
    }

    /// Purges the photos whose 30 days are up. Returns how many went.
    @MainActor
    @discardableResult
    static func purgeExpired(
        now: Date = .now,
        context: ModelContext,
        previewFiles: SharedPreviewFiles? = SharedPreviewFiles.standard,
        restoredAt: Date? = RecentlyDeleted.libraryRestoredAt()
    ) -> Int {
        let expired = trashedItems(context: context).filter { isExpired($0, now: now, restoredAt: restoredAt) }
        // Whoever deleted it, the 30 days are the same for both of us.
        return purge(expired, context: context, previewFiles: previewFiles)
    }

    /// Removes photos in Recently Deleted from Moments for good, with what
    /// hangs off them: memories, comments, notes, tags, favorites, faces and
    /// their places in groups and chapters. Photos still in the library and a
    /// partner's photos are never purged here. Cannot be undone.
    @MainActor
    @discardableResult
    static func deletePermanently(
        _ items: [MediaItem],
        accountID: String = MomentsAccount.localID,
        context: ModelContext,
        previewFiles: SharedPreviewFiles? = SharedPreviewFiles.standard,
        thumbnailCache: ThumbnailCache? = nil
    ) -> Int {
        purge(items.filter { canDelete($0, accountID: accountID) }, context: context,
              previewFiles: previewFiles, thumbnailCache: thumbnailCache)
    }

    @MainActor
    private static func purge(
        _ candidates: [MediaItem],
        context: ModelContext,
        previewFiles: SharedPreviewFiles? = SharedPreviewFiles.standard,
        thumbnailCache: ThumbnailCache? = nil
    ) -> Int {
        PeopleScanWriteBarrier.withLock {
            purgeLocked(candidates, context: context, previewFiles: previewFiles, thumbnailCache: thumbnailCache)
        }
    }

    @MainActor
    private static func purgeLocked(
        _ candidates: [MediaItem],
        context: ModelContext,
        previewFiles: SharedPreviewFiles?,
        thumbnailCache: ThumbnailCache?
    ) -> Int {
        let items = candidates.filter { $0.deletedAt != nil }
        guard !items.isEmpty else { return 0 }
        let idSet = Set(items.map(\.id))
        let memoryIDs: [String] = items.flatMap { $0.memories.map(\.id) }
        // String-keyed records first, all fetched before anything is deleted,
        // in chunks so a large purge stays a small query. If any fetch
        // fails, nothing is purged: no photo goes while its faces, notes or
        // comments would stay behind.
        var notes: [PhotoNote] = []
        var memberships: [UserGroupItem] = []
        var faces: [FaceObservation] = []
        var scans: [FaceScanRecord] = []
        var comments: [Comment] = []
        var voices: [VoiceMemory] = []
        do {
            for start in stride(from: 0, to: items.count, by: 500) {
                let ids = items[start..<min(start + 500, items.count)].map(\.id)
                notes += try context.fetch(FetchDescriptor<PhotoNote>(predicate: #Predicate { ids.contains($0.mediaID) }))
                memberships += try context.fetch(FetchDescriptor<UserGroupItem>(predicate: #Predicate { ids.contains($0.mediaID) }))
                faces += try context.fetch(FetchDescriptor<FaceObservation>(predicate: #Predicate { ids.contains($0.mediaID) }))
                scans += try context.fetch(FetchDescriptor<FaceScanRecord>(predicate: #Predicate { ids.contains($0.id) }))
                voices += try context.fetch(FetchDescriptor<VoiceMemory>(predicate: #Predicate { ids.contains($0.mediaID) }))
            }
            for start in stride(from: 0, to: memoryIDs.count, by: 500) {
                let chunk = Array(memoryIDs[start..<min(start + 500, memoryIDs.count)])
                comments += try context.fetch(FetchDescriptor<Comment>(predicate: #Predicate { chunk.contains($0.memoryID) }))
            }
        } catch {
            return 0
        }
        // This Mac's Apple Photos assets, so a later comparison with Photos
        // does not take them for new photos.
        let photos = MediaSource.photos.rawValue
        let removedAssets: [String] = items.compactMap { item in
            guard item.sourceRaw == photos,
                  (item.ownerAccountID ?? MomentsAccount.localID) == MomentsAccount.localID else { return nil }
            return item.photosLocalIdentifier
        }
        let voiceIDs = voices.map(\.id)
        let voiceRoot = VoiceAudioStore.rootFolder(in: VoiceAudioStore.defaultStoreFolderURL())
        let photoRows = Set(items.map(\.persistentModelID))
        for record in notes { context.delete(record) }
        for record in memberships { context.delete(record) }
        for record in faces { context.delete(record) }
        for record in scans { context.delete(record) }
        for record in comments { context.delete(record) }
        for record in voices { context.delete(record) }
        for item in items {
            for join in item.mediaTags { context.delete(join) }
            for favorite in item.favorites { context.delete(favorite) }
            // This photo's own place fixes; place-wide renames have no photo and stay.
            for override in item.placeOverrides { context.delete(override) }
            // Memories and their revisions go with the photo (cascade).
            context.delete(item)
        }
        let cleanup: @MainActor () -> Void = {
            PhotosRemovedInMoments.add(removedAssets)
            PhotosDeletedWithPhotos.remove(removedAssets)
            previewFiles?.removeFiles(for: idSet)
            (thumbnailCache ?? ThumbnailCache.shared).removeFiles(for: idSet)
            if !voiceIDs.isEmpty {
                VoiceAudioStore.removeAudioFiles(
                    voiceIDs: voiceIDs,
                    in: voiceRoot
                )
            }
        }
        guard context.saveOrReport() else {
            _ = saveObserver
            pending.append(PendingCleanup(photos: photoRows, deleted: [], finish: cleanup))
            return 0
        }
        cleanup()
        return items.count
    }
}
