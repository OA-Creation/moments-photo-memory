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

    /// Canonical `DailyMoment.circleID` marker for couple daily moments synced
    /// through `moments-shared` (as opposed to a friend circle's `DailyCircle.id`).
    static let coupleCircleID = SyncStateStore.defaultZoneName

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
        if let dailySourceJSON = item.dailySourceJSON, !dailySourceJSON.isEmpty {
            record.set("dailySourceJSON", dailySourceJSON)
        }
        record.set("updatedAt", item.updatedAt)
        record.set("updatedBy", item.updatedBy)
        return record
    }

    static func record(_ trip: Trip) -> SyncRecord {
        var coverChoices: [String: String]?
        var coverFocuses: [String: [String: CoverFocus]]?
        if let context = trip.modelContext {
            coverChoices = (try? CrossDeviceCoverSync.coverChoices(in: context)) ?? [:]
            coverFocuses = (try? CrossDeviceCoverSync.coverFocuses(in: context)) ?? [:]
        }
        return record(trip, coverChoices: coverChoices, coverFocuses: coverFocuses)
    }

    static func record(
        _ trip: Trip,
        coverChoices: [String: String]?,
        coverFocuses: [String: [String: CoverFocus]]?
    ) -> SyncRecord {
        // Real chapter title fields only (see `ChapterDisplayTitleResolver.realTitleForSharing`);
        // partner private chapter names live exclusively in `moments-own` LocalDecision.
        var record = SyncRecord(type: .trip, id: trip.id)
        record.set("name", trip.name)
        record.set("startDate", trip.startDate)
        record.set("endDate", trip.endDate)
        record.set("overrideName", trip.overrideName)
        record.set("mergeOverrideID", trip.mergeOverrideID)
        let encodedSplit = CrossDeviceCoverSync.encodeSplitField(
            baseSplitOverrideDayKeys: trip.splitOverrideDayKeys,
            coverID: coverChoices?[trip.id],
            focusByPhoto: coverFocuses?[trip.id]
        )
        record.set("splitOverrideDayKeys", encodedSplit)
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
        if memory.isSealedUntilBothWritten {
            record.set("sealedUntilBothWritten", true)
        }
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

    /// Encodes circle metadata for `.circle` (`moments-circle-<id>`). Local
    /// zone routing and read/send timestamps stay on this device.
    static func record(_ circle: DailyCircle) -> SyncRecord {
        var record = SyncRecord(type: .circleMeta, id: circle.id)
        record.set("name", circle.name)
        record.set("kindRaw", circle.kindRaw)
        record.set("iconGlyph", circle.iconGlyph)
        record.set("ownerAccountID", circle.ownerAccountID)
        record.set("memberNamesJSON", circle.memberNamesJSON)
        record.set("createdAt", circle.createdAt)
        record.set("updatedAt", circle.updatedAt)
        return record
    }

    /// Encodes a daily moment for `.shared` or `.circle`. Local-only fields
    /// (`circleID`, `photosLocalIdentifier`, `promotedMediaID`, `promotedTripID`)
    /// never leave this device; preview/motion assets attach separately.
    static func record(_ moment: DailyMoment) -> SyncRecord {
        var record = SyncRecord(type: .dailyMoment, id: moment.id)
        record.set("authorAccountID", moment.authorAccountID)
        record.set("authorDisplayName", moment.authorDisplayName)
        record.set("captureDate", moment.captureDate)
        record.set("createdAt", moment.createdAt)
        record.set("updatedAt", moment.updatedAt)
        record.set("mediaKindRaw", moment.mediaKindRaw)
        record.set("originalContentHash", moment.originalContentHash)
        record.set("placeName", moment.placeName)
        record.set("remarkText", moment.remarkText)
        record.set("aiPlaceName", moment.aiPlaceName)
        record.set("aiPlaceNote", moment.aiPlaceNote)
        record.set("deletedAt", moment.deletedAt)
        return record
    }

    static func record(_ reply: DailyReply) -> SyncRecord {
        var record = SyncRecord(type: .dailyReply, id: reply.id)
        record.setReference("dailyMomentID", reply.dailyMomentID)
        record.setReference("parentReplyID", reply.parentReplyID)
        record.set("authorAccountID", reply.authorAccountID)
        record.set("authorDisplayName", reply.authorDisplayName)
        record.set("text", reply.text)
        record.set("createdAt", reply.createdAt)
        record.set("updatedAt", reply.updatedAt)
        return record
    }

    static func record(_ reaction: DailyReaction) -> SyncRecord {
        var record = SyncRecord(type: .dailyReaction, id: reaction.id)
        record.setReference("dailyMomentID", reaction.dailyMomentID)
        record.set("accountID", reaction.accountID)
        record.set("isLiked", reaction.isLiked)
        record.set("changedAt", reaction.changedAt)
        return record
    }

    static func record(_ stamp: MemoryStamp) -> SyncRecord {
        var record = SyncRecord(type: .memoryStamp, id: stamp.id)
        record.setReference("memoryID", stamp.memoryID)
        record.set("accountID", stamp.accountID)
        record.set("stampKindRaw", stamp.stampKindRaw)
        record.set("changedAt", stamp.changedAt)
        return record
    }

    static func record(_ capsule: TimeCapsule) -> SyncRecord {
        var record = SyncRecord(type: .timeCapsule, id: capsule.id)
        record.set("groupID", capsule.groupID)
        record.setReference("mediaID", capsule.mediaID)
        record.setReference("tripID", capsule.tripID)
        record.set("authorAccountID", capsule.authorAccountID)
        record.set("title", capsule.title)
        record.set("text", capsule.text)
        record.set("unlockDayKey", capsule.unlockDayKey)
        record.set("sealedAt", capsule.sealedAt)
        record.set("createdAt", capsule.createdAt)
        record.set("updatedAt", capsule.updatedAt)
        return record
    }

    static func record(_ milestone: MilestoneDate) -> SyncRecord {
        var record = SyncRecord(type: .milestoneDate, id: milestone.id)
        record.set("title", milestone.title)
        record.set("kindRaw", milestone.kindRaw)
        record.set("dayKey", milestone.dayKey)
        record.set("repeatsYearly", milestone.repeatsYearly)
        record.set("note", milestone.note)
        record.setReference("linkedTripID", milestone.linkedTripID)
        record.set("createdByAccountID", milestone.createdByAccountID)
        record.set("createdAt", milestone.createdAt)
        record.set("updatedAt", milestone.updatedAt)
        record.set("updatedBy", milestone.updatedBy)
        return record
    }

    static func record(_ place: WishlistPlace) -> SyncRecord {
        var record = SyncRecord(type: .wishlistPlace, id: place.id)
        record.set("displayName", place.displayName)
        record.set("cityName", place.cityName)
        record.set("countryCode", place.countryCode)
        record.set("latitude", place.latitude)
        record.set("longitude", place.longitude)
        record.set("proposedByAccountID", place.proposedByAccountID)
        record.set("reason", place.reason)
        record.set("visitedAt", place.visitedAt)
        record.setReference("visitedTripID", place.visitedTripID)
        record.set("createdAt", place.createdAt)
        record.set("updatedAt", place.updatedAt)
        record.set("updatedBy", place.updatedBy)
        return record
    }

    /// Local-only `transcriptStatusRaw` never leaves the device; `audio` carries
    /// the immutable asset checksum and byte count so local cache eviction does
    /// not fabricate a sync diff on reconcile.
    static func record(_ voice: VoiceMemory) -> SyncRecord {
        var record = SyncRecord(type: .voiceMemory, id: voice.id)
        record.setReference("mediaID", voice.mediaID)
        record.set("authorAccountID", voice.authorAccountID)
        record.set("durationSeconds", voice.durationSeconds)
        record.set("codecRaw", voice.codecRaw)
        record.set("byteCount", voice.byteCount)
        record.set("audioSHA256", voice.audioSHA256)
        record.set("waveformBins", WaveformBins.normalizedData(voice.waveformBins))
        if VoiceMemoryRules.isValidByteCount(voice.byteCount),
           VoiceMemoryRules.isValidSHA256Hex(voice.audioSHA256) {
            record["audio"] = .asset(SyncAssetRef(
                sha256: voice.audioSHA256,
                byteCount: voice.byteCount,
                pixelWidth: 0,
                pixelHeight: 0
            ))
        }
        record.set("transcript", voice.transcript)
        record.set("transcriptLocale", voice.transcriptLocale)
        record.set("createdAt", voice.createdAt)
        record.set("updatedAt", voice.updatedAt)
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
        var coverChoices: [String: String] = [:]
        var coverFocuses: [String: [String: CoverFocus]] = [:]
    }

    struct MediaCloudIdentifierEntry {
        let mediaID: String
        let cloudIdentifier: String
        let updatedAt: Date
    }

    static func decisionSnapshot(
        in context: ModelContext,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        coupleRitualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) throws -> DecisionSnapshot {
        let rows: [LocalDecision] = try context.fetch(FetchDescriptor<LocalDecision>())
        var byKey: [String: LocalDecision] = [:]
        byKey.reserveCapacity(rows.count)
        for row in rows { byKey[row.key] = row }

        var mediaDescriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.photosCloudIdentifier != nil })
        mediaDescriptor.propertiesToFetch = [\.id, \.photosCloudIdentifier, \.ownerAccountID, \.sourceRaw, \.updatedAt]
        let mediaWithCloudIDs: [MediaItem] = (try? context.fetch(mediaDescriptor)) ?? []
        var cloudEntries: [MediaCloudIdentifierEntry] = []
        cloudEntries.reserveCapacity(mediaWithCloudIDs.count)
        for item in mediaWithCloudIDs where isOwnPhoto(item) {
            if let cloudID = item.photosCloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cloudID.isEmpty {
                cloudEntries.append(MediaCloudIdentifierEntry(
                    mediaID: item.id,
                    cloudIdentifier: cloudID,
                    updatedAt: item.updatedAt
                ))
            }
        }
        return decisionSnapshot(
            from: byKey,
            mediaCloudEntries: cloudEntries,
            dailyCirclesEnabled: dailyCirclesEnabled,
            coupleRitualsEnabled: coupleRitualsEnabled
        )
    }

    static func decisionSnapshot(
        from byKey: [String: LocalDecision],
        mediaCloudEntries: [MediaCloudIdentifierEntry] = [],
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        coupleRitualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> DecisionSnapshot {
        var snapshot = DecisionSnapshot()
        if let row = byKey[PeopleDecisionKeys.relations],
           let dict = LibraryDecisions.decode(row.value) as? [String: String] {
            snapshot.relations = dict
        }
        if let row = byKey[PeopleDecisionKeys.keyFaces],
           let dict = LibraryDecisions.decode(row.value) as? [String: String] {
            snapshot.keyFaces = dict
        }
        if let row = byKey[TripCoverChoice.defaultsKey],
           let stored = LibraryDecisions.decode(row.value) as? String {
            snapshot.coverChoices = TripCoverChoice.decode(stored)
        }
        if let row = byKey[TripCoverFocusChoice.defaultsKey],
           let stored = LibraryDecisions.decode(row.value) as? String {
            snapshot.coverFocuses = TripCoverFocusChoice.decode(stored)
        }
        snapshot.peopleGroups = peopleGroupRecords(from: byKey)
            + syncedDecisionRecords(
                from: byKey,
                mediaCloudEntries: mediaCloudEntries,
                dailyCirclesEnabled: dailyCirclesEnabled,
                coupleRitualsEnabled: coupleRitualsEnabled
            )
        snapshot.knownPlaceBook = knownPlaceBookRecord(from: byKey)
        return snapshot
    }

    /// Encodes own-zone synced `LocalDecision` payloads (covers, focus,
    /// pre-import drafts, read activity IDs, on-demand film manifests,
    /// sharded `MediaItem.photosCloudIdentifier` maps, person recipient bindings
    /// behind `DailyCirclesFlag`, and opened time-capsule IDs behind
    /// `CoupleRitualsFlag`) over the already-deployed encrypted `OwnPeopleGroup`
    /// record type (zero CloudKit schema drift, strictly `.own` only).
    static func syncedDecisionRecords(
        from byKey: [String: LocalDecision],
        mediaCloudEntries: [MediaCloudIdentifierEntry] = [],
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        coupleRitualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> [SyncRecord] {
        var records: [SyncRecord] = []
        var shardMaps: [String: [String: String]] = [:]
        var shardStamps: [String: Date] = [:]

        for key in byKey.keys.sorted() where CrossDeviceSyncKeys.isSyncedDecisionKey(
            key,
            dailyCirclesEnabled: dailyCirclesEnabled,
            coupleRitualsEnabled: coupleRitualsEnabled
        ) {
            guard let row = byKey[key] else { continue }
            if key.hasPrefix(CrossDeviceSyncKeys.photosCloudIDShardPrefix) {
                if let raw = LibraryDecisions.decode(row.value) as? String {
                    let map = CrossDeviceSyncKeys.decodeStringMap(raw)
                    if !map.isEmpty {
                        shardMaps[key] = map
                        shardStamps[key] = row.updatedAt
                    }
                }
                continue
            }
            guard let payload = encodedDecisionPayload(forKey: key, rawValue: LibraryDecisions.decode(row.value)) else {
                continue
            }
            records.append(syncedDecisionRecord(key: key, payload: payload, updatedAt: row.updatedAt))
        }

        for entry in mediaCloudEntries {
            let shardKey = CrossDeviceSyncKeys.photosCloudIDShardKey(forMediaID: entry.mediaID)
            shardMaps[shardKey, default: [:]][entry.mediaID] = entry.cloudIdentifier
            if let existing = shardStamps[shardKey] {
                if existing < entry.updatedAt { shardStamps[shardKey] = entry.updatedAt }
            } else {
                shardStamps[shardKey] = entry.updatedAt
            }
        }

        for shardKey in shardMaps.keys.sorted() {
            guard let map = shardMaps[shardKey], !map.isEmpty,
                  let encoded = CrossDeviceSyncKeys.encodeStringMap(map) else { continue }
            records.append(syncedDecisionRecord(
                key: shardKey,
                payload: encoded,
                updatedAt: shardStamps[shardKey] ?? Date(timeIntervalSince1970: 0)
            ))
        }
        return records
    }

    static func syncedDecisionRecord(
        key: String,
        payload: String,
        ownerAccountID: String = SyncAccountMap.localAlias,
        updatedAt: Date
    ) -> SyncRecord {
        var record = SyncRecord(type: .peopleGroup, id: CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: key))
        record.set("name", key)
        record.set("memberPersonIDs", payload)
        record.set("sortOrder", -1)
        record.set("ownerAccountID", ownerAccountID)
        record.set("updatedAt", updatedAt)
        return record
    }

    private static func encodedDecisionPayload(forKey key: String, rawValue: Any?) -> String? {
        guard let rawValue else { return nil }
        if key == CrossDeviceSyncKeys.personRecipientBindingsKey {
            let decoded: PersonRecipientBindings?
            if let data = rawValue as? Data {
                decoded = PersonRecipientBindings.decodeStrictJSON(data)
            } else if let text = rawValue as? String {
                decoded = PersonRecipientBindings.decodeStrictJSON(text)
            } else {
                decoded = nil
            }
            return decoded?.encodeJSONString()
        }
        if key == CrossDeviceSyncKeys.recentReadActivityIDs {
            let ids = SyncedReadStateStore.decode(rawValue)
            return ids.isEmpty ? nil : SyncedReadStateStore.encode(ids)
        }
        if key == CrossDeviceSyncKeys.capsuleOpenedIDsKey {
            let ids = CrossDeviceSyncKeys.decodeStringSet(rawValue)
            return ids.isEmpty ? nil : CrossDeviceSyncKeys.encodeStringSet(Array(ids))
        }
        if key == CrossDeviceSyncKeys.ownerSharingScopeKey {
            return CrossDeviceSyncKeys.decodeOwnerSharingScope(rawValue)
                .flatMap(CrossDeviceSyncKeys.encodeOwnerSharingScope)
        }
        if key == CrossDeviceSyncKeys.privateChapterNamesKey {
            guard let ledger = CrossDeviceSyncKeys.decodePrivateChapterNames(rawValue),
                  !ledger.entries.isEmpty else { return nil }
            return CrossDeviceSyncKeys.encodePrivateChapterNames(ledger)
        }
        if let boolValue = rawValue as? Bool {
            return boolValue ? "true" : "false"
        }
        if let string = rawValue as? String {
            return string.isEmpty ? nil : string
        }
        if let data = rawValue as? Data, let text = String(data: data, encoding: .utf8), !text.isEmpty {
            return text
        }
        return nil
    }

    /// Writes or updates `mediaID -> cloudIdentifier` in its sharded
    /// `LocalDecision` bucket so incremental `SyncLibrarySnapshot` reads pick
    /// up `photosCloudIdentifier` changes without a whole-library re-read.
    static func upsertPhotosCloudIdentifier(
        mediaID: String,
        cloudIdentifier: String?,
        updatedAt: Date = .now,
        in context: ModelContext
    ) throws {
        let shardKey = CrossDeviceSyncKeys.photosCloudIDShardKey(forMediaID: mediaID)
        let existing = try find(LocalDecision.self, #Predicate { $0.key == shardKey }, in: context)
        var map: [String: String] = existing
            .flatMap { LibraryDecisions.decode($0.value) as? String }
            .map(CrossDeviceSyncKeys.decodeStringMap) ?? [:]
        let cleaned = cloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleaned, !cleaned.isEmpty {
            guard map[mediaID] != cleaned else { return }
            map[mediaID] = cleaned
        } else {
            guard map.removeValue(forKey: mediaID) != nil else { return }
        }
        if map.isEmpty {
            if let existing { context.delete(existing) }
            return
        }
        guard let encoded = CrossDeviceSyncKeys.encodeStringMap(map),
              let data = LibraryDecisions.encode(encoded) else { return }
        if let existing {
            existing.value = data
            existing.updatedAt = updatedAt
        } else {
            context.insert(LocalDecision(key: shardKey, value: data, updatedAt: updatedAt))
        }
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
    static func allRecords(
        in context: ModelContext,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        coupleRitualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) throws -> [SyncRecord] {
        let decisions = try decisionSnapshot(
            in: context,
            dailyCirclesEnabled: dailyCirclesEnabled,
            coupleRitualsEnabled: coupleRitualsEnabled
        )
        var records: [SyncRecord] = []
        records += try context.fetch(FetchDescriptor<Place>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<Tag>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<UserGroup>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<Trip>()).map {
            record($0, coverChoices: decisions.coverChoices, coverFocuses: decisions.coverFocuses)
        }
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
        records += try context.fetch(FetchDescriptor<Person>()).map { person in
            record(person, relation: decisions.relations[person.id], keyFaceID: decisions.keyFaces[person.id])
        }
        records += decisions.peopleGroups
        if let book = decisions.knownPlaceBook { records.append(book) }
        records += try context.fetch(FetchDescriptor<FaceObservation>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<DailyCircle>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<DailyMoment>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<DailyReply>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<DailyReaction>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<MemoryStamp>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<TimeCapsule>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<MilestoneDate>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<WishlistPlace>()).map { record($0) }
        records += try context.fetch(FetchDescriptor<VoiceMemory>()).map { record($0) }
        return records
    }

    // MARK: Lookup

    static func record(
        for key: SyncRecordKey,
        in context: ModelContext,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        coupleRitualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) throws -> SyncRecord? {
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
            let decisions = try decisionSnapshot(in: context, dailyCirclesEnabled: dailyCirclesEnabled, coupleRitualsEnabled: coupleRitualsEnabled)
            return record(person, relation: decisions.relations[person.id], keyFaceID: decisions.keyFaces[person.id])
        case .peopleGroup:
            return try decisionSnapshot(in: context, dailyCirclesEnabled: dailyCirclesEnabled, coupleRitualsEnabled: coupleRitualsEnabled).peopleGroups.first { $0.id == id }
        case .knownPlaceBook:
            guard id == OwnZonePeopleCodec.knownPlaceBookRecordID else { return nil }
            return try decisionSnapshot(in: context, dailyCirclesEnabled: dailyCirclesEnabled, coupleRitualsEnabled: coupleRitualsEnabled).knownPlaceBook
        case .faceObservation:
            return try find(FaceObservation.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .circleMeta:
            return try find(DailyCircle.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .dailyMoment:
            return try find(DailyMoment.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .dailyReply:
            return try find(DailyReply.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .dailyReaction:
            return try find(DailyReaction.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .memoryStamp:
            return try find(MemoryStamp.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .timeCapsule:
            return try find(TimeCapsule.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .milestoneDate:
            return try find(MilestoneDate.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .wishlistPlace:
            return try find(WishlistPlace.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .voiceMemory:
            return try find(VoiceMemory.self, #Predicate { $0.id == id }, in: context).map { record($0) }
        case .previewAsset:
            return nil
        }
    }

    static func find<Model: PersistentModel>(_ type: Model.Type, _ predicate: Predicate<Model>, in context: ModelContext) throws -> Model? {
        var descriptor = FetchDescriptor<Model>(predicate: predicate)
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }
}

// MARK: - Cross-Device Sync Backbone Keys & Codecs (A-02, A-11, C-03)

/// Standardized `LocalDecision` keys synced across a person's own devices
/// (Mac ↔ iPhone) via encrypted `.own` records, shared with iPhone pages.
enum CrossDeviceSyncKeys {
    static let recentDraftPrefix = "moments.recent.draft."
    static let recentReadActivityIDs = "moments.recent.readActivityIDs"
    static let filmAvailablePrefix = "moments.film.available."
    static let photosCloudIDShardPrefix = "moments.sync.photosCloudIDs."
    static let partnerAssetBindingShardPrefix = "moments.sync.partnerAssetBindings."
    static let partnerAutoSaveToPhotosKey = "moments.partner.autoSaveToPhotos"
    static let partnerMomentsAlbumCloudIDKey = "moments.partner.momentsAlbumCloudID"
    static let personRecipientBindingsKey = PeopleDecisionKeys.recipientBindings
    static let capsuleOpenedIDsKey = SyncMerger.capsuleOpenedIDsDecisionKey
    static let ownerSharingScopeKey = SyncMerger.ownerSharingScopeDecisionKey
    static let privateChapterNamesKey = SyncMerger.privateChapterNamesDecisionKey
    static let guestLedgerPrefix = GuestZone.decisionKey(for: "")
    static let syncedDecisionRecordPrefix = "moments.decision:"
    static let personRecipientBindingsRecordID = syncedDecisionRecordPrefix + personRecipientBindingsKey
    static let capsuleOpenedIDsRecordID = SyncMerger.capsuleOpenedIDsRecordID
    static let ownerSharingScopeRecordID = SyncMerger.ownerSharingScopeRecordID
    static let privateChapterNamesRecordID = SyncMerger.privateChapterNamesRecordID
    static let photosCloudIDShardCount = 32
    static let partnerAssetBindingShardCount = 32

    static func recentDraftKey(cloudIdentifier: String) -> String {
        recentDraftPrefix + cloudIdentifier
    }

    static func cloudIdentifier(fromRecentDraftKey key: String) -> String? {
        guard key.hasPrefix(recentDraftPrefix) else { return nil }
        let value = String(key.dropFirst(recentDraftPrefix.count))
        return value.isEmpty ? nil : value
    }

    static func filmAvailableKey(chapterID: String) -> String {
        filmAvailablePrefix + chapterID
    }

    static func chapterID(fromFilmAvailableKey key: String) -> String? {
        guard key.hasPrefix(filmAvailablePrefix) else { return nil }
        let value = String(key.dropFirst(filmAvailablePrefix.count))
        return value.isEmpty ? nil : value
    }

    static func photosCloudIDShardKey(forMediaID mediaID: String) -> String {
        let shard = Int(SyncDigest.value(mediaID) % UInt64(photosCloudIDShardCount))
        return String(format: "%@%02x", photosCloudIDShardPrefix, shard)
    }

    static func partnerAssetBindingShardKey(forMediaID mediaID: String) -> String {
        let shard = Int(SyncDigest.value(mediaID) % UInt64(partnerAssetBindingShardCount))
        return String(format: "%@%02x", partnerAssetBindingShardPrefix, shard)
    }

    static func syncedDecisionRecordID(forKey key: String) -> String {
        syncedDecisionRecordPrefix + key
    }

    static func decisionKey(fromSyncedRecordID id: String) -> String? {
        guard id.hasPrefix(syncedDecisionRecordPrefix) else { return nil }
        let key = String(id.dropFirst(syncedDecisionRecordPrefix.count))
        return key.isEmpty ? nil : key
    }

    static func isSyncedDecisionKey(
        _ key: String,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        coupleRitualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> Bool {
        if key == personRecipientBindingsKey {
            return dailyCirclesEnabled
        }
        if key == capsuleOpenedIDsKey {
            return coupleRitualsEnabled
        }
        return key == TripCoverChoice.defaultsKey
            || key == TripCoverFocusChoice.defaultsKey
            || key == recentReadActivityIDs
            || key == ownerSharingScopeKey
            || key == privateChapterNamesKey
            || key == partnerAutoSaveToPhotosKey
            || key == partnerMomentsAlbumCloudIDKey
            || key.hasPrefix(guestLedgerPrefix)
            || key.hasPrefix(recentDraftPrefix)
            || key.hasPrefix(filmAvailablePrefix)
            || key.hasPrefix(photosCloudIDShardPrefix)
            || key.hasPrefix(partnerAssetBindingShardPrefix)
    }

    static func encodeStringSet(_ ids: [String]) -> String? {
        let cleaned = Array(Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        guard !cleaned.isEmpty, let data = try? JSONEncoder().encode(cleaned) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func decodeStringSet(_ raw: Any?) -> Set<String> {
        if let list = raw as? [String] {
            return Set(list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        }
        let text: String?
        if let s = raw as? String {
            text = s
        } else if let data = raw as? Data {
            text = String(data: data, encoding: .utf8)
        } else {
            text = nil
        }
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return [] }
        if trimmed.hasPrefix("["), let data = trimmed.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            return Set(decoded.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        }
        return Set(trimmed.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    static func encodeOwnerSharingScope(_ ledger: OwnerSharingScopeLedger) -> String? {
        SyncMerger.encodeOwnerSharingScope(ledger)
    }

    static func decodeOwnerSharingScope(_ raw: Any?) -> OwnerSharingScopeLedger? {
        if let s = raw as? String { return SyncMerger.decodeOwnerSharingScope(s) }
        if let data = raw as? Data { return SyncMerger.decodeOwnerSharingScope(String(data: data, encoding: .utf8)) }
        return nil
    }

    static func loadOwnerSharingScope(in context: ModelContext) -> OwnerSharingScopeLedger? {
        let key = ownerSharingScopeKey
        guard let row = try? SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context) else { return nil }
        return decodeOwnerSharingScope(LibraryDecisions.decode(row.value))
    }

    @discardableResult
    static func saveOwnerSharingScope(_ ledger: OwnerSharingScopeLedger, in context: ModelContext, updatedAt: Date = .now) throws -> Bool {
        guard let encoded = encodeOwnerSharingScope(ledger), let data = LibraryDecisions.encode(encoded) else { return false }
        let key = ownerSharingScopeKey
        if let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context) {
            existing.value = data
            if existing.updatedAt < updatedAt { existing.updatedAt = updatedAt }
        } else {
            context.insert(LocalDecision(key: key, value: data, updatedAt: updatedAt))
        }
        return true
    }

    @discardableResult
    static func clearOwnerSharingScope(in context: ModelContext) throws -> Bool {
        let key = ownerSharingScopeKey
        guard let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context) else { return false }
        context.delete(existing)
        return true
    }

    /// Read afresh: only what is on disk counts, also when another context
    /// wrote it.
    static func loadGuestLedger(id: String, from container: ModelContainer) -> GuestLedger? {
        let key = GuestZone.decisionKey(for: id)
        let row = try? SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: ModelContext(container))
        return row.flatMap { decodeGuestLedger($0) }
    }

    /// Of every guest zone there ever was, nil for one that cannot be read.
    /// When none can, that is one unreadable ledger, never an empty list.
    static func allGuestLedgers(from container: ModelContainer) -> [(id: String, ledger: GuestLedger?)] {
        let prefix = guestLedgerPrefix
        let descriptor = FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key.starts(with: prefix) })
        guard let rows = try? ModelContext(container).fetch(descriptor) else { return [("", nil)] }
        return rows.map { (String($0.key.dropFirst(prefix.count)), decodeGuestLedger($0)) }
    }

    /// Also while a ledger cannot be read, and after the sharing ended.
    static func wasEverSharedWithAGuest(_ chapter: String, in container: ModelContainer) -> Bool {
        allGuestLedgers(from: container).contains { $0.ledger.map { $0.scope.entries[chapter] != nil } ?? true }
    }

    static func decodeGuestLedger(_ row: LocalDecision) -> GuestLedger? {
        SyncMerger.decodeGuestLedger(LibraryDecisions.decode(row.value) as? String)
    }

    /// Notes what this device knows of a guest zone, on top of what is known
    /// already. The caller saves, then tells the engine (``CloudSyncEngine/refreshGuestSlots()``).
    static func saveGuestLedger(_ ledger: GuestLedger, id: String, in context: ModelContext, updatedAt: Date = .now) throws {
        let key = GuestZone.decisionKey(for: id)
        let row = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context)
        let merged = row.flatMap { decodeGuestLedger($0) }.map { GuestLedger.merge($0, ledger) } ?? ledger
        guard let encoded = SyncMerger.encodeGuestLedger(merged), let data = LibraryDecisions.encode(encoded) else { return }
        if let row {
            row.value = data
            if row.updatedAt < updatedAt { row.updatedAt = updatedAt }
        } else {
            context.insert(LocalDecision(key: key, value: data, updatedAt: updatedAt))
        }
    }

    static func encodePrivateChapterNames(_ ledger: PrivateChapterNameLedger) -> String? { SyncMerger.encodePrivateChapterNames(ledger) }
    static func decodePrivateChapterNames(_ raw: Any?) -> PrivateChapterNameLedger? {
        (raw as? String).flatMap(SyncMerger.decodePrivateChapterNames)
            ?? (raw as? Data).flatMap { SyncMerger.decodePrivateChapterNames(String(data: $0, encoding: .utf8)) }
    }
    static func loadPrivateChapterNames(in context: ModelContext) -> PrivateChapterNameLedger {
        let key = privateChapterNamesKey
        guard let row = try? SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context) else { return PrivateChapterNameLedger() }
        return decodePrivateChapterNames(LibraryDecisions.decode(row.value)) ?? PrivateChapterNameLedger()
    }
    static func loadPrivateChapterNames(from store: any DecisionStore = LibraryDecisions.shared) -> PrivateChapterNameLedger {
        decodePrivateChapterNames(store.object(forKey: privateChapterNamesKey)) ?? PrivateChapterNameLedger()
    }
    private static func savePrivateChapterNames(_ ledger: PrivateChapterNameLedger, stamp: Date, in context: ModelContext) throws -> String? {
        guard let encoded = encodePrivateChapterNames(ledger), let data = LibraryDecisions.encode(encoded) else { return nil }
        let key = privateChapterNamesKey
        if let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context) {
            existing.value = data
            if existing.updatedAt < stamp { existing.updatedAt = stamp }
        } else { context.insert(LocalDecision(key: key, value: data, updatedAt: stamp)) }
        return encoded
    }
    @discardableResult
    static func setPrivateChapterName(
        _ rawAlias: String?, for tripID: String, realName: String? = nil,
        viewerIsOwner: Bool, in context: ModelContext, updatedAt: Date = .now
    ) throws -> String? {
        guard !viewerIsOwner else { return nil }
        var ledger = loadPrivateChapterNames(in: context)
        guard ledger.setAlias(rawAlias, for: tripID, realName: realName, viewerIsOwner: false, at: updatedAt) else { return nil }
        let stamp = ledger.entries[tripID]?.updatedAt ?? SyncRecord.normalizedDate(updatedAt)
        return try savePrivateChapterNames(ledger, stamp: stamp, in: context)
    }
    @discardableResult
    static func restorePrivateChapterName(for tripID: String, viewerIsOwner: Bool = false, in context: ModelContext, updatedAt: Date = .now) throws -> String? {
        try setPrivateChapterName(nil, for: tripID, viewerIsOwner: viewerIsOwner, in: context, updatedAt: updatedAt)
    }
    @discardableResult
    static func clearPrivateChapterNames(for tripIDs: Set<String>, in context: ModelContext, updatedAt: Date = .now) throws -> String? {
        guard !tripIDs.isEmpty else { return nil }
        var ledger = loadPrivateChapterNames(in: context)
        var changed = false
        var stamp = SyncRecord.normalizedDate(updatedAt)
        for tripID in tripIDs where ledger.restore(tripID: tripID, viewerIsOwner: false, at: updatedAt) {
            changed = true
            if let entryStamp = ledger.entries[tripID]?.updatedAt, stamp < entryStamp { stamp = entryStamp }
        }
        guard changed else { return nil }
        return try savePrivateChapterNames(ledger, stamp: stamp, in: context)
    }
    @discardableResult
    static func clearAllPrivateChapterNames(in context: ModelContext, updatedAt: Date = .now) throws -> String? {
        var ledger = loadPrivateChapterNames(in: context)
        guard ledger.restoreAll(at: updatedAt) else { return nil }
        let stamp = ledger.entries.values.map(\.updatedAt).max() ?? SyncRecord.normalizedDate(updatedAt)
        return try savePrivateChapterNames(ledger, stamp: stamp, in: context)
    }

    static func encodeStringMap(_ map: [String: String]) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(map) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func decodeStringMap(_ raw: String?) -> [String: String] {
        guard let data = raw?.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }
}

extension ChapterDisplayTitleResolver {
    static func target(for trip: Trip) -> ChapterTitleTarget { ChapterTitleTarget(tripID: trip.id, realTitle: trip.effectiveName) }
    static func displayTitle(for trip: Trip, viewer: ChapterTitleViewer) -> String { displayTitle(for: target(for: trip), viewer: viewer) }
    static func realTitleForSharing(_ trip: Trip) -> String { realTitleForSharing(target(for: trip)) }
    static func localizedOwnerGreyLine(real: String, ownerDisplayName: String?) -> String? {
        guard let line = ownerGreyLine(real: real, ownerDisplayName: ownerDisplayName) else { return nil }
        if line.arguments.count == 2 {
            return String(localized: "Named by \(line.arguments[0]): \(line.arguments[1])", table: "MainWindow")
        }
        return String(localized: "Shared chapter name: \(line.arguments[0])", table: "MainWindow")
    }
}

/// Cross-device manual cover photo ID and normalized `(x, y)` focus framing
/// sync (A-02). Preserves 100% compatibility with `LocalDecision` keys
/// `moments.trip.coverItemIDs` (`TripCoverChoice`) and `moments.trip.coverFocus`
/// (`TripCoverFocusChoice`) while also carrying shared trips' cover & focus
/// through `.shared` without adding undeployed CloudKit schema fields.
enum CrossDeviceCoverSync {
    struct WireTripCoverEnvelope: Codable, Equatable, Sendable {
        var coverID: String?
        var focus: [String: CoverFocus]?

        var isEmpty: Bool {
            (coverID?.isEmpty ?? true) && (focus?.isEmpty ?? true)
        }
    }

    static let coverWireMarker = "#moments.cover="

    static func encodeSplitField(
        baseSplitOverrideDayKeys: String?,
        coverID: String?,
        focusByPhoto: [String: CoverFocus]?
    ) -> String? {
        let cleanedCover = coverID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCover = (cleanedCover?.isEmpty == false) ? cleanedCover : nil
        let normalizedFocus: [String: CoverFocus]? = {
            guard let focusByPhoto, !focusByPhoto.isEmpty else { return nil }
            var clamped: [String: CoverFocus] = [:]
            for (photoID, value) in focusByPhoto where !photoID.isEmpty {
                clamped[photoID] = CoverFocus(x: value.x, y: value.y)
            }
            return clamped.isEmpty ? nil : clamped
        }()
        let envelope = WireTripCoverEnvelope(coverID: normalizedCover, focus: normalizedFocus)
        guard !envelope.isEmpty else { return baseSplitOverrideDayKeys }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(envelope) else { return baseSplitOverrideDayKeys }
        let trailer = coverWireMarker + String(decoding: data, as: UTF8.self)
        if let base = baseSplitOverrideDayKeys, !base.isEmpty {
            return base + "\n" + trailer
        }
        return trailer
    }

    static func decodeSplitField(_ raw: String?) -> (baseSplitOverrideDayKeys: String?, cover: WireTripCoverEnvelope?) {
        guard let raw, !raw.isEmpty else { return (raw, nil) }
        guard let range = raw.range(of: coverWireMarker, options: .backwards) else {
            return (raw, nil)
        }
        let jsonText = String(raw[range.upperBound...])
        guard let data = jsonText.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(WireTripCoverEnvelope.self, from: data) else {
            return (raw, nil)
        }
        var prefix = String(raw[..<range.lowerBound])
        if prefix.hasSuffix("\n") { prefix.removeLast() }
        let base: String? = prefix.isEmpty ? nil : prefix
        return (base, envelope.isEmpty ? nil : envelope)
    }

    static func coverChoices(in context: ModelContext) throws -> [String: String] {
        let key = TripCoverChoice.defaultsKey
        guard let row = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context),
              let stored = LibraryDecisions.decode(row.value) as? String else {
            return [:]
        }
        return TripCoverChoice.decode(stored)
    }

    static func coverFocuses(in context: ModelContext) throws -> [String: [String: CoverFocus]] {
        let key = TripCoverFocusChoice.defaultsKey
        guard let row = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context),
              let stored = LibraryDecisions.decode(row.value) as? String else {
            return [:]
        }
        return TripCoverFocusChoice.decode(stored)
    }

    /// Writes a manual cover photo and/or framing focus for `tripID` into
    /// `LocalDecision` and bumps `trip.updatedAt` when present so both `.own`
    /// and `.shared` zones propagate the update cleanly.
    static func applyCoverChoice(
        tripID: String,
        coverPhotoID: String?,
        focus: CoverFocus?,
        focusPhotoID: String? = nil,
        in context: ModelContext,
        now: Date = .now
    ) throws {
        var choices = try coverChoices(in: context)
        let cleanedCover = coverPhotoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanedCover, !cleanedCover.isEmpty {
            choices[tripID] = cleanedCover
        } else {
            choices.removeValue(forKey: tripID)
        }
        try writeStringDecision(
            key: TripCoverChoice.defaultsKey,
            value: choices.isEmpty ? nil : TripCoverChoice.encode(choices),
            updatedAt: now,
            in: context
        )

        var focusMap = try coverFocuses(in: context)
        let targetPhotoID = focusPhotoID ?? cleanedCover
        if let focus, let targetPhotoID, !targetPhotoID.isEmpty {
            var chapter = focusMap[tripID] ?? [:]
            chapter[targetPhotoID] = CoverFocus(x: focus.x, y: focus.y)
            focusMap[tripID] = chapter
        } else if cleanedCover == nil && focus == nil {
            focusMap.removeValue(forKey: tripID)
        } else if let targetPhotoID, !targetPhotoID.isEmpty {
            focusMap[tripID]?.removeValue(forKey: targetPhotoID)
            if focusMap[tripID]?.isEmpty == true { focusMap.removeValue(forKey: tripID) }
        }
        try writeStringDecision(
            key: TripCoverFocusChoice.defaultsKey,
            value: focusMap.isEmpty ? nil : TripCoverFocusChoice.encode(focusMap),
            updatedAt: now,
            in: context
        )

        if let trip = try SyncModelCoding.find(Trip.self, #Predicate { $0.id == tripID }, in: context) {
            trip.updatedAt = now
        }
    }

    private static func writeStringDecision(key: String, value: String?, updatedAt: Date, in context: ModelContext) throws {
        let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context)
        guard let value, !value.isEmpty else {
            if let existing { context.delete(existing) }
            return
        }
        guard let data = LibraryDecisions.encode(value) else { return }
        if let existing {
            existing.value = data
            existing.updatedAt = updatedAt
        } else {
            context.insert(LocalDecision(key: key, value: data, updatedAt: updatedAt))
        }
    }
}

/// A memory written on iPhone for a newly taken Apple Photos asset before the
/// Mac has imported that photo into Moments (`A-11`). Stored in `LocalDecision`
/// under `moments.recent.draft.<cloudID>` and synced encrypted via `.own`.
struct PreImportPhotoDraft: Codable, Equatable, Sendable {
    var cloudIdentifier: String
    var text: String
    var createdAt: Date
    var updatedAt: Date
    var authorAccountID: String

    init(
        cloudIdentifier: String,
        text: String,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        authorAccountID: String = MomentsAccount.localID
    ) {
        self.cloudIdentifier = cloudIdentifier
        self.text = text
        self.createdAt = SyncRecord.normalizedDate(createdAt)
        self.updatedAt = SyncRecord.normalizedDate(updatedAt)
        self.authorAccountID = authorAccountID
    }

    func encoded() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func decode(
        _ raw: String?,
        cloudIdentifier: String,
        fallbackDate: Date = .now
    ) -> PreImportPhotoDraft? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            if let decoded = try? decoder.decode(PreImportPhotoDraft.self, from: data) {
                let text = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : decoded
            }
        }
        // Tolerates plain-text drafts written directly to `moments.recent.draft.<cloudID>`.
        return PreImportPhotoDraft(
            cloudIdentifier: cloudIdentifier,
            text: trimmed,
            createdAt: fallbackDate,
            updatedAt: fallbackDate
        )
    }
}

/// Synced storage and deterministic auto-merge for pre-import photo drafts
/// (`moments.recent.draft.<cloudID>`, A-11).
enum PreImportDraftSync {
    static func saveDraft(
        cloudIdentifier: String,
        text: String,
        authorAccountID: String = MomentsAccount.localID,
        now: Date = .now,
        store: any DecisionStore = LibraryDecisions.shared
    ) {
        let cloudID = cloudIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cloudID.isEmpty else { return }
        let key = CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cloudID)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            store.removeObject(forKey: key)
            return
        }
        let existing = draft(for: cloudID, store: store)
        let draft = PreImportPhotoDraft(
            cloudIdentifier: cloudID,
            text: trimmed,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now,
            authorAccountID: authorAccountID
        )
        if let encoded = draft.encoded() {
            store.set(encoded, forKey: key)
        }
    }

    static func saveDraft(
        cloudIdentifier: String,
        text: String,
        authorAccountID: String = MomentsAccount.localID,
        now: Date = .now,
        in context: ModelContext
    ) throws {
        let cloudID = cloudIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cloudID.isEmpty else { return }
        let key = CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cloudID)
        let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if let existing { context.delete(existing) }
            return
        }
        let prior = existing.flatMap {
            PreImportPhotoDraft.decode(
                LibraryDecisions.decode($0.value) as? String,
                cloudIdentifier: cloudID,
                fallbackDate: $0.updatedAt
            )
        }
        let draft = PreImportPhotoDraft(
            cloudIdentifier: cloudID,
            text: trimmed,
            createdAt: prior?.createdAt ?? now,
            updatedAt: now,
            authorAccountID: authorAccountID
        )
        guard let encoded = draft.encoded(), let data = LibraryDecisions.encode(encoded) else { return }
        if let existing {
            existing.value = data
            existing.updatedAt = now
        } else {
            context.insert(LocalDecision(key: key, value: data, updatedAt: now))
        }
    }

    static func draft(
        for cloudIdentifier: String,
        store: any DecisionStore = LibraryDecisions.shared
    ) -> PreImportPhotoDraft? {
        let cloudID = cloudIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cloudID.isEmpty else { return nil }
        let key = CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cloudID)
        return PreImportPhotoDraft.decode(store.string(forKey: key), cloudIdentifier: cloudID)
    }

    static func draft(for cloudIdentifier: String, in context: ModelContext) throws -> PreImportPhotoDraft? {
        let cloudID = cloudIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cloudID.isEmpty else { return nil }
        let key = CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cloudID)
        guard let row = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context) else {
            return nil
        }
        return PreImportPhotoDraft.decode(
            LibraryDecisions.decode(row.value) as? String,
            cloudIdentifier: cloudID,
            fallbackDate: row.updatedAt
        )
    }

    static func allDrafts(in context: ModelContext) throws -> [PreImportPhotoDraft] {
        let rows: [LocalDecision] = try context.fetch(FetchDescriptor<LocalDecision>())
        var result: [PreImportPhotoDraft] = []
        for row in rows {
            guard let cloudID = CrossDeviceSyncKeys.cloudIdentifier(fromRecentDraftKey: row.key),
                  let draft = PreImportPhotoDraft.decode(
                    LibraryDecisions.decode(row.value) as? String,
                    cloudIdentifier: cloudID,
                    fallbackDate: row.updatedAt
                  ) else { continue }
            result.append(draft)
        }
        return result.sorted { ($0.updatedAt, $0.cloudIdentifier) > ($1.updatedAt, $1.cloudIdentifier) }
    }

    static func removeDraft(
        for cloudIdentifier: String,
        store: any DecisionStore = LibraryDecisions.shared
    ) {
        let cloudID = cloudIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cloudID.isEmpty else { return }
        store.removeObject(forKey: CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cloudID))
    }

    static func removeDraft(for cloudIdentifier: String, in context: ModelContext) throws {
        let cloudID = cloudIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cloudID.isEmpty else { return }
        let key = CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cloudID)
        if let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context) {
            context.delete(existing)
        }
    }

    /// Deterministic `Memory.id` for a promoted pre-import draft so Mac and
    /// iPhone converge on the same record without creating duplicates.
    static func promotedMemoryID(mediaID: String, cloudIdentifier: String) -> String {
        "preimport:\(mediaID):\(SyncDigest.hex(cloudIdentifier))"
    }

    /// Converts matching synced `moments.recent.draft.<cloudID>` staging entries
    /// into real `Memory` records on imported `MediaItem`s and removes the
    /// staging `LocalDecision`. Safe to call repeatedly (idempotent) and
    /// conflict-preserving if an own `Memory` already holds different text.
    @discardableResult
    static func mergePreImportDraftsIfNeeded(
        forMediaItem targetItem: MediaItem? = nil,
        in context: ModelContext,
        now: Date = .now
    ) throws -> [Memory] {
        var promoted: [Memory] = []
        if let targetItem {
            guard SyncModelCoding.isOwnPhoto(targetItem),
                  targetItem.deletedAt == nil,
                  let cloudID = targetItem.photosCloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cloudID.isEmpty else {
                return []
            }
            let key = CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cloudID)
            guard let row = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context) else {
                return []
            }
            if let memory = mergeOne(row: row, cloudID: cloudID, into: targetItem, in: context, now: now) {
                promoted.append(memory)
            }
            return promoted
        }

        let rows: [LocalDecision] = try context.fetch(FetchDescriptor<LocalDecision>())
        let draftRows: [(row: LocalDecision, cloudID: String)] = rows.compactMap { row in
            guard let cloudID = CrossDeviceSyncKeys.cloudIdentifier(fromRecentDraftKey: row.key) else { return nil }
            return (row, cloudID)
        }
        guard !draftRows.isEmpty else { return [] }

        let targetCloudIDs = Set(draftRows.map(\.cloudID))
        let items: [MediaItem] = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.photosCloudIdentifier != nil }))
        var itemByCloudID: [String: MediaItem] = [:]
        for item in items where SyncModelCoding.isOwnPhoto(item) && item.deletedAt == nil {
            if let cloudID = item.photosCloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
               targetCloudIDs.contains(cloudID),
               itemByCloudID[cloudID] == nil {
                itemByCloudID[cloudID] = item
            }
        }
        for (row, cloudID) in draftRows {
            guard let item = itemByCloudID[cloudID] else { continue }
            if let memory = mergeOne(row: row, cloudID: cloudID, into: item, in: context, now: now) {
                promoted.append(memory)
            }
        }
        return promoted
    }

    private static func mergeOne(
        row: LocalDecision,
        cloudID: String,
        into item: MediaItem,
        in context: ModelContext,
        now: Date
    ) -> Memory? {
        guard let draft = PreImportPhotoDraft.decode(
            LibraryDecisions.decode(row.value) as? String,
            cloudIdentifier: cloudID,
            fallbackDate: row.updatedAt
        ) else {
            context.delete(row)
            return nil
        }

        let ownMemories = item.memories
            .filter { AuthorNames.isLocal($0.authorAccountID) }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let result: Memory
        if let existing = ownMemories.first {
            let currentText = existing.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if currentText.isEmpty {
                existing.text = draft.text
                existing.updatedAt = existing.updatedAt < draft.updatedAt ? draft.updatedAt : now
                existing.updatedBy = MomentsAccount.localID
                existing.revision += 1
            } else if currentText != draft.text {
                let draftWins = existing.updatedAt < draft.updatedAt
                let losingText = draftWins ? currentText : draft.text
                let losingAt = draftWins ? existing.updatedAt : draft.updatedAt
                let revisionID = existing.id + ":conflict:" + SyncDigest.hex(losingText)
                if !existing.revisions.contains(where: { $0.id == revisionID }) {
                    let revision = MemoryRevision(
                        id: revisionID,
                        memoryID: existing.id,
                        text: losingText,
                        editedBy: MomentsAccount.localID,
                        editedAt: losingAt,
                        baseRevision: existing.revision,
                        reason: SyncMerger.conflictReason,
                        memory: existing
                    )
                    context.insert(revision)
                }
                if draftWins {
                    existing.text = draft.text
                    existing.updatedAt = draft.updatedAt
                    existing.updatedBy = MomentsAccount.localID
                    existing.revision += 1
                }
            }
            result = existing
        } else {
            let memory = Memory(
                id: promotedMemoryID(mediaID: item.id, cloudIdentifier: cloudID),
                text: draft.text,
                author: .me,
                authorAccountID: MomentsAccount.localID,
                createdAt: draft.createdAt,
                updatedAt: draft.updatedAt,
                revision: 1,
                updatedBy: MomentsAccount.localID,
                mediaItem: item
            )
            context.insert(memory)
            result = memory
        }
        context.delete(row)
        return result
    }
}

/// Synced read-state store for partner activity IDs (`moments.recent.readActivityIDs`,
/// A-11 / A-15). Monotonically unions across devices so reading an activity on
/// Mac clears its unread dot on iPhone and vice versa.
enum SyncedReadStateStore {
    static let defaultsKey = CrossDeviceSyncKeys.recentReadActivityIDs

    static func decode(_ raw: Any?) -> Set<String> {
        if let array = raw as? [String] {
            return Set(array.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        }
        guard let text = raw as? String else { return [] }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.hasPrefix("["), let data = trimmed.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            return Set(decoded.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        }
        return Set(
            trimmed.split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    static func encode(_ ids: Set<String>) -> String {
        let sorted = ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let uniqueSorted = Array(Set(sorted)).sorted()
        guard let data = try? JSONEncoder().encode(uniqueSorted) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    static func readActivityIDs(store: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        decode(store.object(forKey: defaultsKey))
    }

    static func readActivityIDs(in context: ModelContext) throws -> Set<String> {
        let key = defaultsKey
        guard let row = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context) else {
            return []
        }
        return decode(LibraryDecisions.decode(row.value))
    }

    @discardableResult
    static func markRead(
        _ ids: some Sequence<String>,
        store: any DecisionStore = LibraryDecisions.shared
    ) -> Set<String> {
        var current = readActivityIDs(store: store)
        let incoming = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !incoming.isSubset(of: current) else { return current }
        current.formUnion(incoming)
        store.set(encode(current), forKey: defaultsKey)
        return current
    }

    @discardableResult
    static func markRead(
        _ ids: some Sequence<String>,
        in context: ModelContext,
        now: Date = .now
    ) throws -> Set<String> {
        let key = defaultsKey
        let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context)
        var current = existing.map { decode(LibraryDecisions.decode($0.value)) } ?? []
        let incoming = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !incoming.isSubset(of: current) else { return current }
        current.formUnion(incoming)
        guard let data = LibraryDecisions.encode(encode(current)) else { return current }
        if let existing {
            existing.value = data
            existing.updatedAt = now
        } else {
            context.insert(LocalDecision(key: key, value: data, updatedAt: now))
        }
        return current
    }
}

/// Lightweight, `.own`-synced descriptor announcing that a chapter has a
/// rendered film ready to stream/pull on demand to iPhone (`C-03`).
/// Never carries video bytes — zero automatic multi-MB MP4 push to iCloud.
struct ChapterFilmManifest: Codable, Equatable, Sendable {
    var chapterID: String
    var versionID: String
    var style: String
    var madeAt: Date
    var durationSeconds: Double?
    var versionNumber: Int?
    var model: String?
    var modelLabel: String?
    /// Optional relay job / download reference for on-demand pull.
    var relayJobID: String?
    /// Approximate MP4 size in bytes so iPhone can guard cellular downloads.
    var assetByteCount: Int?
    /// SHA-256 hex digest of the rendered MP4 for on-demand cache verification.
    var sha256: String?
    /// Explicitly true: iPhone pulls on demand into temporary/cached storage.
    var requiresOnDemandFetch: Bool
    var updatedAt: Date

    init(
        chapterID: String,
        versionID: String,
        style: String,
        madeAt: Date,
        durationSeconds: Double? = nil,
        versionNumber: Int? = nil,
        model: String? = nil,
        modelLabel: String? = nil,
        relayJobID: String? = nil,
        assetByteCount: Int? = nil,
        sha256: String? = nil,
        requiresOnDemandFetch: Bool = true,
        updatedAt: Date = .now
    ) {
        self.chapterID = chapterID
        self.versionID = versionID
        self.style = style
        self.madeAt = SyncRecord.normalizedDate(madeAt)
        self.durationSeconds = durationSeconds
        self.versionNumber = versionNumber
        self.model = model
        self.modelLabel = modelLabel
        self.relayJobID = relayJobID
        self.assetByteCount = assetByteCount
        self.sha256 = sha256
        self.requiresOnDemandFetch = requiresOnDemandFetch
        self.updatedAt = SyncRecord.normalizedDate(updatedAt)
    }

    func encoded() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func decode(_ stored: String?) -> ChapterFilmManifest? {
        guard let data = stored?.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(ChapterFilmManifest.self, from: data)
    }
}

/// Read/write store for `moments.film.available.<chapterID>` manifests (`C-03`).
enum ChapterFilmManifestStore {
    static func key(forChapterID chapterID: String) -> String {
        CrossDeviceSyncKeys.filmAvailableKey(chapterID: chapterID)
    }

    static func chapterID(fromKey key: String) -> String? {
        CrossDeviceSyncKeys.chapterID(fromFilmAvailableKey: key)
    }

    static func manifest(
        forChapterID chapterID: String,
        store: any DecisionStore = LibraryDecisions.shared
    ) -> ChapterFilmManifest? {
        ChapterFilmManifest.decode(store.string(forKey: key(forChapterID: chapterID)))
    }

    static func manifest(forChapterID chapterID: String, in context: ModelContext) throws -> ChapterFilmManifest? {
        let decisionKey = key(forChapterID: chapterID)
        guard let row = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == decisionKey }, in: context),
              let stored = LibraryDecisions.decode(row.value) as? String else {
            return nil
        }
        return ChapterFilmManifest.decode(stored)
    }

    static func allManifests(in context: ModelContext) throws -> [ChapterFilmManifest] {
        let rows: [LocalDecision] = try context.fetch(FetchDescriptor<LocalDecision>())
        var manifests: [ChapterFilmManifest] = []
        for row in rows {
            guard chapterID(fromKey: row.key) != nil,
                  let stored = LibraryDecisions.decode(row.value) as? String,
                  let manifest = ChapterFilmManifest.decode(stored) else { continue }
            manifests.append(manifest)
        }
        return manifests.sorted { ($0.updatedAt, $0.chapterID) > ($1.updatedAt, $1.chapterID) }
    }

    static func publish(
        _ manifest: ChapterFilmManifest,
        store: any DecisionStore = LibraryDecisions.shared
    ) {
        guard let encoded = manifest.encoded() else { return }
        store.set(encoded, forKey: key(forChapterID: manifest.chapterID))
    }

    static func publish(_ manifest: ChapterFilmManifest, in context: ModelContext) throws {
        let decisionKey = key(forChapterID: manifest.chapterID)
        guard let encoded = manifest.encoded(),
              let data = LibraryDecisions.encode(encoded) else { return }
        if let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == decisionKey }, in: context) {
            existing.value = data
            existing.updatedAt = manifest.updatedAt
        } else {
            context.insert(LocalDecision(key: decisionKey, value: data, updatedAt: manifest.updatedAt))
        }
    }

    static func remove(
        forChapterID chapterID: String,
        store: any DecisionStore = LibraryDecisions.shared
    ) {
        store.removeObject(forKey: key(forChapterID: chapterID))
    }

    static func remove(forChapterID chapterID: String, in context: ModelContext) throws {
        let decisionKey = key(forChapterID: chapterID)
        if let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == decisionKey }, in: context) {
            context.delete(existing)
        }
    }
}
