// high-risk: the own zone: what goes into each person's own zone, and which spaces each record type may reach
import Foundation

// Each person's own zone (iPhone plan, stage 2).
//
// Next to the shared zone, each person gets a zone in their own iCloud
// private database that only their own devices read and write. It holds the
// person's own library, so their iPhone sees what their Mac sees. What goes
// in follows one sentence: whatever rests on a photo goes where the photo
// goes. The other person's photos, and everything resting on them (this
// person's own words on them included), reach this person's devices only
// through the shared zone. So when they leave the share they leave every
// device, a new one included, and none of their photos, or anything on
// them, is left behind in this person's iCloud. (Links the other person
// made on this person's photos, such as a tag on one, and the tag itself,
// go with this person's photo; their words on it travel only through the
// shared zone, own-zone design note 3.2.)
//
// Face data will live only in the own zone (AGENTS.md, Privacy): face record
// types list only `.own` in ``SyncRecordType/spaces``.

/// The iCloud spaces Moments syncs into.
public enum SyncSpace: String, Sendable, CaseIterable, Codable {
    /// The zone the inviter shares with the partner, in the inviter's
    /// private database.
    case shared
    /// One person's own zone, in their own private database. Only their own
    /// devices use it.
    case own
    /// Previews of one person's own photos, in their own private database:
    /// a zone of its own, because the sync engine downloads every asset in a
    /// zone it syncs, and a phone should fetch these one at a time.
    case ownPreviews
    /// A per-circle shared zone (`moments-circle-<uuid>`), in the circle
    /// creator's private database (shared via a zone-wide `CKShare`).
    /// Only daily-sharing record types (`CircleMeta`, `DailyMoment`,
    /// `DailyReply`, `DailyReaction`) may ever enter this space.
    case circle
}

extension SyncRecordType {
    /// Where records of this type may ever go. Every type answers here, with
    /// no default, so a new type has to say where it may go: face types list
    /// `.own` only; library chapters, photos, memories, comments and people
    /// never list `.circle`. ``OwnZoneScope`` and ``SyncWireNames`` follow it.
    public var spaces: Set<SyncSpace> {
        switch self {
        case .previewAsset:
            return [.shared, .ownPreviews]
        case .place, .tag, .trip, .mediaItem, .memory, .memoryRevision, .mediaTag, .favorite, .placeOverride,
             .userGroup, .userGroupItem, .photoNote, .placeNote, .collectionMemory, .comment,
             .memoryStamp, .timeCapsule, .milestoneDate, .wishlistPlace, .voiceMemory:
            return [.shared, .own]
        case .person, .peopleGroup, .knownPlaceBook, .faceObservation:
            return [.own]
        case .circleMeta:
            return [.circle]
        case .dailyMoment, .dailyReply, .dailyReaction:
            return [.shared, .circle]
        }
    }
}

/// What a device can tell about one record and its own zone.
public enum OwnZoneVerdict: Equatable, Sendable {
    case belongs
    case excluded
    /// Not decidable from the record and what it rests on: something it rests
    /// on is not on this device (yet), or it is a place or tag, which belongs
    /// only while something in the zone points at it (that needs the whole
    /// library, see ``OwnZoneScope/includedKeys(records:)``).
    case undecided
}

/// Which records belong in this device's person's own zone.
///
/// - Photos: the person's own (``SyncSchema`` `ownerAccountID`).
/// - Trips: every trip except the other person's (``othersTrips``). The
///   person's own photo in one of the other person's trips is still theirs;
///   its trip reference then points at a trip that only the shared zone has.
/// - Chapters and other groups: the person's own (`ownerAccountID`).
/// - Words and choices (memories, notes, comments, favorites, place names,
///   kept versions): the person's own, and only while everything they rest
///   on is in the zone too (words about a whole trip rest on the trip).
///   So the person's words on the other person's photo or trip, or a reply
///   to the other person's comment, stay out: they go where the other
///   person's record goes.
/// - Links on a photo (a tag on it, its place in a chapter): while what they
///   rest on is in the zone, whoever made them.
/// - Places and tags: only while something in the zone points at them (a
///   place's parents with it). One that exists only because of the other
///   person's photos stays out.
/// - Previews: never in the own zone; previews of photos in it go to the
///   own preview zone (``previewKeys(records:ownKeys:)``).
public struct OwnZoneScope: Sendable {
    public let accounts: SyncAccountMap
    /// The other person's trips as this device knows them. On the
    /// inviter's devices none (until trips get an owner in stage 3). On the
    /// partner's devices the trips that came from the shared zone (all of
    /// them are the inviter's), together with
    /// ``receivedTrips(records:accounts:)``. A partner's device must wait
    /// for a complete fetch of the shared zone before working out the
    /// scope, or the other person's trips would look like its own.
    public let othersTrips: Set<String>
    /// Gates V13 couple ritual record types (`MemoryStamp`, `TimeCapsule`).
    /// Defaults to `false` so zero V13 records enter `.own` while the flag is off.
    public let coupleRitualsEnabled: Bool
    /// Gates V14 voice memory record types (`VoiceMemory`).
    /// Defaults to `false` so zero V14 records enter `.own` while the flag is off.
    public let voiceMemoriesEnabled: Bool

    /// This person's words about chapters of people whose guest they are
    /// (``BroughtByOthers/wordsAboutHosts``). No other zone has them.
    public let wordsAboutHosts: Set<String>

    public init(
        accounts: SyncAccountMap,
        othersTrips: Set<String> = [],
        wordsAboutHosts: Set<String> = [],
        coupleRitualsEnabled: Bool = false,
        voiceMemoriesEnabled: Bool = false
    ) {
        self.accounts = accounts
        self.othersTrips = othersTrips
        self.wordsAboutHosts = wordsAboutHosts
        self.coupleRitualsEnabled = coupleRitualsEnabled
        self.voiceMemoriesEnabled = voiceMemoriesEnabled
    }

    // MARK: The whole library (a Mac)

    /// The keys of `records` that belong in the own zone.
    public func includedKeys(records: [SyncRecord]) -> Set<SyncRecordKey> {
        var byKey: [SyncRecordKey: SyncRecord] = [:]
        byKey.reserveCapacity(records.count)
        for record in records { byKey[record.key] = record }
        var memo: [SyncRecordKey: OwnZoneVerdict] = [:]
        memo.reserveCapacity(records.count)
        let lookup = { (key: SyncRecordKey) -> SyncRecord? in byKey[key] }

        var included = Set<SyncRecordKey>()
        var places: [String] = []
        var tags = Set<String>()
        for record in records where !Self.pulledIn.contains(record.type) {
            guard verdict(for: record, lookup: lookup, memo: &memo) == .belongs else { continue }
            included.insert(record.key)
            switch record.type {
            case .mediaItem, .placeOverride:
                if let place = record.fields["placeID"]?.stringValue { places.append(place) }
            case .mediaTag:
                if let tag = record.fields["tagID"]?.stringValue { tags.insert(tag) }
            default:
                break
            }
        }
        // A place with the places it lies in (a spot's area and city).
        while let id = places.popLast() {
            let key = SyncRecordKey(.place, id)
            guard let place = byKey[key], included.insert(key).inserted else { continue }
            if let parent = place.fields["parentID"]?.stringValue { places.append(parent) }
        }
        for id in tags where byKey[SyncRecordKey(.tag, id)] != nil {
            included.insert(SyncRecordKey(.tag, id))
        }
        return included
    }

    /// Previews of the photos in the own zone: what the own preview zone
    /// holds. `ownKeys` is ``includedKeys(records:)`` over the same records.
    public func previewKeys(records: [SyncRecord], ownKeys: Set<SyncRecordKey>) -> Set<SyncRecordKey> {
        var keys = Set<SyncRecordKey>()
        for record in records where record.type == .previewAsset {
            guard let media = record.fields["mediaID"]?.stringValue else { continue }
            if ownKeys.contains(SyncRecordKey(.mediaItem, media)) { keys.insert(record.key) }
        }
        return keys
    }

    // MARK: One record (a device that only pushes)

    /// Whether one record belongs in the own zone, looking up what it rests
    /// on with `lookup` (this device's library). A phone asks this before it
    /// sends anything to the own zone; it gives the same answer as
    /// ``includedKeys(records:)`` whenever it answers `.belongs` or
    /// `.excluded`.
    public func verdict(for record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?) -> OwnZoneVerdict {
        var memo: [SyncRecordKey: OwnZoneVerdict] = [:]
        return verdict(for: record, lookup: lookup, memo: &memo)
    }

    /// Belong only while an included record points at them.
    static let pulledIn: Set<SyncRecordType> = [.place, .tag]

    /// What a kept version can be a version of: every type with authored
    /// text (``SyncMerger`` keeps the losing words of any of them). Its
    /// `memoryID` names the record by ID only. These types' IDs are UUIDs,
    /// so one record at most has the ID; were two to share one, the first
    /// found in this order would decide.
    static let revisedTypes: [SyncRecordType] = [.memory, .photoNote, .placeNote, .collectionMemory, .comment]

    /// One record being decided: what it rests on, how far through that
    /// list the walk is, and the answer so far.
    private struct Pending {
        let key: SyncRecordKey
        let anchors: [[SyncRecordKey]]
        var next = 0
        var result = OwnZoneVerdict.belongs
        /// Something it rests on was still being decided (a loop of
        /// replies): the answer then holds only for this walk.
        var looped = false
    }

    /// What a record's own fields decide, before what it rests on: a final
    /// answer, or the things it rests on.
    private enum Start {
        case decided(OwnZoneVerdict)
        case restsOn([[SyncRecordKey]])
    }

    private func start(_ record: SyncRecord) -> Start {
        if !record.type.spaces.contains(.own) { return .decided(.excluded) }
        if SyncCoordinator.isCoupleRitualKey(record.key) && !coupleRitualsEnabled { return .decided(.excluded) }
        if record.type.isVoiceMemoryType && !voiceMemoriesEnabled { return .decided(.excluded) }
        if Self.pulledIn.contains(record.type) { return .decided(.undecided) }
        if !isThisPersons(record) { return .decided(.excluded) }
        guard let anchors = restsOn(record) else { return .decided(.excluded) }
        return .restsOn(anchors)
    }

    /// Walks what the record rests on without recursion, so a long chain of
    /// replies cannot exhaust the stack, and the answer does not depend on
    /// the order records are asked about. A loop (a reply chain that comes
    /// back to itself) is undecided wherever the walk enters it; only
    /// answers that hold for every walk are remembered in `memo`.
    private func verdict(
        for record: SyncRecord,
        lookup: (SyncRecordKey) -> SyncRecord?,
        memo: inout [SyncRecordKey: OwnZoneVerdict]
    ) -> OwnZoneVerdict {
        if let known = memo[record.key] { return known }
        var stack: [Pending] = []
        var onStack = Set<SyncRecordKey>()
        // The answer just finished for the record on top, handed down.
        var handed: (verdict: OwnZoneVerdict, looped: Bool)

        func open(_ record: SyncRecord) -> (verdict: OwnZoneVerdict, looped: Bool)? {
            switch start(record) {
            case .decided(let verdict):
                memo[record.key] = verdict
                return (verdict, false)
            case .restsOn(let anchors):
                stack.append(Pending(key: record.key, anchors: anchors))
                onStack.insert(record.key)
                return nil
            }
        }

        if let decided = open(record) { return decided.verdict }
        handed = (.belongs, false)
        var fresh = true
        while var top = stack.popLast() {
            if !fresh {
                // The anchor just decided.
                switch handed.verdict {
                case .excluded: top.result = .excluded
                case .undecided:
                    top.result = .undecided
                    top.looped = top.looped || handed.looped
                case .belongs: break
                }
            }
            fresh = false
            if top.result != .excluded, top.next < top.anchors.count {
                let candidates: [SyncRecordKey] = top.anchors[top.next]
                top.next += 1
                stack.append(top)
                guard let anchor = candidates.lazy.compactMap(lookup).first else {
                    // Not on this device (yet).
                    handed = (.undecided, false)
                    continue
                }
                if let known = memo[anchor.key] {
                    handed = (known, false)
                } else if onStack.contains(anchor.key) {
                    handed = (.undecided, true)
                } else if let decided = open(anchor) {
                    handed = decided
                } else {
                    fresh = true
                }
                continue
            }
            onStack.remove(top.key)
            // With today's anchors every loop is one of replies, which comes
            // out the same from any start, so no test tells this apart from
            // remembering every answer. It keeps the answer right should
            // anchors ever make a loop's answer depend on where the walk
            // starts.
            let looped: Bool = top.result == .undecided && top.looped
            if !looped { memo[top.key] = top.result }
            handed = (top.result, looped)
        }
        return handed.verdict
    }

    /// Whether the record itself is this person's, before what it rests on.
    private func isThisPersons(_ record: SyncRecord) -> Bool {
        switch record.type {
        case .mediaItem, .userGroup:
            return accounts.role(of: record.fields["ownerAccountID"]?.stringValue) == .me
        case .milestoneDate:
            return accounts.role(of: record.fields["createdByAccountID"]?.stringValue) == .me
        case .wishlistPlace:
            return accounts.role(of: record.fields["proposedByAccountID"]?.stringValue) == .me
        case .trip:
            return !othersTrips.contains(record.id)
        case .mediaTag, .userGroupItem:
            // Links: anyone's, decided by what they rest on.
            return true
        case .memory, .memoryRevision, .favorite, .placeOverride, .photoNote, .placeNote, .collectionMemory, .comment,
             .person, .peopleGroup, .knownPlaceBook, .faceObservation,
             .memoryStamp, .timeCapsule, .voiceMemory:
            return accounts.canEdit(record)
        case .place, .tag, .previewAsset, .circleMeta, .dailyMoment, .dailyReply, .dailyReaction:
            return false
        }
    }

    /// Each entry is one thing the record rests on, as the keys it may be
    /// (a kept version names its record by ID only). Nil when a field the
    /// record cannot do without is empty.
    private func restsOn(_ record: SyncRecord) -> [[SyncRecordKey]]? {
        func ref(_ field: String) -> String? { record.fields[field]?.stringValue }
        func one(_ type: SyncRecordType, _ field: String) -> [[SyncRecordKey]]? {
            ref(field).map { (id: String) -> [[SyncRecordKey]] in [[SyncRecordKey(type, id)]] }
        }
        switch record.type {
        case .memory, .favorite, .photoNote, .mediaTag, .faceObservation, .voiceMemory:
            return one(.mediaItem, "mediaID")
        case .userGroupItem:
            guard let media = ref("mediaID"), let group = ref("groupID") else { return nil }
            return [[SyncRecordKey(.mediaItem, media)], [SyncRecordKey(.userGroup, group)]]
        case .placeOverride:
            // Per photo, or (with no photo) the person's name for a place.
            return ref("mediaID").map { (id: String) -> [[SyncRecordKey]] in [[SyncRecordKey(.mediaItem, id)]] } ?? []
        case .comment:
            guard var anchors = one(.memory, "memoryID") else { return nil }
            if let parent = ref("parentCommentID") { anchors.append([SyncRecordKey(.comment, parent)]) }
            return anchors
        case .memoryStamp:
            return one(.memory, "memoryID")
        case .timeCapsule:
            // Photo-attached capsule rests on its photo; standalone capsule rests on nothing.
            return ref("mediaID").map { (id: String) -> [[SyncRecordKey]] in [[SyncRecordKey(.mediaItem, id)]] } ?? []
        case .collectionMemory:
            // Words about a whole trip rest on the trip; words about a day
            // rest on nothing.
            guard ref("scopeRaw") == "trip", !wordsAboutHosts.contains(record.id) else { return [] }
            return one(.trip, "scopeKey")
        case .memoryRevision:
            guard let id = ref("memoryID") else { return nil }
            let types: [SyncRecordType] = Self.revisedTypes
            return [types.map { (type: SyncRecordType) -> SyncRecordKey in SyncRecordKey(type, id) }]
        case .mediaItem, .trip, .userGroup, .placeNote, .place, .tag, .previewAsset,
             .person, .peopleGroup, .knownPlaceBook,
             .circleMeta, .dailyMoment, .dailyReply, .dailyReaction,
             .milestoneDate, .wishlistPlace:
            return []
        }
    }

    // MARK: Helpers

    /// Trips holding the other person's photos: on the partner's devices,
    /// trips of the inviter's. Works from the library alone, so it also
    /// holds while the shared zone's state is being rebuilt. Only for the
    /// partner's devices: on the inviter's, every trip is his until the
    /// partner can share trips of her own (stage 3, which adds an owner to
    /// trips), and right after he stops sharing a trip her photos are still
    /// in it for a moment, which would make his own trip look like hers.
    public static func receivedTrips(records: [SyncRecord], accounts: SyncAccountMap) -> Set<String> {
        var trips = Set<String>()
        var holding = Set<String>()
        for record in records {
            switch record.type {
            case .trip:
                trips.insert(record.id)
            case .mediaItem:
                let owner: SyncAuthorRole = accounts.role(of: record.fields["ownerAccountID"]?.stringValue)
                // An account neither person has (one removed from the
                // share) does not make a trip the other person's.
                if owner == .partner, let trip = record.fields["tripID"]?.stringValue { holding.insert(trip) }
            default:
                break
            }
        }
        return holding.intersection(trips)
    }

    /// Records in the own zone that do not belong there, whoever wrote them:
    /// only this person's devices write the own zone, so the Mac deletes
    /// them from the zone (never from the library) when it checks the zone
    /// against the scope.
    public static func strays(zoneKeys: some Sequence<SyncRecordKey>, included: Set<SyncRecordKey>) -> [SyncRecordKey] {
        zoneKeys.filter { (key: SyncRecordKey) -> Bool in !included.contains(key) }.sorted()
    }
}
