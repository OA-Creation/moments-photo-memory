// high-risk: sharing: the stored models as sync records
import Foundation
import MomentsCore
import SwiftData

// SwiftData models <-> MomentsCore `SyncRecord`s.
//
// Encoding writes only the fields `SyncSchema` lists; everything else on a
// model (bookmarks, Apple Photos identifiers, AI working state, faces) never
// leaves this Mac. Applying a record from the server writes only those same
// fields, so local-only fields survive, and it links relationships in either
// arrival order: a child whose parent is not here yet keeps the parent's ID
// and is linked when the parent arrives.

enum SyncModelCoding {
    /// The `MediaItem.sourceRaw` of a photo that came from a sync zone: it has
    /// no local original on this device, only the shared preview (whether it
    /// belongs to the partner or to this person on another device such as
    /// their iPhone).
    static let sharedSourceRaw = "shared"

    /// Whether `item` came from a sync zone (no local original here; uses the
    /// shared preview).
    static func isFromZone(_ item: MediaItem) -> Bool {
        item.sourceRaw == sharedSourceRaw
    }

    /// Whether `item` belongs to this device's person by `ownerAccountID`, as
    /// opposed to the partner's photo. A zone photo (`sourceRaw == "shared"`)
    /// is this person's when its `ownerAccountID` is `local-me` (for example
    /// their own photo on their iPhone); a legacy photo with no
    /// `ownerAccountID` falls back to whether it was imported locally.
    static func isOwnPhoto(_ item: MediaItem) -> Bool {
        if let owner = item.ownerAccountID {
            return owner == MomentsAccount.localID
        }
        return !isFromZone(item)
    }

    // MARK: Encoding

    static func record(_ item: MediaItem) -> SyncRecord {
        var record = SyncRecord(type: .mediaItem, id: item.id)
        record.set("captureDate", item.captureDate)
        record.set("latitude", item.latitude)
        record.set("longitude", item.longitude)
        record.set("kindRaw", item.kindRaw)
        record.set("width", item.width)
        record.set("height", item.height)
        record.set("isScreenshot", item.isScreenshot)
        record.setReference("tripID", item.trip?.id ?? item.tripID)
        record.setReference("placeID", item.place?.id)
        record.set("originalContentHash", item.originalContentHash)
        record.set("perceptualHash", item.perceptualHash)
        record.set("localTimeZoneOffsetMinutes", item.localTimeZoneOffsetMinutes)
        record.set("localDayKey", item.localDayKey)
        record.set("timeZoneIdentifier", item.timeZoneIdentifier)
        record.set("timeConfidenceRaw", item.timeConfidenceRaw)
        record.set("userCorrectedCaptureDateUTC", item.userCorrectedCaptureDateUTC)
        record.set("duration", item.duration)
        record.set("deletedAt", item.deletedAt)
        record.set("deletedBy", item.deletedBy)
        record.set("ownerAccountID", item.ownerAccountID)
        record.set("updatedAt", item.updatedAt)
        record.set("updatedBy", item.updatedBy)
        return record
    }

    static func record(_ trip: Trip) -> SyncRecord {
        var record = SyncRecord(type: .trip, id: trip.id)
        record.set("name", trip.name)
        record.set("startDate", trip.startDate)
        record.set("endDate", trip.endDate)
        record.set("overrideName", trip.overrideName)
        record.set("mergeOverrideID", trip.mergeOverrideID)
        record.set("splitOverrideDayKeys", trip.splitOverrideDayKeys)
        record.set("suggestionStatusRaw", trip.suggestionStatusRaw)
        record.set("confirmedAt", trip.confirmedAt)
        record.set("updatedAt", trip.updatedAt)
        record.set("updatedBy", trip.updatedBy)
        return record
    }

    static func record(_ place: Place) -> SyncRecord {
        var record = SyncRecord(type: .place, id: place.id)
        record.set("name", place.name)
        record.set("kindRaw", place.kindRaw)
        record.set("latitude", place.latitude)
        record.set("longitude", place.longitude)
        record.set("mapLink", place.mapLink)
        record.setReference("parentID", place.parent?.id)
        record.set("updatedAt", place.updatedAt)
        record.set("updatedBy", place.updatedBy)
        return record
    }

    static func record(_ memory: Memory) -> SyncRecord {
        var record = SyncRecord(type: .memory, id: memory.id)
        record.setReference("mediaID", memory.mediaItem?.id ?? memory.mediaID)
        record.set("text", memory.text)
        record.set("authorAccountID", memory.authorAccountID)
        record.set("createdAt", memory.createdAt)
        record.set("revision", memory.revision)
        record.set("updatedAt", memory.updatedAt)
        record.set("updatedBy", memory.updatedBy)
        return record
    }

    static func record(_ revision: MemoryRevision) -> SyncRecord {
        var record = SyncRecord(type: .memoryRevision, id: revision.id)
        record.setReference("memoryID", revision.memory?.id ?? revision.memoryID)
        record.set("text", revision.text)
        record.set("editedBy", revision.editedBy)
        record.set("editedAt", revision.editedAt)
        record.set("baseRevision", revision.baseRevision)
        record.set("reason", revision.reason)
        return record
    }

    static func record(_ comment: Comment) -> SyncRecord {
        var record = SyncRecord(type: .comment, id: comment.id)
        record.setReference("memoryID", comment.memoryID)
        record.setReference("parentCommentID", comment.parentCommentID)
        record.set("text", comment.text)
        record.set("authorAccountID", comment.authorAccountID)
        record.set("createdAt", comment.createdAt)
        record.set("updatedAt", comment.updatedAt)
        return record
    }

    static func record(_ tag: Tag) -> SyncRecord {
        var record = SyncRecord(type: .tag, id: tag.id)
        record.set("normalizedName", tag.normalizedName)
        record.set("displayName", tag.displayName)
        record.set("updatedAt", tag.updatedAt)
        record.set("updatedBy", tag.updatedBy)
        return record
    }

    static func record(_ join: MediaTag) -> SyncRecord {
        var record = SyncRecord(type: .mediaTag, id: join.id)
        record.setReference("mediaID", join.mediaItem?.id ?? join.mediaID)
        record.setReference("tagID", join.tag?.id ?? join.tagID)
        record.set("updatedAt", join.updatedAt)
        record.set("updatedBy", join.updatedBy)
        return record
    }

    static func record(_ favorite: Favorite) -> SyncRecord {
        var record = SyncRecord(type: .favorite, id: favorite.id)
        record.setReference("mediaID", favorite.mediaItem?.id ?? favorite.mediaID)
        record.set("accountID", favorite.accountID)
        record.set("isFavorite", favorite.isFavorite)
        record.set("changedAt", favorite.changedAt)
        return record
    }

    static func record(_ override: PlaceOverride) -> SyncRecord {
        var record = SyncRecord(type: .placeOverride, id: override.id)
        record.setReference("placeID", override.place?.id ?? override.placeID)
        record.setReference("mediaID", override.mediaItem?.id ?? override.mediaID)
        record.set("accountID", override.accountID)
        record.set("nameOverride", override.nameOverride)
        record.set("mapLinkOverride", override.mapLinkOverride)
        record.set("latitude", override.latitude)
        record.set("longitude", override.longitude)
        record.set("updatedAt", override.updatedAt)
        record.set("updatedBy", override.updatedBy)
        return record
    }

    static func record(_ group: UserGroup) -> SyncRecord {
        var record = SyncRecord(type: .userGroup, id: group.id)
        record.set("name", group.name)
        record.set("kindRaw", group.kindRaw)
        record.set("rulesData", group.rulesData)
        record.set("ownerAccountID", group.ownerAccountID)
        record.set("createdAt", group.createdAt)
        record.set("updatedAt", group.updatedAt)
        return record
    }

    static func record(_ item: UserGroupItem) -> SyncRecord {
        var record = SyncRecord(type: .userGroupItem, id: item.id)
        record.setReference("groupID", item.groupID)
        record.setReference("mediaID", item.mediaID)
        record.set("addedBy", item.addedBy)
        record.set("excluded", item.excluded)
        record.set("addedAt", item.addedAt)
        return record
    }

    static func record(_ note: PhotoNote) -> SyncRecord {
        var record = SyncRecord(type: .photoNote, id: note.id)
        record.setReference("mediaID", note.mediaID)
        record.set("authorAccountID", note.authorAccountID)
        record.set("text", note.text)
        record.set("createdAt", note.createdAt)
        record.set("updatedAt", note.updatedAt)
        return record
    }

    static func record(_ note: PlaceNote) -> SyncRecord {
        var record = SyncRecord(type: .placeNote, id: note.id)
        record.set("placeKey", note.placeKey)
        record.set("placeName", note.placeName)
        record.set("text", note.text)
        record.set("authorAccountID", note.authorAccountID)
        record.setReference("sourceNoteID", note.sourceNoteID)
        record.set("updatedAt", note.updatedAt)
        return record
    }

    static func record(_ memory: CollectionMemory) -> SyncRecord {
        var record = SyncRecord(type: .collectionMemory, id: memory.id)
        record.set("scopeRaw", memory.scopeRaw)
        record.set("scopeKey", memory.scopeKey)
        record.set("text", memory.text)
        record.set("authorAccountID", memory.authorAccountID)
        record.set("createdAt", memory.createdAt)
        record.setReference("sourceNoteID", memory.sourceNoteID)
        record.set("updatedAt", memory.updatedAt)
        return record
    }

    static func record(
        _ person: Person,
        relation: String? = nil,
        keyFaceID: String? = nil,
        avatar: SyncAssetRef? = nil
    ) -> SyncRecord {
        var record = SyncRecord(type: .person, id: person.id)
        record.set("name", person.name)
        record.set("hidden", person.hidden)
        if let relation, !relation.isEmpty { record.set("relation", relation) }
        if let keyFaceID, !keyFaceID.isEmpty { record.set("keyFaceID", keyFaceID) }
        if let avatar { record["avatar"] = .asset(avatar) }
        record.set("ownerAccountID", person.ownerAccountID)
        record.set("createdAt", person.createdAt)
        record.set("updatedAt", person.updatedAt)
        return record
    }

    static func record(
        peopleGroup group: PeopleGroup,
        memberPersonIDs: Set<String>,
        sortOrder: Int,
        ownerAccountID: String = SyncAccountMap.localAlias,
        updatedAt: Date
    ) -> SyncRecord {
        var record = SyncRecord(type: .peopleGroup, id: group.id)
        record.set("name", group.name)
        record.set("memberPersonIDs", OwnZonePeopleCodec.encodeMemberIDs(memberPersonIDs))
        record.set("sortOrder", sortOrder)
        record.set("ownerAccountID", ownerAccountID)
        record.set("updatedAt", updatedAt)
        return record
    }

    static func record(
        knownPlaceBook book: KnownPlaceBook,
        ownerAccountID: String = SyncAccountMap.localAlias,
        updatedAt: Date
    ) -> SyncRecord {
        var record = SyncRecord(type: .knownPlaceBook, id: OwnZonePeopleCodec.knownPlaceBookRecordID)
        record.set("payloadData", OwnZonePeopleCodec.encodeKnownPlaceBook(book))
        record.set("ownerAccountID", ownerAccountID)
        record.set("updatedAt", updatedAt)
        return record
    }

    /// Encodes face metadata for the own zone. `embedding` and `cropData`
    /// never leave the Mac.
    static func record(_ face: FaceObservation) -> SyncRecord {
        var record = SyncRecord(type: .faceObservation, id: face.id)
        record.setReference("mediaID", face.mediaID)
        record.setReference("personID", face.personID)
        record.set("clusterID", face.clusterID)
        record.set("rectX", face.rectX)
        record.set("rectY", face.rectY)
        record.set("rectWidth", face.rectWidth)
        record.set("rectHeight", face.rectHeight)
        record.set("quality", face.quality)
        record.set("confirmed", face.confirmed)
        record.set("rejectedPersonIDs", OwnZonePeopleCodec.encodeMemberIDs(face.rejectedPersonIDSet))
        record.set("assignmentSource", face.assignmentSource)
        record.set("ownerAccountID", SyncAccountMap.localAlias)
        record.set("createdAt", face.createdAt)
        record.set("updatedAt", face.updatedAt)
        return record
    }

    // MARK: LocalDecision helpers (own-zone private people & known places)

    /// Per-group sync metadata (`groupID -> [sortOrder, updatedAtMs]`, plus
    /// `"__appliedAt" -> [appliedAtMs]`) so out-of-order arrivals preserve each
    /// group's order and timestamp without changing the `PeopleGroup` schema.
    static let peopleGroupMetaKey = "moments.sync.peopleGroupMeta"
    static let peopleGroupAppliedMarker = "__appliedAt"

    struct DecisionSnapshot {
        var relations: [String: String] = [:]
        var keyFaces: [String: String] = [:]
        var peopleGroups: [SyncRecord] = []
        var knownPlaceBook: SyncRecord?
    }

    static func decisionSnapshot(in context: ModelContext) throws -> DecisionSnapshot {
        let rows: [LocalDecision] = try context.fetch(FetchDescriptor<LocalDecision>())
        var byKey: [String: LocalDecision] = [:]
        byKey.reserveCapacity(rows.count)
        for row in rows { byKey[row.key] = row }
        return decisionSnapshot(from: byKey)
    }

    static func decisionSnapshot(from byKey: [String: LocalDecision]) -> DecisionSnapshot {
        var snapshot = DecisionSnapshot()
        if let row = byKey[PeopleDecisionKeys.relations],
           let dict = LibraryDecisions.decode(row.value) as? [String: String] {
            snapshot.relations = dict
        }
        if let row = byKey[PeopleDecisionKeys.keyFaces],
           let dict = LibraryDecisions.decode(row.value) as? [String: String] {
            snapshot.keyFaces = dict
        }
        snapshot.peopleGroups = peopleGroupRecords(from: byKey)
        snapshot.knownPlaceBook = knownPlaceBookRecord(from: byKey)
        return snapshot
    }

    static func relations(in context: ModelContext) throws -> PersonRelations {
        let key = PeopleDecisionKeys.relations
        guard let row = try find(LocalDecision.self, #Predicate { $0.key == key }, in: context),
              let dict = LibraryDecisions.decode(row.value) as? [String: String] else {
            return PersonRelations()
        }
        return PersonRelations(stored: dict)
    }

    static func keyFaces(in context: ModelContext) throws -> [String: String] {
        let key = PeopleDecisionKeys.keyFaces
        guard let row = try find(LocalDecision.self, #Predicate { $0.key == key }, in: context),
              let dict = LibraryDecisions.decode(row.value) as? [String: String] else {
            return [:]
        }
        return dict
    }

    static func peopleGroupRecords(from byKey: [String: LocalDecision]) -> [SyncRecord] {
        guard let groupsRow = byKey[PeopleDecisionKeys.groups],
              let groupsData = LibraryDecisions.decode(groupsRow.value) as? Data,
              let groups = try? JSONDecoder().decode([PeopleGroup].self, from: groupsData),
              !groups.isEmpty else {
            return []
        }
        let membersRow = byKey[PeopleDecisionKeys.groupMembers]
        var members: [String: Set<String>] = [:]
        if let membersRow,
           let membersData = LibraryDecisions.decode(membersRow.value) as? Data,
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: membersData) {
            members = decoded.mapValues { Set($0) }
        }
        let decisionStamp: Date = {
            if let membersRow, groupsRow.updatedAt < membersRow.updatedAt {
                return membersRow.updatedAt
            }
            return groupsRow.updatedAt
        }()
        let meta: [String: [Double]] = {
            guard let row = byKey[peopleGroupMetaKey],
                  let dict = LibraryDecisions.decode(row.value) as? [String: [Double]] else { return [:] }
            return dict
        }()
        let appliedAt: Date? = meta[peopleGroupAppliedMarker]?.first.map { Date(timeIntervalSince1970: $0 / 1000) }
        let useSyncedMeta: Bool = appliedAt.map { !(SyncRecord.normalizedDate($0) < SyncRecord.normalizedDate(decisionStamp)) } ?? false

        return groups.enumerated().map { index, group in
            let sortOrder: Int
            let updatedAt: Date
            if useSyncedMeta, let entry = meta[group.id], entry.count >= 2 {
                sortOrder = Int(entry[0].rounded())
                updatedAt = Date(timeIntervalSince1970: entry[1] / 1000)
            } else {
                sortOrder = index
                updatedAt = decisionStamp
            }
            return record(
                peopleGroup: group,
                memberPersonIDs: members[group.id] ?? [],
                sortOrder: sortOrder,
                updatedAt: updatedAt
            )
        }
    }

    static func knownPlaceBookRecord(from byKey: [String: LocalDecision]) -> SyncRecord? {
        guard let row = byKey[KnownPlaceStore.key],
              let stored = LibraryDecisions.decode(row.value) as? String else {
            return nil
        }
        let book = KnownPlaceBook.decode(stored)
        return record(knownPlaceBook: book, updatedAt: row.updatedAt)
    }

    /// Every syncable record in the store, for ``SyncCoordinator/reconcile(localRecords:)``
    /// and ``SharingScopeResolver``. Previews and person avatar files are
    /// attached separately by ``SwiftDataSyncStore``.
    static func allRecords(in context: ModelContext) throws -> [SyncRecord] {
        var records: [SyncRecord] = []
        records += try context.fetch(FetchDescriptor<Place>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<Tag>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<UserGroup>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<Trip>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<MediaItem>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<Memory>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<MemoryRevision>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<Comment>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<MediaTag>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<Favorite>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<PlaceOverride>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<UserGroupItem>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<PhotoNote>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<PlaceNote>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<CollectionMemory>()).map { record($0) }
        let decisions = try decisionSnapshot(in: context)
        records += try context.fetch(FetchDescriptor<Person>()).map { person in
            record(person, relation: decisions.relations[person.id], keyFaceID: decisions.keyFaces[person.id])
        }
        records += decisions.peopleGroups
        if let book = decisions.knownPlaceBook { records.append(book) }
        records += try context.fetch(FetchDescriptor<FaceObservation>()).map { record($0) }
        return records
    }

    // MARK: Lookup

    static func record(for key: SyncRecordKey, in context: ModelContext) throws -> SyncRecord? {
        let id = key.id
        switch key.type {
        case .place: return try find(Place.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .tag: return try find(Tag.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .trip: return try find(Trip.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .mediaItem: return try find(MediaItem.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .memory: return try find(Memory.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .memoryRevision: return try find(MemoryRevision.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .comment: return try find(Comment.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .mediaTag: return try find(MediaTag.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .favorite: return try find(Favorite.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .placeOverride: return try find(PlaceOverride.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .userGroup: return try find(UserGroup.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .userGroupItem: return try find(UserGroupItem.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .photoNote: return try find(PhotoNote.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .placeNote: return try find(PlaceNote.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .collectionMemory: return try find(CollectionMemory.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .person:
            guard let person = try find(Person.self, #Predicate { $0.id == id }, in: context) else { return nil }
            let decisions = try decisionSnapshot(in: context)
            return record(person, relation: decisions.relations[person.id], keyFaceID: decisions.keyFaces[person.id])
        case .peopleGroup:
            return try decisionSnapshot(in: context).peopleGroups.first { $0.id == id }
        case .knownPlaceBook:
            guard id == OwnZonePeopleCodec.knownPlaceBookRecordID else { return nil }
            return try decisionSnapshot(in: context).knownPlaceBook
        case .faceObservation:
            return try find(FaceObservation.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .previewAsset: return nil
        }
    }

    static func find<Model: PersistentModel>(_ type: Model.Type, _ predicate: Predicate<Model>, in context: ModelContext) throws -> Model? {
        var descriptor = FetchDescriptor<Model>(predicate: predicate)
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }
}
