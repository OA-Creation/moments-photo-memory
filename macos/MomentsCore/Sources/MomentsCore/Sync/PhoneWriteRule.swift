// high-risk: sharing: what the iPhone may send to and delete from a zone
import Foundation

/// What the iPhone app may write to a zone in stages 1 and 2 (iPhone build
/// plan, package S3; iOS plan, section 5.3). The app and the tests use this
/// one object, so what the tests prove is what the phone does.
///
/// The Macs organize the library: adding photos, chapters, places and tags
/// to a zone, and taking them out, stays with them. The phone only pushes
/// its own person's words and choices:
///
/// - It sends only what its person wrote or chose (``isOwnWords(_:)``):
///   memories and their earlier versions, comments, notes about a photo, a
///   place, a day or a chapter, favorites and personal place names. Never a
///   photo, chapter, place, tag, chapter row or preview, and never the other
///   person's words.
/// - It sends such a record to a zone that already holds it as this
///   person's (an edit), or, in the shared zone, when the zone holds what the sharing rules hang it
///   off, or will once this phone's queued saves are sent
///   (``maySend(_:in:)``): a memory on a shared photo, a comment on a
///   shared memory, a note about a shared chapter, day or place. This
///   person's own photo counts only while it is in a shared chapter on this
///   phone too: moved to a private one, it may still be in the zone until a
///   Mac takes it out, and words written meanwhile stay out
///   (``leavesTheShare(_:in:)``).
/// - It deletes from a zone only what its person deleted by hand, with the
///   earlier versions SwiftData deletes with a memory
///   (``deletionsToSend(_:in:)``): their own record that the zone holds,
///   unless it left the phone with something they may not take out of the
///   zone (a photo leaving the phone takes its memories with it, and those
///   stay in the zone). In the zone of one more person, a picture this person
///   sent also goes when its photo, which that zone does not have, was made
///   private or deleted, as two complete reads of their own zone say
///   (``PhoneSyncWriter/hasPictureToTakeOut()``). The phone of a guest takes
///   this person's own photo out of the other person's zone when it is here
///   in no chapter that zone has, and their own zone says the same, with what
///   hangs off it, as far as a Mac does. A photo that is missing here never
///   goes for that (`GuestTakeBack.swift`).
/// - It must never work out what is shared or read a difference between
///   its library and a zone as a deletion
///   (``SyncCoordinator/reconcile(localRecords:)``,
///   ``SyncCoordinator/updateSharedKeys(_:)``), so a record missing on the
///   phone (still downloading, cleared to save space, restored from an old
///   backup) stays in the zone, and it must never create or delete a
///   zone. ``PhoneSyncWriter`` is the phone's only way in; the
///   coordinator's own guard against the rest comes with the app wiring.
///
/// This is how sync tools keep a device that may hold only part of the data
/// from destroying the rest: a device that only sends (Syncthing's
/// send-only and receive-only folders), and deletions that go out only as
/// explicit acts, never inferred from something being absent.
///
/// Stage 3 widens what the phone may add and change (chapters, sharing);
/// it still never reads a missing record as deleted.
public struct PhoneWriteRule {
    /// The zone a coordinator syncs, as the rule sees it.
    public enum Zone {
        /// The zone both people share.
        case shared
        /// This person's own zone (stage 2). `belongs` says whether a record
        /// the zone does not hold yet belongs there (the own zone's scope).
        /// It must not hold the coordinator strongly: the coordinator holds
        /// the rule.
        case own(belongs: (SyncRecord) -> Bool)
        /// A per-circle daily sharing zone (`moments-circle-<id>`). `id` is
        /// the bare circle identifier (without the `moments-circle-` prefix),
        /// and `belongs` confirms that a local daily record belongs to this
        /// circle so records from other circles or the couple stream can never
        /// leak across zones.
        case circle(id: String, belongs: (SyncRecord) -> Bool)

        /// The sync space this rule guards.
        public var syncSpace: SyncSpace {
            switch self {
            case .shared: return .shared
            case .own: return .own
            case .circle: return .circle
            }
        }
    }

    /// Stage-3 policy for `.shared`-ownership library records (saves only; `.disabled` by default).
    public struct LibraryWritePolicy {
        public let isEnabled: Bool
        /// A photo moved to Recently Deleted says so in the zone, as on the
        /// Mac: the other person's app hides it. Only in a guest zone.
        var sendsDeletionMarks = false
        private let isOwnerProvider: () -> Bool
        private let ownerSharedTripIDsProvider: () -> Set<String>
        public var isOwner: Bool { isOwnerProvider() }
        public var ownerSharedTripIDs: Set<String> { isOwner ? ownerSharedTripIDsProvider() : [] }
        public static let disabled = LibraryWritePolicy(isEnabled: false)
        public init(isEnabled: Bool, isOwner: @escaping () -> Bool = { false }, ownerSharedTripIDs: @escaping () -> Set<String> = { [] }) {
            self.isEnabled = isEnabled; self.isOwnerProvider = isOwner; self.ownerSharedTripIDsProvider = ownerSharedTripIDs
        }
        public static func stage3(isOwner: @escaping () -> Bool, ownerSharedTripIDs: @escaping () -> Set<String> = { [] }) -> LibraryWritePolicy {
            LibraryWritePolicy(isEnabled: true, isOwner: isOwner, ownerSharedTripIDs: ownerSharedTripIDs)
        }
        public static func stage3(isOwner: Bool = false, ownerSharedTripIDs: Set<String> = []) -> LibraryWritePolicy {
            LibraryWritePolicy(isEnabled: true, isOwner: { isOwner }, ownerSharedTripIDs: { ownerSharedTripIDs })
        }
    }

    public let accounts: SyncAccountMap
    public let zone: Zone
    /// Confirms that a daily record (`DailyMoment` / `DailyReply` /
    /// `DailyReaction`) belongs to the couple `moments-shared` stream rather
    /// than a friend circle. Fail-closed (`nil` rejects new daily records in
    /// `.shared`) so friend-circle posts can never leak into `moments-shared`.
    public let sharedDailyBelongs: ((SyncRecord) -> Bool)?
    public let libraryWritePolicy: LibraryWritePolicy
    private let coupleRitualsEnabledProvider: () -> Bool
    private let voiceMemoriesEnabledProvider: () -> Bool
    /// Gates V13 couple-ritual phone writes (`MemoryStamp`, `TimeCapsule`,
    /// `MilestoneDate`, `WishlistPlace`, and `moments.capsule.openedIDs`),
    /// evaluated live so toggling the flag updates push-only rules without
    /// rebuilding the engine.
    public var coupleRitualsEnabled: Bool { coupleRitualsEnabledProvider() }
    /// Gates V14 voice-memory phone writes (`VoiceMemory`), evaluated live so
    /// toggling the flag updates push-only rules without rebuilding the engine.
    public var voiceMemoriesEnabled: Bool { voiceMemoriesEnabledProvider() }

    public init(
        accounts: SyncAccountMap,
        zone: Zone,
        sharedDailyBelongs: ((SyncRecord) -> Bool)? = nil,
        coupleRitualsEnabled: @escaping () -> Bool,
        voiceMemoriesEnabled: @escaping () -> Bool = { false },
        libraryWritePolicy: LibraryWritePolicy = .disabled
    ) {
        self.accounts = accounts
        self.zone = zone
        self.sharedDailyBelongs = sharedDailyBelongs
        self.coupleRitualsEnabledProvider = coupleRitualsEnabled
        self.voiceMemoriesEnabledProvider = voiceMemoriesEnabled
        self.libraryWritePolicy = libraryWritePolicy
    }

    public init(
        accounts: SyncAccountMap,
        zone: Zone,
        sharedDailyBelongs: ((SyncRecord) -> Bool)? = nil,
        coupleRitualsEnabled: Bool = false,
        voiceMemoriesEnabled: Bool = false,
        libraryWritePolicy: LibraryWritePolicy = .disabled
    ) {
        self.init(
            accounts: accounts,
            zone: zone,
            sharedDailyBelongs: sharedDailyBelongs,
            coupleRitualsEnabled: { coupleRitualsEnabled },
            voiceMemoriesEnabled: { voiceMemoriesEnabled },
            libraryWritePolicy: libraryWritePolicy
        )
    }

    /// Parents before children by ``SyncRecordType/uploadRank``; comments/stamps
    /// after memories and revisions after the notes/comments they rest on.
    static func wordsFirst(_ a: SyncRecordKey, _ b: SyncRecordKey) -> Bool {
        func tier(_ type: SyncRecordType) -> Int {
            type == .memoryRevision ? 2 : ((type == .comment || type == .memoryStamp) ? 1 : 0)
        }
        return (a.type.uploadRank, tier(a.type), a) < (b.type.uploadRank, tier(b.type), b)
    }

    /// Words or a choice this device's person made: the only records the
    /// phone ever sends or deletes.
    public func isOwnWords(_ record: SyncRecord) -> Bool {
        switch record.type.spec.ownership {
        case .shared: return false
        case .authored, .perAccount, .appendOnly: return accounts.canEdit(record)
        }
    }

    /// Explicit allowlist for daily-sharing writes originating on the phone
    /// (the person's own `DailyMoment`, `DailyReply`, `DailyReaction`, or
    /// `CircleMeta`). Keeps the phone's `reconcile` ban and library `MediaItem`
    /// protection intact while allowing direct daily shares.
    public func isPhoneDailyWrite(_ record: SyncRecord) -> Bool {
        switch record.type {
        case .circleMeta, .dailyMoment, .dailyReply, .dailyReaction:
            return accounts.canEdit(record)
        default:
            return false
        }
    }

    /// Explicit allowlist for V13 couple-ritual writes originating on the phone
    /// (`MemoryStamp`, `TimeCapsule`, `MilestoneDate`, `WishlistPlace`), gated by
    /// `coupleRitualsEnabled`. Keeps the phone's `reconcile` ban and library
    /// `MediaItem`/`Trip` protection intact.
    public static func isPhoneCoupleRitualWrite(
        _ record: SyncRecord,
        accounts: SyncAccountMap,
        coupleRitualsEnabled: Bool
    ) -> Bool {
        guard coupleRitualsEnabled else { return false }
        switch record.type {
        case .memoryStamp, .timeCapsule:
            return accounts.canEdit(record)
        case .milestoneDate, .wishlistPlace:
            return true
        default:
            return false
        }
    }

    public func isPhoneCoupleRitualWrite(_ record: SyncRecord) -> Bool {
        Self.isPhoneCoupleRitualWrite(record, accounts: accounts, coupleRitualsEnabled: coupleRitualsEnabled)
    }

    private func isPhoneEditable(_ record: SyncRecord) -> Bool {
        isOwnWords(record) || isPhoneCoupleRitualWrite(record)
    }

    /// Q3 A (provisional): only the owner edits an existing shared trip; 1-line flip for Q3 B.
    private var canEditExistingSharedTrip: Bool { libraryWritePolicy.isOwner }
    func isOwnMediaItem(_ record: SyncRecord) -> Bool {
        record.type == .mediaItem && record.fields["deletedAt"] == nil && accounts.role(of: record.fields["ownerAccountID"]?.stringValue) == .me
    }
    func hasValidPreviewAsset(_ record: SyncRecord) -> Bool {
        guard record.type == .previewAsset, case .asset(let ref)? = record.fields["preview"] else { return false }
        return ref.byteCount > 0
    }
    func isPhoneLibraryCandidate(_ record: SyncRecord) -> Bool {
        libraryWritePolicy.isEnabled && (record.type == .trip || record.type == .mediaItem || record.type == .previewAsset || record.type == .place)
    }

    /// Stage-3 allowlist for `.shared`-ownership library saves (NEVER used for deletes).
    public func isPhoneLibraryWrite(_ record: SyncRecord, in zoneCopy: SyncZoneCopy) -> Bool {
        guard libraryWritePolicy.isEnabled, record.type.spaces.contains(zone.syncSpace) else { return false }
        switch zone {
        case .circle: return false
        case .own(let belongs):
            switch record.type {
            case .trip: return (zoneCopy.zoneRecord(for: record.key).map(belongs) ?? true) && belongs(record)
            case .mediaItem:
                guard isOwnMediaItem(record) else { return false }
                return zoneCopy.zoneRecord(for: record.key).map { accounts.role(of: $0.fields["ownerAccountID"]?.stringValue) == .me } ?? belongs(record)
            case .place: return zoneCopy.isPassAllowedLibraryKey(record.key) || isReferencedByQueuedOwnMediaPlace(record.id, in: zoneCopy)
            default: return false
            }
        case .shared:
            switch record.type {
            case .trip:
                return zoneCopy.zoneRecord(for: record.key) != nil ? canEditExistingSharedTrip
                    : (libraryWritePolicy.isOwner && libraryWritePolicy.ownerSharedTripIDs.contains(record.id))
            case .mediaItem:
                let isMarked: Bool = libraryWritePolicy.sendsDeletionMarks && record.fields["deletedAt"] != nil
                    && zoneCopy.isInZone(record.key) && accounts.role(of: record.string("ownerAccountID")) == .me
                guard isMarked || isOwnMediaItem(record), let tripID = record.fields["tripID"]?.stringValue else { return false }
                if let held = zoneCopy.zoneRecord(for: record.key), accounts.role(of: held.fields["ownerAccountID"]?.stringValue) != .me { return false }
                let tripKey = SyncRecordKey(.trip, tripID)
                return zoneCopy.isInZone(tripKey) || isAllowedQueuedSharedParent(tripKey, in: zoneCopy)
            case .previewAsset:
                guard hasValidPreviewAsset(record), let mediaID = record.fields["mediaID"]?.stringValue else { return false }
                let mediaKey = SyncRecordKey(.mediaItem, mediaID)
                guard let media = zoneCopy.zoneRecord(for: mediaKey) ?? zoneCopy.queuedRecord(for: mediaKey), isOwnMediaItem(media) else { return false }
                return zoneCopy.isInZone(mediaKey) || isAllowedQueuedSharedParent(mediaKey, in: zoneCopy)
            case .place: return zoneCopy.isPassAllowedLibraryKey(record.key) || isReferencedByQueuedOwnMediaPlace(record.id, in: zoneCopy)
            case .mediaTag: return isAllowedShareCompanionJoin(record, targetField: "tagID", targetType: .tag, in: zoneCopy)
            case .tag: return isAllowedShareCompanionTarget(record, field: "tagID", joinType: .mediaTag, in: zoneCopy)
            case .userGroupItem: return isAllowedShareCompanionJoin(record, targetField: "groupID", targetType: .userGroup, in: zoneCopy)
            case .userGroup: return isAllowedShareCompanionTarget(record, field: "groupID", joinType: .userGroupItem, in: zoneCopy)
            default: return false
            }
        }
    }

    static func placeChain(startingAt startID: String?, lookup: (SyncRecordKey) -> SyncRecord?) -> Set<String> {
        var current = startID, visited = Set<String>()
        while let id = current, visited.insert(id).inserted { current = lookup(SyncRecordKey(.place, id))?.fields["parentID"]?.stringValue }
        return visited
    }

    private func isReferencedByQueuedOwnMediaPlace(_ placeID: String, in zoneCopy: SyncZoneCopy) -> Bool {
        guard libraryWritePolicy.isEnabled else { return false }
        return zoneCopy.queuedSaveRecords().contains { media in
            guard isOwnMediaItem(media) else { return false }
            let mediaAllowed: Bool
            switch zone {
            case .circle: return false
            case .shared: mediaAllowed = isAllowedQueuedSharedParent(media.key, in: zoneCopy)
            case .own(let belongs):
                mediaAllowed = zoneCopy.zoneRecord(for: media.key)
                    .map { accounts.role(of: $0.fields["ownerAccountID"]?.stringValue) == .me } ?? belongs(media)
            }
            guard mediaAllowed else { return false }
            return Self.placeChain(startingAt: media.fields["placeID"]?.stringValue) {
                zoneCopy.queuedRecord(for: $0) ?? zoneCopy.zoneRecord(for: $0)
            }.contains(placeID)
        }
    }

    private func isAllowedShareCompanionTarget(_ record: SyncRecord, field: String, joinType: SyncRecordType, in zoneCopy: SyncZoneCopy) -> Bool {
        guard libraryWritePolicy.isOwner else { return false }
        if zoneCopy.isPassAllowedLibraryKey(record.key) { return true }
        guard zoneCopy.isQueuedToSave(record.key) else { return false }
        return zoneCopy.queuedSaveRecords().contains { join in
            guard join.type == joinType, join.fields[field]?.stringValue == record.id,
                  let mediaID = join.fields["mediaID"]?.stringValue else { return false }
            let mediaKey = SyncRecordKey(.mediaItem, mediaID)
            return zoneCopy.isInZone(mediaKey) || isAllowedQueuedSharedParent(mediaKey, in: zoneCopy)
        }
    }

    private func isAllowedShareCompanionJoin(_ record: SyncRecord, targetField: String, targetType: SyncRecordType, in zoneCopy: SyncZoneCopy) -> Bool {
        guard libraryWritePolicy.isOwner, zoneCopy.isPassAllowedLibraryKey(record.key) || zoneCopy.isQueuedToSave(record.key),
              let mediaID = record.fields["mediaID"]?.stringValue, let targetID = record.fields[targetField]?.stringValue else { return false }
        let mediaKey = SyncRecordKey(.mediaItem, mediaID), targetKey = SyncRecordKey(targetType, targetID)
        return (zoneCopy.isInZone(mediaKey) || isAllowedQueuedSharedParent(mediaKey, in: zoneCopy))
            && (zoneCopy.isInZone(targetKey) || zoneCopy.isQueuedToSave(targetKey) || zoneCopy.isPassAllowedLibraryKey(targetKey))
    }

    func mayDeleteLocally(_ record: SyncRecord) -> Bool {
        record.type.spaces.contains(zone.syncSpace) && (!SyncCoordinator.isCoupleRitualKey(record.key) || coupleRitualsEnabled)
            && (!record.type.isVoiceMemoryType || voiceMemoriesEnabled) && isPhoneEditable(record) && ownZoneAllowsHeld(record)
    }

    /// Whether the phone may send `record` to the zone: a save of it, or,
    /// with the zone's copy, its deletion. A record the zone holds must be
    /// this person's there too, so a copy on the phone that lost its author
    /// never sends the other person's words as theirs.
    public func maySend(_ record: SyncRecord, in zoneCopy: SyncZoneCopy) -> Bool {
        guard record.type.spaces.contains(zone.syncSpace) else { return false }
        if SyncCoordinator.isCoupleRitualKey(record.key) {
            guard coupleRitualsEnabled else { return false }
            if record.type.isCoupleRitualType {
                guard isPhoneCoupleRitualWrite(record) else { return false }
            }
        }
        if record.type.isVoiceMemoryType {
            guard voiceMemoriesEnabled else { return false }
        }
        if !isPhoneEditable(record) { return isPhoneLibraryWrite(record, in: zoneCopy) }
        if case .own(let belongs) = zone, requiresOwnZoneBelongsWhenHeld(record) {
            guard belongs(record) else { return false }
            if let held = zoneCopy.zoneRecord(for: record.key) {
                return isPhoneEditable(held) && belongs(held)
            }
            return true
        }
        if let held = zoneCopy.zoneRecord(for: record.key) {
            guard isPhoneEditable(held) else { return false }
            if case .shared = zone { return !leavesTheShare(record, in: zoneCopy) }
            return true
        }
        switch zone {
        case .own(let belongs):
            return belongs(record)
        case .shared:
            if record.type == .dailyMoment {
                return isPhoneDailyWrite(record) && (sharedDailyBelongs?(record) ?? false)
            }
            if record.type == .dailyReply || record.type == .dailyReaction {
                guard isPhoneDailyWrite(record), sharedDailyBelongs?(record) ?? false else { return false }
                return restsOnSharedRecord(record, in: zoneCopy)
            }
            if (record.type == .timeCapsule && record.string("mediaID") == nil)
                || record.type == .milestoneDate
                || record.type == .wishlistPlace {
                return true
            }
            return restsOnSharedRecord(record, in: zoneCopy) && !leavesTheShare(record, in: zoneCopy)
        case .circle(let circleID, let belongs):
            guard isPhoneDailyWrite(record) else { return false }
            switch record.type {
            case .circleMeta:
                return record.id == circleID && belongs(record)
            case .dailyMoment:
                return belongs(record)
            case .dailyReply, .dailyReaction:
                return belongs(record) && restsOnSharedRecord(record, in: zoneCopy)
            default:
                return false
            }
        }
    }

    /// Of the records deleted on the phone since the last pass, the
    /// deletions it sends, parents before what rests on them. A deletion
    /// goes out when the zone holds the record as this person's own words,
    /// unless what the record rests on left the phone at the same time and
    /// its own deletion does not go out: then the record only went with it
    /// (SwiftData deletes a photo's memories with the photo, and a memory's
    /// earlier versions with the memory). A photo the zone still holds keeps
    /// its memories there; a memory deleted by hand takes its earlier
    /// versions out with it.
    public func deletionsToSend(_ deleted: Set<SyncRecordKey>, in zoneCopy: SyncZoneCopy) -> [SyncRecordKey] {
        var decided: [SyncRecordKey: Bool] = [:]
        func sends(_ key: SyncRecordKey, depth: Int) -> Bool {
            if let known = decided[key] { return known }
            var result = false
            if depth < 8,
               key.type.spaces.contains(zone.syncSpace),
               (!SyncCoordinator.isCoupleRitualKey(key) || coupleRitualsEnabled),
               (!key.type.isVoiceMemoryType || voiceMemoriesEnabled),
               let base = zoneCopy.zoneRecord(for: key),
               isPhoneEditable(base),
               ownZoneAllowsHeld(base) {
                result = restsOn(base).allSatisfy { (anchor: SyncRecordKey) -> Bool in
                    !deleted.contains(anchor) || sends(anchor, depth: depth + 1)
                }
            }
            decided[key] = result
            return result
        }
        return deleted.filter { sends($0, depth: 0) }.sorted()
    }

    /// In `.own`, `.shared`-ownership couple-ritual records (`MilestoneDate`,
    /// `WishlistPlace`) are editable by either partner in the shared zone, so
    /// `isPhoneEditable` does not verify creator/proposer ownership. They rest
    /// on no photo (`OwnZoneScope` never returns `.undecided`), so the phone
    /// must always verify `belongs` in `.own`, even when the zone already holds
    /// a copy or is deleting one. Photo-anchored records keep the `held != nil`
    /// fast path so deleting a phone's own memory after evicting its photo still
    /// clears `.own`.
    private func requiresOwnZoneBelongsWhenHeld(_ record: SyncRecord) -> Bool {
        record.type == .milestoneDate || record.type == .wishlistPlace
    }

    private func ownZoneAllowsHeld(_ held: SyncRecord) -> Bool {
        guard case .own(let belongs) = zone, requiresOwnZoneBelongsWhenHeld(held) else {
            return true
        }
        return belongs(held)
    }

    // MARK: Where a record rests

    /// What a record hangs off, as the sharing rules see it
    /// (``SharingScopeResolver``): the photo under a memory, note, favorite
    /// or personal place name; the memory under a comment or an earlier
    /// version. Notes about a place, a day or a chapter rest on no record.
    func restsOn(_ record: SyncRecord) -> [SyncRecordKey] {
        record.anchorKeys(includingTrip: false)
    }

    /// Whether the shared zone holds what the sharing rules hang this
    /// record off, so the Mac that shares the chapter would put it there
    /// too (``SharingScopeResolver/includedKeys(scope:records:)``). What
    /// this phone has queued to save counts: it passed this rule, and goes
    /// up in the same pass (``SyncRecordType/uploadRank``; an earlier
    /// version can go just before its place note, and the Macs link
    /// versions by ID). Only words count that way: a photo or chapter is
    /// never the phone's to send.
    private func isAllowedQueuedSharedParent(_ key: SyncRecordKey, in zoneCopy: SyncZoneCopy) -> Bool {
        guard libraryWritePolicy.isEnabled, zoneCopy.isQueuedToSave(key) else { return false }
        switch key.type {
        case .trip: return libraryWritePolicy.isOwner && libraryWritePolicy.ownerSharedTripIDs.contains(key.id)
        case .mediaItem:
            guard let media = zoneCopy.queuedRecord(for: key), isOwnMediaItem(media),
                  let tripID = media.fields["tripID"]?.stringValue else { return false }
            let tripKey = SyncRecordKey(.trip, tripID)
            return zoneCopy.isInZone(tripKey) || isAllowedQueuedSharedParent(tripKey, in: zoneCopy)
        case .place:
            return zoneCopy.queuedRecord(for: key) != nil && (zoneCopy.isPassAllowedLibraryKey(key) || isReferencedByQueuedOwnMediaPlace(key.id, in: zoneCopy))
        default: return false
        }
    }

    /// Whether `record` rests on a photo of this person's that is private on
    /// this phone while the zone still holds it. The own zone can bring a
    /// move here before a Mac has taken the photo out of the shared zone, and
    /// a chapter can leave the zone before the invited person's Mac takes
    /// their photos in it out, so the zone's copy alone does not say that a
    /// photo is shared. New words
    /// and edits wait on the phone (and in the own zone); a catch-up sends
    /// them once the photo is in a shared chapter again. Deletions still go
    /// out.
    ///
    /// Words about a day or a place wait when every photo that keeps that
    /// day or place in the zone is such a photo.
    private func leavesTheShare(_ record: SyncRecord, in zoneCopy: SyncZoneCopy) -> Bool {
        func allLeave(_ photos: [SyncRecordKey]?) -> Bool {
            guard let photos, !photos.isEmpty else { return false }
            return photos.allSatisfy { photoLeavesTheShare($0, in: zoneCopy) }
        }
        func ref(_ field: String) -> String? { record.fields[field]?.stringValue }
        let source = ref("sourceNoteID").map { SyncRecordKey(.photoNote, $0) }
        let sourceLeaves = source.map { anchorLeavesTheShare($0, in: zoneCopy) } ?? false
        switch record.type {
        case .collectionMemory:
            switch ref("scopeRaw") {
            case "trip": return false
            case "day":
                return allLeave(ref("scopeKey").flatMap { zoneCopy.zonePhotoIndex().byDay[$0] })
            default:
                return sourceLeaves
            }
        case .placeNote:
            // Shared through its place or through the note it was taken from.
            if let source, !sourceLeaves, zoneCopy.isInZone(source) || zoneCopy.isQueuedToSave(source) { return false }
            guard let photos = ref("placeKey").flatMap({ zoneCopy.zonePhotoIndex().byPlaceNoteKey[$0] }) else { return sourceLeaves }
            return allLeave(photos)
        case .placeOverride where ref("mediaID") == nil:
            return allLeave(ref("placeID").flatMap { zoneCopy.zonePhotoIndex().byPlaceID[$0] })
        default:
            return restsOn(record).contains { anchorLeavesTheShare($0, in: zoneCopy) }
        }
    }

    private func anchorLeavesTheShare(_ key: SyncRecordKey, in zoneCopy: SyncZoneCopy) -> Bool {
        if key.type == .mediaItem { return photoLeavesTheShare(key, in: zoneCopy) }
        guard let anchor = zoneCopy.localRecord(for: key) ?? zoneCopy.zoneRecord(for: key) else { return false }
        return leavesTheShare(anchor, in: zoneCopy)
    }

    private func photoLeavesTheShare(_ key: SyncRecordKey, in zoneCopy: SyncZoneCopy) -> Bool {
        guard let photo = zoneCopy.localRecord(for: key),
              accounts.role(of: photo.fields["ownerAccountID"]?.stringValue) == .me else { return false }
        // The photo can be gone from the zone before the words on it are.
        if let held = zoneCopy.zoneRecord(for: key),
           accounts.role(of: held.fields["ownerAccountID"]?.stringValue) != .me { return false }
        guard let tripID = photo.fields["tripID"]?.stringValue, !zoneCopy.isLeavingZone(tripID: tripID) else { return true }
        let tripKey = SyncRecordKey(.trip, tripID)
        return !zoneCopy.isInZone(tripKey) && !isAllowedQueuedSharedParent(tripKey, in: zoneCopy)
    }

    private func restsOnSharedRecord(_ record: SyncRecord, in zoneCopy: SyncZoneCopy) -> Bool {
        func there(_ key: SyncRecordKey) -> Bool {
            if zoneCopy.isInZone(key) { return true }
            if case .shared = key.type.spec.ownership { return isAllowedQueuedSharedParent(key, in: zoneCopy) }
            return zoneCopy.isQueuedToSave(key)
        }
        func ref(_ field: String) -> String? { record.fields[field]?.stringValue }
        func fromNote() -> Bool { ref("sourceNoteID").map { there(SyncRecordKey(.photoNote, $0)) } ?? false }
        switch record.type {
        case .memoryRevision:
            return restsOn(record).contains(where: there)
        case .collectionMemory:
            let key = ref("scopeKey") ?? ""
            switch ref("scopeRaw") {
            case "trip": return there(SyncRecordKey(.trip, key))
            case "day":
                return zoneCopy.zoneDayKeys().contains(key) || (libraryWritePolicy.isEnabled && zoneCopy.queuedSaveRecords().contains {
                    $0.type == .mediaItem && $0.fields["localDayKey"]?.stringValue == key && isAllowedQueuedSharedParent($0.key, in: zoneCopy)
                })
            default: return fromNote()
            }
        case .placeNote:
            if fromNote() { return true }
            return ref("placeKey").map { key in
                zoneCopy.zonePlaceNoteKeys().contains(key) || (libraryWritePolicy.isEnabled && zoneCopy.queuedSaveRecords().contains {
                    $0.type == .place && $0.fields["name"]?.stringValue.map(SharingScopeResolver.placeNoteKey) == key && isAllowedQueuedSharedParent($0.key, in: zoneCopy)
                })
            } ?? false
        default:
            let anchors = restsOn(record)
            return !anchors.isEmpty && anchors.allSatisfy(there)
        }
    }
}

/// The zone's photos by what they keep in the zone with them.
public struct ZonePhotoIndex {
    /// By `localDayKey`.
    public var byDay: [String: [SyncRecordKey]] = [:]
    /// By the photo's place and every place that one lies in.
    public var byPlaceID: [String: [SyncRecordKey]] = [:]
    /// The same places, as place notes name them.
    public var byPlaceNoteKey: [String: [SyncRecordKey]] = [:]

    public init() {}

    init(photos: [SyncRecord], places: [SyncRecord]) {
        let placeByKey = Dictionary(places.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        for photo in photos {
            if let day = photo.fields["localDayKey"]?.stringValue { byDay[day, default: []].append(photo.key) }
            let chain = PhoneWriteRule.placeChain(startingAt: photo.fields["placeID"]?.stringValue) { placeByKey[$0] }
            var names = Set<String>()
            for id in chain {
                byPlaceID[id, default: []].append(photo.key)
                if let name = placeByKey[SyncRecordKey(.place, id)]?.fields["name"]?.stringValue {
                    names.insert(SharingScopeResolver.placeNoteKey(name))
                }
            }
            for name in names { byPlaceNoteKey[name, default: []].append(photo.key) }
        }
    }
}

/// A zone as one device last fetched it: what the rules ask about it.
public protocol SyncZoneCopy: AnyObject {
    func isInZone(_ key: SyncRecordKey) -> Bool
    /// The zone's copy of a record, in local spelling.
    func zoneRecord(for key: SyncRecordKey) -> SyncRecord?
    /// Whether this device has queued the record to save to the zone.
    func isQueuedToSave(_ key: SyncRecordKey) -> Bool
    /// The days (`localDayKey`) of the zone's photos.
    func zoneDayKeys() -> Set<String>
    /// The zone's places, as place notes name them
    /// (``SharingScopeResolver/placeNoteKey(_:)``).
    func zonePlaceNoteKeys() -> Set<String>
    func zonePhotoIndex() -> ZonePhotoIndex
    /// This device's own copy of a record, which can be ahead of the zone's.
    func localRecord(for key: SyncRecordKey) -> SyncRecord?
    /// A trip its owner stopped sharing that the zone may still hold.
    func isLeavingZone(tripID: String) -> Bool
    func queuedRecord(for key: SyncRecordKey) -> SyncRecord?
    func queuedSaveRecords() -> [SyncRecord]
    func isPassAllowedLibraryKey(_ key: SyncRecordKey) -> Bool
}

public extension SyncZoneCopy {
    func zonePhotoIndex() -> ZonePhotoIndex { ZonePhotoIndex() }
    func localRecord(for key: SyncRecordKey) -> SyncRecord? { nil }
    func isLeavingZone(tripID: String) -> Bool { false }
    func queuedRecord(for key: SyncRecordKey) -> SyncRecord? { nil }
    func queuedSaveRecords() -> [SyncRecord] { [] }
    func isPassAllowedLibraryKey(_ key: SyncRecordKey) -> Bool { false }
}

extension SyncCoordinator: SyncZoneCopy {
    public func zoneRecord(for key: SyncRecordKey) -> SyncRecord? {
        state.base(for: key)
    }

    public func isQueuedToSave(_ key: SyncRecordKey) -> Bool {
        pending.hasPendingSave(key)
    }

    public func zoneDayKeys() -> Set<String> {
        Set(zoneRecords(of: .mediaItem).compactMap { $0.fields["localDayKey"]?.stringValue })
    }

    public func zonePlaceNoteKeys() -> Set<String> {
        Set(zoneRecords(of: .place).compactMap { $0.fields["name"]?.stringValue.map(SharingScopeResolver.placeNoteKey) })
    }

    public func zonePhotoIndex() -> ZonePhotoIndex {
        ZonePhotoIndex(photos: zoneRecords(of: .mediaItem), places: zoneRecords(of: .place))
    }

    public func localRecord(for key: SyncRecordKey) -> SyncRecord? { local.record(for: key) }
    public func isLeavingZone(tripID: String) -> Bool { removalWriter?.isRemoving(tripID: tripID) ?? false }

    public func queuedRecord(for key: SyncRecordKey) -> SyncRecord? { pending.hasPendingSave(key) ? local.record(for: key) : nil }
    public func queuedSaveRecords() -> [SyncRecord] { isPhoneMode ? pending.keys(for: .save).compactMap { local.record(for: $0) } : [] }

    private func zoneRecords(of type: SyncRecordType) -> [SyncRecord] {
        let keys = state.allBaseKeys().filter { $0.type == type }
        let ordered = scaleEnabled ? SyncStateStore.bucketedByShard(keys, key: { $0 }) : keys
        return ordered.compactMap { self.state.base(for: $0) }
    }
}

/// The library as one zone may see it. The coordinator reads single records
/// through it; ``PhoneSyncWriter`` puts every snapshot it is given through
/// ``visible(_:)``, so none of its passes can go around the view.
protocol FilteredLocalStore: SyncLocalStore {
    func visible(_ records: [SyncRecord]) -> [SyncRecord]
}

extension GuestZoneView: FilteredLocalStore {}
extension PartnerZoneView: FilteredLocalStore {}

/// How the iPhone app syncs one zone under ``PhoneWriteRule``: the only
/// calls it makes about what to send. Making one installs the rule on the
/// coordinator, so an edit the coordinator meets on its own (a fetch
/// merging an edit made here) follows the rule too.
///
/// The app hands over what its person's own actions saved
/// (``saved(_:deleted:)``), never what sync applied, and catches up after
/// each fetch and at launch (``catchUp(localRecords:)``). It never calls
/// ``SyncCoordinator/reconcile(localRecords:)`` or
/// ``SyncCoordinator/updateSharedKeys(_:)`` (the coordinator's phone guard
/// refuses both).
public final class PhoneSyncWriter {
    public let rule: PhoneWriteRule
    public let coordinator: SyncCoordinator
    /// The zone's days and places for one pass, so a pass over many notes
    /// reads the zone copy once. A pass queues saves and deletions of words
    /// and may let go of the zone copy of words; the zone's photos and
    /// places stay as they were until the next fetch.
    private var pass: PassZoneView?
    // The controller supplies only explicit, current-generation tombstones.
    // Never infer a removal from an empty selection or a missing local record.
    public struct RemovalScope: Equatable, Sendable {
        public let epoch: Int64
        public let ids: Set<String>

        public init(epoch: Int64 = 0, ids: Set<String> = []) {
            self.epoch = epoch
            self.ids = ids
        }
    }
    public var ownerRemovalScope: (() -> RemovalScope)?
    private var removedTrips = Set<String>()
    /// In a guest zone: this person's photos that were moved to a private
    /// chapter leave it with what hangs off them, without waiting for a Mac.
    /// Never in `moments-shared`.
    private(set) var takesOutLeftPhotos = false
    private var leftPhotos = Set<SyncRecordKey>()
    /// Stands for wherever such a photo is now.
    private static let leftTripID = "moments.left"
    /// On a guest's phone: photos of theirs that they made private leave the
    /// other person's zone (`GuestTakeBack.swift`).
    private(set) var takesBackOwnPhotos = false
    var privatePhotos: [SyncRecordKey: PrivatePhoto] = [:]
    /// What the last pass found may leave. Not saved: asked anew after a restart.
    var confirmedTakeBacks = Set<SyncRecordKey>()
    /// What has to be out of the zone before each photo goes.
    var notesBeforePhotos: [SyncRecordKey: Set<SyncRecordKey>] = [:]
    /// Whether a photo waits only for the own zone to be read.
    public internal(set) var awaitsOwnZone = false
    private var removalEpoch: Int64 = 0
    private var needsCompleteRead = false
    // A server base still permits edits while removal waits for a full read.
    // Keep those edits queued so a move or re-share can release them.
    private(set) var heldRemovalSaves = Set<SyncRecordKey>()
    private var inputsChanged = false
    private lazy var evidence = coordinator.state.loadPhoneRemovalEvidence()
    private var evidenceDirty = false
    private(set) var removalGraphBuilds = 0

    public init(
        coordinator: SyncCoordinator,
        zone: PhoneWriteRule.Zone,
        sharedDailyBelongs: ((SyncRecord) -> Bool)? = nil,
        coupleRitualsEnabled: @escaping () -> Bool,
        voiceMemoriesEnabled: @escaping () -> Bool = { false },
        libraryWritePolicy: PhoneWriteRule.LibraryWritePolicy = .disabled
    ) {
        let rule = PhoneWriteRule(
            accounts: coordinator.accounts,
            zone: zone,
            sharedDailyBelongs: sharedDailyBelongs,
            coupleRitualsEnabled: coupleRitualsEnabled,
            voiceMemoriesEnabled: voiceMemoriesEnabled,
            libraryWritePolicy: libraryWritePolicy
        )
        self.rule = rule
        self.coordinator = coordinator
        coordinator.isPhoneMode = true
        coordinator.coupleRitualsEnabled = coupleRitualsEnabled
        coordinator.voiceMemoriesEnabled = voiceMemoriesEnabled
        coordinator.pushOnly = { [unowned coordinator, weak self] (record: SyncRecord) -> Bool in
            if record.type == .previewAsset, let photo = record.string("mediaID"),
               self?.isPrivateHere(SyncRecordKey(.mediaItem, photo)) == true { return false }
            // Edited on its way out of the host's zone: the pass that calls the
            // removal off sends it, nothing before.
            if self?.takesBackOwnPhotos == true, coordinator.authorizedZoneRemovals.contains(record.key) { return false }
            let zoneCopy: any SyncZoneCopy = self?.pass ?? coordinator
            return rule.maySend(record, in: zoneCopy) && self?.lacksItsPhotos(record, in: zoneCopy) != true
        }
        coordinator.pushOnlyDelete = { rule.mayDeleteLocally($0) }
        if case .shared = zone, libraryWritePolicy.isOwner, libraryWritePolicy.isEnabled,
           coordinator.database == .privateDatabase, coordinator.space == .shared {
            coordinator.removalWriter = self
            restoreConfirmedDependencyVersions()
        }
    }

    public convenience init(
        coordinator: SyncCoordinator,
        zone: PhoneWriteRule.Zone,
        sharedDailyBelongs: ((SyncRecord) -> Bool)? = nil,
        coupleRitualsEnabled: Bool = false,
        voiceMemoriesEnabled: Bool = false,
        libraryWritePolicy: PhoneWriteRule.LibraryWritePolicy = .disabled
    ) {
        self.init(
            coordinator: coordinator,
            zone: zone,
            sharedDailyBelongs: sharedDailyBelongs,
            coupleRitualsEnabled: { coupleRitualsEnabled },
            voiceMemoriesEnabled: { voiceMemoriesEnabled },
            libraryWritePolicy: libraryWritePolicy
        )
    }

    /// The writer for the zone of one person shared with. `ledger` is what the
    /// owner chose for that person, read anew each time; on the guest's phone
    /// there is none. The daily stream and the couple's rituals never go there.
    public convenience init(
        guestZone coordinator: SyncCoordinator,
        ledger: @escaping () -> GuestLedger?,
        voiceMemoriesEnabled: @escaping () -> Bool = { false }
    ) {
        let isOwner: Bool = coordinator.database == .privateDatabase
        var policy = PhoneWriteRule.LibraryWritePolicy.stage3(
            isOwner: { isOwner }, ownerSharedTripIDs: { ledger()?.sharedTripIDs ?? [] }
        )
        policy.sendsDeletionMarks = true
        self.init(
            coordinator: coordinator, zone: .shared, coupleRitualsEnabled: { false },
            voiceMemoriesEnabled: voiceMemoriesEnabled, libraryWritePolicy: policy
        )
        // Which references can go is known only once the zone was read.
        coordinator.zoneIsComplete = false
        guard isOwner else {
            takesBackOwnPhotos = true
            coordinator.takeBackWriter = self
            return
        }
        takesOutLeftPhotos = true
        ownerRemovalScope = {
            guard let scope = ledger()?.scope else { return RemovalScope() }
            let stopped: [String] = scope.entries.compactMap { $0.value.shared ? nil : $0.key }
            return RemovalScope(epoch: scope.shareEpoch, ids: Set(stopped))
        }
    }

    private func seen(_ records: [SyncRecord]) -> [SyncRecord] {
        (coordinator.local as? FilteredLocalStore)?.visible(records) ?? records
    }

    /// Whether a pass has a picture to take out by now whose photo this person
    /// made private or deleted. It waits for reads of the own zone, and nothing
    /// else tells that they are done. Asked after each read.
    public func hasPictureToTakeOut() -> Bool {
        guard takesOutLeftPhotos else { return false }
        coordinator.notePicturesAhead()
        let left: Set<SyncRecordKey> = photosThatLeft()
        return coordinator.picturesAhead.keys.contains { (key: SyncRecordKey) -> Bool in
            coordinator.pending.pending(key)?.operation != .delete && mayTakeOutAhead(key)
                && (isPhotoDeleted(ofPicture: key) || left.contains(Self.photo(of: key)))
        }
    }

    /// What the question above and the pass both go by, so that no pass is
    /// asked for that then does nothing. The guest may have the same file in
    /// the zone; its picture stays.
    private func mayTakeOutAhead(_ key: SyncRecordKey) -> Bool {
        evidence.partnerPhotos[Self.photo(of: key).id] == nil && coordinator.isLeftBehind(key)
    }

    private func isPhotoDeleted(ofPicture key: SyncRecordKey) -> Bool { coordinator.local.record(for: Self.photo(of: key)) == nil }

    private static func photo(of picture: SyncRecordKey) -> SyncRecordKey {
        SyncRecordKey(.mediaItem, GuestZoneView.photo(ofPreview: picture.id))
    }

    /// Pictures of this person's that the zone has though their photo was
    /// deleted for good. The one thing taken out for a photo that is not here,
    /// and not because it is not: two complete reads of the own zone, begun
    /// after the picture was found, say so. A photo that comes back is shared
    /// as new, and its picture made and sent again.
    private func picturesOfDeletedPhotos() -> Set<SyncRecordKey> {
        guard takesOutLeftPhotos else { return [] }
        return Set(coordinator.picturesAhead.keys.filter { (key: SyncRecordKey) -> Bool in
            isPhotoDeleted(ofPicture: key) && mayTakeOutAhead(key)
        })
    }

    /// One whole pass over a zone that was read to its end, once this person
    /// shares with several people. It takes the whole library, previews
    /// included: what is no longer shared leaves, and
    /// what may be there and is not goes up. Only the ledger says that
    /// something leaves, never a record that is missing here
    /// (``picturesOfDeletedPhotos()`` asks the own zone).
    public func settleWholeZone(localRecords: [SyncRecord]) {
        coordinator.notePicturesAhead()
        refreshRemovals()
        takeBackPrivatePhotos()
        catchUp(localRecords: localRecords)
        releaseGuestHolds(localRecords)
        shareTrips(rule.libraryWritePolicy.ownerSharedTripIDs, localRecords: localRecords, keepingNewer: true)
    }

    /// As on a guest's Mac: what the zone dropped and is not shared any more
    /// may go there again once it is.
    private func releaseGuestHolds(_ localRecords: [SyncRecord]) {
        guard takesBackOwnPhotos, !coordinator.heldBackKeys.isEmpty else { return }
        let trips = Set(coordinator.state.allBaseKeys().filter { $0.type == .trip }.map(\.id))
        coordinator.releaseHolds(outside: SharingScopeResolver.includedKeys(
            scope: .selectedTrips(trips), records: seen(localRecords), voiceMemoriesEnabled: rule.voiceMemoriesEnabled))
    }

    /// What this person's own actions saved since the last pass: records
    /// written or changed, and records deleted, as the save notifications
    /// list them. Never pass what sync applied (a deletion from the zone
    /// takes a photo's memories with it on the phone too): only the person
    /// acted here. Parents go first, so words written together with what
    /// they rest on go up together.
    public func saved(_ saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>) {
        let liveSaved = saved.subtracting(deleted)
        let allowedPlaces = rule.libraryWritePolicy.isEnabled ? referencedPlaceKeys(for: liveSaved) : []
        inPass(allowedLibraryKeys: allowedPlaces) {
            for key in liveSaved.sorted(by: PhoneWriteRule.wordsFirst) {
                coordinator.localRecordChanged(key)
            }
            let sent = Set(rule.deletionsToSend(deleted, in: coordinator))
            func sendsInFlight(_ key: SyncRecordKey, depth: Int) -> Bool {
                guard depth < 8 else { return false }
                if sent.contains(key) { return true }
                guard let inFlight = coordinator.inFlightSaveRecord(for: key),
                      (!SyncCoordinator.isCoupleRitualKey(key) || rule.coupleRitualsEnabled),
                      (!key.type.isVoiceMemoryType || rule.voiceMemoriesEnabled),
                      (rule.isOwnWords(inFlight) || rule.isPhoneCoupleRitualWrite(inFlight)) else { return false }
                return rule.restsOn(inFlight).allSatisfy { (anchor: SyncRecordKey) -> Bool in
                    !deleted.contains(anchor) || sendsInFlight(anchor, depth: depth + 1)
                }
            }
            for key in deleted.sorted() {
                if sent.contains(key) {
                    coordinator.localRecordDeleted(key)
                    if takesBackOwnPhotos { coordinator.countAsDeletedByHand(key) }
                } else if !coordinator.isInZone(key) {
                    if coordinator.inFlightSaveRecord(for: key) != nil {
                        if sendsInFlight(key, depth: 0) {
                            coordinator.localRecordDeleted(key)
                        } else {
                            coordinator.discardUnsentSave(key)
                        }
                    } else {
                        // Never reached the zone: forget an unsent save.
                        coordinator.localRecordDeleted(key)
                    }
                }
            }
        }
    }

    /// After a fetch, and at launch: this person's own words on the phone
    /// that the zone lacks or holds in another version, and that the rule
    /// now lets out (a note about a day the zone did not hold when it was
    /// written, an edit made while sync was off), are queued. Like a
    /// reconcile, but it only ever sends: nothing missing on the phone is
    /// read as deleted. A copy stamped earlier than the zone's (a slow clock
    /// or an older store) is resolved as a conflict: the zone's words win on
    /// the phone and the phone's words are kept as an earlier version.
    public func catchUp(localRecords: [SyncRecord]) {
        let localRecords = seen(localRecords)
        let placeCandidates: Set<SyncRecordKey> = rule.libraryWritePolicy.isEnabled ? Set(localRecords.compactMap { record -> SyncRecordKey? in
            guard record.type == .mediaItem || record.type == .trip, coordinator.pending.pending(record.key) == nil else { return nil }
            if let base = coordinator.state.base(for: record.key),
               SyncCoordinator.comparable(record).digest == SyncCoordinator.comparable(base).digest { return nil }
            return record.key
        }) : []
        let allowedPlaces = referencedPlaceKeys(for: placeCandidates)
        inPass(allowedLibraryKeys: allowedPlaces) {
            let ordered = localRecords.sorted { (a: SyncRecord, b: SyncRecord) -> Bool in
                PhoneWriteRule.wordsFirst(a.key, b.key)
            }
            for record in ordered where (rule.isOwnWords(record) || rule.isPhoneCoupleRitualWrite(record) || rule.isPhoneLibraryCandidate(record))
                && (!SyncCoordinator.isCoupleRitualKey(record.key) || rule.coupleRitualsEnabled)
                && (!record.type.isVoiceMemoryType || rule.voiceMemoriesEnabled) {
                guard coordinator.pending.pending(record.key) == nil else { continue }
                if let base = coordinator.state.base(for: record.key) {
                    if SyncCoordinator.comparable(record).digest == SyncCoordinator.comparable(base).digest { continue }
                    if Self.isOlder(record, than: base) {
                        if rule.maySend(record, in: pass ?? coordinator), !coordinator.staysPrivateHere(base) {
                            coordinator.resolveOlderLocalCopy(record, against: base)
                        }
                        continue
                    }
                }
                coordinator.localRecordChanged(record.key)
            }
        }
    }

    /// At launch, before anything is fetched or read: words on a photo whose
    /// removal is still queued, written before the app was closed. A move of
    /// the photo that arrives before the first ``catchUp(localRecords:)``
    /// must not take them into the share.
    public func noteWordsWrittenBefore(localRecords: [SyncRecord]) {
        guard !coordinator.authorizedZoneRemovals.isEmpty else { return }
        for record in seen(localRecords) where record.type.spaces.contains(coordinator.space)
            && rule.isOwnWords(record) && !coordinator.isInZone(record.key) {
            coordinator.notePrivateWords(record)
        }
    }

    /// Owner-only explicit push of chosen trips and their `SharingScopeResolver`
    /// subgraph into `moments-shared`. Caller must include `tripIDs` in
    /// `libraryWritePolicy.ownerSharedTripIDs` beforehand. `keepingNewer`, for
    /// a pass that repeats: an older copy here never replaces the zone's.
    @discardableResult
    public func shareTrips(_ tripIDs: Set<String>, localRecords: [SyncRecord], keepingNewer: Bool = false) -> Set<SyncRecordKey> {
        guard case .shared = rule.zone, rule.libraryWritePolicy.isEnabled, rule.libraryWritePolicy.isOwner,
              coordinator.database == .privateDatabase, coordinator.space == .shared else { return [] }
        let targetTrips = tripIDs.intersection(rule.libraryWritePolicy.ownerSharedTripIDs)
        if keepingNewer, targetTrips.isEmpty { coordinator.releaseHolds(outside: []) }
        guard !targetTrips.isEmpty else { return [] }
        let restoring = !removedTrips.isDisjoint(with: targetTrips)
        if ownerRemovalScope == nil { removedTrips.subtract(targetTrips) }
        let eligible = seen(localRecords).filter {
            if $0.type == .mediaItem { return rule.isOwnMediaItem($0) }
            if $0.type == .previewAsset { return rule.hasValidPreviewAsset($0) }
            return true
        }
        let byKey = Dictionary(eligible.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let subgraph = SharingScopeResolver.includedKeys(scope: .selectedTrips(targetTrips), records: eligible, sharedDailyMomentIDs: [], coupleRitualsEnabled: rule.coupleRitualsEnabled, voiceMemoriesEnabled: rule.voiceMemoriesEnabled)
            .filter { $0.type != .milestoneDate && $0.type != .wishlistPlace && !($0.type == .timeCapsule && byKey[$0]?.fields["mediaID"] == nil) }
        // What left the zone stays out while the ledger here still calls it
        // shared: another device may have taken it out and know better. This
        // phone never puts it back by itself, not even when it was its own
        // removal that iCloud never answered. A pass that finds it no longer
        // shared ends that; shared again after it, it goes out as new.
        if keepingNewer { coordinator.releaseHolds(outside: subgraph) }
        var queued = Set<SyncRecordKey>()
        inPass(allowedLibraryKeys: subgraph) {
            for key in subgraph.sorted(by: PhoneWriteRule.wordsFirst) {
                if keepingNewer, let base = coordinator.state.base(for: key), let mine = byKey[key], Self.isOlder(mine, than: base) { continue }
                if coordinator.pending.pending(key)?.operation != .delete, let base = coordinator.state.base(for: key), let localRec = coordinator.local.record(for: key),
                   SyncCoordinator.comparable(localRec).digest == SyncCoordinator.comparable(base).digest { continue }
                coordinator.localRecordChanged(key)
                if coordinator.isQueuedToSave(key) { queued.insert(key) }
            }
        }
        // Revoke even records absent from this snapshot. With a provider,
        // leave the cached IDs intact until refresh compares the live scope.
        if restoring || !heldRemovalSaves.isEmpty || !coordinator.authorizedZoneRemovals.isEmpty {
            if ownerRemovalScope == nil && removedTrips.isEmpty && restoring {
                coordinator.cancelZoneRemovals(except: [])
                coordinator.updateRemovalLinks(.init(epoch: removalEpoch, byTrip: [:]))
            }
            refreshRemovals()
        }
        return queued
    }

    /// Owner-only explicit removal of chosen trips from `moments-shared` ONLY
    /// (never deletes locally or in `moments-own`), preserving partner photos/words,
    /// daily posts, standalone couple rituals, and shared references of remaining trips.
    @discardableResult
    public func unshareTrips(_ tripIDs: Set<String>, remainingSharedTripIDs: Set<String>, sharedDailyMomentIDs: Set<String> = []) -> Set<SyncRecordKey> {
        guard case .shared = rule.zone, rule.libraryWritePolicy.isEnabled, rule.libraryWritePolicy.isOwner,
              coordinator.database == .privateDatabase, coordinator.space == .shared, !tripIDs.isEmpty else { return [] }
        removedTrips.formUnion(tripIDs)
        removedTrips.subtract(remainingSharedTripIDs)
        return applyRemovals(removedTrips, remainingSharedTripIDs: remainingSharedTripIDs, sharedDailyMomentIDs: sharedDailyMomentIDs)
    }

    // Before the first fetch can replace a base, pin the version an older
    // writer had already queued for deletion. A link by itself proves nothing.
    private func restoreConfirmedDependencyVersions() {
        guard !coordinator.authorizedZoneRemovals.isEmpty else { return }
        var links = coordinator.removalLinks
        guard links.dependencyVersions == nil else { return }
        var versions = [SyncRecordKey: UInt64]()
        for keys in links.byTrip.values {
            for key in keys where key.type == .place || key.type == .tag || key.type == .userGroup {
                guard coordinator.authorizedZoneRemovals.contains(key),
                      coordinator.pending.pending(key)?.operation == .delete,
                      let base = coordinator.state.base(for: key) else { continue }
                versions[key] = SyncCoordinator.comparableDigest(base)
            }
        }
        guard !versions.isEmpty else { return }
        links.dependencyVersions = versions
        coordinator.updateRemovalLinks(links)
    }

    /// Photos the zone holds, or holds something of, that are here in no shared
    /// chapter. Only a photo that is here says so, never a missing one.
    private func photosThatLeft() -> Set<SyncRecordKey> {
        guard takesOutLeftPhotos else { return [] }
        var photos = Set<SyncRecordKey>()
        for key in coordinator.state.allBaseKeys() {
            if key.type == .mediaItem { photos.insert(key); continue }
            if let photo = coordinator.state.base(for: key)?.string("mediaID") { photos.insert(SyncRecordKey(.mediaItem, photo)) }
        }
        photos.formUnion(coordinator.pending.keys(for: .save).filter { $0.type == .mediaItem })
        photos.formUnion(coordinator.inFlightSaveRecords.map(\.key).filter { $0.type == .mediaItem })
        let shared: Set<String> = rule.libraryWritePolicy.ownerSharedTripIDs
        return photos.filter { (key: SyncRecordKey) -> Bool in
            guard let photo = coordinator.local.record(for: key),
                  coordinator.accounts.role(of: photo.string("ownerAccountID")) == .me else { return false }
            return photo.string("tripID").map(shared.contains) != true
        }
    }

    func isRemoving(tripID: String) -> Bool { removedTrips.contains(tripID) }

    func resetRemovalEvidence() {
        evidence = .init(epoch: removalEpoch)
        evidenceDirty = true
    }

    // Registration and dry runs do not count. Persist the first version
    // before handing it to the transport, once per outgoing batch.
    func recordDispatch(_ sending: [(SyncPendingChange, SyncRecord)]) throws {
        var next = evidence
        for (change, row) in sending {
            switch change.key.type {
            case .place, .tag, .userGroup:
                let digest = SyncCoordinator.comparableDigest(SyncSchema.sanitized(row))
                if var upload = next.uploads[change.key] {
                    if upload.learnedServerVersion != nil { continue }
                    upload.digests = (upload.digests ?? [upload.digest]).union([digest])
                    next.uploads[change.key] = upload
                } else {
                    let base = coordinator.state.base(for: change.key)
                    next.uploads[change.key] = .init(
                        sequence: change.sequence,
                        digest: digest,
                        digests: [digest],
                        hadBase: base != nil,
                        sourceVersion: base.map(SyncCoordinator.comparableDigest)
                    )
                }
            default: continue
            }
        }
        guard next.uploads != evidence.uploads else { return }
        try coordinator.state.savePhoneRemovalEvidence(next)
        evidence = next
        evidenceDirty = false
    }

    func flushRemovalEvidence() throws {
        // Dispatched versions are retained until deletion or an independent
        // replacement is resolved by a complete removal pass.
        guard evidenceDirty else { return }
        try coordinator.state.savePhoneRemovalEvidence(evidence)
        evidenceDirty = false
    }

    func recordRemovedPhoto(_ key: SyncRecordKey) {
        guard key.type == .mediaItem, let trip = coordinator.removalLinks.byTrip.first(where: { $0.value.contains(key) })?.key else { return }
        evidence.removedPhotos[key.id] = trip
        evidenceDirty = true
    }

    func recordConfirmedRemoval(_ key: SyncRecordKey) {
        guard key.type == .place || key.type == .tag || key.type == .userGroup else { return }
        evidence.cleanupIntents?[key] = nil
        evidence.uploads[key] = nil
        evidenceDirty = true
    }

    func recordSaveAcknowledged(_ key: SyncRecordKey) {
        guard evidence.cleanupIntents?[key] == nil,
              evidence.uploads[key]?.learnedServerVersion == nil,
              evidence.uploads.removeValue(forKey: key) != nil else { return }
        evidenceDirty = true
    }

    // A fetch or conflict can teach this phone a value it never dispatched.
    // Keep that boundary durable so a later retry cannot rebrand it as owner
    // first-upload evidence.
    func recordServerLearned(_ record: SyncRecord) {
        guard record.type == .place || record.type == .tag || record.type == .userGroup,
              var upload = evidence.uploads[record.key] else { return }
        let digest = SyncCoordinator.comparableDigest(record)
        guard !(upload.digests ?? [upload.digest]).contains(digest) else { return }
        upload.learnedServerVersion = digest
        evidence.uploads[record.key] = upload
        evidenceDirty = true
    }

    // Same checksum, two libraries. The partner parent deliberately never
    // becomes a base here. Remember its references across pages and restarts.
    func recordPartnerPhoto(_ row: SyncRecord, recordName: String) {
        evidence.partnerPhotos[row.id] = .init(recordName: recordName, placeID: row.string("placeID"))
        evidence.removedPhotos[row.id] = nil
        evidenceDirty = true
        if !removedTrips.isEmpty || !leftPhotos.isEmpty { inputsChanged = true }
    }

    func forgetPartnerPhoto(recordName: String) {
        guard let id = evidence.partnerPhotos.first(where: { $0.value.recordName == recordName })?.key else { return }
        evidence.partnerPhotos[id] = nil
        evidenceDirty = true
    }

    // Once a removal drains, unrelated edits must not rescan the zone.
    // A later upload or fetch of a removed chapter can reopen the work.
    func noteRemovalInput(_ key: SyncRecordKey, record: SyncRecord? = nil) {
        guard !inputsChanged, !removedTrips.isEmpty || !leftPhotos.isEmpty else { return }
        if !coordinator.authorizedZoneRemovals.isEmpty {
            inputsChanged = true
        } else if !coordinator.removalLinks.byTrip.isEmpty {
            // Only missing dependencies remain. A kept photo unrelated
            // to any outstanding link cannot change their ownership.
            if key.type == .mediaItem, let row = record ?? coordinator.local.record(for: key),
               let trip = row.string("tripID"), !removedTrips.contains(trip),
               !coordinator.removalLinks.byTrip.values.contains(where: { keys in
                   keys.contains(key) || row.string("placeID").map { keys.contains(SyncRecordKey(.place, $0)) } == true
               }) { return }
            inputsChanged = true
        } else if key.type == .trip {
            inputsChanged = removedTrips.contains(key.id)
        } else if key.type == .mediaItem || key.type == .collectionMemory,
                  let row = record ?? coordinator.local.record(for: key),
                  let id = row.string(key.type == .mediaItem ? "tripID" : "scopeKey") {
            inputsChanged = removedTrips.contains(id)
        } else if let record {
            // A late preview, memory or reply may be the only server row
            // left. Follow the same missing parents as applyRemovals.
            var frontier = record.anchorKeys()
            var seen = Set<SyncRecordKey>()
            while let parent = frontier.popLast() {
                guard seen.insert(parent).inserted, parent.type != .dailyMoment else { continue }
                if parent.type == .trip {
                    if removedTrips.contains(parent.id) { inputsChanged = true; return }
                } else if let row = coordinator.state.base(for: parent) ?? coordinator.local.record(for: parent) {
                    frontier.append(contentsOf: row.anchorKeys())
                }
            }
        }
    }

    public func refreshRemovals(force: Bool = true) {
        guard case .shared = rule.zone, rule.libraryWritePolicy.isEnabled, rule.libraryWritePolicy.isOwner,
              coordinator.database == .privateDatabase, coordinator.space == .shared else { return }
        let scope = ownerRemovalScope?() ?? RemovalScope(epoch: removalEpoch, ids: removedTrips)
        let ids = scope.ids
        guard force || inputsChanged || ids != removedTrips || scope.epoch != removalEpoch || (needsCompleteRead && coordinator.zoneIsComplete) else { return }
        inputsChanged = false
        removalEpoch = scope.epoch
        removedTrips = ids
        leftPhotos = photosThatLeft()
        // What hung off a photo that is gone from the zone already still has
        // to go: only the link kept with the removal says so.
        let unfinished: Set<SyncRecordKey> = coordinator.removalLinks.byTrip[Self.leftTripID] ?? []
        if evidence.epoch != removalEpoch {
            let before = evidence
            resetRemovalEvidence()
            evidence.removedPhotos = before.removedPhotos.filter { $0.value == Self.leftTripID }
            evidence.cleanupIntents = before.cleanupIntents?.filter { unfinished.contains($0.key) }
            evidence.uploads = before.uploads.filter { unfinished.contains($0.key) }
        }
        if !evidence.removedPhotos.isEmpty {
            let retained = evidence.removedPhotos.filter { ids.contains($0.value) || (takesOutLeftPhotos && $0.value == Self.leftTripID) }
            if retained.count != evidence.removedPhotos.count {
                evidence.removedPhotos = retained
                evidenceDirty = true
            }
        }
        let isLeaving: Bool = !leftPhotos.isEmpty || !unfinished.isEmpty || !picturesOfDeletedPhotos().isEmpty
        if ids.isEmpty, !isLeaving {
            needsCompleteRead = false
            heldRemovalSaves.removeAll()
            if ownerRemovalScope != nil {
                coordinator.cancelZoneRemovals(except: [])
                coordinator.updateRemovalLinks(.init(epoch: removalEpoch, byTrip: [:]))
            }
            return
        }
        let leaving: Set<String> = isLeaving ? ids.union([Self.leftTripID]) : ids
        _ = applyRemovals(leaving, remainingSharedTripIDs: rule.libraryWritePolicy.ownerSharedTripIDs, sharedDailyMomentIDs: [])
    }

    private func applyRemovals(_ tripIDs: Set<String>, remainingSharedTripIDs: Set<String>, sharedDailyMomentIDs: Set<String>) -> Set<SyncRecordKey> {
        inputsChanged = false
        needsCompleteRead = !coordinator.zoneIsComplete
        if needsCompleteRead { coordinator.waitedForWholeZone = true }
        removalGraphBuilds += 1
        let bases = coordinator.orderedBaseKeys().compactMap { coordinator.state.base(for: $0) }
        let baseByKey = Dictionary(uniqueKeysWithValues: bases.map { ($0.key, $0) })
        let pendingSaveKeys = coordinator.pending.keys(for: .save)
        let flying = coordinator.inFlightSaveRecords
        var graph = baseByKey
        for record in flying where graph[record.key] == nil { graph[record.key] = record }
        for key in pendingSaveKeys where graph[key] == nil { graph[key] = coordinator.local.record(for: key) }

        // A child can arrive after its parent was removed. Restore missing
        // links for traversal only. Only server bases can be deleted.
        var frontier = Array(graph.values)
        while let record = frontier.popLast() {
            for key in record.anchorKeys() where graph[key] == nil && key.type != .dailyMoment {
                if key.type == .trip {
                    graph[key] = SyncRecord(type: .trip, id: key.id)
                } else if key.type == .mediaItem && evidence.partnerPhotos[key.id] != nil {
                    continue
                } else if let parent = coordinator.local.record(for: key) {
                    graph[key] = parent
                    frontier.append(parent)
                }
            }
        }
        for id in tripIDs where graph[SyncRecordKey(.trip, id)] == nil {
            graph[SyncRecordKey(.trip, id)] = SyncRecord(type: .trip, id: id)
        }
        // Follow the desired move for positive references, but also retain
        // the old edges for cleanup. A pending move out of A keeps its
        // preview and place. A move into A must never upload to that trip.
        let server = Array(graph.values)
        let old = coordinator.removalLinks
        var links = old.byTrip.filter { tripIDs.contains($0.key) && (old.epoch == removalEpoch || $0.key == Self.leftTripID) }
        // Turning a move into a zone-only delete replaces its pending save.
        // Preserve that move on subsequent passes while the server still
        // has the old parent and the owner still has the new one.
        for (trip, keys) in links {
            for key in keys where key.type == .mediaItem && coordinator.authorizedZoneRemovals.contains(key) {
                guard let base = baseByKey[key], base.string("tripID") != trip,
                      let source = old.moveSources?[key.id], source == SyncCoordinator.comparableDigest(base),
                      let local = coordinator.local.record(for: key), local.string("tripID") == trip,
                      rule.isOwnMediaItem(local) else { continue }
                graph[key] = local
            }
        }
        for record in flying { graph[record.key] = record }
        for key in pendingSaveKeys {
            if let local = coordinator.local.record(for: key) { graph[key] = local }
        }
        for key in leftPhotos {
            // One in a chapter that leaves goes with that chapter.
            guard var photo = graph[key], photo.string("tripID").map(tripIDs.contains) != true else { continue }
            photo.setReference("tripID", Self.leftTripID)
            graph[key] = photo
        }
        let combined = Array(graph.values)
        let effectiveRemaining = remainingSharedTripIDs.union(combined.filter { $0.type == .trip }.map(\.id)).subtracting(tripIDs)
        func scopeKeys(_ trips: Set<String>, in records: [SyncRecord], daily: Set<String> = []) -> Set<SyncRecordKey> {
            SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: records, sharedDailyMomentIDs: daily, coupleRitualsEnabled: true, voiceMemoriesEnabled: true)
        }
        let partnerPhotos = Set((bases + combined).compactMap { (r: SyncRecord) -> String? in
            r.type == .mediaItem && coordinator.accounts.role(of: r.fields["ownerAccountID"]?.stringValue) != .me ? r.id : nil
        }).union(evidence.partnerPhotos.keys)
        let partnerPhotoMems = Set(combined.compactMap { (r: SyncRecord) -> String? in
            r.type == .memory && (r.fields["mediaID"]?.stringValue.map { partnerPhotos.contains($0) } ?? false) ? r.id : nil
        })
        // Remember the version even when a newer one disqualifies it.
        // A second refresh while the old photo is still present must not
        // turn the replacement into a fresh deletion candidate.
        var versions = old.dependencyVersions ?? [:]
        if old.epoch != removalEpoch { versions = versions.filter { old.byTrip[Self.leftTripID]?.contains($0.key) == true } }
        var referenced = Set<SyncRecordKey>()
        func isProtected(_ r: SyncRecord) -> Bool {
            if r.type == .place || r.type == .tag || r.type == .userGroup {
                referenced.insert(r.key)
                if baseByKey[r.key] == nil, let upload = evidence.uploads[r.key], versions[r.key] == nil {
                    versions[r.key] = upload.digest
                }
                if let upload = evidence.uploads[r.key], upload.hadBase == true,
                   versions[r.key] == nil, let source = upload.sourceVersion {
                    versions[r.key] = source
                }
                if let base = baseByKey[r.key] {
                    let digest = SyncCoordinator.comparableDigest(base)
                    if let upload = evidence.uploads[r.key], upload.hadBase == false,
                       versions[r.key] == nil,
                       upload.sourceVersion == nil,
                       !(upload.digests ?? [upload.digest]).contains(digest) {
                        // A colliding partner record cannot become its own
                        // proof of ownership for a first upload.
                        return true
                    }
                    if let intent = evidence.cleanupIntents?[r.key] {
                        if digest == intent || evidence.uploads[r.key].map({ ($0.digests ?? [$0.digest]).contains(digest) }) == true {
                            versions[r.key] = digest
                        } else {
                            return true
                        }
                    }
                    if let expected = versions[r.key], expected != digest,
                       evidence.uploads[r.key].map({ ($0.digests ?? [$0.digest]).contains(digest) }) != true { return true }
                    versions[r.key] = digest
                }
            }
            if r.type == .previewAsset, let media = r.string("mediaID"),
               baseByKey[SyncRecordKey(.mediaItem, media)] == nil,
               evidence.removedPhotos[media] == nil, baseByKey[r.key] != nil {
                // It came before its photo, or the photo is not to come.
                guard mayTakeOutAhead(r.key) else { return true }
            }
            switch r.type {
            case .dailyMoment, .dailyReply, .dailyReaction, .milestoneDate, .wishlistPlace: return true
            case .timeCapsule where r.fields["mediaID"] == nil: return true
            case .mediaItem: return partnerPhotos.contains(r.id)
            default:
                return !coordinator.accounts.canEdit(r)
                    || (r.fields["mediaID"]?.stringValue.map { partnerPhotos.contains($0) } ?? false)
                    || (r.fields["memoryID"]?.stringValue.map { partnerPhotoMems.contains($0) } ?? false)
            }
        }
        var keep = scopeKeys(effectiveRemaining, in: combined, daily: sharedDailyMomentIDs)
        if !partnerPhotos.isEmpty {
            // A partner photo stays even if its parent chapter leaves. Keep
            // the place chain, tags and groups that photo still references.
            for photo in evidence.partnerPhotos.values {
                for id in PhoneWriteRule.placeChain(startingAt: photo.placeID, lookup: { graph[$0] }) {
                    keep.insert(SyncRecordKey(.place, id))
                }
            }
            for row in combined where row.string("mediaID").map(partnerPhotos.contains) == true {
                if let tag = row.string("tagID") { keep.insert(SyncRecordKey(.tag, tag)) }
                if let group = row.string("groupID") { keep.insert(SyncRecordKey(.userGroup, group)) }
            }
            let partnerGraph = combined.filter { $0.type != .mediaItem || partnerPhotos.contains($0.id) }
            keep.formUnion(scopeKeys(tripIDs, in: partnerGraph).filter { $0.type != .trip && $0.type != .collectionMemory })
        }
        if let intents = evidence.cleanupIntents {
            for (key, _) in intents where coordinator.zoneIsComplete && keep.contains(key) {
                evidence.cleanupIntents?[key] = nil
                evidenceDirty = true
            }
            for (key, original) in intents where !keep.contains(key) {
                guard let base = baseByKey[key] else { continue } // Unknown is unresolved, never proof to forget.
                let digest = SyncCoordinator.comparableDigest(base)
                let known = evidence.uploads[key].map { ($0.digests ?? [$0.digest]).contains(digest) } ?? false
                if coordinator.zoneIsComplete && digest != original && !known {
                    evidence.cleanupIntents?[key] = nil
                    evidenceDirty = true
                }
            }
        }
        let sent = Set(flying.map(\.key))
        let relevant = Set((server + combined).compactMap { record -> String? in
            switch record.type {
            case .trip: return baseByKey[record.key] == nil && !sent.contains(record.key) ? nil : record.id
            case .mediaItem: return record.string("tripID")
            case .collectionMemory where record.string("scopeRaw") == "trip": return record.string("scopeKey")
            default: return nil
            }
        }).union(pendingSaveKeys.filter { $0.type == .trip }.map(\.id))
        var dropAll = Set<SyncRecordKey>()
        for id in tripIDs.intersection(relevant) {
            var candidates = scopeKeys([id], in: combined)
            if !flying.isEmpty || !pendingSaveKeys.isEmpty { candidates.formUnion(scopeKeys([id], in: server)) }
            candidates.subtract(keep)
            candidates = candidates.filter { key in
                guard let record = baseByKey[key] ?? graph[key] else { return false }
                return !isProtected(record)
            }
            dropAll.formUnion(candidates)
            let known = candidates.filter { key in
                if baseByKey[key] != nil || sent.contains(key) { return true }
                return coordinator.pending.hasPendingSave(key) && evidence.uploads[key] != nil
            }
            if !known.isEmpty { links[id, default: []].formUnion(known) }
        }
        for id in Array(links.keys) {
            let retained = links[id, default: []].filter { key in
                if keep.contains(key) { return false }
                // Older queues linked even unsent dependencies. Only keep a
                // link backed by a version or rebuilt from this pass's graph.
                if key.type == .place || key.type == .tag || key.type == .userGroup {
                    guard versions[key] != nil || evidence.uploads[key] != nil || evidence.cleanupIntents?[key] != nil else { return false }
                    referenced.insert(key)
                }
                if let record = baseByKey[key] { return !isProtected(record) }
                return true // The first upload can still be acknowledged after restart.
            }
            links[id] = retained.isEmpty ? nil : retained
            dropAll.formUnion(retained)
        }
        // Persist the intent before the removal link, authorization and
        // pending delete. It remains authoritative through unknown bases.
        for key in dropAll where key.type == .place || key.type == .tag || key.type == .userGroup {
            if evidence.cleanupIntents == nil { evidence.cleanupIntents = [:] }
            if evidence.cleanupIntents?[key] == nil,
               let digest = baseByKey[key].map(SyncCoordinator.comparableDigest)
                ?? evidence.uploads[key]?.digest {
                evidence.cleanupIntents?[key] = digest
                evidenceDirty = true
            }
        }
        // Only an actual save converted to a delete can override a kept
        // server parent. A stale phone copy alone is never evidence of a move.
        var moveSources = [String: UInt64]()
        for key in dropAll where key.type == .mediaItem {
            guard let base = baseByKey[key], let row = graph[key],
                  let trip = row.string("tripID"), links[trip]?.contains(key) == true,
                  base.string("tripID") != trip, rule.isOwnMediaItem(row) else { continue }
            moveSources[key.id] = SyncCoordinator.comparableDigest(base)
        }
        versions = versions.filter { referenced.contains($0.key) }
        coordinator.updateRemovalLinks(.init(epoch: removalEpoch, byTrip: links,
                                             moveSources: moveSources.isEmpty ? nil : moveSources,
                                             dependencyVersions: versions.isEmpty ? nil : versions))
        heldRemovalSaves = needsCompleteRead ? dropAll.intersection(pendingSaveKeys) : []
        for key in pendingSaveKeys where dropAll.contains(key) {
            coordinator.discardUnsentSave(key)
        }
        guard coordinator.zoneIsComplete else { return [] }
        let dropBase = dropAll.union(picturesOfDeletedPhotos()).filter { baseByKey[$0] != nil }
        coordinator.cancelZoneRemovals(except: dropBase)
        return coordinator.removeFromSharedZoneOnly(dropBase)
    }

    private func referencedPlaceKeys(for candidateKeys: Set<SyncRecordKey>) -> Set<SyncRecordKey> {
        var allowed = Set<SyncRecordKey>()
        for key in candidateKeys where key.type == .mediaItem {
            guard let media = coordinator.local.record(for: key), rule.isOwnMediaItem(media) else { continue }
            if let held = coordinator.zoneRecord(for: key), coordinator.accounts.role(of: held.fields["ownerAccountID"]?.stringValue) != .me { continue }
            switch rule.zone {
            case .circle: continue
            case .own(let belongs): guard coordinator.isInZone(key) || belongs(media) else { continue }
            case .shared:
                guard let tripID = media.fields["tripID"]?.stringValue else { continue }
                let tripKey = SyncRecordKey(.trip, tripID)
                let tripQueued = (candidateKeys.contains(tripKey) || coordinator.isQueuedToSave(tripKey)) && coordinator.local.record(for: tripKey) != nil
                guard coordinator.isInZone(tripKey) || (rule.libraryWritePolicy.isOwner && rule.libraryWritePolicy.ownerSharedTripIDs.contains(tripID) && tripQueued) else { continue }
            }
            for placeID in PhoneWriteRule.placeChain(startingAt: media.fields["placeID"]?.stringValue, lookup: coordinator.local.record(for:)) { allowed.insert(SyncRecordKey(.place, placeID)) }
        }
        return allowed
    }

    private static func isOlder(_ record: SyncRecord, than base: SyncRecord) -> Bool {
        let field = record.type.spec.stampField
        guard let mine = record.fields[field]?.dateValue,
              let zones = base.fields[field]?.dateValue else { return false }
        return mine < zones
    }

    private func inPass(allowedLibraryKeys: Set<SyncRecordKey> = [], _ work: () -> Void) {
        pass = PassZoneView(coordinator, allowedLibraryKeys: allowedLibraryKeys)
        defer { pass = nil }
        work()
    }
}

/// The coordinator's zone copy, with its days and places read once.
private final class PassZoneView: SyncZoneCopy {
    private unowned let coordinator: SyncCoordinator
    private let allowedLibraryKeys: Set<SyncRecordKey>
    private lazy var days: Set<String> = coordinator.zoneDayKeys()
    private lazy var places: Set<String> = coordinator.zonePlaceNoteKeys()
    private lazy var photos: ZonePhotoIndex = coordinator.zonePhotoIndex()

    init(_ coordinator: SyncCoordinator, allowedLibraryKeys: Set<SyncRecordKey> = []) {
        self.coordinator = coordinator
        self.allowedLibraryKeys = allowedLibraryKeys
    }

    func isInZone(_ key: SyncRecordKey) -> Bool { coordinator.isInZone(key) }
    func zoneRecord(for key: SyncRecordKey) -> SyncRecord? { coordinator.zoneRecord(for: key) }
    func isQueuedToSave(_ key: SyncRecordKey) -> Bool { coordinator.isQueuedToSave(key) }
    func zoneDayKeys() -> Set<String> { days }
    func zonePlaceNoteKeys() -> Set<String> { places }
    func zonePhotoIndex() -> ZonePhotoIndex { photos }
    func localRecord(for key: SyncRecordKey) -> SyncRecord? { coordinator.localRecord(for: key) }
    func isLeavingZone(tripID: String) -> Bool { coordinator.isLeavingZone(tripID: tripID) }
    func queuedRecord(for key: SyncRecordKey) -> SyncRecord? { coordinator.queuedRecord(for: key) }
    func queuedSaveRecords() -> [SyncRecord] { coordinator.queuedSaveRecords() }
    func isPassAllowedLibraryKey(_ key: SyncRecordKey) -> Bool { allowedLibraryKeys.contains(key) }
}
