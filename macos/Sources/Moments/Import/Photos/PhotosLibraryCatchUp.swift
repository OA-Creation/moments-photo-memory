import Foundation
import MomentsCore
import SwiftData

/// The store side of keeping Apple Photos references current: reading the
/// library's Apple Photos items and writing what changed. Each call opens its
/// own context, so it runs off the main thread with 50,000 photos.
enum PhotosLibraryStore {
    /// This Mac's person's Apple Photos items, Recently Deleted included. A
    /// partner's photos point into their Mac's Photos library, not this one.
    static func entries(in container: ModelContainer, accountID: String = MomentsAccount.localID) -> [PhotosLibraryReconciliation.Entry] {
        let context = ModelContext(container)
        let photos = MediaSource.photos.rawValue
        var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.sourceRaw == photos })
        descriptor.propertiesToFetch = [\.id, \.photosLocalIdentifier, \.photosCloudIdentifier, \.photosAssetMissing, \.ownerAccountID, \.captureDate]
        let items = (try? context.fetch(descriptor)) ?? []
        return items.compactMap { item in
            guard (item.ownerAccountID ?? MomentsAccount.localID) == accountID,
                  let local = item.photosLocalIdentifier else { return nil }
            return PhotosLibraryReconciliation.Entry(
                id: item.id,
                localIdentifier: local,
                cloudIdentifier: item.photosCloudIdentifier,
                isMarkedMissing: item.photosAssetMissing == true,
                captureDate: item.captureDate
            )
        }
    }

    /// Points relinked items at this Mac's photo and sets or clears the
    /// "no longer in Apple Photos" mark. Returns whether anything changed.
    @discardableResult
    static func apply(_ plan: PhotosLibraryReconciliation.Plan, in container: ModelContainer) throws -> Bool {
        guard !plan.isEmpty else { return false }
        let missing = Set(plan.newlyMissing)
        let found = Set(plan.foundAgain)
        let targetIDs = Array(plan.relinked.keys) + plan.newlyMissing + plan.foundAgain
        let context = ModelContext(container)
        let items = try ChunkedFetch.itemsOrThrow(
            withIDs: targetIDs,
            propertiesToFetch: [\MediaItem.id, \MediaItem.sourceRaw, \MediaItem.photosLocalIdentifier, \MediaItem.photosAssetMissing],
            context: context
        )
        var changed = false
        for item in items where item.source == .photos {
            if let local = plan.relinked[item.id] {
                item.photosLocalIdentifier = local
                item.photosAssetMissing = false
            } else if missing.contains(item.id) {
                item.photosAssetMissing = true
            } else if found.contains(item.id) {
                item.photosAssetMissing = false
            } else {
                continue
            }
            changed = true
        }
        if changed { try context.save() }
        return changed
    }

    /// Marks the items of deleted Apple Photos assets; returns how many.
    @discardableResult
    static func markMissing(localIdentifiers: [String], in container: ModelContainer) throws -> Int {
        guard !localIdentifiers.isEmpty else { return 0 }
        let context = ModelContext(container)
        let items = try ChunkedFetch.photosItemsOrThrow(
            withLocalIdentifiers: localIdentifiers,
            propertiesToFetch: [\MediaItem.id, \MediaItem.photosLocalIdentifier, \MediaItem.photosAssetMissing],
            context: context
        )
        var count = 0
        for item in items {
            guard item.photosAssetMissing != true else { continue }
            item.photosAssetMissing = true
            count += 1
        }
        if count > 0 { try context.save() }
        return count
    }

    /// Clears the "no longer in Apple Photos" mark of photos Photos has
    /// again (restored from its own Recently Deleted, or shown again).
    /// Only marked photos are read, so it costs little with 50,000 photos.
    /// Like `markMissing`, any owner: a `.photos` item's local identifier
    /// always points into this Mac's Photos library (a partner's photos come
    /// in as shared items). Returns the local identifiers cleared.
    @discardableResult
    static func clearMissing(localIdentifiers: [String], in container: ModelContainer) throws -> Set<String> {
        guard !localIdentifiers.isEmpty else { return [] }
        let ids = Set(localIdentifiers)
        let context = ModelContext(container)
        let photos = MediaSource.photos.rawValue
        let missing: Bool? = true
        var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.sourceRaw == photos && $0.photosAssetMissing == missing })
        descriptor.propertiesToFetch = [\.id, \.photosLocalIdentifier, \.photosAssetMissing]
        var cleared = Set<String>()
        for item in try context.fetch(descriptor) {
            guard let local = item.photosLocalIdentifier, ids.contains(local) else { continue }
            item.photosAssetMissing = false
            cleared.insert(local)
        }
        if !cleared.isEmpty { try context.save() }
        return cleared
    }

    /// Follows photos deleted in Apple Photos: a photo without a written or voice
    /// memory, comment or note by either person goes to Recently
    /// Deleted, as if deleted here, and is remembered as deleted with Photos,
    /// so restoring it in Photos brings it back. A protected photo stays,
    /// marked as no longer in Photos. Only this Mac's own photos. Returns the
    /// local identifiers moved to Recently Deleted.
    ///
    /// When a large part of the library goes at once (`PhotosDeletionBurst`),
    /// nothing is moved: the photos are only marked, and those moved since
    /// the loss began come back out of Recently Deleted, marked too.
    @discardableResult
    static func followDeletions(localIdentifiers: [String], in container: ModelContainer, now: Date = .now) throws -> [String] {
        guard !localIdentifiers.isEmpty else { return [] }
        let context = ModelContext(container)
        let items = try ChunkedFetch.photosItemsOrThrow(
            withLocalIdentifiers: localIdentifiers,
            propertiesToFetch: [\MediaItem.id, \MediaItem.photosLocalIdentifier, \MediaItem.photosAssetMissing, \MediaItem.ownerAccountID, \MediaItem.deletedAt],
            context: context
        ).filter { item in
            (item.ownerAccountID ?? MomentsAccount.localID) == MomentsAccount.localID
        }
        guard !items.isEmpty else { return [] }
        if try isUnusualLoss(of: items, context: context, now: now) {
            try PeopleScanWriteBarrier.withLock { try keepInsteadOfDeleting(items, context: context, now: now) }
            return []
        }
        let protectedIDs = try protectedPhotoIDs(items, context: context)
        return try PeopleScanWriteBarrier.withLock {
            var trashed: [String] = []
            var changedAny = false
            for item in items {
                var changed = false
                if item.photosAssetMissing != true {
                    item.photosAssetMissing = true
                    changed = true
                }
                if item.deletedAt == nil, !protectedIDs.contains(item.id), let local = item.photosLocalIdentifier {
                    item.deletedAt = now
                    item.deletedBy = MomentsAccount.localID
                    item.updatedAt = now
                    item.updatedBy = MomentsAccount.localID
                    trashed.append(local)
                    changed = true
                }
                guard changed else { continue }
                changedAny = true
            }
            guard changedAny else { return [] }
            // Remembered before the save, so a restore in Photos that arrives
            // right after finds it.
            PhotosDeletedWithPhotos.add(trashed)
            try context.save()
            return trashed
        }
    }

    /// The photos followed into Recently Deleted within the burst window.
    /// Read from the library, so quitting never starts the count again.
    private static func recentlyFollowed(context: ModelContext, now: Date) throws -> [MediaItem] {
        let followed = PhotosDeletedWithPhotos.identifiers()
        guard !followed.isEmpty else { return [] }
        let photos = MediaSource.photos.rawValue
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.sourceRaw == photos && $0.deletedAt != nil })
        return try context.fetch(descriptor).filter { item in
            guard let local = item.photosLocalIdentifier, followed.contains(local), RecentlyDeleted.canDelete(item) else { return false }
            return PhotosDeletionBurst.continues(lastSeen: item.deletedAt, now: now)
        }
    }

    private static func isUnusualLoss(of items: [MediaItem], context: ModelContext, now: Date) throws -> Bool {
        if PhotosDeletionBurst.continues(lastSeen: PhotosUnusualLoss.lastSeen(), now: now) { return true }
        let going = items.filter { $0.deletedAt == nil && $0.photosAssetMissing != true }.count
        let gone = try recentlyFollowed(context: context, now: now).count
        guard going + gone >= PhotosDeletionBurst.minimumCount else { return false }
        let photos = MediaSource.photos.rawValue
        let missing: Bool? = true
        let kept = try context.fetchCount(FetchDescriptor<MediaItem>(predicate: #Predicate {
            $0.sourceRaw == photos && $0.deletedAt == nil
        }))
        let marked = try context.fetchCount(FetchDescriptor<MediaItem>(predicate: #Predicate {
            $0.sourceRaw == photos && $0.deletedAt == nil && $0.photosAssetMissing == missing
        }))
        return PhotosDeletionBurst.isUnusual(removed: going + gone, library: kept - marked + gone)
    }

    private static func keepInsteadOfDeleting(_ items: [MediaItem], context: ModelContext, now: Date) throws {
        let back = try recentlyFollowed(context: context, now: now)
        // Read before the marks below. A photo or two deleted meanwhile does
        // not make the loss last longer, or someone who deletes a little
        // every day would never be followed again.
        let going = items.filter { $0.deletedAt == nil && $0.photosAssetMissing != true }.count
        let goesOn = PhotosDeletionBurst.continues(lastSeen: PhotosUnusualLoss.lastSeen(), now: now)
        for item in back {
            item.deletedAt = nil
            item.deletedBy = nil
            item.updatedAt = now
            item.updatedBy = MomentsAccount.localID
        }
        for item in items + back where item.photosAssetMissing != true { item.photosAssetMissing = true }
        // Remembered before the save: a step that arrives after a failed save
        // must not be followed as an ordinary deletion.
        if !goesOn || going >= PhotosDeletionBurst.minimumCount { PhotosUnusualLoss.remember(now) }
        if context.hasChanges { try context.save() }
        PhotosDeletedWithPhotos.remove(back.compactMap(\.photosLocalIdentifier))
        MomentsLog.notice(.importing, "photos-unusual-loss-only-marked", count: items.count + back.count)
    }

    /// Brings back photos that went to Recently Deleted because they were
    /// deleted in Apple Photos, once Photos has them again (restored from its
    /// own Recently Deleted). Photos deleted in Moments by hand stay where
    /// they are. Returns the local identifiers brought back.
    @discardableResult
    static func followRestores(localIdentifiers: [String], in container: ModelContainer, now: Date = .now) throws -> [String] {
        let followed = PhotosDeletedWithPhotos.identifiers()
        let ids = Set(localIdentifiers).intersection(followed)
        guard !ids.isEmpty else { return [] }
        let context = ModelContext(container)
        let items = try ChunkedFetch.photosItemsOrThrow(
            withLocalIdentifiers: ids,
            propertiesToFetch: [\MediaItem.id, \MediaItem.photosLocalIdentifier, \MediaItem.photosAssetMissing, \MediaItem.ownerAccountID, \MediaItem.deletedAt],
            context: context
        )
        var restored: [String] = []
        var changed = false
        for item in items {
            guard let local = item.photosLocalIdentifier, ids.contains(local), RecentlyDeleted.canDelete(item) else { continue }
            if item.deletedAt != nil {
                item.deletedAt = nil
                item.deletedBy = nil
                item.updatedAt = now
                item.updatedBy = MomentsAccount.localID
                restored.append(local)
            } else if item.photosAssetMissing != true {
                continue
            }
            // Brought back by hand already: it is in Photos again.
            item.photosAssetMissing = false
            changed = true
        }
        if changed { try context.save() }
        PhotosDeletedWithPhotos.remove(Array(ids))
        return restored
    }

    /// Keep either person's writing or recording, even before transcription
    /// and when voice capture has since been disabled.
    private static func protectedPhotoIDs(_ items: [MediaItem], context: ModelContext) throws -> Set<String> {
        func written(_ text: String) -> Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var found = Set<String>()
        var memoryOwners: [String: String] = [:]
        for item in items {
            for memory in item.memories {
                memoryOwners[memory.id] = item.id
                if written(memory.text) { found.insert(item.id) }
            }
        }
        let mediaIDs = items.map(\.id)
        for start in stride(from: 0, to: mediaIDs.count, by: 500) {
            let chunk = Array(mediaIDs[start..<min(start + 500, mediaIDs.count)])
            for note in try context.fetch(FetchDescriptor<PhotoNote>(predicate: #Predicate { chunk.contains($0.mediaID) })) where written(note.text) {
                found.insert(note.mediaID)
            }
            for voice in try context.fetch(FetchDescriptor<VoiceMemory>(predicate: #Predicate { chunk.contains($0.mediaID) })) {
                found.insert(voice.mediaID)
            }
        }
        let memoryIDs = Array(memoryOwners.keys)
        for start in stride(from: 0, to: memoryIDs.count, by: 500) {
            let chunk = Array(memoryIDs[start..<min(start + 500, memoryIDs.count)])
            for comment in try context.fetch(FetchDescriptor<Comment>(predicate: #Predicate { chunk.contains($0.memoryID) })) where written(comment.text) {
                if let owner = memoryOwners[comment.memoryID] { found.insert(owner) }
            }
        }
        return found
    }

    /// What following edits made in Apple Photos changes in Moments.
    struct EditPlan: Equatable, Sendable {
        /// Assets whose date, place or size Moments takes over: the import
        /// reads them again.
        var refresh: [String] = []
        /// A date or place changed, so chapters nobody touched are grouped
        /// again; a new size alone changes no chapter.
        var regroups = false
        /// Photos (item ids) whose place follows their new camera location.
        var placeFollows: [String] = []
        /// This Mac's photos of the edited assets, item id by asset, for
        /// their thumbnails.
        var itemIDs: [String: String] = [:]
        /// The same with photos in Recently Deleted, for the small copies the
        /// partner sees: a photo put back must not bring its earlier look.
        var copyIDs: [String: [String]] = [:]
    }

    /// Compares what Apple Photos now says of edited assets with this Mac's
    /// own photos in Moments (`PhotosEditFollowing`): a time corrected in
    /// Moments and a location set by hand there stay. Photos in Recently
    /// Deleted and the partner's photos are left alone.
    static func editPlan(for facts: [PhotosAssetFacts], in container: ModelContainer) -> EditPlan {
        guard !facts.isEmpty else { return EditPlan() }
        let byLocal = Dictionary(facts.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { _, last in last })
        let context = ModelContext(container)
        let photos = MediaSource.photos.rawValue
        var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.sourceRaw == photos })
        descriptor.propertiesToFetch = [
            \.id, \.photosLocalIdentifier, \.ownerAccountID, \.captureDate, \.deletedAt,
            \.userCorrectedCaptureDateUTC, \.latitude, \.longitude, \.width, \.height
        ]
        var plan = EditPlan()
        for item in (try? context.fetch(descriptor)) ?? [] {
            guard let local = item.photosLocalIdentifier, let fact = byLocal[local],
                  (item.ownerAccountID ?? MomentsAccount.localID) == MomentsAccount.localID else { continue }
            plan.copyIDs[local, default: []].append(item.id)
            guard item.deletedAt == nil else { continue }
            plan.itemIDs[local] = item.id
            let stored = PhotosEditFollowing.Stored(
                captureDate: item.captureDate,
                location: item.cameraLocation,
                timeSetByHand: item.userCorrectedCaptureDateUTC != nil,
                placeSetByHand: false
            )
            // A place the import would not keep (0, 0) is no place.
            let location = fact.location.flatMap { point in
                ImportLocation.usable(latitude: point.latitude, longitude: point.longitude).map { _ in point }
            }
            var changes = PhotosEditFollowing.changes(stored: stored, creationDate: fact.creationDate, location: location)
            // Read only for a moved photo: it looks through the overrides.
            if changes.contains(.place), item.manualLocation != nil { changes.remove(.place) }
            // Cropped: the stored size is the old one.
            let resized = fact.pixelWidth > 0 && fact.pixelHeight > 0
                && (fact.pixelWidth != item.width || fact.pixelHeight != item.height)
            guard !changes.isEmpty || resized else { continue }
            plan.refresh.append(local)
            if !changes.isEmpty { plan.regroups = true }
            if changes.contains(.place) { plan.placeFollows.append(item.id) }
        }
        plan.refresh.sort()
        plan.placeFollows.sort()
        return plan
    }

    /// Moves photos to the place of their camera location, once the import
    /// has read the new one (`ManualLocationEditing.followCameraLocation`).
    /// Returns whether a new city or area waits for its name.
    static func followPlaces(itemIDs: [String], in container: ModelContainer, now: Date = .now) throws -> Bool {
        guard !itemIDs.isEmpty else { return false }
        let context = ModelContext(container)
        let items = try ChunkedFetch.itemsOrThrow(withIDs: itemIDs, context: context).filter { item in
            item.deletedAt == nil && item.manualLocation == nil
        }
        let namesNeeded = ManualLocationEditing.followCameraLocation(of: items, context: context, now: now)
        if context.hasChanges { try context.save() }
        return namesNeeded
    }

    /// Photos still in the library whose Apple Photos asset is gone.
    static func missingCount(in context: ModelContext) -> Int {
        let photos = MediaSource.photos.rawValue
        let missing: Bool? = true
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate {
            $0.sourceRaw == photos && $0.photosAssetMissing == missing && $0.deletedAt == nil
        })
        return (try? context.fetchCount(descriptor)) ?? 0
    }

    /// Own-zone synced photos (`sourceRaw == "shared"`) that arrived without a
    /// local Apple Photos identifier on this Mac (for example after a fresh
    /// reinstall or device swap) yet carry a `photosCloudIdentifier` that can
    /// be rebound once Apple Photos access is available.
    static func syncedOwnCloudEntries(
        in container: ModelContainer,
        accountID: String = MomentsAccount.localID
    ) -> [(id: String, cloudIdentifier: String)] {
        let context = ModelContext(container)
        let shared = SyncModelCoding.sharedSourceRaw
        let predicate: Predicate<MediaItem> = #Predicate<MediaItem> { item in
            item.sourceRaw == shared && item.deletedAt == nil
        }
        var descriptor = FetchDescriptor<MediaItem>(predicate: predicate)
        descriptor.propertiesToFetch = [
            \MediaItem.id,
            \MediaItem.photosLocalIdentifier,
            \MediaItem.photosCloudIdentifier,
            \MediaItem.ownerAccountID
        ]
        let items: [MediaItem] = (try? context.fetch(descriptor)) ?? []
        return items.compactMap { (item: MediaItem) -> (id: String, cloudIdentifier: String)? in
            guard item.photosLocalIdentifier == nil,
                  (item.ownerAccountID ?? MomentsAccount.localID) == accountID,
                  let cloudID = item.photosCloudIdentifier?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines),
                  !cloudID.isEmpty else { return nil }
            return (id: item.id, cloudIdentifier: cloudID)
        }
    }

    /// Writes resolved `photosLocalIdentifier` values onto own-zone synced
    /// photos on this Mac without overwriting already-taken local identifiers.
    /// Returns the `MediaItem.id`s that were updated.
    @discardableResult
    static func rebindSyncedPhotos(
        _ localByMediaID: [String: String],
        in container: ModelContainer
    ) throws -> Set<String> {
        guard !localByMediaID.isEmpty else { return [] }
        let context = ModelContext(container)
        let existingPredicate: Predicate<MediaItem> = #Predicate<MediaItem> { item in
            item.photosLocalIdentifier != nil
        }
        var existingDescriptor = FetchDescriptor<MediaItem>(predicate: existingPredicate)
        existingDescriptor.propertiesToFetch = [\MediaItem.photosLocalIdentifier]
        var taken = Set(((try? context.fetch(existingDescriptor)) ?? []).compactMap(\.photosLocalIdentifier))
        let targetIDs = Array(localByMediaID.keys)
        var rebound = Set<String>()
        for item in try ChunkedFetch.itemsOrThrow(withIDs: targetIDs, context: context) {
            guard item.photosLocalIdentifier == nil,
                  let localID = localByMediaID[item.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !localID.isEmpty,
                  taken.insert(localID).inserted else { continue }
            item.photosLocalIdentifier = localID
            item.photosAssetMissing = false
            rebound.insert(item.id)
        }
        if !rebound.isEmpty { try context.save() }
        return rebound
    }
}

/// The Apple Photos assets whose photos were removed from Moments for good
/// (purged from Recently Deleted). When Photos' change history cannot be
/// read and the library is compared instead, these are not new photos, so a
/// photo someone removed never comes back on its own. Only this Mac's own
/// photos: a partner's identifiers point into another library. A library
/// decision: local, travels with backups, never synced.
enum PhotosRemovedInMoments {
    static let key = "moments.photos.removedAssets"

    /// One change at a time: a purge may run while a launch check reads.
    private static let lock = NSLock()

    static func identifiers(store: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        Set(store.stringArray(forKey: key) ?? [])
    }

    static func add(_ identifiers: [String], store: any DecisionStore = LibraryDecisions.shared) {
        guard !identifiers.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var all = store.stringArray(forKey: key) ?? []
        let before = all.count
        var known = Set(all)
        for identifier in identifiers where known.insert(identifier).inserted {
            all.append(identifier)
        }
        guard all.count > before else { return }
        store.set(all, forKey: key)
    }
}

/// Places and chapters still owed to edits made in Apple Photos. Written
/// before the photos take an edit over and cleared once their places and
/// chapters have followed, so a quit or a stop in between does not lose the
/// move: by then the photo holds its new place, and comparing with Photos no
/// longer shows it. A library decision, local to this Mac.
enum PhotosEditsOwed {
    static let placesKey = "moments.photos.editPlacesOwed"
    static let regroupKey = "moments.photos.editRegroupOwed"

    /// Photos (Moments identifiers) whose place has to follow their new
    /// camera location.
    static func places(store: any DecisionStore = LibraryDecisions.shared) -> [String] {
        store.stringArray(forKey: placesKey) ?? []
    }

    static func regroups(store: any DecisionStore = LibraryDecisions.shared) -> Bool {
        store.object(forKey: regroupKey) as? Bool ?? false
    }

    static func owe(places: [String], regroups: Bool, store: any DecisionStore = LibraryDecisions.shared) {
        if places.isEmpty { store.removeObject(forKey: placesKey) } else { store.set(places, forKey: placesKey) }
        if regroups { store.set(true, forKey: regroupKey) } else { store.removeObject(forKey: regroupKey) }
    }

    static func clear(store: any DecisionStore = LibraryDecisions.shared) {
        store.removeObject(forKey: placesKey)
        store.removeObject(forKey: regroupKey)
    }
}

/// The members of the chosen albums when Moments last looked, so a photo
/// added to one of them later is found (`PhotosLibraryChanges.addedToAlbums`).
/// Kept for one set of albums; choosing other albums starts over. Local
/// identifiers of this Mac's library. A library decision: local, travels
/// with backups, never synced.
enum PhotosAlbumMembers {
    static let key = "moments.photos.albumMembersSeen"
    static let albumsKey = "moments.photos.albumMembersSeenAlbums"

    /// The members seen for exactly these albums; nil before the first look.
    static func seen(for albums: [String], store: any DecisionStore = LibraryDecisions.shared) -> Set<String>? {
        guard let stored = store.stringArray(forKey: albumsKey), Set(stored) == Set(albums),
              let members = store.stringArray(forKey: key) else { return nil }
        return Set(members)
    }

    static func remember(_ members: Set<String>, for albums: [String], store: any DecisionStore = LibraryDecisions.shared) {
        store.set(members.sorted(), forKey: key)
        store.set(Array(Set(albums)).sorted(), forKey: albumsKey)
    }
}

/// When Apple Photos last lost an unusually large part of the library
/// (`PhotosDeletionBurst`), so later, smaller steps of the same loss are only
/// marked too, also after a restart. A library decision, never synced.
enum PhotosUnusualLoss {
    static let key = "moments.photos.unusualLossSeenAt"

    static func lastSeen(store: any DecisionStore = LibraryDecisions.shared) -> Date? {
        (store.object(forKey: key) as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
    }

    static func remember(_ date: Date, store: any DecisionStore = LibraryDecisions.shared) {
        store.set(NSNumber(value: date.timeIntervalSince1970), forKey: key)
    }
}

/// The Apple Photos assets whose photos went to Recently Deleted because
/// they were deleted in Photos, so restoring one in Photos brings its photo
/// back, and a photo deleted here by hand is never brought back that way.
/// Local identifiers of this Mac's own photos only. A library decision:
/// local, travels with backups, never synced.
enum PhotosDeletedWithPhotos {
    static let key = "moments.photos.deletedWithPhotos"
    private static let lock = NSLock()

    static func identifiers(store: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        Set(store.stringArray(forKey: key) ?? [])
    }

    static func add(_ identifiers: [String], store: any DecisionStore = LibraryDecisions.shared) {
        guard !identifiers.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var all = store.stringArray(forKey: key) ?? []
        let before = all.count
        var known = Set(all)
        for identifier in identifiers where known.insert(identifier).inserted {
            all.append(identifier)
        }
        guard all.count > before else { return }
        store.set(all, forKey: key)
    }

    static func remove(_ identifiers: [String], store: any DecisionStore = LibraryDecisions.shared) {
        guard !identifiers.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let gone = Set(identifiers)
        let all = store.stringArray(forKey: key) ?? []
        let kept = all.filter { !gone.contains($0) }
        guard kept.count < all.count else { return }
        store.set(kept, forKey: key)
    }
}
