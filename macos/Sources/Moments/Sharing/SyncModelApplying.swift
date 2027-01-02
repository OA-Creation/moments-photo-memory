// high-risk: sharing: writes the records that arrived from the other person into the store
import Foundation
import MomentsCore
import SwiftData

/// Writes records that arrived from the server into SwiftData.
///
/// Only the fields `SyncSchema` lists are written. A record whose parent has
/// not arrived yet keeps the parent's ID; when the parent arrives, its
/// waiting children are linked.
struct SyncModelApplier {
    /// Existing rows named by one incoming batch plus rows created while it
    /// is applied. The index is batch-scoped so failed applies cannot leak
    /// stale objects into a later batch.
    final class BatchLookupIndex {
        private let queriedMediaIDs: Set<String>
        private let queriedTripIDs: Set<String>
        private let duplicateMediaIDs: Set<String>
        private let duplicateTripIDs: Set<String>
        private(set) var mediaByID: [String: MediaItem]
        private(set) var tripsByID: [String: Trip]

        init(records: [SyncRecord], accounts: SyncAccountMap, context: ModelContext) throws {
            var mediaIDs = Set<String>()
            var tripIDs = Set<String>()
            for wireRecord in records {
                var identifiedRecord = wireRecord
                if let id = wireRecord.fields[SyncSchema.idField]?.stringValue { identifiedRecord.id = id }
                let record = accounts.fromWire(identifiedRecord)
                switch record.type {
                case .mediaItem:
                    mediaIDs.insert(record.id)
                    if let id = record.string("tripID") { tripIDs.insert(id) }
                case .trip:
                    tripIDs.insert(record.id)
                default:
                    if let id = record.string("mediaID") { mediaIDs.insert(id) }
                }
            }
            queriedMediaIDs = mediaIDs
            queriedTripIDs = tripIDs
            var indexedMedia: [String: MediaItem] = [:]
            var duplicateMedia = Set<String>()
            for item in try ChunkedFetch.itemsOrThrow(withIDs: mediaIDs, context: context) {
                if duplicateMedia.contains(item.id) { continue }
                if indexedMedia.removeValue(forKey: item.id) != nil {
                    duplicateMedia.insert(item.id)
                } else {
                    indexedMedia[item.id] = item
                }
            }
            mediaByID = indexedMedia
            duplicateMediaIDs = duplicateMedia
            var indexedTrips: [String: Trip] = [:]
            var duplicateTrips = Set<String>()
            for chunk in ChunkedFetch.chunks(tripIDs) {
                for trip in try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { chunk.contains($0.id) })) {
                    if duplicateTrips.contains(trip.id) { continue }
                    if indexedTrips.removeValue(forKey: trip.id) != nil {
                        duplicateTrips.insert(trip.id)
                    } else {
                        indexedTrips[trip.id] = trip
                    }
                }
            }
            tripsByID = indexedTrips
            duplicateTripIDs = duplicateTrips
        }

        func media(_ id: String) -> MediaItem? { mediaByID[id] }
        func trip(_ id: String) -> Trip? { tripsByID[id] }
        func queriedMedia(_ id: String) -> Bool { queriedMediaIDs.contains(id) }
        func queriedTrip(_ id: String) -> Bool { queriedTripIDs.contains(id) }
        func hasDuplicateMedia(_ id: String) -> Bool { duplicateMediaIDs.contains(id) }
        func hasDuplicateTrip(_ id: String) -> Bool { duplicateTripIDs.contains(id) }
        func add(_ item: MediaItem) { if !hasDuplicateMedia(item.id) { mediaByID[item.id] = item } }
        func add(_ trip: Trip) { if !hasDuplicateTrip(trip.id) { tripsByID[trip.id] = trip } }
        func removeMedia(_ id: String) { mediaByID.removeValue(forKey: id) }
        func removeTrip(_ id: String) { tripsByID.removeValue(forKey: id) }
    }

    /// Collects applied `MediaItem`s across a batch so waiting memories, tags,
    /// favorites and place overrides are fetched once per batch in chunks
    /// instead of four separate fetches per photo.
    final class MediaChildLinkBatch {
        private var itemsByID: [String: MediaItem] = [:]

        var isEmpty: Bool { itemsByID.isEmpty }
        var count: Int { itemsByID.count }

        func add(_ item: MediaItem) {
            itemsByID[item.id] = item
        }

        func item(id: String) -> MediaItem? {
            itemsByID[id]
        }

        func remove(id: String) {
            itemsByID.removeValue(forKey: id)
        }

        @discardableResult
        func take(id: String) -> MediaItem? {
            itemsByID.removeValue(forKey: id)
        }

        func takeAll() -> [String: MediaItem] {
            let taken = itemsByID
            itemsByID.removeAll(keepingCapacity: true)
            return taken
        }
    }

    let context: ModelContext
    let accounts: SyncAccountMap
    /// Place links whose target has not arrived yet (SwiftData keeps these
    /// two only as relationships, so the ID is remembered here).
    let orphans: SyncOrphanLinks
    /// Person avatar files on disk; nil when avatars are not synced.
    let avatars: PersonAvatarFiles?
    /// Optional batch accumulator for deferring `linkChildren(ofMedia:)` across
    /// a fetched batch. Nil links immediately for single-record callers.
    let mediaChildLinkBatch: MediaChildLinkBatch?
    let batchLookupIndex: BatchLookupIndex?
    /// Target `DailyMoment.circleID` when applying records fetched from a
    /// specific zone (`SyncModelCoding.coupleCircleID` for `.shared`, or bare
    /// `circleID` for `.circle`).
    let defaultDailyCircleID: String?
    /// Gates `DailyCirclesFlag`-guarded synced decisions (such as
    /// `moments.people.recipientBindings`) so flag-off devices perform zero
    /// writes or deletions on them.
    let dailyCirclesEnabled: Bool
    /// Gates `CoupleRitualsFlag`-guarded synced decisions (`moments.capsule.openedIDs`).
    let coupleRitualsEnabled: Bool
    let keepsOwnMemoriesWithoutPhoto: Bool

    init(
        context: ModelContext,
        accounts: SyncAccountMap,
        orphans: SyncOrphanLinks,
        avatars: PersonAvatarFiles? = nil,
        mediaChildLinkBatch: MediaChildLinkBatch? = nil,
        batchLookupIndex: BatchLookupIndex? = nil,
        defaultDailyCircleID: String? = nil,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        coupleRitualsEnabled: Bool = CoupleRitualsFlag.isEnabled,
        keepsOwnMemoriesWithoutPhoto: Bool = false
    ) {
        self.keepsOwnMemoriesWithoutPhoto = keepsOwnMemoriesWithoutPhoto
        self.context = context
        self.accounts = accounts
        self.orphans = orphans
        self.avatars = avatars
        self.mediaChildLinkBatch = mediaChildLinkBatch
        self.batchLookupIndex = batchLookupIndex
        self.defaultDailyCircleID = defaultDailyCircleID
        self.dailyCirclesEnabled = dailyCirclesEnabled
        self.coupleRitualsEnabled = coupleRitualsEnabled
    }

    func apply(_ record: SyncRecord) throws {
        switch record.type {
        case .place: try applyPlace(record)
        case .tag: try applyTag(record)
        case .trip: try applyTrip(record)
        case .mediaItem: try applyMedia(record)
        case .memory: try applyMemory(record)
        case .memoryRevision: try applyRevision(record)
        case .comment: try applyComment(record)
        case .mediaTag: try applyMediaTag(record)
        case .favorite: try applyFavorite(record)
        case .placeOverride: try applyPlaceOverride(record)
        case .userGroup: try applyGroup(record)
        case .userGroupItem: try applyGroupItem(record)
        case .photoNote: try applyPhotoNote(record)
        case .placeNote: try applyPlaceNote(record)
        case .collectionMemory: try applyCollectionMemory(record)
        case .person: try applyPerson(record)
        case .peopleGroup: try applyPeopleGroup(record)
        case .knownPlaceBook: try applyKnownPlaceBook(record)
        case .faceObservation: try applyFaceObservation(record)
        case .circleMeta: try applyCircleMeta(record)
        case .dailyMoment: try applyDailyMoment(record)
        case .dailyReply: try applyDailyReply(record)
        case .dailyReaction: try applyDailyReaction(record)
        case .memoryStamp: try applyMemoryStamp(record)
        case .timeCapsule: try applyTimeCapsule(record)
        case .milestoneDate: try applyMilestoneDate(record)
        case .wishlistPlace: try applyWishlistPlace(record)
        case .voiceMemory: try applyVoiceMemory(record)
        case .previewAsset: break
        }
    }

    /// The server deleted the record. A photo that leaves the share is
    /// removed from this Mac only if it came from the other Mac; this
    /// person's own photo (and its original) is never deleted by sync, and
    /// is this person's again (the same file joined to the other person's
    /// trip was theirs in the zone). Likewise a place or tag this person's
    /// own photos still use (a city through its areas and spots), and a
    /// chapter this person made, only left the share: they stay here.
    /// Returns what left this Mac: the record, unless it stays, and what
    /// SwiftData deletes with it (a photo's memories with their earlier
    /// versions, a memory's earlier versions).
    @discardableResult
    func delete(_ key: SyncRecordKey) throws -> Set<SyncRecordKey> {
        let id = key.id
        switch key.type {
        case .mediaItem:
            guard let item = try findMedia(id) else { return [] }
            if Self.hasLocalOriginal(item) {
                item.ownerAccountID = nil
                return []
            }
            var left: Set<SyncRecordKey> = [key]
            // What this person wrote on the partner's photo stays, without the
            // photo, and is linked again when it returns.
            let isTheirs: Bool = keepsOwnMemoriesWithoutPhoto && !SyncModelCoding.isOwnPhoto(item)
            for memory in Array(item.memories) {
                if isTheirs, AuthorNames.isLocal(memory.authorAccountID) {
                    memory.mediaID = item.id
                    memory.mediaItem = nil
                } else {
                    left.formUnion(Self.goesWith(memory))
                }
            }
            context.delete(item)
            batchLookupIndex?.removeMedia(id)
            try? PartnerAssetBindingStore.removeBindings(forMediaIDs: [id], in: context)
            PartnerAssetBindingStore.shared.evictInMemory(mediaIDs: [id])
            return left
        case .place:
            guard let place = try find(Place.self, #Predicate { $0.id == id }), !Self.isUsedHere(place) else { return [] }
            context.delete(place)
            return [key]
        case .tag:
            guard let tag = try find(Tag.self, #Predicate { $0.id == id }) else { return [] }
            let usedHere = tag.mediaTags.contains { $0.mediaItem.map(Self.hasLocalOriginal) ?? false }
            if usedHere { return [] }
            context.delete(tag)
            return [key]
        case .trip:
            let deleted = try deleteModel(Trip.self, #Predicate { $0.id == id }, key)
            if !deleted.isEmpty { batchLookupIndex?.removeTrip(id) }
            return deleted
        case .memory:
            guard let memory = try find(Memory.self, #Predicate { $0.id == id }) else { return [] }
            let left = Self.goesWith(memory)
            context.delete(memory)
            return left
        case .memoryRevision: return try deleteModel(MemoryRevision.self, #Predicate { $0.id == id }, key)
        case .comment: return try deleteModel(Comment.self, #Predicate { $0.id == id }, key)
        case .mediaTag: return try deleteModel(MediaTag.self, #Predicate { $0.id == id }, key)
        case .favorite: return try deleteModel(Favorite.self, #Predicate { $0.id == id }, key)
        case .placeOverride: return try deleteModel(PlaceOverride.self, #Predicate { $0.id == id }, key)
        case .userGroup:
            guard let group = try find(UserGroup.self, #Predicate { $0.id == id }),
                  !AuthorNames.isLocal(group.ownerAccountID) else { return [] }
            context.delete(group)
            return [key]
        case .userGroupItem: return try deleteModel(UserGroupItem.self, #Predicate { $0.id == id }, key)
        case .photoNote: return try deleteModel(PhotoNote.self, #Predicate { $0.id == id }, key)
        case .placeNote: return try deleteModel(PlaceNote.self, #Predicate { $0.id == id }, key)
        case .collectionMemory: return try deleteModel(CollectionMemory.self, #Predicate { $0.id == id }, key)
        case .person: return try deletePerson(id, key)
        case .peopleGroup: return try deletePeopleGroup(id, key)
        case .knownPlaceBook: return try deleteKnownPlaceBook(id, key)
        case .faceObservation: return try deleteModel(FaceObservation.self, #Predicate { $0.id == id }, key)
        case .circleMeta:
            if let expected = defaultDailyCircleID, id != expected { return [] }
            let deleted = try deleteModel(DailyCircle.self, #Predicate { $0.id == id }, key)
            _ = PersonBindingStore.removeCircleBindings(circleID: id, in: context)
            return deleted
        case .dailyMoment:
            guard let moment = try find(DailyMoment.self, #Predicate { $0.id == id }) else { return [] }
            if let expected = defaultDailyCircleID, !moment.circleID.isEmpty, moment.circleID != expected {
                return []
            }
            context.delete(moment)
            return [key]
        case .dailyReply:
            guard let reply = try find(DailyReply.self, #Predicate { $0.id == id }) else { return [] }
            let replyMomentID = reply.dailyMomentID
            if let expected = defaultDailyCircleID,
               let parent = try find(DailyMoment.self, #Predicate { $0.id == replyMomentID }),
               !parent.circleID.isEmpty, parent.circleID != expected {
                return []
            }
            context.delete(reply)
            return [key]
        case .dailyReaction:
            guard let reaction = try find(DailyReaction.self, #Predicate { $0.id == id }) else { return [] }
            let reactionMomentID = reaction.dailyMomentID
            if let expected = defaultDailyCircleID,
               let parent = try find(DailyMoment.self, #Predicate { $0.id == reactionMomentID }),
               !parent.circleID.isEmpty, parent.circleID != expected {
                return []
            }
            context.delete(reaction)
            return [key]
        case .memoryStamp: return try deleteModel(MemoryStamp.self, #Predicate { $0.id == id }, key)
        case .timeCapsule: return try deleteModel(TimeCapsule.self, #Predicate { $0.id == id }, key)
        case .milestoneDate: return try deleteModel(MilestoneDate.self, #Predicate { $0.id == id }, key)
        case .wishlistPlace: return try deleteModel(WishlistPlace.self, #Predicate { $0.id == id }, key)
        case .voiceMemory: return try deleteModel(VoiceMemory.self, #Predicate { $0.id == id }, key)
        case .previewAsset: return []
        }
    }

    /// A memory and its earlier versions, which SwiftData deletes with it
    /// (``Memory/revisions`` cascades, as ``MediaItem/memories`` does).
    private static func goesWith(_ memory: Memory) -> Set<SyncRecordKey> {
        var keys: Set<SyncRecordKey> = [SyncRecordKey(.memory, memory.id)]
        for revision in memory.revisions { keys.insert(SyncRecordKey(.memoryRevision, revision.id)) }
        return keys
    }

    // MARK: Per type

    private func applyPlace(_ r: SyncRecord) throws {
        let id = r.id
        let place = try find(Place.self, #Predicate { $0.id == id }) ?? insert(Place(id: id, name: ""))
        place.name = r.string("name") ?? ""
        place.kindRaw = r.string("kindRaw") ?? PlaceKind.spot.rawValue
        place.latitude = r.double("latitude")
        place.longitude = r.double("longitude")
        place.mapLink = r.string("mapLink")
        place.updatedAt = r.date("updatedAt") ?? .now
        place.updatedBy = r.string("updatedBy")
        orphans.resolve(.placeParent, of: id, to: nil)
        if let parentID = r.string("parentID") {
            if place.parent?.id != parentID {
                place.parent = try find(Place.self, #Predicate { $0.id == parentID })
                if place.parent == nil { orphans.resolve(.placeParent, of: id, to: parentID) }
            }
        } else {
            place.parent = nil
        }
        // Children and photos that arrived first.
        for childID in orphans.waiting(.placeParent, on: id) {
            if let child = try find(Place.self, #Predicate { $0.id == childID }) { child.parent = place }
            orphans.resolve(.placeParent, of: childID, to: nil)
        }
        for mediaID in orphans.waiting(.mediaPlace, on: id) {
            if let item = try findMedia(mediaID) { item.place = place }
            orphans.resolve(.mediaPlace, of: mediaID, to: nil)
        }
    }

    private func applyTag(_ r: SyncRecord) throws {
        let id = r.id
        let tag = try find(Tag.self, #Predicate { $0.id == id }) ?? insert(Tag(id: id, displayName: ""))
        tag.displayName = r.string("displayName") ?? ""
        tag.normalizedName = r.string("normalizedName") ?? Tag.normalize(tag.displayName)
        tag.updatedAt = r.date("updatedAt") ?? .now
        tag.updatedBy = r.string("updatedBy")
        for join in try context.fetch(FetchDescriptor<MediaTag>(predicate: #Predicate { $0.tagID == id })) where join.tag == nil {
            join.tag = tag
        }
    }

    private func applyTrip(_ r: SyncRecord) throws {
        let id = r.id
        let trip: Trip
        if batchLookupIndex?.hasDuplicateTrip(id) == true {
            trip = try find(Trip.self, #Predicate { $0.id == id }) ?? insert(Trip(id: id, name: ""))
        } else if let indexed = batchLookupIndex?.trip(id) {
            trip = indexed
        } else if batchLookupIndex?.queriedTrip(id) == true {
            trip = insert(Trip(id: id, name: ""))
        } else {
            trip = try find(Trip.self, #Predicate { $0.id == id }) ?? insert(Trip(id: id, name: ""))
        }
        batchLookupIndex?.add(trip)
        trip.name = r.string("name") ?? ""
        trip.startDate = r.date("startDate")
        trip.endDate = r.date("endDate")
        trip.overrideName = r.string("overrideName")
        trip.mergeOverrideID = r.string("mergeOverrideID")
        let decodedSplit = CrossDeviceCoverSync.decodeSplitField(r.string("splitOverrideDayKeys"))
        trip.splitOverrideDayKeys = decodedSplit.baseSplitOverrideDayKeys
        trip.suggestionStatusRaw = r.string("suggestionStatusRaw")
        trip.confirmedAt = r.date("confirmedAt")
        trip.updatedAt = r.date("updatedAt") ?? .now
        trip.updatedBy = r.string("updatedBy")
        if let cover = decodedSplit.cover {
            try applySyncedTripCover(cover, forTripID: id, updatedAt: trip.updatedAt)
        }
        let tripID: String? = id
        for item in try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.tripID == tripID })) where item.trip == nil {
            item.trip = trip
        }
    }

    private func applySyncedTripCover(
        _ cover: CrossDeviceCoverSync.WireTripCoverEnvelope,
        forTripID tripID: String,
        updatedAt: Date
    ) throws {
        if let coverID = cover.coverID, !coverID.isEmpty {
            var choices = try CrossDeviceCoverSync.coverChoices(in: context)
            if choices[tripID] != coverID {
                choices[tripID] = coverID
                try writeDecision(
                    key: TripCoverChoice.defaultsKey,
                    value: TripCoverChoice.encode(choices),
                    updatedAt: updatedAt
                )
            }
        }
        if let focusByPhoto = cover.focus, !focusByPhoto.isEmpty {
            var focusMap = try CrossDeviceCoverSync.coverFocuses(in: context)
            var normalized: [String: CoverFocus] = [:]
            for (photoID, value) in focusByPhoto where !photoID.isEmpty {
                normalized[photoID] = CoverFocus(x: value.x, y: value.y)
            }
            if !normalized.isEmpty, focusMap[tripID] != normalized {
                focusMap[tripID] = normalized
                try writeDecision(
                    key: TripCoverFocusChoice.defaultsKey,
                    value: TripCoverFocusChoice.encode(focusMap),
                    updatedAt: updatedAt
                )
            }
        }
    }

    private func applyMedia(_ r: SyncRecord) throws {
        let id = r.id
        let item: MediaItem
        let wasNewlyInserted: Bool
        if let existing = try findMedia(id) {
            item = existing
            wasNewlyInserted = false
        } else {
            item = insert(MediaItem(id: id, source: .file))
            item.sourceRaw = SyncModelCoding.sharedSourceRaw
            wasNewlyInserted = true
        }
        batchLookupIndex?.add(item)
        item.captureDate = r.date("captureDate")
        item.latitude = r.double("latitude")
        item.longitude = r.double("longitude")
        item.kindRaw = r.string("kindRaw") ?? MediaKind.photo.rawValue
        item.width = r.int("width") ?? 0
        item.height = r.int("height") ?? 0
        item.isScreenshot = r.bool("isScreenshot") ?? false
        item.originalContentHash = r.string("originalContentHash") ?? item.originalContentHash
        item.perceptualHash = r.string("perceptualHash")
        item.localTimeZoneOffsetMinutes = r.int("localTimeZoneOffsetMinutes")
        item.localDayKey = r.string("localDayKey")
        item.timeZoneIdentifier = r.string("timeZoneIdentifier")
        item.timeConfidenceRaw = r.string("timeConfidenceRaw")
        item.userCorrectedCaptureDateUTC = r.date("userCorrectedCaptureDateUTC")
        item.duration = r.double("duration")
        item.deletedAt = r.date("deletedAt")
        item.deletedBy = r.string("deletedBy")
        item.ownerAccountID = local(r.string("ownerAccountID"))
        let rawIncomingSource = r.string("dailySourceJSON")
        let validatedIncomingSource: String? = rawIncomingSource.flatMap {
            PromotedDailySource.decode(from: $0)?.encodedJSON()
        }
        if SyncModelCoding.isOwnPhoto(item) {
            // Own photo: write-once immutable, and never inject onto a local-original photo.
            if let validatedIncomingSource,
               (item.dailySourceJSON?.isEmpty ?? true),
               (wasNewlyInserted || SyncModelCoding.isFromZone(item)) {
                item.dailySourceJSON = validatedIncomingSource
            }
        } else {
            // Partner's photo in the zone: follow the owner's authoritative value
            // (also lets SyncCoordinator.keepingOwnersChoices / putBackMoves revert
            // local tampering of dailySourceJSON back to base's value or nil).
            if let validatedIncomingSource {
                if item.dailySourceJSON != validatedIncomingSource {
                    item.dailySourceJSON = validatedIncomingSource
                }
            } else if rawIncomingSource == nil {
                item.dailySourceJSON = nil
            }
        }
        item.updatedAt = r.date("updatedAt") ?? .now
        item.updatedBy = r.string("updatedBy")

        let tripID = r.string("tripID")
        item.tripID = tripID
        if let tripID {
            if item.trip?.id != tripID {
                if batchLookupIndex?.hasDuplicateTrip(tripID) == true {
                    item.trip = try find(Trip.self, #Predicate { $0.id == tripID })
                } else if batchLookupIndex?.queriedTrip(tripID) == true {
                    item.trip = batchLookupIndex?.trip(tripID)
                } else {
                    item.trip = try find(Trip.self, #Predicate { $0.id == tripID })
                }
            }
        } else {
            item.trip = nil
        }
        orphans.resolve(.mediaPlace, of: id, to: nil)
        if let placeID = r.string("placeID") {
            if item.place?.id != placeID {
                item.place = try find(Place.self, #Predicate { $0.id == placeID })
                if item.place == nil { orphans.resolve(.mediaPlace, of: id, to: placeID) }
            }
        } else {
            item.place = nil
        }
        if let mediaChildLinkBatch {
            mediaChildLinkBatch.add(item)
        } else {
            try linkChildren(ofMedia: item)
        }
        if SyncModelCoding.isOwnPhoto(item) {
            if item.photosCloudIdentifier?.isEmpty ?? true {
                let shardKey = CrossDeviceSyncKeys.photosCloudIDShardKey(forMediaID: id)
                if let shardRow = try find(LocalDecision.self, #Predicate { $0.key == shardKey }),
                   let raw = LibraryDecisions.decode(shardRow.value) as? String,
                   let cloudID = CrossDeviceSyncKeys.decodeStringMap(raw)[id],
                   !cloudID.isEmpty {
                    item.photosCloudIdentifier = cloudID
                }
            }
            if let rawCloudID = item.photosCloudIdentifier {
                let cloudID = rawCloudID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cloudID.isEmpty {
                    let draftKey = CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cloudID)
                    if try find(LocalDecision.self, #Predicate { $0.key == draftKey }) != nil {
                        try linkDeferredChildrenIfNeeded(ofMedia: item)
                        _ = try? PreImportDraftSync.mergePreImportDraftsIfNeeded(forMediaItem: item, in: context)
                    }
                }
            }
        }
    }

    /// Links any deferred orphan children of `item` before merging pre-import
    /// drafts, so `PreImportDraftSync` sees unlinked memories instead of
    /// creating a duplicate.
    private func linkDeferredChildrenIfNeeded(ofMedia item: MediaItem) throws {
        guard let pending = mediaChildLinkBatch?.item(id: item.id) else { return }
        try linkChildren(ofMedia: pending)
        mediaChildLinkBatch?.remove(id: item.id)
    }

    /// Memories, tags, favorites and personal place names that arrived
    /// before their photo.
    private func linkChildren(ofMedia item: MediaItem) throws {
        let mediaID: String? = item.id
        for memory in try context.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.mediaID == mediaID })) where memory.mediaItem == nil {
            memory.mediaItem = item
        }
        for join in try context.fetch(FetchDescriptor<MediaTag>(predicate: #Predicate { $0.mediaID == mediaID })) where join.mediaItem == nil {
            join.mediaItem = item
        }
        for favorite in try context.fetch(FetchDescriptor<Favorite>(predicate: #Predicate { $0.mediaID == mediaID })) where favorite.mediaItem == nil {
            favorite.mediaItem = item
        }
        for override in try context.fetch(FetchDescriptor<PlaceOverride>(predicate: #Predicate { $0.mediaID == mediaID })) where override.mediaItem == nil {
            override.mediaItem = item
        }
    }

    /// Links memories, tags, favorites and personal place names that arrived
    /// before any photo in `itemsByID`, querying each table once per chunk
    /// instead of once per photo.
    static func linkChildren(ofMediaBatch itemsByID: [String: MediaItem], in context: ModelContext) throws {
        guard !itemsByID.isEmpty else { return }
        for rawChunk in ChunkedFetch.chunks(itemsByID.keys) {
            let chunk: [String?] = rawChunk.map(Optional.some)
            for memory in try context.fetch(FetchDescriptor<Memory>(predicate: #Predicate { chunk.contains($0.mediaID) })) where memory.mediaItem == nil {
                if let id = memory.mediaID, let item = itemsByID[id] { memory.mediaItem = item }
            }
            for join in try context.fetch(FetchDescriptor<MediaTag>(predicate: #Predicate { chunk.contains($0.mediaID) })) where join.mediaItem == nil {
                if let id = join.mediaID, let item = itemsByID[id] { join.mediaItem = item }
            }
            for favorite in try context.fetch(FetchDescriptor<Favorite>(predicate: #Predicate { chunk.contains($0.mediaID) })) where favorite.mediaItem == nil {
                if let id = favorite.mediaID, let item = itemsByID[id] { favorite.mediaItem = item }
            }
            for override in try context.fetch(FetchDescriptor<PlaceOverride>(predicate: #Predicate { chunk.contains($0.mediaID) })) where override.mediaItem == nil {
                if let id = override.mediaID, let item = itemsByID[id] { override.mediaItem = item }
            }
        }
    }

    private func applyMemory(_ r: SyncRecord) throws {
        let id = r.id
        let memory = try find(Memory.self, #Predicate { $0.id == id }) ?? insert(Memory(id: id, text: ""))
        memory.text = r.string("text") ?? ""
        memory.authorAccountID = local(r.string("authorAccountID"))
        memory.author = accounts.role(of: memory.authorAccountID) == .me ? .me : .partner
        memory.createdAt = r.date("createdAt") ?? memory.createdAt
        memory.revision = r.int("revision") ?? memory.revision
        memory.sealedUntilBothWritten = (r.bool("sealedUntilBothWritten") == true) ? true : nil
        memory.updatedAt = r.date("updatedAt") ?? .now
        memory.updatedBy = r.string("updatedBy")
        let mediaID = r.string("mediaID")
        memory.mediaID = mediaID
        if let mediaID, memory.mediaItem?.id != mediaID {
            memory.mediaItem = try findMedia(mediaID)
        }
        let memoryID: String? = id
        for revision in try context.fetch(FetchDescriptor<MemoryRevision>(predicate: #Predicate { $0.memoryID == memoryID })) where revision.memory == nil {
            revision.memory = memory
        }
    }

    private func applyRevision(_ r: SyncRecord) throws {
        let id = r.id
        let revision = try find(MemoryRevision.self, #Predicate { $0.id == id })
            ?? insert(MemoryRevision(id: id, text: "", baseRevision: 0))
        revision.text = r.string("text") ?? ""
        revision.editedBy = r.string("editedBy")
        revision.editedAt = r.date("editedAt") ?? .now
        revision.baseRevision = r.int("baseRevision") ?? 0
        revision.reason = r.string("reason")
        let memoryID = r.string("memoryID")
        revision.memoryID = memoryID
        if let memoryID, revision.memory?.id != memoryID {
            revision.memory = try find(Memory.self, #Predicate { $0.id == memoryID })
        }
    }

    /// Comments refer to their memory and parent by ID only, so either can
    /// arrive first.
    private func applyComment(_ r: SyncRecord) throws {
        let id = r.id
        let comment = try find(Comment.self, #Predicate { $0.id == id })
            ?? insert(Comment(id: id, memoryID: "", text: ""))
        comment.memoryID = r.string("memoryID") ?? comment.memoryID
        comment.parentCommentID = r.string("parentCommentID")
        comment.text = r.string("text") ?? ""
        comment.authorAccountID = local(r.string("authorAccountID")) ?? SyncAccountMap.localAlias
        comment.createdAt = r.date("createdAt") ?? comment.createdAt
        comment.updatedAt = r.date("updatedAt") ?? .now
    }

    private func applyMediaTag(_ r: SyncRecord) throws {
        let id = r.id
        let join = try find(MediaTag.self, #Predicate { $0.id == id }) ?? insert(MediaTag(id: id))
        join.updatedAt = r.date("updatedAt") ?? .now
        join.updatedBy = r.string("updatedBy")
        let mediaID = r.string("mediaID")
        let tagID = r.string("tagID")
        join.mediaID = mediaID
        join.tagID = tagID
        if let mediaID, join.mediaItem?.id != mediaID {
            join.mediaItem = try findMedia(mediaID)
        }
        if let tagID, join.tag?.id != tagID {
            join.tag = try find(Tag.self, #Predicate { $0.id == tagID })
        }
    }

    private func applyFavorite(_ r: SyncRecord) throws {
        let id = r.id
        let accountID = local(r.string("accountID")) ?? SyncAccountMap.localAlias
        let favorite = try find(Favorite.self, #Predicate { $0.id == id })
            ?? insert(Favorite(id: id, mediaID: r.string("mediaID"), accountID: accountID, isFavorite: false))
        favorite.accountID = accountID
        favorite.isFavorite = r.bool("isFavorite") ?? false
        favorite.changedAt = r.date("changedAt") ?? .now
        let mediaID = r.string("mediaID")
        favorite.mediaID = mediaID
        if let mediaID, favorite.mediaItem?.id != mediaID {
            favorite.mediaItem = try findMedia(mediaID)
        }
    }

    private func applyPlaceOverride(_ r: SyncRecord) throws {
        let id = r.id
        let accountID = local(r.string("accountID")) ?? SyncAccountMap.localAlias
        let override = try find(PlaceOverride.self, #Predicate { $0.id == id })
            ?? insert(PlaceOverride(id: id, accountID: accountID))
        override.accountID = accountID
        override.nameOverride = r.string("nameOverride")
        override.mapLinkOverride = r.string("mapLinkOverride")
        override.latitude = r.double("latitude")
        override.longitude = r.double("longitude")
        override.updatedAt = r.date("updatedAt") ?? .now
        override.updatedBy = r.string("updatedBy")
        let placeID = r.string("placeID")
        let mediaID = r.string("mediaID")
        override.placeID = placeID
        override.mediaID = mediaID
        if let placeID, override.place?.id != placeID {
            override.place = try find(Place.self, #Predicate { $0.id == placeID })
        }
        if let mediaID, override.mediaItem?.id != mediaID {
            override.mediaItem = try findMedia(mediaID)
        }
    }

    private func applyGroup(_ r: SyncRecord) throws {
        let id = r.id
        let group = try find(UserGroup.self, #Predicate { $0.id == id }) ?? insert(UserGroup(id: id, name: ""))
        group.name = r.string("name") ?? ""
        group.kindRaw = r.string("kindRaw") ?? UserGroup.Kind.manual.rawValue
        group.rulesData = r.data("rulesData") ?? Data()
        group.ownerAccountID = local(r.string("ownerAccountID")) ?? SyncAccountMap.localAlias
        group.createdAt = r.date("createdAt") ?? group.createdAt
        group.updatedAt = r.date("updatedAt") ?? .now
    }

    private func applyGroupItem(_ r: SyncRecord) throws {
        let id = r.id
        let item = try find(UserGroupItem.self, #Predicate { $0.id == id })
            ?? insert(UserGroupItem(id: id, groupID: "", mediaID: ""))
        item.groupID = r.string("groupID") ?? ""
        item.mediaID = r.string("mediaID") ?? ""
        item.addedBy = local(r.string("addedBy")) ?? SyncAccountMap.localAlias
        item.excluded = r.bool("excluded") ?? false
        item.addedAt = r.date("addedAt") ?? .now
    }

    private func applyPhotoNote(_ r: SyncRecord) throws {
        let id = r.id
        let note: PhotoNote
        if let existing = try find(PhotoNote.self, #Predicate { $0.id == id }) {
            note = existing
        } else {
            // A note from the other Mac was organized there; it is never
            // organized again here.
            note = insert(PhotoNote(id: id, mediaID: r.string("mediaID") ?? "", text: "", status: .done))
        }
        note.mediaID = r.string("mediaID") ?? note.mediaID
        note.authorAccountID = local(r.string("authorAccountID")) ?? SyncAccountMap.localAlias
        note.text = r.string("text") ?? ""
        note.createdAt = r.date("createdAt") ?? note.createdAt
        note.updatedAt = r.date("updatedAt") ?? .now
    }

    private func applyPlaceNote(_ r: SyncRecord) throws {
        let id = r.id
        let note = try find(PlaceNote.self, #Predicate { $0.id == id }) ?? insert(PlaceNote(id: id, placeName: "", text: ""))
        note.placeName = r.string("placeName") ?? ""
        note.placeKey = r.string("placeKey") ?? PlaceNote.key(for: note.placeName)
        note.text = r.string("text") ?? ""
        note.authorAccountID = local(r.string("authorAccountID")) ?? SyncAccountMap.localAlias
        note.sourceNoteID = r.string("sourceNoteID")
        note.updatedAt = r.date("updatedAt") ?? .now
    }

    private func applyCollectionMemory(_ r: SyncRecord) throws {
        let id = r.id
        let memory = try find(CollectionMemory.self, #Predicate { $0.id == id })
            ?? insert(CollectionMemory(id: id, scope: .day, scopeKey: "", text: ""))
        memory.scopeRaw = r.string("scopeRaw") ?? NoteMemoryScope.day.rawValue
        memory.scopeKey = r.string("scopeKey") ?? ""
        memory.text = r.string("text") ?? ""
        memory.authorAccountID = local(r.string("authorAccountID")) ?? SyncAccountMap.localAlias
        memory.createdAt = r.date("createdAt") ?? memory.createdAt
        memory.sourceNoteID = r.string("sourceNoteID")
        memory.updatedAt = r.date("updatedAt") ?? .now
    }

    private func applyPerson(_ r: SyncRecord) throws {
        let id = r.id
        let person = try find(Person.self, #Predicate { $0.id == id }) ?? insert(Person(id: id))
        person.name = r.string("name")
        person.hidden = r.bool("hidden") ?? false
        person.ownerAccountID = local(r.string("ownerAccountID")) ?? SyncAccountMap.localAlias
        person.createdAt = r.date("createdAt") ?? person.createdAt
        person.updatedAt = r.date("updatedAt") ?? .now

        let incomingRelation: PersonRelation? = r.string("relation").flatMap { PersonRelation(storedValue: $0) }
        var relations = try SyncModelCoding.relations(in: context)
        if relations.relation(of: id) != incomingRelation {
            relations = relations.setting(incomingRelation, for: id)
            try writeDecision(
                key: PeopleDecisionKeys.relations,
                value: relations.stored.isEmpty ? nil : relations.stored,
                updatedAt: person.updatedAt
            )
        }

        let incomingKeyFace: String? = r.string("keyFaceID").flatMap { $0.isEmpty ? nil : $0 }
        var keyFaces = try SyncModelCoding.keyFaces(in: context)
        if keyFaces[id] != incomingKeyFace {
            keyFaces[id] = incomingKeyFace
            try writeDecision(
                key: PeopleDecisionKeys.keyFaces,
                value: keyFaces.isEmpty ? nil : keyFaces,
                updatedAt: person.updatedAt
            )
        }

        if r["avatar"] == nil {
            avatars?.remove(personID: id)
        }
    }

    private func applyPeopleGroup(_ r: SyncRecord) throws {
        if let decisionKey = CrossDeviceSyncKeys.decisionKey(fromSyncedRecordID: r.id) {
            try applySyncedDecisionEnvelope(r, decisionKey: decisionKey)
            return
        }
        let id = r.id
        let name = r.string("name") ?? ""
        let memberIDs = OwnZonePeopleCodec.decodeMemberIDs(r.string("memberPersonIDs"))
        let stamp = SyncRecord.normalizedDate(r.date("updatedAt") ?? .now)

        var groups = try readPeopleGroups()
        var members = try readPeopleGroupMembers()
        var meta = try readPeopleGroupMeta()

        let sortOrder = r.int("sortOrder") ?? groups.count
        if let index = groups.firstIndex(where: { $0.id == id }) {
            groups[index].name = name
        } else {
            groups.append(PeopleGroup(id: id, name: name))
        }
        if memberIDs.isEmpty {
            members.removeValue(forKey: id)
        } else {
            members[id] = memberIDs
        }
        let stampMs = (stamp.timeIntervalSince1970 * 1000).rounded()
        meta[id] = [Double(sortOrder), stampMs]

        groups.sort { left, right in
            let leftOrder = meta[left.id]?.first ?? Double(Int.max)
            let rightOrder = meta[right.id]?.first ?? Double(Int.max)
            if leftOrder != rightOrder { return leftOrder < rightOrder }
            return left.id < right.id
        }

        let latestStamp = latestMetaStamp(in: meta) ?? stamp
        let latestMs = (latestStamp.timeIntervalSince1970 * 1000).rounded()
        meta[SyncModelCoding.peopleGroupAppliedMarker] = [latestMs]

        try writePeopleGroupState(groups: groups, members: members, meta: meta, updatedAt: latestStamp, markSeeded: true)
    }

    private func applySyncedDecisionEnvelope(_ r: SyncRecord, decisionKey: String) throws {
        guard CrossDeviceSyncKeys.isSyncedDecisionKey(
            decisionKey,
            dailyCirclesEnabled: dailyCirclesEnabled,
            coupleRitualsEnabled: coupleRitualsEnabled
        ) else { return }
        let stamp = SyncRecord.normalizedDate(r.date("updatedAt") ?? .now)
        let payload = r.string("memberPersonIDs") ?? ""

        if FriendSavedPictures.isKey(decisionKey) {
            // An entry only says that it is there: an empty one takes nothing away.
            try writeDecision(key: decisionKey, value: FriendSavedPictures.entryValue, updatedAt: stamp)
            return
        }

        if ShareHistoryMarks.isKey(decisionKey) {
            try writeDecision(key: decisionKey, value: ShareHistoryMarks.entryValue, updatedAt: stamp)
            ShareHistoryMarks.noteWrite()
            return
        }

        if decisionKey == CrossDeviceSyncKeys.personRecipientBindingsKey {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                try writeDecision(key: decisionKey, value: nil, updatedAt: stamp)
                return
            }
            guard let decoded = PersonRecipientBindings.decodeStrictJSON(trimmed),
                  let canonicalData = decoded.encodeJSONData() else {
                MomentsLog.error(.sharing, "person-recipient-bindings-decode-failed")
                return
            }
            try writeDecision(
                key: decisionKey,
                value: canonicalData,
                updatedAt: stamp
            )
            return
        }

        if decisionKey == CrossDeviceSyncKeys.recentReadActivityIDs {
            let incoming = SyncedReadStateStore.decode(payload)
            let existing = try SyncedReadStateStore.readActivityIDs(in: context)
            let merged = RecentFeed.mergedReadIDs(local: existing, synced: incoming)
            try writeDecision(
                key: decisionKey,
                value: merged.isEmpty ? nil : SyncedReadStateStore.encode(merged),
                updatedAt: stamp
            )
            return
        }

        if decisionKey == CrossDeviceSyncKeys.capsuleOpenedIDsKey {
            let incoming = CrossDeviceSyncKeys.decodeStringSet(payload)
            let existingRow = try find(LocalDecision.self, #Predicate { $0.key == decisionKey })
            let existing = existingRow
                .flatMap { LibraryDecisions.decode($0.value) }
                .map(CrossDeviceSyncKeys.decodeStringSet) ?? []
            let merged = existing.union(incoming).sorted()
            try writeDecision(
                key: decisionKey,
                value: merged.isEmpty ? nil : CrossDeviceSyncKeys.encodeStringSet(merged),
                updatedAt: stamp
            )
            return
        }

        if decisionKey == CrossDeviceSyncKeys.ownerSharingScopeKey {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                try writeDecision(key: decisionKey, value: nil, updatedAt: stamp)
                return
            }
            guard let incoming = CrossDeviceSyncKeys.decodeOwnerSharingScope(trimmed) else {
                MomentsLog.error(.sharing, "owner-sharing-scope-decode-failed"); return
            }
            let existingRow = try find(LocalDecision.self, #Predicate { $0.key == decisionKey })
            let local = existingRow.flatMap { LibraryDecisions.decode($0.value) }.flatMap(CrossDeviceSyncKeys.decodeOwnerSharingScope)
            let merged = local.map { OwnerSharingScopeLedger.merge($0, incoming) } ?? incoming
            guard let encoded = CrossDeviceSyncKeys.encodeOwnerSharingScope(merged) else { return }
            let mergedStamp = existingRow.map { $0.updatedAt < stamp ? stamp : $0.updatedAt } ?? stamp
            try writeDecision(key: decisionKey, value: encoded, updatedAt: mergedStamp)
            return
        }

        if decisionKey == CrossDeviceSyncKeys.privateChapterNamesKey {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { try writeDecision(key: decisionKey, value: nil, updatedAt: stamp); return }
            guard let incoming = CrossDeviceSyncKeys.decodePrivateChapterNames(trimmed) else {
                MomentsLog.error(.sharing, "private-chapter-names-decode-failed"); return
            }
            let existingRow = try find(LocalDecision.self, #Predicate { $0.key == decisionKey })
            let local = existingRow.flatMap { LibraryDecisions.decode($0.value) }.flatMap(CrossDeviceSyncKeys.decodePrivateChapterNames)
            guard let encoded = CrossDeviceSyncKeys.encodePrivateChapterNames(local.map { PrivateChapterNameLedger.merge($0, incoming) } ?? incoming) else { return }
            try writeDecision(key: decisionKey, value: encoded, updatedAt: existingRow.map { $0.updatedAt < stamp ? stamp : $0.updatedAt } ?? stamp)
            return
        }

        if decisionKey.hasPrefix(CrossDeviceSyncKeys.partnerAssetBindingShardPrefix) {
            let incomingMap = PartnerAssetBindingShardCodec.decode(payload)
            let existingRow = try find(LocalDecision.self, #Predicate { $0.key == decisionKey })
            let localMap = existingRow
                .flatMap { LibraryDecisions.decode($0.value) as? String }
                .map(PartnerAssetBindingShardCodec.decode) ?? [:]
            let merged = PartnerAssetBindingShardCodec.merge(local: localMap, incoming: incomingMap)
            try writeDecision(
                key: decisionKey,
                value: PartnerAssetBindingShardCodec.encode(merged),
                updatedAt: stamp
            )
            PartnerAssetBindingStore.shared.ingestSyncedBindings(merged)
            return
        }

        if decisionKey == CrossDeviceSyncKeys.partnerMomentsAlbumCloudIDKey {
            let cleaned = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            try writeDecision(
                key: decisionKey,
                value: cleaned.isEmpty ? nil : cleaned,
                updatedAt: stamp
            )
            PartnerAssetBindingStore.shared.setAlbumCloudIdentifier(cleaned.isEmpty ? nil : cleaned)
            return
        }

        if decisionKey.hasPrefix(CrossDeviceSyncKeys.photosCloudIDShardPrefix) {
            let incomingMap = CrossDeviceSyncKeys.decodeStringMap(payload)
            try writeDecision(
                key: decisionKey,
                value: incomingMap.isEmpty ? nil : CrossDeviceSyncKeys.encodeStringMap(incomingMap),
                updatedAt: stamp
            )
            for (mediaID, cloudID) in incomingMap where !cloudID.isEmpty {
                guard let item = try find(MediaItem.self, #Predicate { $0.id == mediaID }),
                      SyncModelCoding.isOwnPhoto(item) else { continue }
                if item.photosCloudIdentifier != cloudID {
                    item.photosCloudIdentifier = cloudID
                }
                let cleanedCloudID = cloudID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanedCloudID.isEmpty {
                    let draftKey = CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cleanedCloudID)
                    if try find(LocalDecision.self, #Predicate { $0.key == draftKey }) != nil {
                        try linkDeferredChildrenIfNeeded(ofMedia: item)
                        _ = try? PreImportDraftSync.mergePreImportDraftsIfNeeded(forMediaItem: item, in: context)
                    }
                }
            }
            return
        }

        if let cloudID = CrossDeviceSyncKeys.cloudIdentifier(fromRecentDraftKey: decisionKey) {
            try writeDecision(
                key: decisionKey,
                value: payload.isEmpty ? nil : payload,
                updatedAt: stamp
            )
            let targetCloudID: String? = cloudID
            let matching = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.photosCloudIdentifier == targetCloudID }))
            if let item = matching.first(where: { SyncModelCoding.isOwnPhoto($0) && $0.deletedAt == nil }) {
                try linkDeferredChildrenIfNeeded(ofMedia: item)
                _ = try? PreImportDraftSync.mergePreImportDraftsIfNeeded(forMediaItem: item, in: context)
            }
            return
        }

        try writeDecision(
            key: decisionKey,
            value: payload.isEmpty ? nil : payload,
            updatedAt: stamp
        )
    }

    private func applyKnownPlaceBook(_ r: SyncRecord) throws {
        let book = OwnZonePeopleCodec.decodeKnownPlaceBook(r.data("payloadData"))
        let stamp = r.date("updatedAt") ?? .now
        try writeDecision(key: KnownPlaceStore.key, value: book.encoded(), updatedAt: stamp)
    }

    /// Updates face metadata while preserving any locally computed `embedding`
    /// and `cropData` on the Mac.
    private func applyFaceObservation(_ r: SyncRecord) throws {
        let id = r.id
        let face: FaceObservation
        if let existing = try find(FaceObservation.self, #Predicate { $0.id == id }) {
            face = existing
        } else {
            face = insert(FaceObservation(
                id: id,
                mediaID: r.string("mediaID") ?? "",
                rect: (
                    x: r.double("rectX") ?? 0,
                    y: r.double("rectY") ?? 0,
                    w: r.double("rectWidth") ?? 0,
                    h: r.double("rectHeight") ?? 0
                ),
                embedding: Data(),
                cropData: Data(),
                quality: r.double("quality") ?? 0
            ))
        }
        if let mediaID = r.string("mediaID") { face.mediaID = mediaID }
        face.personID = r.string("personID")
        face.clusterID = r.string("clusterID")
        if let x = r.double("rectX") { face.rectX = x }
        if let y = r.double("rectY") { face.rectY = y }
        if let w = r.double("rectWidth") { face.rectWidth = w }
        if let h = r.double("rectHeight") { face.rectHeight = h }
        if let quality = r.double("quality") { face.quality = quality }
        face.confirmed = r.bool("confirmed") ?? false
        face.rejectedPersonIDs = OwnZonePeopleCodec.encodeMemberIDs(
            OwnZonePeopleCodec.decodeMemberIDs(r.string("rejectedPersonIDs"))
        )
        face.assignmentSource = r.string("assignmentSource") ?? (face.confirmed ? "user" : "auto")
        face.createdAt = r.date("createdAt") ?? face.createdAt
        face.updatedAt = r.date("updatedAt") ?? .now
    }

    private func applyCircleMeta(_ r: SyncRecord) throws {
        let id = r.id
        if let expected = defaultDailyCircleID, id != expected { return }
        let circle: DailyCircle
        if let existing = try find(DailyCircle.self, #Predicate { $0.id == id }) {
            circle = existing
        } else {
            circle = insert(DailyCircle(
                id: id,
                zoneName: SyncStateStore.circleZoneName(for: id),
                name: r.string("name") ?? ""
            ))
        }
        if circle.zoneName.isEmpty {
            circle.zoneName = SyncStateStore.circleZoneName(for: id)
        }
        circle.name = r.string("name") ?? ""
        circle.kindRaw = r.string("kindRaw") ?? DailyCircle.Kind.group.rawValue
        circle.iconGlyph = r.string("iconGlyph") ?? ""
        circle.ownerAccountID = local(r.string("ownerAccountID")) ?? SyncAccountMap.localAlias
        circle.memberNamesJSON = r.string("memberNamesJSON") ?? "{}"
        circle.createdAt = r.date("createdAt") ?? circle.createdAt
        circle.updatedAt = r.date("updatedAt") ?? .now
    }

    private func applyDailyMoment(_ r: SyncRecord) throws {
        let id = r.id
        let fallbackCircleID = defaultDailyCircleID ?? SyncModelCoding.coupleCircleID
        let moment: DailyMoment
        if let existing = try find(DailyMoment.self, #Predicate { $0.id == id }) {
            if let expected = defaultDailyCircleID, !existing.circleID.isEmpty, existing.circleID != expected {
                return
            }
            moment = existing
            if moment.circleID.isEmpty {
                moment.circleID = fallbackCircleID
            }
        } else {
            moment = insert(DailyMoment(id: id, circleID: fallbackCircleID))
        }
        moment.authorAccountID = local(r.string("authorAccountID")) ?? SyncAccountMap.localAlias
        moment.authorDisplayName = r.string("authorDisplayName") ?? ""
        moment.captureDate = r.date("captureDate")
        moment.createdAt = r.date("createdAt") ?? moment.createdAt
        moment.updatedAt = r.date("updatedAt") ?? .now
        moment.mediaKindRaw = r.string("mediaKindRaw") ?? MediaKind.photo.rawValue
        moment.originalContentHash = r.string("originalContentHash") ?? moment.originalContentHash
        moment.placeName = r.string("placeName")
        moment.remarkText = r.string("remarkText") ?? ""
        moment.aiPlaceName = r.string("aiPlaceName")
        moment.aiPlaceNote = r.string("aiPlaceNote")
        moment.deletedAt = r.date("deletedAt")
        if r["motionClip"] != nil {
            moment.hasMotionClip = true
        }
    }

    private func applyDailyReply(_ r: SyncRecord) throws {
        let id = r.id
        if let expected = defaultDailyCircleID {
            if let momentID = r.string("dailyMomentID"),
               let parent = try find(DailyMoment.self, #Predicate { $0.id == momentID }),
               !parent.circleID.isEmpty, parent.circleID != expected {
                return
            }
            if let existing = try find(DailyReply.self, #Predicate { $0.id == id }) {
                let existingMomentID = existing.dailyMomentID
                if let existingParent = try find(DailyMoment.self, #Predicate { $0.id == existingMomentID }),
                   !existingParent.circleID.isEmpty, existingParent.circleID != expected {
                    return
                }
            }
        }
        let reply = try find(DailyReply.self, #Predicate { $0.id == id })
            ?? insert(DailyReply(id: id, dailyMomentID: "", text: ""))
        reply.dailyMomentID = r.string("dailyMomentID") ?? reply.dailyMomentID
        reply.parentReplyID = r.string("parentReplyID")
        reply.authorAccountID = local(r.string("authorAccountID")) ?? SyncAccountMap.localAlias
        reply.authorDisplayName = r.string("authorDisplayName") ?? ""
        reply.text = r.string("text") ?? ""
        reply.createdAt = r.date("createdAt") ?? reply.createdAt
        reply.updatedAt = r.date("updatedAt") ?? .now
    }

    private func applyDailyReaction(_ r: SyncRecord) throws {
        let id = r.id
        if let expected = defaultDailyCircleID {
            if let momentID = r.string("dailyMomentID"),
               let parent = try find(DailyMoment.self, #Predicate { $0.id == momentID }),
               !parent.circleID.isEmpty, parent.circleID != expected {
                return
            }
            if let existing = try find(DailyReaction.self, #Predicate { $0.id == id }) {
                let existingMomentID = existing.dailyMomentID
                if let existingParent = try find(DailyMoment.self, #Predicate { $0.id == existingMomentID }),
                   !existingParent.circleID.isEmpty, existingParent.circleID != expected {
                    return
                }
            }
        }
        let reaction = try find(DailyReaction.self, #Predicate { $0.id == id })
            ?? insert(DailyReaction(id: id, dailyMomentID: "", accountID: SyncAccountMap.localAlias, isLiked: false))
        reaction.dailyMomentID = r.string("dailyMomentID") ?? reaction.dailyMomentID
        reaction.accountID = local(r.string("accountID")) ?? SyncAccountMap.localAlias
        reaction.isLiked = r.bool("isLiked") ?? false
        reaction.changedAt = r.date("changedAt") ?? .now
    }

    private func applyMemoryStamp(_ r: SyncRecord) throws {
        let id = r.id
        let stamp = try find(MemoryStamp.self, #Predicate { $0.id == id })
            ?? insert(MemoryStamp(id: id, memoryID: r.string("memoryID") ?? "", accountID: SyncAccountMap.localAlias))
        stamp.memoryID = r.string("memoryID") ?? stamp.memoryID
        stamp.accountID = local(r.string("accountID")) ?? SyncAccountMap.localAlias
        stamp.stampKindRaw = r.string("stampKindRaw")
        stamp.changedAt = r.date("changedAt") ?? .now
    }

    private func applyTimeCapsule(_ r: SyncRecord) throws {
        let id = r.id
        let validUnlockDayKey: String? = r.string("unlockDayKey")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { CalendarDay(isoString: $0)?.isoString }
        if let capsule = try find(TimeCapsule.self, #Predicate { $0.id == id }) {
            if let validUnlockDayKey { capsule.unlockDayKey = validUnlockDayKey }
            capsule.tripID = r.string("tripID")
            capsule.title = r.string("title")
            capsule.text = r.string("text") ?? ""
            capsule.sealedAt = r.date("sealedAt") ?? capsule.sealedAt
            capsule.updatedAt = r.date("updatedAt") ?? .now
        } else {
            guard let unlockDayKey = validUnlockDayKey else { return }
            _ = insert(TimeCapsule(
                id: id,
                groupID: r.string("groupID"),
                mediaID: r.string("mediaID"),
                tripID: r.string("tripID"),
                authorAccountID: local(r.string("authorAccountID")) ?? SyncAccountMap.localAlias,
                title: r.string("title"),
                text: r.string("text") ?? "",
                unlockDayKey: unlockDayKey,
                sealedAt: r.date("sealedAt") ?? .now,
                createdAt: r.date("createdAt") ?? .now,
                updatedAt: r.date("updatedAt") ?? .now
            ))
        }
    }

    private func applyMilestoneDate(_ r: SyncRecord) throws {
        let id = r.id
        let validDayKey: String? = r.string("dayKey")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { CalendarDay(isoString: $0)?.isoString }
        let kindRaw = r.string("kindRaw").flatMap { MilestoneDate.Kind(rawValue: $0)?.rawValue }
        if let milestone = try find(MilestoneDate.self, #Predicate { $0.id == id }) {
            milestone.title = r.string("title") ?? milestone.title
            if let kindRaw { milestone.kindRaw = kindRaw }
            if let validDayKey { milestone.dayKey = validDayKey }
            milestone.repeatsYearly = r.bool("repeatsYearly") ?? milestone.repeatsYearly
            milestone.note = r.string("note")
            milestone.linkedTripID = r.string("linkedTripID")
            if id == MilestoneDate.togetherStartID {
                if let creator = local(r.string("createdByAccountID"))?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !creator.isEmpty {
                    milestone.createdByAccountID = creator
                }
                if let createdAt = r.date("createdAt") {
                    milestone.createdAt = createdAt
                }
            }
            milestone.updatedAt = r.date("updatedAt") ?? .now
            milestone.updatedBy = local(r.string("updatedBy"))
        } else {
            guard let dayKey = validDayKey else { return }
            let kind = kindRaw.flatMap(MilestoneDate.Kind.init(rawValue:)) ?? .custom
            _ = insert(MilestoneDate(
                id: id,
                title: r.string("title") ?? "",
                kind: kind,
                dayKey: dayKey,
                repeatsYearly: r.bool("repeatsYearly") ?? true,
                note: r.string("note"),
                linkedTripID: r.string("linkedTripID"),
                createdByAccountID: local(r.string("createdByAccountID")) ?? SyncAccountMap.localAlias,
                createdAt: r.date("createdAt") ?? .now,
                updatedAt: r.date("updatedAt") ?? .now,
                updatedBy: local(r.string("updatedBy"))
            ))
        }
    }

    private func applyWishlistPlace(_ r: SyncRecord) throws {
        let id = r.id
        let trimmedName = r.string("displayName")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let place = try find(WishlistPlace.self, #Predicate { $0.id == id }) {
            if let trimmedName, !trimmedName.isEmpty { place.displayName = trimmedName }
            place.cityName = r.string("cityName")
            place.countryCode = r.string("countryCode")
            place.latitude = r.double("latitude")
            place.longitude = r.double("longitude")
            place.reason = r.string("reason")
            place.visitedAt = r.date("visitedAt")
            place.visitedTripID = r.string("visitedTripID")
            place.updatedAt = r.date("updatedAt") ?? .now
            place.updatedBy = local(r.string("updatedBy"))
        } else {
            guard let displayName = trimmedName, !displayName.isEmpty else { return }
            _ = insert(WishlistPlace(
                id: id,
                displayName: displayName,
                cityName: r.string("cityName"),
                countryCode: r.string("countryCode"),
                latitude: r.double("latitude"),
                longitude: r.double("longitude"),
                proposedByAccountID: local(r.string("proposedByAccountID")) ?? SyncAccountMap.localAlias,
                reason: r.string("reason"),
                visitedAt: r.date("visitedAt"),
                visitedTripID: r.string("visitedTripID"),
                createdAt: r.date("createdAt") ?? .now,
                updatedAt: r.date("updatedAt") ?? .now,
                updatedBy: local(r.string("updatedBy"))
            ))
        }
    }

    private func applyVoiceMemory(_ r: SyncRecord) throws {
        let id = r.id
        let incomingTranscript = r.string("transcript")
        let incomingLocale = r.string("transcriptLocale")
        let hasIncomingTranscript = incomingTranscript.map {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } ?? false

        if let voice = try find(VoiceMemory.self, #Predicate { $0.id == id }) {
            let transcriptChanged = voice.transcript != incomingTranscript
            voice.transcript = incomingTranscript
            voice.transcriptLocale = incomingLocale
            voice.updatedAt = r.date("updatedAt") ?? .now
            if transcriptChanged, voice.transcriptStatus != .edited {
                voice.transcriptStatus = hasIncomingTranscript ? .ready : .ambient
            }
            return
        }

        guard let rawMediaID = r.string("mediaID") else { return }
        let mediaID = rawMediaID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mediaID.isEmpty,
              let durationSeconds = r.double("durationSeconds"),
              let byteCount = r.int("byteCount"),
              let codecRaw = r.string("codecRaw"),
              let audioSHA256 = r.string("audioSHA256"),
              VoiceMemoryRules.validatePayload(
                  durationSeconds: durationSeconds,
                  byteCount: byteCount,
                  codecRaw: codecRaw,
                  audioSHA256: audioSHA256
              ) == nil else {
            return
        }
        if case .asset(let assetRef)? = r["audio"] {
            guard assetRef.sha256 == audioSHA256,
                  assetRef.byteCount == byteCount else {
                return
            }
        }
        let authorAccountID: String = {
            let trimmed = local(r.string("authorAccountID"))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty == false) ? trimmed! : SyncAccountMap.localAlias
        }()
        let waveform = WaveformBins.normalizedData(r.data("waveformBins") ?? WaveformBins.silent)
        let status: VoiceTranscriptState = hasIncomingTranscript ? .ready : .ambient
        _ = insert(VoiceMemory(
            id: id,
            mediaID: mediaID,
            authorAccountID: authorAccountID,
            durationSeconds: durationSeconds,
            codecRaw: codecRaw,
            byteCount: byteCount,
            audioSHA256: audioSHA256,
            waveformBins: waveform,
            transcript: incomingTranscript,
            transcriptLocale: incomingLocale,
            transcriptStatusRaw: status.rawValue,
            createdAt: r.date("createdAt") ?? .now,
            updatedAt: r.date("updatedAt") ?? .now
        ))
    }

    private func deletePerson(_ id: String, _ key: SyncRecordKey) throws -> Set<SyncRecordKey> {
        let existing = try find(Person.self, #Predicate { $0.id == id })
        if let existing { context.delete(existing) }

        var relations = try SyncModelCoding.relations(in: context)
        if relations.relation(of: id) != nil {
            relations = relations.setting(nil, for: id)
            try writeDecision(
                key: PeopleDecisionKeys.relations,
                value: relations.stored.isEmpty ? nil : relations.stored,
                updatedAt: .now
            )
        }
        var keyFaces = try SyncModelCoding.keyFaces(in: context)
        if keyFaces.removeValue(forKey: id) != nil {
            try writeDecision(
                key: PeopleDecisionKeys.keyFaces,
                value: keyFaces.isEmpty ? nil : keyFaces,
                updatedAt: .now
            )
        }
        avatars?.remove(personID: id)
        return existing != nil ? [key] : []
    }

    private func deletePeopleGroup(_ id: String, _ key: SyncRecordKey) throws -> Set<SyncRecordKey> {
        if let decisionKey = CrossDeviceSyncKeys.decisionKey(fromSyncedRecordID: id) {
            // The list of saved friends' pictures only grows: this entry stays
            // and is sent again.
            if FriendSavedPictures.isKey(decisionKey) { return [] }
            // Nor is it ever forgotten with whom something was shared.
            if ShareHistoryMarks.isKey(decisionKey) { return [] }
            guard CrossDeviceSyncKeys.isSyncedDecisionKey(
                decisionKey,
                dailyCirclesEnabled: dailyCirclesEnabled,
                coupleRitualsEnabled: coupleRitualsEnabled
            ),
                  let row = try find(LocalDecision.self, #Predicate { $0.key == decisionKey }) else {
                return []
            }
            context.delete(row)
            return [key]
        }
        var groups = try readPeopleGroups()
        guard groups.contains(where: { $0.id == id }) else { return [] }
        groups.removeAll { $0.id == id }
        var members = try readPeopleGroupMembers()
        members.removeValue(forKey: id)
        var meta = try readPeopleGroupMeta()
        meta.removeValue(forKey: id)
        let latestStamp = latestMetaStamp(in: meta) ?? .now
        if groups.isEmpty {
            meta.removeAll()
        } else {
            meta[SyncModelCoding.peopleGroupAppliedMarker] = [(latestStamp.timeIntervalSince1970 * 1000).rounded()]
        }
        try writePeopleGroupState(groups: groups, members: members, meta: meta, updatedAt: latestStamp, markSeeded: false)
        return [key]
    }

    private func deleteKnownPlaceBook(_ id: String, _ key: SyncRecordKey) throws -> Set<SyncRecordKey> {
        let decisionKey = KnownPlaceStore.key
        guard id == OwnZonePeopleCodec.knownPlaceBookRecordID,
              let row = try find(LocalDecision.self, #Predicate { $0.key == decisionKey }) else {
            return []
        }
        context.delete(row)
        return [key]
    }

    private func writeDecision(key: String, value: Any?, updatedAt: Date) throws {
        let existing = try find(LocalDecision.self, #Predicate { $0.key == key })
        guard let value else {
            if let existing { context.delete(existing) }
            return
        }
        guard let data = LibraryDecisions.encode(value) else { return }
        if let existing {
            existing.value = data
            existing.updatedAt = updatedAt // stamp: the received version's
        } else {
            context.insert(LocalDecision(key: key, value: data, updatedAt: updatedAt))
        }
    }

    private func readPeopleGroups() throws -> [PeopleGroup] {
        let key = PeopleDecisionKeys.groups
        guard let row = try find(LocalDecision.self, #Predicate { $0.key == key }),
              let data = LibraryDecisions.decode(row.value) as? Data,
              let decoded = try? JSONDecoder().decode([PeopleGroup].self, from: data) else {
            return []
        }
        return decoded
    }

    private func readPeopleGroupMembers() throws -> [String: Set<String>] {
        let key = PeopleDecisionKeys.groupMembers
        guard let row = try find(LocalDecision.self, #Predicate { $0.key == key }),
              let data = LibraryDecisions.decode(row.value) as? Data,
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            return [:]
        }
        return decoded.mapValues { Set($0) }
    }

    private func readPeopleGroupMeta() throws -> [String: [Double]] {
        let key = SyncModelCoding.peopleGroupMetaKey
        guard let row = try find(LocalDecision.self, #Predicate { $0.key == key }),
              let decoded = LibraryDecisions.decode(row.value) as? [String: [Double]] else {
            return [:]
        }
        return decoded
    }

    private func latestMetaStamp(in meta: [String: [Double]]) -> Date? {
        var latest: Date?
        for (key, entry) in meta where key != SyncModelCoding.peopleGroupAppliedMarker && entry.count >= 2 {
            let candidate = Date(timeIntervalSince1970: entry[1] / 1000)
            if let current = latest {
                if current < candidate { latest = candidate }
            } else {
                latest = candidate
            }
        }
        return latest
    }

    private func writePeopleGroupState(
        groups: [PeopleGroup],
        members: [String: Set<String>],
        meta: [String: [Double]],
        updatedAt: Date,
        markSeeded: Bool
    ) throws {
        if groups.isEmpty {
            try writeDecision(key: PeopleDecisionKeys.groups, value: nil, updatedAt: updatedAt)
        } else if let encoded = try? JSONEncoder().encode(groups) {
            try writeDecision(key: PeopleDecisionKeys.groups, value: encoded, updatedAt: updatedAt)
        }
        if members.isEmpty {
            try writeDecision(key: PeopleDecisionKeys.groupMembers, value: nil, updatedAt: updatedAt)
        } else {
            let sorted = members.mapValues { $0.sorted() }
            if let encoded = try? JSONEncoder().encode(sorted) {
                try writeDecision(key: PeopleDecisionKeys.groupMembers, value: encoded, updatedAt: updatedAt)
            }
        }
        try writeDecision(
            key: SyncModelCoding.peopleGroupMetaKey,
            value: meta.isEmpty ? nil : meta,
            updatedAt: updatedAt
        )
        if markSeeded {
            try writeDecision(key: PeopleDecisionKeys.groupsSeeded, value: true, updatedAt: updatedAt)
        }
    }

    // MARK: Helpers

    /// Records arrive in local spelling already; this only keeps the type.
    private func local(_ accountID: String?) -> String? { accountID }

    private func find<Model: PersistentModel>(_ type: Model.Type, _ predicate: Predicate<Model>) throws -> Model? {
        try SyncModelCoding.find(type, predicate, in: context)
    }

    private func findMedia(_ id: String) throws -> MediaItem? {
        if batchLookupIndex?.hasDuplicateMedia(id) == true {
            return try find(MediaItem.self, #Predicate { $0.id == id })
        }
        if batchLookupIndex?.queriedMedia(id) == true { return batchLookupIndex?.media(id) }
        return try find(MediaItem.self, #Predicate { $0.id == id })
    }

    private func insert<Model: PersistentModel>(_ model: Model) -> Model {
        context.insert(model)
        return model
    }

    /// Whether a locally imported photo on this device lies in the place or
    /// in a place inside it.
    private static func isUsedHere(_ place: Place, depth: Int = 0) -> Bool {
        if place.items.contains(where: hasLocalOriginal) { return true }
        guard depth < 8 else { return false }
        return place.children.contains { isUsedHere($0, depth: depth + 1) }
    }

    /// A photo with a local original on this device (not one that came only
    /// from a sync zone). Whose photo it is lives in `ownerAccountID`
    /// (`SyncModelCoding.isOwnPhoto(_:)`).
    private static func hasLocalOriginal(_ item: MediaItem) -> Bool {
        !SyncModelCoding.isFromZone(item)
    }

    /// Deletes what the predicate finds; `key` left this Mac when it did.
    private func deleteModel<Model: PersistentModel>(_ type: Model.Type, _ predicate: Predicate<Model>, _ key: SyncRecordKey) throws -> Set<SyncRecordKey> {
        guard let model = try find(type, predicate) else { return [] }
        context.delete(model)
        return [key]
    }
}

// MARK: - Conflict Revision Query & 1-Click Restore (A-16)

/// Cross-platform (Mac & iOS) query and non-destructive 1-click restore helpers
/// for conflict revisions (`MemoryRevision`) attached by `memoryID` to
/// `CollectionMemory`, `PhotoNote`, `PlaceNote`, or `Memory`.
enum ConflictRevisionStore {
    /// All revisions for `recordID`, newest first.
    static func revisions(forRecordID recordID: String, in context: ModelContext) -> [MemoryRevision] {
        let target: String? = recordID
        let descriptor = FetchDescriptor<MemoryRevision>(predicate: #Predicate { $0.memoryID == target })
        let rows: [MemoryRevision] = (try? context.fetch(descriptor)) ?? []
        return rows.sorted { ($0.editedAt, $0.id) > ($1.editedAt, $1.id) }
    }

    /// Only conflict revisions (`conflict`, `conflict:<Type>`, `deleteConflict*`)
    /// for `recordID`, newest first.
    static func conflictRevisions(forRecordID recordID: String, in context: ModelContext) -> [MemoryRevision] {
        revisions(forRecordID: recordID, in: context).filter { SyncMerger.isConflictReason($0.reason) }
    }

    static func hasConflictRevisions(forRecordID recordID: String, in context: ModelContext) -> Bool {
        !conflictRevisions(forRecordID: recordID, in: context).isEmpty
    }

    static func revisions(for memory: CollectionMemory, in context: ModelContext) -> [MemoryRevision] {
        revisions(forRecordID: memory.id, in: context)
    }

    static func revisions(for note: PhotoNote, in context: ModelContext) -> [MemoryRevision] {
        revisions(forRecordID: note.id, in: context)
    }

    static func revisions(for note: PlaceNote, in context: ModelContext) -> [MemoryRevision] {
        revisions(forRecordID: note.id, in: context)
    }

    /// Restores `revision.text` into `memory`, preserving the replaced live
    /// text as a new `MemoryRevision` first so nothing is ever lost.
    @discardableResult
    static func restore(
        _ revision: MemoryRevision,
        into memory: CollectionMemory,
        in context: ModelContext,
        now: Date = .now
    ) -> MemoryRevision? {
        let backup = preserveCurrentTextIfDifferent(
            recordID: memory.id,
            recordType: .collectionMemory,
            source: memory.sourceNoteID,
            currentText: memory.text,
            incomingText: revision.text,
            editedBy: memory.authorAccountID,
            editedAt: memory.updatedAt,
            baseRevision: 0,
            memory: nil,
            in: context,
            now: now
        )
        memory.text = revision.text
        memory.sourceNoteID = SourceNotes.including(SyncMerger.source(ofRevisionReason: revision.reason), in: memory.sourceNoteID)
        memory.updatedAt = .edited(after: memory.updatedAt, now: now)
        return backup
    }

    /// Restores `revision.text` into `note`, preserving the replaced live text
    /// as a new `MemoryRevision` first so nothing is ever lost.
    @discardableResult
    static func restore(
        _ revision: MemoryRevision,
        into note: PhotoNote,
        in context: ModelContext,
        now: Date = .now
    ) -> MemoryRevision? {
        let backup = preserveCurrentTextIfDifferent(
            recordID: note.id,
            recordType: .photoNote,
            currentText: note.text,
            incomingText: revision.text,
            editedBy: note.authorAccountID,
            editedAt: note.updatedAt,
            baseRevision: 0,
            memory: nil,
            in: context,
            now: now
        )
        note.text = revision.text
        note.updatedAt = .edited(after: note.updatedAt, now: now)
        return backup
    }

    /// Restores `revision.text` into `note`, preserving the replaced live text
    /// as a new `MemoryRevision` first so nothing is ever lost.
    @discardableResult
    static func restore(
        _ revision: MemoryRevision,
        into note: PlaceNote,
        in context: ModelContext,
        now: Date = .now
    ) -> MemoryRevision? {
        let backup = preserveCurrentTextIfDifferent(
            recordID: note.id,
            recordType: .placeNote,
            source: note.sourceNoteID,
            currentText: note.text,
            incomingText: revision.text,
            editedBy: note.authorAccountID,
            editedAt: note.updatedAt,
            baseRevision: 0,
            memory: nil,
            in: context,
            now: now
        )
        note.text = revision.text
        note.sourceNoteID = SourceNotes.including(SyncMerger.source(ofRevisionReason: revision.reason), in: note.sourceNoteID)
        note.updatedAt = .edited(after: note.updatedAt, now: now)
        return backup
    }

    /// Restores `revision.text` into `memory`, preserving the replaced live
    /// text as a linked `MemoryRevision` and bumping `memory.revision`.
    @discardableResult
    static func restore(
        _ revision: MemoryRevision,
        into memory: Memory,
        in context: ModelContext,
        now: Date = .now
    ) -> MemoryRevision? {
        let backup = preserveCurrentTextIfDifferent(
            recordID: memory.id,
            recordType: .memory,
            currentText: memory.text,
            incomingText: revision.text,
            editedBy: memory.updatedBy ?? memory.authorAccountID ?? MomentsAccount.localID,
            editedAt: memory.updatedAt,
            baseRevision: memory.revision,
            memory: memory,
            in: context,
            now: now
        )
        memory.text = revision.text
        memory.revision += 1
        memory.updatedAt = .edited(after: memory.updatedAt, now: now)
        memory.updatedBy = MomentsAccount.localID
        return backup
    }

    private static func preserveCurrentTextIfDifferent(
        recordID: String,
        recordType: SyncRecordType,
        source: String? = nil,
        currentText: String,
        incomingText: String,
        editedBy: String?,
        editedAt: Date,
        baseRevision: Int,
        memory: Memory?,
        in context: ModelContext,
        now: Date
    ) -> MemoryRevision? {
        guard currentText != incomingText,
              !currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let id = SyncMerger.restoreBackupRevisionID(forRecordID: recordID, text: currentText, at: now)
        if let existing = try? SyncModelCoding.find(MemoryRevision.self, #Predicate { $0.id == id }, in: context) {
            return existing
        }
        let backup = MemoryRevision(
            id: id,
            memoryID: recordID,
            text: currentText,
            editedBy: editedBy,
            editedAt: editedAt,
            baseRevision: baseRevision,
            reason: SyncMerger.restoreReason(for: recordType, source: source),
            memory: memory
        )
        context.insert(backup)
        return backup
    }
}

// MARK: - Unbacked Own-Zone Ghost Shell Eviction (iCloud Storage Wipe Recovery)

/// Cleans up unbacked synced own-zone shell records when the user deletes
/// Moments' iCloud data (`moments-own` purged/deleted from System Settings or
/// `CKError.userDeletedZone` / `.zoneNotFound`), while preserving 100% of any
/// locally backed photos, accessible Apple Photos assets, shared-zone records,
/// and user-written memories/notes/comments.
enum OwnZoneGhostEviction {
    struct Result: Equatable, Sendable {
        var evictedMediaCount = 0
        var evictedFaceCount = 0
        var evictedPersonCount = 0
        var evictedTripCount = 0
        var evictedPlaceCount = 0
        var evictedTagCount = 0
        var evictedUserGroupCount = 0
        var evictedVoiceMemoryCount = 0
        var evictedVoiceMemoryIDs: Set<String> = []
        var evictedDecisionCount = 0
        var modifiedDecisions = false

        var evictedAny: Bool {
            evictedMediaCount > 0
                || evictedFaceCount > 0
                || evictedPersonCount > 0
                || evictedTripCount > 0
                || evictedPlaceCount > 0
                || evictedTagCount > 0
                || evictedUserGroupCount > 0
                || evictedVoiceMemoryCount > 0
                || evictedDecisionCount > 0
        }
    }

    static func evictUnbackedGhosts(
        in context: ModelContext,
        ownZoneBaseKeys: Set<SyncRecordKey>,
        otherZonesHold: (SyncRecordKey) -> Bool,
        previews: SharedPreviewFiles?,
        avatars: PersonAvatarFiles?,
        photosSource: (any PhotosAssetSource)?,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        coupleRitualsEnabled: Bool = CoupleRitualsFlag.isEnabled,
        voiceMemoriesEnabled: Bool = VoiceMemoriesFlag.isEnabled,
        fetchCoupleRituals: ((ModelContext) throws -> (milestones: [MilestoneDate], wishlist: [WishlistPlace]))? = nil
    ) async throws -> Result {
        var result = Result()

        let allItems = try context.fetch(FetchDescriptor<MediaItem>())
        let allMemories = try context.fetch(FetchDescriptor<Memory>())
        let allComments = try context.fetch(FetchDescriptor<Comment>())
        let allPhotoNotes = try context.fetch(FetchDescriptor<PhotoNote>())
        let allCollectionMemories = try context.fetch(FetchDescriptor<CollectionMemory>())
        let allPlaceNotes = try context.fetch(FetchDescriptor<PlaceNote>())
        let allTrips = try context.fetch(FetchDescriptor<Trip>())
        let allFaces = try context.fetch(FetchDescriptor<FaceObservation>())
        let allPeople = try context.fetch(FetchDescriptor<Person>())
        let allDecisions = try context.fetch(FetchDescriptor<LocalDecision>())

        // 1. Collect every media item and trip protected by user-written text.
        var memoryIDsWithWrittenComments = Set<String>()
        for comment in allComments where hasNonEmptyText(comment.text) {
            memoryIDsWithWrittenComments.insert(comment.memoryID)
        }

        var writtenMediaIDs = Set<String>()
        for memory in allMemories {
            let hasContent = hasNonEmptyText(memory.text) || memoryIDsWithWrittenComments.contains(memory.id)
            if hasContent, let mediaID = memory.mediaItem?.id ?? memory.mediaID {
                writtenMediaIDs.insert(mediaID)
            }
        }
        for note in allPhotoNotes where hasNonEmptyText(note.text) {
            writtenMediaIDs.insert(note.mediaID)
        }
        let allTimeCapsules = try context.fetch(FetchDescriptor<TimeCapsule>())
        let allMilestones: [MilestoneDate]
        let allWishlistPlaces: [WishlistPlace]
        if coupleRitualsEnabled {
            if let fetchCoupleRituals {
                let fetched = try fetchCoupleRituals(context)
                allMilestones = fetched.milestones
                allWishlistPlaces = fetched.wishlist
            } else {
                allMilestones = try context.fetch(FetchDescriptor<MilestoneDate>())
                allWishlistPlaces = try context.fetch(FetchDescriptor<WishlistPlace>())
            }
        } else {
            allMilestones = []
            allWishlistPlaces = []
        }
        for capsule in allTimeCapsules where hasNonEmptyText(capsule.text) {
            if let mediaID = capsule.mediaID, !mediaID.isEmpty {
                writtenMediaIDs.insert(mediaID)
            }
        }
        let allVoiceMemories: [VoiceMemory] = voiceMemoriesEnabled
            ? (try context.fetch(FetchDescriptor<VoiceMemory>()))
            : []
        for voice in allVoiceMemories where !voice.mediaID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            writtenMediaIDs.insert(voice.mediaID)
        }

        var tripIDsWithWrittenMemories = Set<String>()
        var hasAnyWrittenCollectionMemory = false
        for memory in allCollectionMemories where hasNonEmptyText(memory.text) {
            hasAnyWrittenCollectionMemory = true
            switch memory.scope {
            case .trip:
                tripIDsWithWrittenMemories.insert(memory.scopeKey)
            case .photo:
                writtenMediaIDs.insert(memory.scopeKey)
            case .day:
                break
            }
        }
        let hasAnyWrittenPlaceNote = allPlaceNotes.contains { hasNonEmptyText($0.text) }

        // 2. Identify candidate synced own-zone items for batch PhotoKit lookup.
        let ownSyncedCandidates = allItems.filter { item in
            SyncModelCoding.isOwnPhoto(item)
                && SyncModelCoding.isFromZone(item)
                && !otherZonesHold(SyncRecordKey(.mediaItem, item.id))
        }

        var presentPhotosLocalIDs = Set<String>()
        var presentPhotosCloudIDs = Set<String>()
        if let photosSource, photosSource.authorizationStatus.canRead, !ownSyncedCandidates.isEmpty {
            let localIDs = Array(Set(ownSyncedCandidates.compactMap { item -> String? in
                let trimmed = item.photosLocalIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (trimmed?.isEmpty == false) ? trimmed : nil
            }))
            if !localIDs.isEmpty {
                presentPhotosLocalIDs = (try? await photosSource.presentLocalIdentifiers(localIDs)) ?? []
            }

            let unresolvedCloudIDs = Array(Set(ownSyncedCandidates.compactMap { item -> String? in
                if let local = item.photosLocalIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                   presentPhotosLocalIDs.contains(local) {
                    return nil
                }
                let trimmed = item.photosCloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (trimmed?.isEmpty == false) ? trimmed : nil
            }))
            if !unresolvedCloudIDs.isEmpty {
                let resolved = await photosSource.localIdentifiers(forCloudIdentifiers: unresolvedCloudIDs)
                for (cloudID, localID) in resolved where !localID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    presentPhotosCloudIDs.insert(cloudID)
                }
            }
        }

        let mountedVolumes = OriginalMediaBookmark.mountedVolumes()

        // 3. Classify MediaItems: preserve anything backed, local, shared, or carrying written memories.
        var evictedItems: [MediaItem] = []
        var survivingItems: [MediaItem] = []
        for item in allItems {
            let isOwnSynced = SyncModelCoding.isOwnPhoto(item) && SyncModelCoding.isFromZone(item)
            guard isOwnSynced else {
                survivingItems.append(item)
                continue
            }
            if otherZonesHold(SyncRecordKey(.mediaItem, item.id)) {
                survivingItems.append(item)
                continue
            }
            if isLocallyBackedOrWritten(
                item,
                previews: previews,
                mountedVolumes: mountedVolumes,
                presentPhotosLocalIDs: presentPhotosLocalIDs,
                presentPhotosCloudIDs: presentPhotosCloudIDs,
                writtenMediaIDs: writtenMediaIDs,
                tripIDsWithWrittenMemories: tripIDsWithWrittenMemories
            ) {
                survivingItems.append(item)
                continue
            }
            evictedItems.append(item)
        }

        let evictedMediaIDs = Set(evictedItems.map(\.id))
        let survivingMediaIDs = Set(survivingItems.map(\.id))
        let survivingOwnMediaCount = survivingItems.reduce(0) { $0 + (SyncModelCoding.isOwnPhoto($1) ? 1 : 0) }
        let evictedTripCandidateIDs = Set(evictedItems.compactMap { $0.trip?.id ?? $0.tripID })
        let survivingItemTripIDs = Set(survivingItems.compactMap { $0.trip?.id ?? $0.tripID })

        // 4. Delete evicted ghost MediaItems and their dangling child records.
        if !evictedMediaIDs.isEmpty {
            var evictedMemoryIDs = Set<String>()
            for item in evictedItems {
                for memory in item.memories { evictedMemoryIDs.insert(memory.id) }
            }
            for memory in allMemories {
                if let mediaID = memory.mediaID, evictedMediaIDs.contains(mediaID) {
                    evictedMemoryIDs.insert(memory.id)
                    if memory.mediaItem == nil { context.delete(memory) }
                }
            }
            if !evictedMemoryIDs.isEmpty {
                for comment in allComments where evictedMemoryIDs.contains(comment.memoryID) {
                    context.delete(comment)
                }
                for revision in try context.fetch(FetchDescriptor<MemoryRevision>())
                where revision.memory == nil && revision.memoryID.map(evictedMemoryIDs.contains) == true {
                    context.delete(revision)
                }
            }
            for note in allPhotoNotes where evictedMediaIDs.contains(note.mediaID) {
                context.delete(note)
            }
            for join in try context.fetch(FetchDescriptor<MediaTag>()) {
                let mediaID = join.mediaItem?.id ?? join.mediaID
                if let mediaID, evictedMediaIDs.contains(mediaID) {
                    context.delete(join)
                }
            }
            for favorite in try context.fetch(FetchDescriptor<Favorite>()) {
                let mediaID = favorite.mediaItem?.id ?? favorite.mediaID
                if let mediaID, evictedMediaIDs.contains(mediaID) {
                    context.delete(favorite)
                }
            }
            for override in try context.fetch(FetchDescriptor<PlaceOverride>()) {
                let mediaID = override.mediaItem?.id ?? override.mediaID
                if let mediaID, evictedMediaIDs.contains(mediaID) {
                    context.delete(override)
                }
            }
            for groupItem in try context.fetch(FetchDescriptor<UserGroupItem>())
            where evictedMediaIDs.contains(groupItem.mediaID) {
                context.delete(groupItem)
            }
            for scan in try context.fetch(FetchDescriptor<FaceScanRecord>())
            where evictedMediaIDs.contains(scan.id) {
                context.delete(scan)
            }
            if coupleRitualsEnabled {
                if !evictedMemoryIDs.isEmpty {
                    for stamp in try context.fetch(FetchDescriptor<MemoryStamp>())
                    where evictedMemoryIDs.contains(stamp.memoryID) {
                        context.delete(stamp)
                    }
                }
                for capsule in allTimeCapsules where capsule.mediaID.map(evictedMediaIDs.contains) == true {
                    context.delete(capsule)
                }
            }
            for item in evictedItems {
                context.delete(item)
            }
            result.evictedMediaCount = evictedItems.count
            try? PartnerAssetBindingStore.removeBindings(forMediaIDs: evictedMediaIDs, in: context)
            PartnerAssetBindingStore.shared.evictInMemory(mediaIDs: evictedMediaIDs)
        }

        // 4b. Delete orphan synced VoiceMemory rows when enabled (caller removes
        //     matching Own/ and Cache/ audio files only after SwiftData save commits).
        var evictedVoiceIDs = Set<String>()
        if voiceMemoriesEnabled && !allVoiceMemories.isEmpty {
            for voice in allVoiceMemories {
                let key = SyncRecordKey(.voiceMemory, voice.id)
                guard !otherZonesHold(key) else { continue }
                let onEvictedMedia = evictedMediaIDs.contains(voice.mediaID)
                let isDanglingSynced = !survivingMediaIDs.contains(voice.mediaID)
                    && ownZoneBaseKeys.contains(key)
                if onEvictedMedia || isDanglingSynced {
                    evictedVoiceIDs.insert(voice.id)
                    context.delete(voice)
                    result.evictedVoiceMemoryCount += 1
                }
            }
            result.evictedVoiceMemoryIDs = evictedVoiceIDs
        }

        // 5. Delete dangling FaceObservations (belonging to evicted ghost media,
        //    or synced faces whose photo is absent and carry no local crop/embedding).
        var survivingFacePersonIDs = Set<String>()
        var evictedFacePersonIDs = Set<String>()
        for face in allFaces {
            let onEvictedMedia = evictedMediaIDs.contains(face.mediaID)
            let isDanglingSyncedFace = !survivingMediaIDs.contains(face.mediaID)
                && face.cropData.isEmpty
                && face.embedding.isEmpty
                && ownZoneBaseKeys.contains(SyncRecordKey(.faceObservation, face.id))
            if onEvictedMedia || isDanglingSyncedFace {
                if let personID = face.personID { evictedFacePersonIDs.insert(personID) }
                context.delete(face)
                result.evictedFaceCount += 1
            } else if let personID = face.personID {
                survivingFacePersonIDs.insert(personID)
            }
        }

        // 6. Delete now-empty synced Persons (0 surviving faces, and either unnamed
        //    or tracked in ownZoneBaseKeys with evicted faces / empty own library).
        var evictedPersonIDs = Set<String>()
        var survivingPersonCount = 0
        for person in allPeople {
            if survivingFacePersonIDs.contains(person.id) {
                survivingPersonCount += 1
                continue
            }
            guard AuthorNames.isLocal(person.ownerAccountID) else {
                survivingPersonCount += 1
                continue
            }
            let hasName = hasNonEmptyText(person.name)
            let wasSyncedInOwnZone = ownZoneBaseKeys.contains(SyncRecordKey(.person, person.id))
            let shouldEvict = !hasName
                || (wasSyncedInOwnZone && (evictedFacePersonIDs.contains(person.id) || survivingOwnMediaCount == 0))
            if shouldEvict {
                evictedPersonIDs.insert(person.id)
                avatars?.remove(personID: person.id)
                context.delete(person)
                result.evictedPersonCount += 1
            } else {
                survivingPersonCount += 1
            }
        }

        // 7. Delete now-empty Trips (0 surviving items, 0 written CollectionMemories,
        //    not held by moments-shared, and either held evicted items or synced in ownZoneBaseKeys).
        var evictedTripIDs = Set<String>()
        var survivingOwnTripCount = 0
        for trip in allTrips {
            let hasSurvivingItems = survivingItemTripIDs.contains(trip.id)
            let hasWrittenMemory = tripIDsWithWrittenMemories.contains(trip.id)
            let heldByOtherZone = otherZonesHold(SyncRecordKey(.trip, trip.id))
            if hasSurvivingItems || hasWrittenMemory || heldByOtherZone {
                survivingOwnTripCount += 1
                continue
            }
            let wasFromOwnZone = evictedTripCandidateIDs.contains(trip.id)
                || ownZoneBaseKeys.contains(SyncRecordKey(.trip, trip.id))
            if wasFromOwnZone {
                evictedTripIDs.insert(trip.id)
                context.delete(trip)
                result.evictedTripCount += 1
            } else {
                survivingOwnTripCount += 1
            }
        }

        // 8. Delete now-unreferenced synced Places and Tags so ghost places/tags
        //    do not linger on the Map or tag lists.
        if !evictedMediaIDs.isEmpty || !ownZoneBaseKeys.isEmpty {
            let allPlaces = try context.fetch(FetchDescriptor<Place>())
            var placeByID: [String: Place] = [:]
            placeByID.reserveCapacity(allPlaces.count)
            for place in allPlaces { placeByID[place.id] = place }

            var survivingPlaceIDs = Set<String>()
            func markPlaceChain(_ start: Place?) {
                var current = start
                var depth = 0
                while let place = current, depth < 16 {
                    guard survivingPlaceIDs.insert(place.id).inserted else { break }
                    current = place.parent
                    depth += 1
                }
            }
            for item in survivingItems { markPlaceChain(item.place) }
            let remainingOverrides = try context.fetch(FetchDescriptor<PlaceOverride>())
            for override in remainingOverrides {
                let mediaID = override.mediaItem?.id ?? override.mediaID
                if let mediaID, evictedMediaIDs.contains(mediaID) { continue }
                if let place = override.place {
                    markPlaceChain(place)
                } else if let placeID = override.placeID {
                    markPlaceChain(placeByID[placeID])
                }
            }
            let evictedPlaceCandidates = Set(evictedItems.compactMap { $0.place?.id })
            for place in allPlaces where !survivingPlaceIDs.contains(place.id) {
                guard !otherZonesHold(SyncRecordKey(.place, place.id)) else { continue }
                if ownZoneBaseKeys.contains(SyncRecordKey(.place, place.id)) || evictedPlaceCandidates.contains(place.id) {
                    context.delete(place)
                    result.evictedPlaceCount += 1
                }
            }

            let allTags = try context.fetch(FetchDescriptor<Tag>())
            var survivingTagIDs = Set<String>()
            for join in try context.fetch(FetchDescriptor<MediaTag>()) {
                let mediaID = join.mediaItem?.id ?? join.mediaID
                if let mediaID, evictedMediaIDs.contains(mediaID) { continue }
                if let tagID = join.tag?.id ?? join.tagID {
                    survivingTagIDs.insert(tagID)
                }
            }
            for tag in allTags where !survivingTagIDs.contains(tag.id) {
                guard !otherZonesHold(SyncRecordKey(.tag, tag.id)) else { continue }
                if ownZoneBaseKeys.contains(SyncRecordKey(.tag, tag.id)) {
                    context.delete(tag)
                    result.evictedTagCount += 1
                }
            }
        }

        // 9. Clean up now-empty synced UserGroups when the own library is empty.
        let remainingGroupItems = try context.fetch(FetchDescriptor<UserGroupItem>()).filter {
            !evictedMediaIDs.contains($0.mediaID)
        }
        let populatedGroupIDs = Set(remainingGroupItems.map(\.groupID))
        var survivingUserGroupCount = 0
        for group in try context.fetch(FetchDescriptor<UserGroup>()) {
            guard AuthorNames.isLocal(group.ownerAccountID),
                  !otherZonesHold(SyncRecordKey(.userGroup, group.id)) else {
                survivingUserGroupCount += 1
                continue
            }
            let isEmptyGroup = !populatedGroupIDs.contains(group.id)
            if isEmptyGroup && ownZoneBaseKeys.contains(SyncRecordKey(.userGroup, group.id)) && survivingOwnMediaCount == 0 {
                context.delete(group)
                result.evictedUserGroupCount += 1
            } else {
                survivingUserGroupCount += 1
            }
        }

        // 10. Clean up synced LocalDecision rows that would otherwise re-queue
        //     ghost metadata (photosCloudIDs shards, deleted person relations /
        //     keyFaces / groups, deleted trip covers, and synced cache decisions
        //     when zero surviving own content remains). Never deletes pre-import
        //     user drafts (`moments.recent.draft.*`).
        let hasSurvivingOwnCoupleRituals: Bool
        if coupleRitualsEnabled {
            let survivingCapsules = allTimeCapsules.contains {
                AuthorNames.isLocal($0.authorAccountID) && $0.mediaID.map(evictedMediaIDs.contains) != true
            }
            let survivingMilestones = allMilestones.contains {
                AuthorNames.isLocal($0.createdByAccountID)
            }
            let survivingWishlist = allWishlistPlaces.contains {
                AuthorNames.isLocal($0.proposedByAccountID)
            }
            hasSurvivingOwnCoupleRituals = survivingCapsules || survivingMilestones || survivingWishlist
        } else {
            hasSurvivingOwnCoupleRituals = false
        }
        let hasSurvivingOwnVoiceMemories = voiceMemoriesEnabled && allVoiceMemories.contains {
            AuthorNames.isLocal($0.authorAccountID)
                && !evictedVoiceIDs.contains($0.id)
                && survivingMediaIDs.contains($0.mediaID)
        }
        let hasAnySurvivingOwnContent = survivingOwnMediaCount > 0
            || survivingPersonCount > 0
            || survivingOwnTripCount > 0
            || survivingUserGroupCount > 0
            || hasAnyWrittenCollectionMemory
            || hasAnyWrittenPlaceNote
            || hasSurvivingOwnCoupleRituals
            || hasSurvivingOwnVoiceMemories

        let decisionsOutcome = cleanSyncedDecisions(
            allDecisions,
            evictedMediaIDs: evictedMediaIDs,
            evictedPersonIDs: evictedPersonIDs,
            evictedTripIDs: evictedTripIDs,
            ownZoneBaseKeys: ownZoneBaseKeys,
            hasAnySurvivingOwnContent: hasAnySurvivingOwnContent,
            dailyCirclesEnabled: dailyCirclesEnabled,
            coupleRitualsEnabled: coupleRitualsEnabled,
            in: context
        )
        result.evictedDecisionCount = decisionsOutcome.deletedCount
        result.modifiedDecisions = decisionsOutcome.modified

        return result
    }

    /// Removes local `.m4a` files (both `Own/` and `Cache/`) for voice memories
    /// evicted by ``evictUnbackedGhosts``. Call strictly AFTER `context.save()`
    /// succeeds so a failed save never orphans or deletes audio on disk.
    static func removeEvictedVoiceAudioFiles(for result: Result, in voiceAudioRoot: URL?) {
        guard let voiceAudioRoot, !result.evictedVoiceMemoryIDs.isEmpty else { return }
        VoiceAudioStore.removeAudioFiles(voiceIDs: result.evictedVoiceMemoryIDs, bucket: nil, in: voiceAudioRoot)
    }

    private static func isLocallyBackedOrWritten(
        _ item: MediaItem,
        previews: SharedPreviewFiles?,
        mountedVolumes: Set<String>,
        presentPhotosLocalIDs: Set<String>,
        presentPhotosCloudIDs: Set<String>,
        writtenMediaIDs: Set<String>,
        tripIDsWithWrittenMemories: Set<String>
    ) -> Bool {
        // 1. Readable local original file bookmark (or on a temporarily unplugged disk).
        if hasBackingBookmark(item.originalBookmarkData, mountedVolumes: mountedVolumes)
            || hasBackingBookmark(item.pairedVideoBookmarkData, mountedVolumes: mountedVolumes) {
            return true
        }
        // 2. Existing non-empty local preview file on disk.
        if let previews, SharedPreviewFiles.isNonEmptyFile(at: previews.url(mediaID: item.id)) {
            return true
        }
        // 3. Accessible Apple Photos asset (only populated when `authorizationStatus.canRead == true`).
        if let localID = item.photosLocalIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !localID.isEmpty,
           presentPhotosLocalIDs.contains(localID) {
            return true
        }
        if let cloudID = item.photosCloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cloudID.isEmpty,
           presentPhotosCloudIDs.contains(cloudID) {
            return true
        }
        // 4. User-written memory, photo note, comment, draft, or trip memory.
        if writtenMediaIDs.contains(item.id) || hasNonEmptyText(item.reviewMemoryDraft) {
            return true
        }
        if let tripID = item.trip?.id ?? item.tripID, tripIDsWithWrittenMemories.contains(tripID) {
            return true
        }
        return false
    }

    private static func hasBackingBookmark(_ data: Data?, mountedVolumes: Set<String>) -> Bool {
        guard let data, !data.isEmpty else { return false }
        if let path = OriginalMediaBookmark.recordedPath(data),
           DiskVolumes.isDisconnected(path: path, mountedVolumes: mountedVolumes) {
            return true
        }
        guard let resolved = try? OriginalMediaBookmark.resolve(data) else { return false }
        let accessed = resolved.url.startAccessingSecurityScopedResource()
        defer { if accessed { resolved.url.stopAccessingSecurityScopedResource() } }
        return FileManager.default.fileExists(atPath: resolved.url.path)
    }

    private static func hasNonEmptyText(_ text: String?) -> Bool {
        guard let text else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func cleanSyncedDecisions(
        _ rows: [LocalDecision],
        evictedMediaIDs: Set<String>,
        evictedPersonIDs: Set<String>,
        evictedTripIDs: Set<String>,
        ownZoneBaseKeys: Set<SyncRecordKey>,
        hasAnySurvivingOwnContent: Bool,
        dailyCirclesEnabled: Bool,
        coupleRitualsEnabled: Bool,
        in context: ModelContext
    ) -> (deletedCount: Int, modified: Bool) {
        var deletedCount = 0
        var modified = false
        var deletedKeys = Set<String>()

        func deleteDecision(_ row: LocalDecision) {
            guard deletedKeys.insert(row.key).inserted else { return }
            context.delete(row)
            deletedCount += 1
            modified = true
        }

        var byKey: [String: LocalDecision] = [:]
        byKey.reserveCapacity(rows.count)
        for row in rows { byKey[row.key] = row }

        // Remove evicted media IDs from sharded `photosCloudIDs.*` LocalDecisions.
        if !evictedMediaIDs.isEmpty {
            for row in rows where row.key.hasPrefix(CrossDeviceSyncKeys.photosCloudIDShardPrefix) {
                guard let raw = LibraryDecisions.decode(row.value) as? String else { continue }
                var map = CrossDeviceSyncKeys.decodeStringMap(raw)
                let before = map.count
                for mediaID in evictedMediaIDs { map.removeValue(forKey: mediaID) }
                guard map.count != before else { continue }
                if map.isEmpty {
                    deleteDecision(row)
                } else if let encoded = CrossDeviceSyncKeys.encodeStringMap(map),
                          let data = LibraryDecisions.encode(encoded) {
                    row.value = data
                    modified = true
                }
            }
        }

        // Remove evicted person IDs from relations, keyFaces, and people groups.
        if !evictedPersonIDs.isEmpty {
            if let row = byKey[PeopleDecisionKeys.relations],
               var dict = LibraryDecisions.decode(row.value) as? [String: String] {
                let before = dict.count
                for id in evictedPersonIDs { dict.removeValue(forKey: id) }
                if dict.count != before {
                    if dict.isEmpty {
                        deleteDecision(row)
                    } else if let data = LibraryDecisions.encode(dict) {
                        row.value = data
                        modified = true
                    }
                }
            }
            if let row = byKey[PeopleDecisionKeys.keyFaces],
               var dict = LibraryDecisions.decode(row.value) as? [String: String] {
                let before = dict.count
                for id in evictedPersonIDs { dict.removeValue(forKey: id) }
                if dict.count != before {
                    if dict.isEmpty {
                        deleteDecision(row)
                    } else if let data = LibraryDecisions.encode(dict) {
                        row.value = data
                        modified = true
                    }
                }
            }
            if let membersRow = byKey[PeopleDecisionKeys.groupMembers],
               let membersData = LibraryDecisions.decode(membersRow.value) as? Data,
               var decoded = try? JSONDecoder().decode([String: [String]].self, from: membersData) {
                var changed = false
                for (groupID, memberList) in decoded {
                    let filtered = memberList.filter { !evictedPersonIDs.contains($0) }
                    if filtered.count != memberList.count {
                        changed = true
                        if filtered.isEmpty {
                            decoded.removeValue(forKey: groupID)
                        } else {
                            decoded[groupID] = filtered
                        }
                    }
                }
                if changed {
                    if decoded.isEmpty {
                        deleteDecision(membersRow)
                    } else if let encoded = try? JSONEncoder().encode(decoded),
                              let data = LibraryDecisions.encode(encoded) {
                        membersRow.value = data
                        modified = true
                    }
                }
            }
        }

        // Remove evicted trip IDs from TripCoverChoice / TripCoverFocusChoice.
        if !evictedTripIDs.isEmpty {
            if let row = byKey[TripCoverChoice.defaultsKey],
               let stored = LibraryDecisions.decode(row.value) as? String {
                var choices = TripCoverChoice.decode(stored)
                let before = choices.count
                for id in evictedTripIDs { choices.removeValue(forKey: id) }
                if choices.count != before {
                    if choices.isEmpty {
                        deleteDecision(row)
                    } else if let data = LibraryDecisions.encode(TripCoverChoice.encode(choices)) {
                        row.value = data
                        modified = true
                    }
                }
            }
            if let row = byKey[TripCoverFocusChoice.defaultsKey],
               let stored = LibraryDecisions.decode(row.value) as? String {
                var focuses = TripCoverFocusChoice.decode(stored)
                let before = focuses.count
                for id in evictedTripIDs { focuses.removeValue(forKey: id) }
                if focuses.count != before {
                    if focuses.isEmpty {
                        deleteDecision(row)
                    } else if let data = LibraryDecisions.encode(TripCoverFocusChoice.encode(focuses)) {
                        row.value = data
                        modified = true
                    }
                }
            }
            if let row = byKey[CrossDeviceSyncKeys.privateChapterNamesKey],
               var ledger = CrossDeviceSyncKeys.decodePrivateChapterNames(LibraryDecisions.decode(row.value)) {
                let before = ledger.entries.count
                for id in evictedTripIDs { ledger.entries.removeValue(forKey: id) }
                if ledger.entries.count != before {
                    if ledger.entries.isEmpty { deleteDecision(row) }
                    else if let encoded = CrossDeviceSyncKeys.encodePrivateChapterNames(ledger), let data = LibraryDecisions.encode(encoded) {
                        row.value = data; modified = true
                    }
                }
            }
        }

        // When zero surviving own content remains on this device (pure synced-down
        // shell library), also clear synced PeopleGroups, KnownPlaceBook, and
        // synced non-draft cache decisions that came from `moments-own` so
        // `reconcile` queues 0 records instead of repopulating iCloud.
        if !hasAnySurvivingOwnContent {
            if let groupsRow = byKey[PeopleDecisionKeys.groups],
               let groupsData = LibraryDecisions.decode(groupsRow.value) as? Data,
               let groups = try? JSONDecoder().decode([PeopleGroup].self, from: groupsData),
               !groups.isEmpty,
               groups.allSatisfy({ ownZoneBaseKeys.contains(SyncRecordKey(.peopleGroup, $0.id)) }) {
                deleteDecision(groupsRow)
                if let membersRow = byKey[PeopleDecisionKeys.groupMembers] {
                    deleteDecision(membersRow)
                }
                if let metaRow = byKey[SyncModelCoding.peopleGroupMetaKey] {
                    deleteDecision(metaRow)
                }
            }

            if let bookRow = byKey[KnownPlaceStore.key],
               ownZoneBaseKeys.contains(SyncRecordKey(.knownPlaceBook, OwnZonePeopleCodec.knownPlaceBookRecordID)) {
                deleteDecision(bookRow)
            }

            for row in rows where CrossDeviceSyncKeys.isSyncedDecisionKey(
                row.key,
                dailyCirclesEnabled: dailyCirclesEnabled,
                coupleRitualsEnabled: coupleRitualsEnabled
            ) {
                // Never delete pre-import user-written drafts.
                if row.key.hasPrefix(CrossDeviceSyncKeys.recentDraftPrefix) { continue }
                // Nor what keeps friends' saved pictures out of the library.
                if FriendSavedPictures.isKey(row.key) || ShareHistoryMarks.isKey(row.key) { continue }
                let recordID = CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: row.key)
                guard ownZoneBaseKeys.contains(SyncRecordKey(.peopleGroup, recordID)) else { continue }
                deleteDecision(row)
            }
        }

        return (deletedCount, modified)
    }
}
