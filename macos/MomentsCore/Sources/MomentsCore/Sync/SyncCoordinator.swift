// high-risk: sharing: the local records as the sync layer sees them, and what is sent
import Foundation

/// The app's local database as the sync layer sees it. Records are in their
/// local spelling (`local-me` for this device's person).
///
/// The Mac app implements it over SwiftData; tests use ``InMemorySyncLocalStore``.
public protocol SyncLocalStore: AnyObject {
    func record(for key: SyncRecordKey) -> SyncRecord?
    /// Optional bulk live lookup for a large scope addition. Missing results
    /// still go through record(for:) and no result survives the queue pass.
    func livePhotos(ids: [String]) -> [SyncRecord]
    /// Insert or update from the server. Must not report the write back as a
    /// local change (the coordinator would send it again).
    func apply(_ record: SyncRecord)
    /// The server deleted the record. Delete it locally without reporting
    /// it. Returns what left the library: the record, unless the app keeps
    /// it (this person's own photo, a place or tag their photos use, a
    /// chapter they made), and what the app deletes with it (a photo's
    /// memories with their earlier versions, a memory's earlier versions).
    @discardableResult
    func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey>
    /// Insert or update from the server and report whether the record is now
    /// present locally. Defaults to calling ``apply(_:)`` then ``record(for:)``.
    func applyCheckingPresence(_ incoming: SyncRecord) -> Bool
}

public extension SyncLocalStore {
    func livePhotos(ids: [String]) -> [SyncRecord] { [] }

    func applyCheckingPresence(_ incoming: SyncRecord) -> Bool {
        apply(incoming)
        return record(for: incoming.key) != nil
    }
}

/// One pending change's CloudKit record name for `CKSyncEngine` registration,
/// computed without reading local records or encoding wire payloads.
public enum PendingRecordRegistration: Equatable, Sendable {
    case save(recordName: String)
    case delete(recordName: String)
}

/// One change ready for the server, in the wire spelling.
public enum SyncOutgoing: Equatable, Sendable {
    case save(SyncRecord, recordName: String, systemFields: Data?, change: SyncPendingChange)
    case delete(SyncRecordType, recordName: String, change: SyncPendingChange)

    public var change: SyncPendingChange {
        switch self {
        case .save(_, _, _, let change), .delete(_, _, let change): return change
        }
    }
}

/// Glue between the local store, the pending queue, the merge rules and
/// whatever talks to the server (`CKSyncEngine` in the app, an in-memory
/// server in tests). It holds no CloudKit types, so it is the same on Mac and
/// on a future iPhone app.
///
/// Both devices filter what they send through ``updateSharedKeys(_:)``: the
/// owner's set comes from the trips they chose, the partner's from the trips
/// that arrived in the shared zone, so neither sends the rest of their own
/// library. Owner saves wait for the first scope decision.
public final class SyncCoordinator {
    /// What the shared zone's coordinator asks of this person's own zone.
    public struct OwnZoneView {
        /// The own zone's version of a record, as this device last saw it.
        public let version: (SyncRecordKey) -> SyncRecord?
        public let completedReads: () -> Int
        public let knowsOnlyPart: () -> Bool
        /// Whether the own zone's record of a photo could not be read.
        public var isUnread: (SyncRecordKey) -> Bool = { _ in false }
        /// Whether iCloud just answered that there is no own zone to wait for.
        public var isMissing: () -> Bool = { false }

        public init(version: @escaping (SyncRecordKey) -> SyncRecord?, completedReads: @escaping () -> Int, knowsOnlyPart: @escaping () -> Bool) {
            self.version = version
            self.completedReads = completedReads
            self.knowsOnlyPart = knowsOnlyPart
        }
    }

    /// Joins one library's two zones on one device (``ownZone``), or parts
    /// them: each then goes by itself, as before the own zone had a say.
    public static func join(shared: SyncCoordinator, own: SyncCoordinator, enabled: Bool = true) {
        guard enabled else { shared.ownZone = nil; own.sharedZoneVersion = nil; own.theirCopyWaits = nil; return }
        shared.ownZone = OwnZoneView(
            version: { [weak own] in own?.state.base(for: $0) },
            completedReads: { [weak own] in own?.completedReads ?? 0 },
            knowsOnlyPart: { [weak own] in own?.knowsOnlyPart == true }
        )
        shared.ownZone?.isUnread = { [weak own] in own?.unreadPhotos.contains($0) == true }
        own.sharedZoneVersion = { [weak shared] in shared?.state.base(for: $0) }
        own.theirCopyWaits = { [weak shared] in shared?.waitingCopies.contains($0) == true }
    }

    public let accounts: SyncAccountMap
    public let state: SyncStateStore
    public let database: SyncDatabaseScope
    /// Which sync space this coordinator talks to (`.shared`, `.own`, or
    /// `.ownPreviews`). Any record whose ``SyncRecordType/spaces`` leaves out
    /// this space is refused at every send, reconcile, scope and fetch entry.
    public let space: SyncSpace
    public let scaleEnabled: Bool
    public private(set) var pending: SyncPendingQueue
    let local: SyncLocalStore
    private let now: () -> Date
    private var pendingDirty = false
    private var pendingMustFlushImmediately = false
    private var pendingDrainedSinceFlush = 0
    private var lastPendingFlushAt: Date?
    private(set) var pendingFlushWriteCount = 0
    static let pendingThrottleMinCount = 500
    static let pendingThrottleMaxDrained = 3_000
    static let pendingThrottleInterval: TimeInterval = 2.0
    /// Optional custom wire record-name builder (for example
    /// ``OwnZoneRecordName/make(type:wireID:key:)`` in `.own` / `.ownPreviews`).
    private let recordNameBuilder: ((SyncRecordType, String) -> String)?
    /// On a device that syncs multiple zones into one library: returns true
    /// when another zone still holds `key`, so a deletion fetched from this
    /// zone keeps the local record until ``settleDroppedAfterFetch(wasDeleted:)``
    /// decides whether it left the library or is held back from this zone.
    public var otherZonesHold: ((SyncRecordKey) -> Bool)?
    /// For the owner's shared zone: this person's own zone's version of `key`
    /// as this device last saw it. It says what was changed here when the
    /// shared zone brings a record of theirs for the first time.
    public var ownZoneVersion: ((SyncRecordKey) -> SyncRecord?)?
    /// For the shared zone, while this person's own zone syncs here too: the
    /// own zone alone says when a private photo of theirs joins the share
    /// (``keepsPrivatePlace(_:against:)``, ``waitsForOwnZone(_:deleting:)``). Nil
    /// without one: the shared zone is then all there is to go by.
    public var ownZone: OwnZoneView?
    /// Whether the transport has yet to read the own zone in its current pass.
    /// Until it has, no save of this person's photos, or of what hangs off
    /// them, goes into the shared zone. Removals do not wait for this.
    public var ownZoneUnreadInPass: (() -> Bool)?
    /// For the own zone: the shared zone's version of `key` as this device
    /// last saw it. It says where a photo was before the own zone had it.
    public var sharedZoneVersion: ((SyncRecordKey) -> SyncRecord?)?
    /// For the own zone: whether the shared zone remembers the other person's
    /// record of the same file (``theirCopies``). When this person's own copy
    /// joins theirs on another device, the own zone drops it: the photo then
    /// stays here, and becomes theirs (``takeOverTheirCopies()``).
    var theirCopyWaits: ((SyncRecordKey) -> Bool)?
    /// How often this zone was read to its end in this session
    /// (``noteCompletedRead()``).
    public private(set) var completedReads = 0
    /// A refused save brought one record of this zone without what changed
    /// around it: words, say, without the move of their photo.
    public private(set) var knowsOnlyPart = false
    /// Where the other zone looks this one up when it runs in another engine.
    weak var placeBoard: PlaceBoard?
    /// Photos whose record in this zone could not be read, by the last listing
    /// of it. They may have moved: only they wait, not the whole library.
    public var unreadPhotos = Set<SyncRecordKey>() {
        didSet { if space == .own, unreadPhotos != oldValue { placeBoard?.noteUnread(unreadPhotos) } }
    }
    /// How often the own zone had been read when a save was queued here. Words
    /// and the first save of a photo wait for the next read.
    private var queuedAtRead: [SyncRecordKey: Int] = [:]
    /// The photo of this person's that a queued record hangs off. A large
    /// queue is looked through for every batch, and the library is slow. Asked
    /// anew after each read and reconcile: the photo may be deleted by then.
    private var ownPhotoKeys: [SyncRecordKey: SyncRecordKey] = [:]
    private var ownPhotoKeysRead = 0
    /// Photos the shared zone has elsewhere than this library, and how often
    /// the own zone had been read then. Nothing of them leaves the shared
    /// zone until the next such read: the move may be on its way.
    private var unsettledPlaces: [SyncRecordKey: Int] = [:]
    /// Records dropped by this zone during the current fetch while another
    /// zone held them; settled by ``settleDroppedAfterFetch(wasDeleted:)``.
    /// Held back like ``heldBackKeys`` until then. On disk before the server
    /// versions go: a fetch may stop partway, and what it took out must not
    /// look new here after a restart.
    private var droppedDuringFetch = Set<SyncRecordKey>()
    /// What this zone took out could not be read back. It is not nothing:
    /// until the next look at the library, no record that this zone is not
    /// known to have goes out.
    private var dropsUnread = false
    /// What is shared only through a trip this zone dropped: a photo added to
    /// it since, its place, a note about the trip.
    private var restsOnDropped = Set<SyncRecordKey>()
    /// Whether this zone dropped a trip at all, and whether it did since
    /// ``restsOnDropped`` was worked out.
    private var hasDroppedTrips = false
    private var droppedTripSinceScope = false
    /// Records dropped by this zone while another zone holds them, held back
    /// from being re-uploaded to this zone across relaunches.
    public private(set) var heldBackKeys: Set<SyncRecordKey>
    private var heldBackDirty = false
    /// Everything this zone dropped that is still in the library.
    public var droppedKeys: Set<SyncRecordKey> { heldBackKeys.union(droppedDuringFetch) }
    /// Tells of a record the moment this zone drops it, before the fetch ends.
    public var onDropped: ((SyncRecordKey) -> Void)?
    /// For the shared zone: whether this person's own zone dropped `key`, so
    /// another of their devices really deleted it.
    public var ownZoneDropped: ((SyncRecordKey) -> Bool)?
    /// Persisted keys explicitly authorized for removal from the owner's `.shared` zone.
    public private(set) var authorizedZoneRemovals: Set<SyncRecordKey>
    private var authorizedZoneRemovalsDirty = false
    /// What belongs in the shared zone. Nil means the resolver has not run yet.
    public private(set) var sharedKeys: Set<SyncRecordKey>?
    /// Changes to records outside the shared set, checked again on the next
    /// ``updateSharedKeys(_:)`` (a new memory on a shared photo is outside
    /// the set until the set is recomputed).
    private var deferred = Set<SyncRecordKey>()
    // A destination resolved during the scope pass can make the snapshot
    // used by the immediately following reconciliation stale.
    private var appliedMoves = Set<SyncRecordKey>()
    /// The last resolved scope plus direct additions on its selected anchors.
    private var scopeKeys: Set<SyncRecordKey>?
    // Partial restore decisions can authorize edits but must never seed
    // the first full exit diff, which needs all the recovered bases.
    private var restoringKeys: Set<SyncRecordKey>?
    private var ownerSaveKeys: Set<SyncRecordKey>? { restoringKeys ?? scopeKeys }
    private var keyOnlyScope = false
    // Keep only the resolver inputs, never a second copy of the words or assets.
    // A missing or ambiguous key cannot authorize a replacement. The next
    // full scope resolution rebuilds these inputs from the new relationships.
    private var resolvedLinks: [SyncRecordKey: [String: SyncValue]]?

    private static func scopeLinks(_ record: SyncRecord) -> [String: SyncValue] {
        // Collection and place scopes are scalar fields, unlike schema links.
        var links = record.fields.filter { field in
            field.key == "scopeRaw" || field.key == "scopeKey" || field.key == "placeKey"
        }
        for field in record.type.spec.references { links[field.name] = record[field.name] }
        return links
    }

    // Only the snapshot can nominate a path. At each boundary its edges
    // must still exist in the live store, including reverse links (a place
    // is shared because a shared photo points at it, not vice versa).
    private enum Witness: Hashable {
        case target(SyncRecordKey), day(String), placeName(String)
    }
    private var witnesses: [Witness: [SyncRecordKey]] = [:]
    private var phaseRows: [SyncRecordKey: SyncRecord]?

    private func liveRow(_ key: SyncRecordKey) -> SyncRecord? {
        if let row = phaseRows?[key] { return row }
        guard let row = local.record(for: key), row.key == key else { return nil }
        phaseRows?[key] = row
        return row
    }

    private func indexWitnesses(_ row: SyncRecord) {
        func add(_ field: String, _ make: (String) -> Witness) {
            if let id = row.string(field) { witnesses[make(id), default: []].append(row.key) }
        }
        switch row.type {
        case .mediaItem:
            add("localDayKey", Witness.day)
            add("placeID") { .target(SyncRecordKey(.place, $0)) }
        case .place:
            add("name") { .placeName(SharingScopeResolver.placeNoteKey($0)) }
            add("parentID") { .target(SyncRecordKey(.place, $0)) }
        case .mediaTag: add("tagID") { .target(SyncRecordKey(.tag, $0)) }
        case .userGroupItem: add("groupID") { .target(SyncRecordKey(.userGroup, $0)) }
        default: break
        }
    }

    private func matchesResolvedScope(_ record: SyncRecord, directAddition: Bool = false) -> Bool {
        guard let resolvedLinks else { return true }
        var visiting = Set<SyncRecordKey>()
        func belongs(_ row: SyncRecord) -> Bool {
            guard !isIgnored(row.key), visiting.insert(row.key).inserted else { return false }
            defer { visiting.remove(row.key) }
            if let expected = resolvedLinks[row.key] {
                if row.type.spec.ownership != .shared && expected != Self.scopeLinks(row) { return false }
            } else if !directAddition || row.key != record.key {
                // A partner photo or memory fetched since the key-only pass
                // may anchor a new reply. Never select the fetched row itself
                // or let a fetch nominate a trip.
                guard keyOnlyScope, row.key != record.key, row.type == .mediaItem || row.type == .memory,
                      sharedKeys?.contains(row.key) == true, let base = state.base(for: row.key),
                      Self.scopeLinks(base) == Self.scopeLinks(row) else { return false }
            }

            func follows(_ type: SyncRecordType, _ id: String?) -> Bool {
                guard let id, let parent = liveRow(SyncRecordKey(type, id)) else { return false }
                return belongs(parent)
            }
            func witnessed(_ link: Witness, by matches: (SyncRecord) -> Bool) -> Bool {
                for key in witnesses[link] ?? [] {
                    if let current = liveRow(key), matches(current), belongs(current) { return true }
                }
                return false
            }

            // Exhaustive counterpart of SharingScopeResolver.includedKeys.
            // Roots must also have been selected in the resolved snapshot.
            switch row.type {
            case .trip, .milestoneDate, .wishlistPlace:
                return true
            case .dailyMoment, .dailyReply, .dailyReaction:
                return dailyBelongsToZone?(row) == true
            case .mediaItem:
                return follows(.trip, row.string("tripID"))
            case .place:
                return witnessed(.target(row.key)) {
                    $0.string($0.type == .place ? "parentID" : "placeID") == row.id
                }
            case .tag, .userGroup:
                let field = row.type == .tag ? "tagID" : "groupID"
                return witnessed(.target(row.key)) { $0.string(field) == row.id }
            case .placeOverride:
                if let media = row.string("mediaID") { return follows(.mediaItem, media) }
                return follows(.place, row.string("placeID"))
            case .timeCapsule:
                return row.string("mediaID").map { follows(.mediaItem, $0) } ?? true
            case .memory, .previewAsset, .photoNote, .mediaTag, .favorite, .userGroupItem, .voiceMemory:
                return follows(.mediaItem, row.string("mediaID"))
            case .comment, .memoryStamp:
                return follows(.memory, row.string("memoryID"))
            case .memoryRevision:
                // Multiple live parent types are ambiguous even if only one is shared.
                let parents = row.anchorKeys().compactMap(liveRow)
                return parents.count == 1 && belongs(parents[0])
            case .collectionMemory:
                switch row.string("scopeRaw") {
                case "trip": return follows(.trip, row.string("scopeKey"))
                case "day":
                    guard let day = row.string("scopeKey") else { return false }
                    return witnessed(.day(day)) { $0.string("localDayKey") == day }
                default: return follows(.photoNote, row.string("sourceNoteID"))
                }
            case .placeNote:
                if follows(.photoNote, row.string("sourceNoteID")) { return true }
                guard let name = row.string("placeKey") else { return false }
                return witnessed(.placeName(name)) { $0.string("name").map(SharingScopeResolver.placeNoteKey) == name }
            case .person, .peopleGroup, .knownPlaceBook, .faceObservation, .circleMeta:
                return false
            }
        }
        return belongs(record)
    }

    /// Whether this Mac holds the whole zone as of its last fetch. While a
    /// fetch is under way, or before the first one after launch, the
    /// partner's Mac takes nothing out of the zone by scope: a photo or a
    /// note whose trip or photo has not arrived yet would look as if it had
    /// left. It starts cleared on the partner's Mac; the app clears it when
    /// a fetch starts and sets it when a fetch is done without errors.
    ///
    /// While this device has refused records for their format, or needs an
    /// update (``formats``), the zone is not all here either, whatever the
    /// app set: a refused record would look as if it had left the zone (the
    /// catch-up after a restore would take it off this device).
    public var zoneIsComplete: Bool {
        get {
            guard fetchedWholeZone else { return false }
            guard let formats else { return true }
            return !formats.needsUpdate && !formats.hasRefusedRecords
        }
        set { fetchedWholeZone = newValue }
    }
    private var fetchedWholeZone: Bool
    /// Set when a scope update on the partner's Mac left things in place
    /// because ``zoneIsComplete`` was not set; the app tidies again once it
    /// is.
    public var waitedForWholeZone = false
    /// For a device that only pushes (the planned iPhone app; iOS plan,
    /// section 5.3): the records it may send or delete. Anything else it
    /// receives and keeps but never queues, even when this device's copy
    /// differs from the zone's (it came in through the device's other zone,
    /// say); a deletion of it stays on this device. Words a conflict keeps
    /// as an earlier version go out when the record they come from may.
    /// Such a device never calls ``reconcile(localRecords:)`` or
    /// ``updateSharedKeys(_:)``. Nil, as on the Mac: whatever the person may
    /// edit is sent.
    public var pushOnly: ((SyncRecord) -> Bool)?
    /// An unverified destination must neither collect local saves during
    /// catch-up nor consume a previously queued save while offline.
    public var holdLocalSave: ((SyncRecordKey) -> Bool)?
    /// Words still being written on this device. They are queued as any change
    /// and stay in the queue until their box is left.
    public var unfinishedWords: UnfinishedWords?
    /// Delete-specific guard for push-only devices (`PhoneSyncWriter`), keeping
    /// local deletes of library records blocked even when Stage-3 saves are allowed.
    public var pushOnlyDelete: ((SyncRecord) -> Bool)?
    // Re-evaluate once per server batch, after installing all returned bases.
    weak var removalWriter: PhoneSyncWriter?
    private var removalLinksDirty = false
    private(set) lazy var removalLinks = state.loadPhoneRemovalLinks()
        ?? SyncStateStore.PhoneRemovalLinks(epoch: 0, byTrip: [:])

    func updateRemovalLinks(_ links: SyncStateStore.PhoneRemovalLinks) {
        guard links != removalLinks else { return }
        removalLinks = links
        removalLinksDirty = true
    }

    private func forgetRemovalLink(_ key: SyncRecordKey) {
        guard removalWriter != nil else { return }
        if removalLinks.dependencyVersions?.removeValue(forKey: key) != nil {
            if removalLinks.dependencyVersions?.isEmpty == true { removalLinks.dependencyVersions = nil }
            removalLinksDirty = true
        }
        if key.type == .mediaItem, removalLinks.moveSources?.removeValue(forKey: key.id) != nil {
            if removalLinks.moveSources?.isEmpty == true { removalLinks.moveSources = nil }
            removalLinksDirty = true
        }
        for trip in Array(removalLinks.byTrip.keys) where removalLinks.byTrip[trip]?.remove(key) != nil {
            if removalLinks.byTrip[trip]?.isEmpty == true { removalLinks.byTrip[trip] = nil }
            removalLinksDirty = true
        }
    }

    func cancelZoneRemovals(except keys: Set<SyncRecordKey>) {
        for key in authorizedZoneRemovals.subtracting(keys) { discardPending(key) }
    }
    /// Optional zone-membership predicate for standalone daily records
    /// (`.dailyMoment` in `.shared` or `.circle`, `.circleMeta` in `.circle`)
    /// when ``sharedKeys`` is active. Defaults to `nil` (fail-closed) so
    /// friend-circle daily records can never join `moments-shared`, and vice
    /// versa.
    public var dailyBelongsToZone: ((SyncRecord) -> Bool)?
    /// Optional predicate for feature-gated record keys that must be ignored
    /// while their feature flag is off: never fetched into `state.base` or
    /// `local`, never sent, and never deleted from the server even if an
    /// earlier session with the flag on stored a base entry.
    public var ignoresKey: ((SyncRecordKey) -> Bool)?
    /// Whether V13 couple-ritual records (`.memoryStamp`, `.timeCapsule`, …)
    /// and the `moments.capsule.openedIDs` decision are active on this
    /// coordinator. Defaults to `false` (fail-closed) so callers that do not
    /// opt in never send, fetch, or delete couple-ritual keys.
    public var coupleRitualsEnabled: () -> Bool = { false }
    /// Whether V14 voice-memory records (`.voiceMemory`) are active on this
    /// coordinator. Defaults to `false` (fail-closed) so callers that do not
    /// opt in never send, fetch, or delete voice-memory keys.
    public var voiceMemoriesEnabled: () -> Bool = { false }

    private func isIgnored(_ key: SyncRecordKey) -> Bool {
        if Self.isCoupleRitualKey(key), !coupleRitualsEnabled() { return true }
        if key.type.isVoiceMemoryType, !voiceMemoriesEnabled() { return true }
        return ignoresKey?(key) == true
    }
    /// Set by ``PhoneSyncWriter``: refuses ``reconcile(localRecords:)`` and
    /// ``updateSharedKeys(_:)``, treats deletions reaching
    /// ``localRecordDeleted(_:)`` as hand deletions (skipping `letGo`), leaves
    /// a delete tombstone when an in-flight save is deleted, re-checks
    /// ``pushOnly`` when a batch leaves, and preserves queued local words if a
    /// fetched deletion cascades through SwiftData.
    public internal(set) var isPhoneMode = false
    /// Saves handed out by ``outgoingBatch(limit:now:markInFlight:)`` in phone
    /// mode that have not settled yet, with the local record sent so a hand
    /// deletion while the first save is on its way leaves a delete tombstone.
    private var savesInFlight: [SyncRecordKey: (sequence: Int, record: SyncRecord)] = [:]
    private var ownerShare: Bool { !isPhoneMode && database == .privateDatabase && space == .shared }
    /// Whether first uploads are recorded until they are answered. On the
    /// partner's Mac only their own photos: where a photo is decides what on
    /// it is private.
    private var recordsFirstSaves: Bool { ownerShare || (!isPhoneMode && database == .sharedDatabase && space == .shared) }
    // Keep only identity and version evidence for selected first uploads.
    // Once excluded, evidence travels with the durable queue until resolved.
    private var firstSaves: [SyncRecordKey: SyncPendingQueue.FirstWrite] = [:]
    // What `first-saves.json` holds, so a restart still knows what was sent.
    private var writtenFirstSaves: [SyncRecordKey: SyncPendingQueue.FirstWrite] = [:]
    // First saves the library had lost, brought back by a fetch after a scope
    // pass. That pass could not place them, so the next one compares them.
    private var recoveredFirstSaves = Set<SyncRecordKey>()
    /// What must be on disk before a batch may leave and could not be
    /// written. `atDispatch`: only the next real batch can show it is over.
    private var unwrittenSendRecord: (error: any Error, atDispatch: Bool)?
    /// Why changes wait here although iCloud could take them: this device's
    /// disk. Nil when nothing waits, or once that write went through.
    public var sendBlockedByDisk: (any Error)? { pending.isEmpty ? nil : unwrittenSendRecord?.error }
    // Queued deletes that may have reached the server without an answer:
    // those of an earlier launch, and those handed out in this one.
    private var maybeSentDeletes = Set<SyncRecordKey>()
    /// Deletes the queue on disk names. In the owner's share only these may
    /// leave: after a restart, the zone's news of any other one would read as
    /// deleted elsewhere and take the record out of this library.
    private var savedDeletes = Set<SyncRecordKey>()
    // A read started before a zone-only removal can finish after it. Keep
    // the removed versions for this session, separate from durable work.
    private struct RemovedWrite {
        let write: SyncPendingQueue.FirstWrite
        let changeTag: String?
        let systemFields: Data?

        init(_ write: SyncPendingQueue.FirstWrite, base: SyncStateStore.BaseEntry?) {
            self.write = write
            changeTag = base?.recordChangeTag
            systemFields = changeTag == nil ? base?.systemFields : nil
        }

        func differs(from tag: String?, fields: Data?) -> Bool {
            if let changeTag { return tag.map { $0 != changeTag } ?? false }
            // Transports without a separate tag encode it in their system fields.
            guard let systemFields, let fields else { return false }
            return fields != systemFields
        }
    }
    private var removedWrites: [SyncRecordKey: RemovedWrite] = [:]
    // Versions from elsewhere merged into the library on their way out of
    // the share. They leave the zone only once ``librarySaved()`` says so.
    private var unsavedExitMerges: [SyncRecordKey: SyncPendingQueue.FirstWrite.Version] = [:]
    private var exitedSaves: [SyncRecordKey: SyncPendingQueue.FirstWrite] {
        get { ownerShare ? pending.exitedWrites ?? [:] : [:] }
        set {
            pending.exitedWrites = newValue.isEmpty ? nil : newValue
            pendingDirty = true
            pendingMustFlushImmediately = true
        }
    }
    /// The zone's device list and sync format (``SyncDeviceRegistry``).
    /// When set, nothing leaves unless it ``SyncDeviceRegistry/maySend``,
    /// every save leaves stamped with the format it is written in, and a
    /// record in a format this build cannot read is refused rather than
    /// applied (``fetched(_:recordName:systemFields:)`` and
    /// ``saveConflicted(_:serverRecord:recordName:systemFields:)`` return
    /// nil, and ``SyncDeviceRegistry/needsUpdate`` is then set). The device
    /// entries themselves go to the registry, not through here.
    public var formats: SyncDeviceRegistry?

    /// The trips the saved settings share, for the time before the first
    /// scope after launch and while catching up after a restore (no scope is
    /// worked out then). The settings are the account's, one folder above
    /// the engine's own.
    private lazy var savedScope: SharingScope = state.loadAccountSettings().scope

    public init(
        accounts: SyncAccountMap,
        state: SyncStateStore,
        database: SyncDatabaseScope,
        space: SyncSpace = .shared,
        local: SyncLocalStore,
        recordNameBuilder: ((SyncRecordType, String) -> String)? = nil,
        scaleEnabled: Bool? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.accounts = accounts
        self.state = state
        self.database = database
        self.space = space
        self.local = local
        self.recordNameBuilder = recordNameBuilder
        self.scaleEnabled = scaleEnabled ?? state.scaleEnabled
        self.now = now
        self.pending = state.loadPending()
        self.maybeSentDeletes = Set(pending.keys(for: .delete))
        self.savedDeletes = maybeSentDeletes
        self.heldBackKeys = state.loadHeldBackKeys()
        let dropped = state.loadDropped()
        // With a server version still here, the drop was not saved whole and
        // the fetch brings it again, or the record is back in the zone.
        self.droppedDuringFetch = dropped.keys.filter { !state.hasBase(for: $0) }
        // Nobody else sees the own zone, and a drop there means deleted.
        self.dropsUnread = dropped.unread && space != .own
        self.authorizedZoneRemovals = state.loadAuthorizedZoneRemovals()
        if space == .shared {
            self.writtenFirstSaves = state.loadFirstSaves()
            // A server version means the answer, or a fetch, already came.
            self.firstSaves = writtenFirstSaves.filter { !state.hasBase(for: $0.key) }
            self.keptWords = state.loadKeptWords()
            self.savedKeptWords = keptWords
            self.sameFileAsTheirs = state.loadSameFileAsTheirs()
            self.savedSameFileAsTheirs = sameFileAsTheirs
            self.theirCopies = state.loadTheirCopies()
            for (key, copy) in theirCopies {
                if copy.isLanding { interruptedLandings.insert(key) }
                if copy.takenAt != nil { takenCopies.insert(key) }
                if copy.takenAt == nil || copy.isLanding { waitingCopies.insert(key) }
            }
        }
        // After a restore the owner's Mac, too, knows the zone only once it
        // has fetched it again.
        self.fetchedWholeZone = database == .privateDatabase && !state.isCatchingUpAfterRestore
        self.hasDroppedTrips = droppedKeys.contains { $0.type == .trip }
        self.droppedTripSinceScope = hasDroppedTrips
    }

    private func enqueuePendingSave(_ key: SyncRecordKey) {
        if let resolvedLinks {
            guard resolvedLinks[key] != nil, let live = liveRow(key), accounts.canEdit(live),
                  matchesResolvedScope(live) else { return }
        }
        if authorizedZoneRemovals.remove(key) != nil { authorizedZoneRemovalsDirty = true }
        photosWithPrivateWords.remove(key)
        removalWriter?.noteRemovalInput(key)
        if space == .shared, let ownZone {
            ownPhotoKeys[key] = nil
            if !pending.hasPendingSave(key) { queuedAtRead[key] = ownZone.completedReads() }
        }
        pending.enqueueSave(key)
        pendingDirty = true
        pendingMustFlushImmediately = true
    }

    private func enqueuePendingDelete(_ key: SyncRecordKey) {
        pending.enqueueDelete(key)
        pendingDirty = true
        pendingMustFlushImmediately = true
    }

    /// A fresh parent in the remaining selection supersedes the exit.
    /// An unknown destination is held until scope resolves it: a scope pass
    /// does, and brings what is ``usedByOthersPhotos(sharedTrips:)``. A
    /// version changed elsewhere is merged into the library first and leaves
    /// once that is saved.
    private func settleExit(_ server: SyncRecord, inPassWith used: Set<SyncRecordKey>? = nil) -> Bool {
        let key = server.key
        guard let sent = exitedSaves[key] else { return false }
        let anchors = anchorKeys(of: server)
        // The old trip can still be selected after the local photo moved
        // away. Only a destination we never sent proves a remote move.
        let destination = anchors.first
        let changedParent = !sent.knows(anchor: destination)
        let editable = accounts.canEdit(server) && !isOnOthersPhoto(server)
        // The server and the owner may both have moved this photo since
        // dispatch. Resolve tripID before letting a fetch restore membership,
        // just as the conflict path does with no acknowledged common base.
        var restore = changedParent && editable && anchors.contains { scopeKeys?.contains($0) == true }
        // Then the zone's copy leaves, as it does when a fetch came first.
        let stays = changedParent && local.record(for: key).map { staysWhereItIsHere($0, server: server, sent: sent) } == true
        if stays {
            restore = false
        } else if restore, key.type == .mediaItem, let mine = local.record(for: key) {
            let winner = SyncMerger.merge(base: nil, local: mine, server: server).merged
            restore = winner["tripID"] == server["tripID"]
        }
        if restore {
            exitedSaves[key] = nil
            deferred.remove(key)
            if pending.pending(key)?.operation == .delete { discardPending(key) }
            return false
        }
        let echo = scopeKeys != nil && editable && sent.removalRefused != true
            && sent.matches(anchor: destination, digest: Self.comparableDigest(SyncSchema.sanitized(server)))
        if !echo || used?.contains(key) == true {
            if pending.pending(key)?.operation == .delete { discardPending(key) }
            let unplaced = changedParent && !stays && !(used != nil && isOutsideTheShare(destination))
            if !echo, !unplaced { mergeExit(server, sent: sent) }
        } else if pending.pending(key) == nil {
            if used == nil, Self.pulledInTypes.contains(key.type) {
                // ``librarySaved()`` looks at the other person's photos once
                // for all of them, not once per record.
                unsavedExitMerges[key] = exitVersion(server)
            } else {
                enqueuePendingDelete(key)
            }
        }
        return true
    }

    private func exitVersion(_ record: SyncRecord) -> SyncPendingQueue.FirstWrite.Version {
        .init(anchor: anchorKeys(of: record).first, digest: Self.comparableDigest(SyncSchema.sanitized(record)))
    }

    /// Whether a record changed elsewhere may be merged here and then leave
    /// the zone: this person may change it, the library still has it (when
    /// deleted here, the zone may hold the only copy of someone's words),
    /// and it is not the other person's photo or anything on one.
    private func canMergeExit(_ server: SyncRecord) -> Bool {
        let key = server.key
        guard scopeKeys?.contains(key) == false, exitedSaves[key]?.removalRefused != true, !isIgnored(key),
              accounts.canEdit(server), !isOnOthersPhoto(server),
              let mine = local.record(for: key), accounts.canEdit(mine),
              !lostWhatItHangsOff(server, isHere: { local.record(for: $0) != nil }) else { return false }
        // Their photo may not be fetched yet: go by the copy here too.
        guard let photo = photoKey(of: server), !state.hasBase(for: photo),
              let owner = local.record(for: photo)?.fields["ownerAccountID"]?.stringValue else { return true }
        return accounts.role(of: owner) == .me
    }

    /// Takes a version changed elsewhere into the library. There is no
    /// common version to compare with, and sent does not mean stored: the
    /// zone may have refused the words here because it had others. A copy
    /// unchanged since it was sent is replaced whole unless it is the later
    /// one, otherwise the later change wins. Words that lose are always kept
    /// as an earlier version. A record only this Mac moved stays where it is
    /// here: another change elsewhere does not bring it back into the share.
    private func mergeExit(_ server: SyncRecord, sent: SyncPendingQueue.FirstWrite) {
        let key = server.key
        unsavedExitMerges[key] = nil
        guard canMergeExit(server), let mine = local.record(for: key) else { return }
        // A file that could not be stored here arrives as a missing field.
        guard !key.type.spec.fields.contains(where: {
            $0.kind == .asset && server.fields[$0.name] == nil && mine.fields[$0.name] != nil
        }) else { return }
        let theirs = exitVersion(server), ours = exitVersion(mine)
        if ours != theirs {
            var result = server
            var kept: [SyncRecord] = []
            if !sent.matches(anchor: ours.anchor, digest: ours.digest) || Self.changedLater(mine, than: server) {
                let merge = merged(base: nil, local: mine, server: server)
                kept = merge.keptRevisions
                result = merge.merged
            } else {
                for field in key.type.spec.fields where field.isAuthoredText {
                    guard let text = mine.string(field.name), !text.isEmpty, text != server.string(field.name) else { continue }
                    kept.append(SyncMerger.keptRevision(of: mine, text: text))
                }
            }
            if staysWhereItIsHere(mine, server: server, sent: sent) { Self.keepPlace(of: mine, in: &result) }
            // The words that lose come first: without them, nothing changes.
            for revision in kept where local.record(for: revision.key) == nil {
                guard local.applyCheckingPresence(revision) else { return }
            }
            if exitVersion(result) != ours, !local.applyCheckingPresence(result) { return }
        }
        unsavedExitMerges[key] = theirs
    }

    /// Whether a record moved here stays there, whatever else changed in the
    /// zone's copy, and however late. It does when the zone has it at a place
    /// this Mac sent: only this Mac moved it. When both moved it, the later
    /// move wins as usual, except from a place here that is not shared into
    /// one that may be: the private words written here would go out with it.
    private func staysWhereItIsHere(_ mine: SyncRecord, server: SyncRecord, sent: SyncPendingQueue.FirstWrite) -> Bool {
        if mine.type == .mediaItem, accounts.role(of: server.fields["ownerAccountID"]?.stringValue) != .me { return false }
        let here = anchorKeys(of: mine).first, there = anchorKeys(of: server).first
        guard here != there else { return false }
        if sent.knows(anchor: there) || keepsPrivatePlace(mine, against: server) { return true }
        return sent.knowsAnother(than: here) && isPrivate(mine, butMaybeNot: server)
    }

    /// The same with a common version, which says who moved it. A merge keeps
    /// a photo moved only here by itself. The photo or memory that words hang
    /// off counts as fixed there, so the zone's would come back.
    private func staysWhereItIsHere(_ mine: SyncRecord, server: SyncRecord, base: SyncRecord) -> Bool {
        if keepsPrivatePlace(mine, against: server) { return true }
        let was = anchorKeys(of: base).first, there = anchorKeys(of: server).first
        if there == was { return ownerShare && mine.type != .mediaItem }
        return movedOnBothSides(mine, server: server, base: base) && isPrivate(mine, butMaybeNot: server)
    }

    // MARK: Where a photo is

    /// Whether this person's photo is here in no shared trip while the shared
    /// zone has it elsewhere. The shared zone never moves it out of there:
    /// its copy may be from before the move, whatever its time says. A move
    /// into the share made on another device comes through the own zone.
    private func keepsPrivatePlace(_ mine: SyncRecord, against server: SyncRecord) -> Bool {
        guard ownZone != nil, space == .shared, mine.type == .mediaItem, !state.isCatchingUpAfterRestore,
              accounts.role(of: server.fields["ownerAccountID"]?.stringValue) == .me,
              accounts.role(of: mine.fields["ownerAccountID"]?.stringValue) == .me,
              ref(mine, "tripID") != ref(server, "tripID") else { return false }
        return !isShared(tripID: ref(mine, "tripID"))
    }

    /// Whether a trip is shared, by the settings on the owner's devices, and
    /// by what the shared zone holds on the partner's.
    private func isShared(tripID: String?) -> Bool {
        if space == .shared, database == .sharedDatabase { return tripID.map { state.hasBase(for: SyncRecordKey(.trip, $0)) } ?? false }
        let settings = state.loadAccountSettings()
        if space == .own, settings.role == .participant { return tripID.map { otherZonesHold?(SyncRecordKey(.trip, $0)) == true } ?? false }
        return tripID.map { settings.scope.contains(tripID: $0) } ?? (settings.scope == .wholeLibrary)
    }

    /// Whether a change to a photo of this person's, or to something on it,
    /// waits for the own zone. A save goes into the shared zone only once the
    /// own zone holds the photo where it is here: its answer is where moves
    /// made on two devices meet, before anyone else sees the words.
    private func waitsForOwnZone(_ key: SyncRecordKey, deleting: Bool) -> Bool {
        if !deleting, waitsForDroppedTrip(key) { return true }
        guard let ownZone, space == .shared, !deleting || !unsettledPlaces.isEmpty, let photoKey = ownPhotoKey(of: key), !ownZone.isMissing() else { return false }
        if let reads = unsettledPlaces[photoKey], ownZone.completedReads() <= reads { return true }
        if deleting {
            // The own zone put it back where the shared zone has it: the next
            // reconcile takes the removal back.
            guard unsettledPlaces[photoKey] != nil, let photo = local.record(for: photoKey), local.record(for: key) != nil,
                  let there = state.base(for: photoKey) else { return false }
            return ref(there, "tripID") == ref(photo, "tripID") && isShared(tripID: ref(photo, "tripID"))
        }
        if ownZoneUnreadInPass?() == true || ownZone.isUnread(photoKey) { return true }
        // Since a launch, a refused save may have shown only part of it.
        if ownZone.completedReads() == 0 { return true }
        if let reads = queuedAtRead[key], ownZone.completedReads() <= reads, key.type != .mediaItem || !state.hasBase(for: photoKey) { return true }
        // Deleted there, but kept here for a change made since: the own zone
        // will not have it again before it is shared.
        guard let known = ownZone.version(photoKey) else { return ownZoneDropped?(photoKey) != true }
        // Words on a photo that left the zone go back only with the photo.
        if key != photoKey, hasDropped(photoKey), !pending.hasPendingSave(photoKey) { return true }
        guard let photo = local.record(for: photoKey) ?? state.base(for: photoKey) else { return false }
        return ref(known, "tripID") != ref(photo, "tripID") || ownZone.knowsOnlyPart()
    }

    /// This zone was read to its end now, not merely found complete earlier: a
    /// pass that failed, or asked iCloud nothing, says nothing about the moves
    /// made on other devices.
    public func noteCompletedRead() {
        completedReads += 1
        knowsOnlyPart = false
        if space == .own { placeBoard?.noteCompletedRead() }
    }

    private func ownPhotoKey(of key: SyncRecordKey) -> SyncRecordKey? {
        if let reads = ownZone?.completedReads(), reads != ownPhotoKeysRead { ownPhotoKeys = [:]; ownPhotoKeysRead = reads }
        if let known = ownPhotoKeys[key] { return known }
        let photo = ownPhoto(of: key)?.key
        // Only a photo found: one still unknown here may arrive later.
        if let photo { ownPhotoKeys[key] = photo }
        return photo
    }

    /// This person's photo that a record is, or hangs off.
    private func ownPhoto(of key: SyncRecordKey) -> SyncRecord? {
        guard let row = local.record(for: key) ?? state.base(for: key), let photoKey = photoKey(of: row),
              let photo = local.record(for: photoKey) ?? state.base(for: photoKey),
              accounts.role(of: photo.fields["ownerAccountID"]?.stringValue) == .me else { return nil }
        return photo
    }

    private func noteUnsettledPlace(_ server: SyncRecord) {
        guard let ownZone, server.type == .mediaItem, let mine = local.record(for: server.key) else { return }
        guard keepsPrivatePlace(mine, against: server) else { unsettledPlaces[server.key] = nil; return }
        // Still where it was last seen: only this device moved it since.
        if let base = state.base(for: server.key), ref(base, "tripID") == ref(server, "tripID") { return }
        unsettledPlaces[server.key] = ownZone.completedReads()
    }

    /// In the own zone: which side's place a photo takes when they differ.
    /// Nil: neither rule applies, and the later change decides. Without a
    /// common version, the shared zone's says where the photo was.
    private func settledPlace(_ mine: SyncRecord, server: SyncRecord, base: SyncRecord?) -> SyncRecord? {
        guard space == .own, let sharedZoneVersion, mine.type == .mediaItem, !state.isCatchingUpAfterRestore,
              accounts.role(of: server.fields["ownerAccountID"]?.stringValue) == .me else { return nil }
        let here = ref(mine, "tripID"), there = ref(server, "tripID")
        guard here != there else { return nil }
        let common = base ?? sharedZoneVersion(mine.key)
        if let common {
            if ref(common, "tripID") == there { return mine }
            if ref(common, "tripID") == here { return server }
        }
        if isShared(tripID: here) { return isShared(tripID: there) ? nil : server }
        // A trip made and shared on another device may not be known here yet.
        let maybe = there.map { SyncRecordKey(.trip, $0) }.map { local.record(for: $0) == nil || sharedZoneVersion($0) != nil } ?? false
        guard isShared(tripID: there) || maybe else { return nil }
        // An old copy that knows neither zone is no move.
        return common != nil || Self.changedLater(mine, than: server) ? mine : nil
    }

    /// This person's own record, moved to two different places.
    private func movedOnBothSides(_ mine: SyncRecord, server: SyncRecord, base: SyncRecord) -> Bool {
        if mine.type == .mediaItem, accounts.role(of: server.fields["ownerAccountID"]?.stringValue) != .me { return false }
        let places = [mine, server, base].map { anchorKeys(of: $0).first }
        return Set(places).count == places.count
    }

    /// The removal of a record that left the share here is still queued when
    /// a change from elsewhere arrives. Merges the change into the library
    /// from the last common version; the removal waits for
    /// ``librarySaved()``. A move into a trip that may be shared is not
    /// taken: what was written here since would go out with it. When the
    /// library cannot take the change, the zone keeps its copy and the exit
    /// checks try again. Returns false for anything else, also for what was
    /// deleted here.
    private func takeLateChange(_ server: SyncRecord) -> Bool {
        let key = server.key
        guard mergesBeforeRemoving(key), exitedSaves[key] == nil, !state.isCatchingUpAfterRestore,
              let removal = pending.pending(key), removal.operation == .delete,
              let base = state.base(for: key), exitVersion(base) != exitVersion(server),
              let mine = local.record(for: key), accounts.canEdit(mine), accounts.canEdit(server), !isOnOthersPhoto(server)
        else { return false }
        // Words older than the common version were not made from it: the later
        // ones stay, and the older ones are kept as an earlier version.
        let older = Self.changedLater(base, than: server) && key.type.spec.fields.contains { $0.isAuthoredText }
        var merge = merged(base: older ? nil : base, local: mine, server: server)
        if anchorKeys(of: merge.merged).first != anchorKeys(of: mine).first,
           key.type != .mediaItem || ref(merge.merged, "tripID").map(mayBeShared) == true
               || (isPhoneMode && anchorKeys(of: mine).first != anchorKeys(of: base).first) {
            Self.keepPlace(of: mine, in: &merge.merged)
        }
        // A file that could not be stored here arrives as a missing field.
        for field in key.type.spec.fields where field.kind == .asset && server.fields[field.name] == nil {
            merge.merged.fields[field.name] = mine.fields[field.name]
        }
        // The words that lose come first: without them, nothing changes.
        let taken = merge.keptRevisions.allSatisfy {
            local.record(for: $0.key) != nil || local.applyCheckingPresence($0)
        } && (exitVersion(merge.merged) == exitVersion(mine) || local.applyCheckingPresence(merge.merged))
        if taken {
            unsavedExitMerges[key] = exitVersion(server)
        } else if !ownerShare {
            untakenLateChanges.insert(key)
        } else {
            discardPending(key)
            let known = exitVersion(base), there = exitVersion(server).anchor
            // The exit checks must not take the move either: to them the
            // photo's place there is then one this Mac knows.
            let moved = key.type == .mediaItem && there != known.anchor && there.map { mayBeShared($0.id) } == true
            exitedSaves[key] = .init(sequence: removal.sequence, anchor: known.anchor, digest: known.digest,
                                     earlier: moved ? [.init(anchor: there, digest: known.digest)] : nil)
        }
        return true
    }

    /// Whether a trip is shared, or may turn out to be: this device does not
    /// have it yet, or the zone has it and it is not leaving (a trip made
    /// and shared on this person's other device).
    private func mayBeShared(_ id: String) -> Bool {
        let trip = SyncRecordKey(.trip, id)
        let leaving = isPhoneMode ? authorizedZoneRemovals.contains(trip) : pending.pending(trip)?.operation == .delete
        return isTripSharedHere(id) || local.record(for: trip) == nil || (state.hasBase(for: trip) && !leaving)
    }

    /// Whether the removal of this record from the share waits for what
    /// others changed in it. On the owner's phone only the removals it was
    /// told to make (``authorizedZoneRemovals``), not a deletion by hand. On
    /// the partner's Mac what they take out themselves: their own photos and
    /// words, never anything of the owner's.
    private func mergesBeforeRemoving(_ key: SyncRecordKey) -> Bool {
        guard space == .shared else { return false }
        if isPhoneMode { return database == .privateDatabase && authorizedZoneRemovals.contains(key) }
        return true
    }

    /// Late changes the library here could not take, where no exit is kept:
    /// the last known version stays the old one, so another read finds them.
    private var untakenLateChanges = Set<SyncRecordKey>()

    /// On the owner's devices: the partner's words that stay here although
    /// they left the zone, or will (``wentWithWhatItIsAbout(_:)``). On disk,
    /// and kept by a restore: this may be the only copy there is.
    private var keptWords = Set<SyncRecordKey>()
    /// Photos the zone has, or had, as the partner's while this person has the
    /// same file here as their own. What the partner wrote there goes by the
    /// partner's photo.
    private var sameFileAsTheirs = Set<SyncRecordKey>()
    private var savedKeptWords = Set<SyncRecordKey>()
    private var savedSameFileAsTheirs = Set<SyncRecordKey>()

    /// In the shared zone: photos of the other person that were left out here,
    /// because this person has the same file as their own, private photo
    /// (``landsOnOwnUnsharedPhoto(_:)``). The zone does not bring them again,
    /// so they are remembered, on disk, for when that photo leaves the own zone.
    /// There can be thousands (a folder both people imported), so they change
    /// only through ``setTheirCopy(_:for:)``, one by one.
    private var theirCopies: [SyncRecordKey: SyncStateStore.TheirCopy] = [:]
    private var theirCopiesDirty = false
    /// Those that became the photo here: remembered on for the words from
    /// before (``staysFromBeforeTaking(_:)``).
    private var takenCopies = Set<SyncRecordKey>()
    /// Those that have not become the photo here yet.
    private(set) var waitingCopies = Set<SyncRecordKey>()
    /// The app ended while these became the photo here: the library may have
    /// been saved, the zone's version was not.
    private var interruptedLandings = Set<SyncRecordKey>()

    private func setTheirCopy(_ copy: SyncStateStore.TheirCopy?, for key: SyncRecordKey) {
        if copy == nil { interruptedLandings.remove(key) }
        if theirCopies[key] != copy {
            theirCopies[key] = copy
            theirCopiesDirty = true
        }
        if copy?.takenAt != nil { takenCopies.insert(key) } else { takenCopies.remove(key) }
        let waits = copy.map { $0.takenAt == nil || interruptedLandings.contains(key) } ?? false
        if waits { waitingCopies.insert(key) } else { waitingCopies.remove(key) }
        placeBoard?.noteTheirCopy(key, waits: waits)
    }

    /// This person's own photo was dropped by their own zone while the shared
    /// zone has the same file as the other person's: another device put it into
    /// a shared trip, where the two became one photo, theirs. It becomes that
    /// here too, in place, so nothing on it goes. Call it before a pass reads the
    /// library: one that still saw the photo as private would take it, and
    /// the words on it, for something that leaves the share.
    /// True when the library changed and has to be saved.
    @discardableResult
    public func takeOverTheirCopies() -> Bool { takeOverTheirCopies(waitingCopies) }

    @discardableResult
    private func takeOverTheirCopies(_ candidates: Set<SyncRecordKey>) -> Bool {
        guard space == .shared, !candidates.isEmpty, !state.isCatchingUpAfterRestore else { return false }
        var landing: [SyncRecordKey] = []
        for key in candidates.sorted() {
            guard let copy = theirCopies[key] else { continue }
            let interrupted = interruptedLandings.contains(key)
            if state.hasBase(for: key) {
                if !interrupted { setTheirCopy(nil, for: key) } else { settleLanding(copy, for: key) }
            } else if interrupted {
                if local.record(for: key) != nil { landing.append(key) } else { settleLanding(copy, for: key) }
            } else if ownZoneDropped?(key) == true, !pending.hasPendingSave(key), let mine = local.record(for: key),
                      accounts.role(of: mine.fields["ownerAccountID"]?.stringValue) == .me {
                landing.append(key)
            }
        }
        guard !landing.isEmpty else { return false }
        // On disk before the library is saved: after a crash between the two
        // this goes on, and what was written here in private still stays.
        let before = theirCopies
        let inZone = ownWritingInZone(on: Set(landing))
        var started = theirCopies
        for key in landing where started[key]?.takenAt == nil {
            started[key]?.takenAt = now()
            started[key]?.shared = inZone[key] ?? []
            started[key]?.isLanding = true
        }
        if started != before { guard (try? state.saveTheirCopies(started)) != nil else { return false } }
        for key in landing {
            guard let copy = started[key] else { continue }
            guard local.applyCheckingPresence(copy.record) else {
                // Tried again. The file says it began, which a restart settles.
                theirCopiesDirty = true
                continue
            }
            interruptedLandings.remove(key)
            setTheirCopy(copy, for: key)
            // It waited as a private photo: sent now, it would only bring
            // theirs back where this person deleted the file by hand.
            deferred.remove(key)
            if copy.isGone {
                // Taken out since: the picture goes with it, and this person's
                // words stay, as when it had been theirs here all along.
                noteTakenOutByTheZone(local.applyDeletion(key))
            } else {
                state.setBase(copy.record, recordName: copy.recordName, systemFields: copy.systemFields, recordChangeTag: copy.changeTag)
                sharedKeys?.insert(key)
                ownGone.remove(key)
            }
            landings.insert(key)
        }
        return true
    }

    /// Landed since the zone's versions were last saved.
    private var landings = Set<SyncRecordKey>()

    /// It is the photo here, and all of it is on disk.
    private func settleLanding(_ copy: SyncStateStore.TheirCopy, for key: SyncRecordKey) {
        var copy = copy
        copy.isLanding = false
        interruptedLandings.remove(key)
        setTheirCopy(copy, for: key)
    }

    /// What the zone has on a photo that is still private here though another
    /// device has shared it: until the own zone tells, that is no reason to
    /// take it out of the share. One already on its way out goes.
    private func sharedOnTheirCopies(outside scope: Set<SyncRecordKey>) -> Set<SyncRecordKey> {
        guard space == .shared, !waitingCopies.isEmpty else { return [] }
        return Set(state.allBaseKeys().filter { key in
            guard !scope.contains(key), key.type != .mediaItem, pending.pending(key)?.operation != .delete, !isIgnored(key), !isHeld(key),
                  local.record(for: key) != nil, let photo = state.base(for: key).flatMap({ photoKey(of: $0) }) else { return false }
            return waitingCopies.contains(photo) && !state.hasBase(for: photo)
        })
    }

    /// The photo a row is on; for a note about a place or a day (and what was
    /// kept of it earlier) the one whose note it was made from.
    private func photoWrittenOn(_ row: SyncRecord) -> SyncRecordKey? {
        if let photo = photoKey(of: row) { return photo }
        return sourceNote(of: row).flatMap { local.record(for: $0) ?? state.base(for: $0) }.flatMap { photoKey(of: $0) }
    }

    /// The photo note that a note about a place or a day was made from.
    private func sourceNote(of row: SyncRecord) -> SyncRecordKey? {
        switch row.type {
        case .placeNote, .collectionMemory:
            return ref(row, "sourceNoteID").map { SyncRecordKey(.photoNote, $0) }
        case .memoryRevision:
            let notes = anchorKeys(of: row).filter { $0.type == .placeNote || $0.type == .collectionMemory }
            return notes.lazy.compactMap { self.local.record(for: $0) }.first.flatMap { sourceNote(of: $0) }
        default:
            return nil
        }
    }

    /// Made from a photo note that is gone, perhaps with a photo deleted by
    /// hand elsewhere: which photo it was on cannot be told any more, so it
    /// counts as one of those (``takenCopies``).
    private func lostItsSource(_ row: SyncRecord) -> Bool {
        guard let source = sourceNote(of: row) else { return false }
        return local.record(for: source) == nil && !state.hasBase(for: source)
    }

    /// Tags and chapters that only what ``staysFromBeforeTaking(_:)`` holds
    /// would bring into the zone.
    private var restsOnPrivate = Set<SyncRecordKey>()

    private func holdWhatRestsOnPrivate(_ keys: Set<SyncRecordKey>) {
        restsOnPrivate = []
        guard space == .shared, !takenCopies.isEmpty else { return }
        func pointsAt(_ row: SyncRecord) -> SyncRecordKey? {
            switch row.type {
            case .mediaTag: ref(row, "tagID").map { SyncRecordKey(.tag, $0) }
            case .userGroupItem: ref(row, "groupID").map { SyncRecordKey(.userGroup, $0) }
            default: nil
            }
        }
        var held = Set<SyncRecordKey>()
        var resting = Set<SyncRecordKey>()
        for key in keys where staysFromBeforeTaking(key) {
            held.insert(key)
            if let target = local.record(for: key).flatMap(pointsAt), !state.hasBase(for: target) { resting.insert(target) }
        }
        guard !resting.isEmpty else { return }
        for key in keys where (key.type == .mediaTag || key.type == .userGroupItem) && !held.contains(key) {
            if let target = local.record(for: key).flatMap(pointsAt) { resting.remove(target) }
        }
        restsOnPrivate = resting
    }

    /// What this person has in the zone on these photos.
    private func ownWritingInZone(on photos: Set<SyncRecordKey>) -> [SyncRecordKey: Set<SyncRecordKey>] {
        var found: [SyncRecordKey: Set<SyncRecordKey>] = [:]
        for key in state.allBaseKeys() where key.type != .mediaItem {
            guard let base = state.base(for: key), accounts.canEdit(base), let photo = photoWrittenOn(base), photos.contains(photo) else { continue }
            found[photo, default: []].insert(key)
        }
        return found
    }

    /// Words written on a private photo before it became the other person's
    /// here, and not in the zone. Perhaps this person shared the photo, or
    /// deleted it by hand, on another device: from here the two look the same,
    /// so these stay on this device until they are changed.
    private func staysFromBeforeTaking(_ key: SyncRecordKey) -> Bool {
        guard space == .shared, !takenCopies.isEmpty, key.type != .mediaItem, key.type != .previewAsset, !state.hasBase(for: key) else { return false }
        if restsOnPrivate.contains(key) { return true }
        guard let row = local.record(for: key) else { return false }
        let copies: [SyncStateStore.TheirCopy]
        if let photo = photoWrittenOn(row) {
            guard takenCopies.contains(photo), let copy = theirCopies[photo] else { return false }
            if let here = local.record(for: photo), accounts.role(of: here.fields["ownerAccountID"]?.stringValue) == .me { return false }
            copies = [copy]
        } else {
            guard lostItsSource(row) else { return false }
            copies = takenCopies.compactMap { theirCopies[$0] }
        }
        guard !copies.contains(where: { $0.shared.contains(key) }), let last = copies.compactMap(\.takenAt).max() else { return false }
        return row.stamp.map { !(last < $0) } ?? true
    }

    /// Photos on their way out of the share on which something was written on
    /// this phone since. Not saved: after a restart
    /// ``PhoneSyncWriter/noteWordsWrittenBefore(localRecords:)`` finds them.
    private var photosWithPrivateWords = Set<SyncRecordKey>()

    func notePrivateWords(_ record: SyncRecord) {
        guard removalWriter != nil, record.type != .mediaItem, let photo = photoKey(of: record),
              authorizedZoneRemovals.contains(photo) else { return }
        photosWithPrivateWords.insert(photo)
    }

    /// Words the zone knows in another version, whose own removal is queued.
    private func hasPrivateEdits(on photo: SyncRecordKey) -> Bool {
        authorizedZoneRemovals.contains { key in
            guard key.type != .mediaItem, let base = state.base(for: key), photoKey(of: base) == photo,
                  let mine = local.record(for: key) else { return false }
            return Self.comparable(mine) != Self.comparable(base)
        }
    }

    /// The owner moved the photo on another device to a trip that is still in
    /// the share, and this phone changed nothing: the phone follows, and the
    /// removal is worked out again. Not when something was written on it here
    /// since: that was written in private and would go out with the photo.
    private func followsMoveOnPhone(_ server: SyncRecord) -> Bool {
        guard removalWriter != nil, server.type == .mediaItem, authorizedZoneRemovals.contains(server.key),
              let base = state.base(for: server.key), base.string("tripID") != server.string("tripID"),
              let trip = server.string("tripID"), let mine = local.record(for: server.key) else { return false }
        // Into the share a move comes through the own zone.
        if keepsPrivatePlace(mine, against: server) { return false }
        // It may have come already, and be here as the shared zone has it.
        let unchanged = Self.comparable(mine) == Self.comparable(base)
            || (ownZone != nil && Self.comparable(mine) == Self.comparable(server))
        return local.record(for: SyncRecordKey(.trip, trip)) != nil && mayBeShared(trip) && unchanged
            && !photosWithPrivateWords.contains(server.key) && !hasPrivateEdits(on: server.key)
    }

    /// The zone's copy as the phone's removal rule should know it once a late
    /// change is merged. Which photos leave is worked out from the trip in
    /// the last known version, so a move that is not followed must not call
    /// the removal off: the private words here would go out with the photo.
    /// Only a read made for the removal keeps a photo moved here on its way
    /// out (`readForRemoval`), and a fetch that has it at the same private
    /// place as here: after any other fetch the rule decides again, as before.
    private func leavingBase(_ server: SyncRecord, readForRemoval: Bool = false) -> SyncRecord {
        let key = server.key
        guard isPhoneMode, key.type == .mediaItem, authorizedZoneRemovals.contains(key),
              let base = state.base(for: key) else { return server }
        var known = server
        known.fields["tripID"] = base.fields["tripID"]
        let agreed = local.record(for: key)?.string("tripID") == server.string("tripID") && ref(server, "tripID").map(isTripSharedHere) != true
        if readForRemoval || agreed, removalLinks.moveSources?[key.id] == Self.comparableDigest(base) {
            var links = removalLinks
            links.moveSources?[key.id] = Self.comparableDigest(known)
            updateRemovalLinks(links)
        }
        return known
    }

    private static func keepPlace(of mine: SyncRecord, in result: inout SyncRecord) {
        for name in mine.type == .mediaItem ? ["tripID"] : ["mediaID", "memoryID"] {
            result.fields[name] = mine.fields[name]
        }
    }

    /// Whether one version of a record is in no shared trip while the other
    /// may be in one, by the trip of its photo. Only the owner of the share
    /// asks: in the shared zone, and in their own zone, which brings the same
    /// moves. The settings are read afresh, since a trip may have joined or
    /// left the share after the last scope.
    private func isPrivate(_ record: SyncRecord, butMaybeNot other: SyncRecord) -> Bool {
        guard database == .privateDatabase, space == .shared || space == .own else { return false }
        let settings = state.loadAccountSettings()
        guard space == .shared || settings.role == .owner else { return false }
        func photo(of record: SyncRecord) -> SyncRecord? {
            record.type == .mediaItem ? record : photoKey(of: record).flatMap { local.record(for: $0) }
        }
        func isSelected(_ trip: String?) -> Bool {
            trip.map { settings.scope.contains(tripID: $0) } ?? (settings.scope == .wholeLibrary)
        }
        if isSelected(photo(of: record).flatMap { ref($0, "tripID") }) { return false }
        guard anchorKeys(of: other).first != nil else { return false }
        guard let otherPhoto = photo(of: other) else { return true }
        guard let trip = ref(otherPhoto, "tripID") else { return false }
        return isSelected(trip) || local.record(for: SyncRecordKey(.trip, trip)) == nil
            || (space == .shared && sharedTripIDs?.contains(trip) == true)
    }

    /// Whether a trip is shared. The phone goes by its own rule.
    private func isTripSharedHere(_ trip: String) -> Bool {
        if let removalWriter { return removalWriter.rule.libraryWritePolicy.ownerSharedTripIDs.contains(trip) }
        return isSharedTrip(trip)
    }

    /// The library is on disk: what ``mergeExit(_:sent:)`` took in may now
    /// leave the zone. The version counts as one this Mac knows from here on,
    /// also after a restart, so reading it again changes nothing here.
    /// Call right after every successful save, before ``flush(force:)``.
    public func librarySaved() {
        guard !unsavedExitMerges.isEmpty else { return }
        let merges = unsavedExitMerges
        unsavedExitMerges.removeAll()
        guard ownerShare else { return }
        let used = usedByOthersPhotos(ifAnyOf: merges.keys)
        for (key, version) in merges {
            guard var sent = exitedSaves[key], let server = state.base(for: key), version == exitVersion(server) else { continue }
            if !sent.matches(anchor: version.anchor, digest: version.digest) {
                guard canMergeExit(server) else { continue }
                sent.earlier = (sent.earlier ?? []).union([version])
                exitedSaves[key] = sent
            }
            if pending.pending(key) == nil, scopeKeys?.contains(key) == false, sent.removalRefused != true, !used.contains(key) {
                enqueuePendingDelete(key)
                noteRemovalRead(key)
            }
        }
    }

    /// A parent this Mac knows and does not share, or none at all.
    private func isOutsideTheShare(_ parent: SyncRecordKey?) -> Bool {
        guard let parent else { return true }
        return local.record(for: parent) != nil && scopeKeys?.contains(parent) == false
    }

    /// Reads every zone record, so callers do it once per round, and only
    /// when a place, tag or chapter is among `keys`.
    private func usedByOthersPhotos(ifAnyOf keys: some Sequence<SyncRecordKey>) -> Set<SyncRecordKey> {
        guard let scopeKeys, keys.contains(where: { Self.pulledInTypes.contains($0.type) }) else { return [] }
        return usedByOthersPhotos(sharedTrips: Set(scopeKeys.filter { $0.type == .trip }.map(\.id)))
    }

    /// The places, tags and chapters that the other person's photos still in
    /// a shared trip point at. They stay in the zone.
    private func usedByOthersPhotos(sharedTrips: Set<String>) -> Set<SyncRecordKey> {
        var used = Set<SyncRecordKey>()
        guard !scaleEnabled || state.hasNonLocalMedia else { return used }
        for key in orderedBaseKeys() {
            guard let base = state.base(for: key), hangsOffOthersPhotoStillShared(base, sharedTrips: sharedTrips) else { continue }
            used.formUnion(pointedAt(by: base))
        }
        return used
    }

    /// A delete goes through whatever the zone holds by then: CloudKit has
    /// none that fails when the record changed. So, when the transport reads
    /// records by name (``unresolvedExitReads()``), the removal of a record
    /// this person keeps goes out only right after such a read. Off by
    /// default: without those reads nothing would ever leave.
    public var readsBeforeRemoving = false
    /// What is known of each queued removal. Not saved: a restart reads again.
    private struct RemovalRead {
        let sequence: Int
        /// Whether this person keeps the record, looked up once: a deletion
        /// made here goes out as it is.
        let staysHere: Bool
        var at: Date?
        /// How often the zone answered the read with an error.
        var refusals = 0
        /// The trip a read last found the photo in.
        var foundIn: String?
    }
    private var removalReads: [SyncRecordKey: RemovalRead] = [:]
    /// Long enough to read a large trip before its removal is sent.
    static let removalReadLifetime: TimeInterval = 300
    /// A record that cannot be read must not stay in the share for good.
    static let removalReadRefusals = 3

    private func removalRead(_ change: SyncPendingChange) -> RemovalRead {
        if let read = removalReads[change.key], read.sequence == change.sequence { return read }
        let read = RemovalRead(sequence: change.sequence, staysHere: local.record(for: change.key) != nil)
        removalReads[change.key] = read
        return read
    }

    private func needsRemovalRead(_ change: SyncPendingChange) -> Bool {
        guard readsBeforeRemoving, change.operation == .delete, mergesBeforeRemoving(change.key), !isIgnored(change.key),
              state.hasBase(for: change.key) else { return false }
        let read = removalRead(change)
        guard read.staysHere, read.refusals < Self.removalReadRefusals else { return false }
        guard let at = read.at else { return true }
        let age = now().timeIntervalSince(at)
        return age < 0 || age > Self.removalReadLifetime
    }

    /// The zone's copy was just read, by name or as it was merged here.
    private func noteRemovalRead(_ key: SyncRecordKey) {
        guard readsBeforeRemoving, let change = pending.pending(key), change.operation == .delete else { return }
        var read = removalRead(change)
        read.at = now()
        read.refusals = 0
        removalReads[key] = read
    }

    /// Whether removals are held until they are read (offline, say).
    public var removalsWaitForReads: Bool {
        readsBeforeRemoving && pending.keys(for: .delete).contains { pending.pending($0).map(needsRemovalRead) == true }
    }

    /// The zone answered this read with an error that is about the record, not
    /// the connection, the account or iCloud being busy: a removal would not
    /// go through then either, so those only wait.
    public func exitReadRefused(_ read: ExitRead) {
        guard let change = pending.pending(read.key), change.sequence == read.sequence, needsRemovalRead(change) else { return }
        removalReads[read.key]?.refusals += 1
    }

    /// The zone's copy of a record whose removal is queued, just read by name.
    private func verifiedRemoval(_ read: ExitRead, record: SyncRecord?, systemFields: Data?, recordChangeTag: String?) {
        let key = read.key
        guard let record else {
            if finishExit(key) || settleOwnDeletion(key) { return }
            // On the phone, too, nothing is left to remove. Settled now, the
            // library keeps its copy when a fetch lists the deletion later.
            // Not when the own zone dropped it too: then it was deleted.
            // Nor when it was deleted here since the removal was first looked at.
            if local.record(for: key) == nil || (isPhoneMode && ownZoneDropped?(key) != true),
               let change = pending.pending(key) { didDelete(change) }
            return
        }
        guard formats?.admits(record) != false else { return }
        var server = accounts.fromWire(decodeID(record))
        guard server.key == key, let base = state.base(for: key) else { return }
        // The next fetch brings their record.
        if remadeByTheOther(server) { return noteOwnCopyLeft(key) }
        // A point read does not bring files.
        for field in key.type.spec.fields where field.kind == .asset { server.fields[field.name] = base.fields[field.name] }
        if exitVersion(server) != exitVersion(base) {
            var isUnsettled = false
            if ownZone != nil, key.type == .mediaItem, let found = ref(server, "tripID"), removalReads[key]?.foundIn != found {
                removalReads[key]?.foundIn = found
                noteUnsettledPlace(server)
                isUnsettled = unsettledPlaces[key] != nil
            }
            removalWriter?.recordServerLearned(server)
            if key.type == .place || key.type == .tag || key.type == .userGroup {
                // Changed by someone else, it may not be this phone's to remove.
                removalWriter?.noteRemovalInput(key, record: server)
            }
            if followsMoveOnPhone(server) {
                guard local.applyCheckingPresence(server) else { return exitReadRefused(read) }
                removalWriter?.noteRemovalInput(key, record: server)
                discardPending(key)
            } else if !takeLateChange(server) {
                _ = settleExit(server)
            } else if untakenLateChanges.remove(key) != nil {
                return exitReadRefused(read)
            } else {
                server = leavingBase(server, readForRemoval: true)
            }
            state.setBase(server, recordName: read.recordName, systemFields: systemFields, recordChangeTag: recordChangeTag)
            // Read again once the own zone has said where the photo is: it
            // may stay in the share.
            if isUnsettled { return }
        }
        noteRemovalRead(key)
    }

    /// A token may already have advanced past an unacknowledged save.
    /// Read by name without relying on another incremental delivery.
    public struct ExitRead: Sendable {
        public let key: SyncRecordKey
        public let recordName: String
        fileprivate let sequence: Int
    }

    private func needsExitRead(_ key: SyncRecordKey, _ write: SyncPendingQueue.FirstWrite) -> Bool {
        ownerShare && scopeKeys?.contains(key) == false && write.removalRefused != true
            && !isIgnored(key) && pending.pending(key) == nil && !state.hasBase(for: key)
    }

    public func unresolvedExitReads() -> [ExitRead] {
        let exits: [ExitRead] = exitedSaves.compactMap { key, write in
            guard needsExitRead(key, write) else { return nil }
            let name = makeRecordName(type: key.type, wireID: accounts.wireID(key.id, type: key.type))
            return ExitRead(key: key, recordName: name, sequence: write.sequence)
        }
        guard readsBeforeRemoving else { return exits }
        return exits + pending.nextBatch(limit: .max, holding: { _ in true }).filter(needsRemovalRead).map { change in
            ExitRead(key: change.key, recordName: state.baseRecordName(for: change.key)
                ?? makeRecordName(type: change.key.type, wireID: accounts.wireID(change.key.id, type: change.key.type)),
                     sequence: change.sequence)
        }
    }

    /// Only a current point read can bypass the held-snapshot filter.
    /// Pass nil solely for confirmed absence. Failures leave the exit durable.
    public func verifiedExit(_ read: ExitRead, record: SyncRecord?, systemFields: Data?, recordChangeTag: String? = nil) {
        let key = read.key
        if let change = pending.pending(key), change.sequence == read.sequence, needsRemovalRead(change) {
            verifiedRemoval(read, record: record, systemFields: systemFields, recordChangeTag: recordChangeTag)
            return
        }
        guard let write = exitedSaves[key], write.sequence == read.sequence,
              needsExitRead(key, write) else { return }
        guard let record else {
            _ = finishExit(key)
            return
        }
        guard formats?.admits(record) != false else { return }
        let server = accounts.fromWire(decodeID(record))
        // Never remove a different writer's version or a photo that has
        // moved to another trip.
        guard server.key == key, accounts.canEdit(server), !isOnOthersPhoto(server) else { return }
        let anchor = anchorKeys(of: server).first
        if !write.matches(anchor: anchor, digest: Self.comparableDigest(SyncSchema.sanitized(server))) {
            // Changed elsewhere since. A point read does not bring files,
            // so a record that carries one is left to a fetch.
            guard write.knows(anchor: anchor),
                  !key.type.spec.fields.contains(where: { $0.kind == .asset }), canMergeExit(server) else { return }
        }
        state.setBase(server, recordName: read.recordName, systemFields: systemFields, recordChangeTag: recordChangeTag)
        _ = settleExit(server)
        // This read counts for the removal it just queued.
        noteRemovalRead(key)
    }

    /// The zone's copy of a record deleted here before its first save was
    /// answered. Only exactly what this Mac sent counts. Another version, or
    /// words on a photo the other person's Mac took out, come in as usual.
    /// So does a record without its queued save: the queue is written after
    /// the library, so the app may have quit before the library was saved,
    /// and the zone then holds the only copy.
    private func isDeletedFirstSave(_ server: SyncRecord) -> Bool {
        let key = server.key
        guard ownerShare, let sent = firstSaves[key], pending.hasPendingSave(key), !state.hasBase(for: key), local.record(for: key) == nil,
              !state.isRebuildingEmptyLibrary, !state.isCatchingUpAfterRestore,
              accounts.canEdit(server), !isOnOthersPhoto(server),
              !lostWhatItHangsOff(server, isHere: { local.record(for: $0) != nil || firstSaves[$0] != nil })
        else { return false }
        return sent.matches(anchor: anchorKeys(of: server).first,
                            digest: Self.comparableDigest(SyncSchema.sanitized(server)))
    }

    /// Server removal settles a zone-only exit. The private library copy
    /// must survive even when a fetch or a gone callback beats didDelete.
    private func finishExit(_ key: SyncRecordKey) -> Bool {
        guard let sent = exitedSaves[key] else { return false }
        removedWrites[key] = RemovedWrite(sent, base: state.baseEntry(for: key))
        exitedSaves[key] = nil
        if pending.pending(key)?.operation == .delete { discardPending(key) }
        state.removeBase(key)
        forgetRemovalLink(key)
        return true
    }

    /// The server answered for a record shared again while its delete was
    /// unanswered. Returns whether there was one.
    private func settleWithdrawnDelete(_ key: SyncRecordKey) -> Bool {
        guard pending.withdrawnDeletes?.remove(key) != nil else { return false }
        if pending.withdrawnDeletes?.isEmpty == true { pending.withdrawnDeletes = nil }
        maybeSentDeletes.remove(key)
        pendingDirty = true
        pendingMustFlushImmediately = true
        return true
    }

    /// Whether a deletion in the shared zone is this device taking a record
    /// it keeps out of the share: its own delete is still unanswered, or was
    /// withdrawn when the record was shared again. Nothing here goes with it.
    /// Not when the own zone dropped it too: then it was really deleted.
    private func settleOwnDeletion(_ key: SyncRecordKey) -> Bool {
        guard !isPhoneMode, space == .shared, state.hasBase(for: key), local.record(for: key) != nil,
              ownZoneDropped?(key) != true else { return false }
        if pending.pending(key)?.operation == .delete {
            maybeSentDeletes.remove(key)
            discardPending(key)
            sharedKeys?.remove(key)
        } else if settleWithdrawnDelete(key) {
            enqueuePendingSave(key)
        } else {
            return false
        }
        state.removeBase(key)
        return true
    }

    private func discardPending(_ key: SyncRecordKey) {
        firstSaves.removeValue(forKey: key)
        if authorizedZoneRemovals.remove(key) != nil { authorizedZoneRemovalsDirty = true }
        guard pending.pending(key) != nil else { return }
        pending.discard(key)
        pendingDirty = true
        pendingMustFlushImmediately = true
    }

    /// Drop only the exact stale save observed by a send pass. A newer delete
    /// for the same key must survive an ownership recheck.
    private func discardPendingSaveIfCurrent(_ change: SyncPendingChange) {
        guard change.operation == .save, pending.pending(change.key) == change else { return }
        // A blocked retry is not a scope decision. Keep dispatch evidence
        // until a resolved exit or an acknowledgement settles the first write.
        guard !ownerShare || firstSaves[change.key] == nil else { return }
        discardPending(change.key)
    }

    private func markPendingSent(_ change: SyncPendingChange, allowThrottle: Bool) {
        guard pending.markSent(change) else { return }
        if change.operation == .delete, pending.pending(change.key) == nil, authorizedZoneRemovals.remove(change.key) != nil {
            authorizedZoneRemovalsDirty = true
        }
        pendingDirty = true
        if allowThrottle && change.operation == .save {
            pendingDrainedSinceFlush += 1
        } else {
            pendingMustFlushImmediately = true
        }
    }

    func removeAllPending() {
        firstSaves.removeAll()
        recoveredFirstSaves.removeAll()
        removedWrites.removeAll()
        removalReads.removeAll()
        untakenLateChanges.removeAll()
        photosWithPrivateWords.removeAll()
        unsavedExitMerges.removeAll()
        if let removalWriter {
            removalWriter.resetRemovalEvidence()
            updateRemovalLinks(.init(epoch: 0, byTrip: [:]))
        }
        if !authorizedZoneRemovals.isEmpty {
            authorizedZoneRemovals.removeAll()
            authorizedZoneRemovalsDirty = true
        }
        guard !pending.isEmpty || pending.exitedWrites != nil || pending.withdrawnDeletes != nil else { return }
        pending.removeAll()
        pendingDirty = true
        pendingMustFlushImmediately = true
    }

    func orderedBaseKeys() -> [SyncRecordKey] {
        bucketed(state.allBaseKeys(), key: { $0 })
    }

    private func bucketed<T>(_ items: [T], key: (T) -> SyncRecordKey) -> [T] {
        scaleEnabled ? SyncStateStore.bucketedByShard(items, key: key) : items
    }

    private func makeRecordName(type: SyncRecordType, wireID: String) -> String {
        recordNameBuilder?(type, wireID) ?? SyncRecordName.make(type: type, id: wireID)
    }

    /// After a fetch of this zone: settles every record this zone dropped
    /// while another zone on this device still held it. If `wasDeleted` says
    /// the drop is a real deletion (for example the other person deleted a
    /// tag on this person's photo in the shared zone), the record is removed
    /// from the local store; otherwise it stays locally and is held back from
    /// being re-uploaded to this zone.
    public func settleDroppedAfterFetch(wasDeleted: (SyncRecord) -> Bool) {
        letGoOfWordsOnWhatWasDeleted()
        takeOverTheirCopies()
        let keys = droppedDuringFetch
        droppedDuringFetch.removeAll()
        for key in keys where !isIgnored(key) {
            guard let record = local.record(for: key) else { continue }
            if wasDeleted(record) {
                if heldBackKeys.remove(key) != nil { heldBackDirty = true }
                noteTakenOutByTheZone(local.applyDeletion(key))
            } else {
                if heldBackKeys.insert(key).inserted { heldBackDirty = true }
            }
        }
    }

    /// Whether a fetch took something out and has not finished since.
    public var hasUnsettledDrops: Bool { !droppedDuringFetch.isEmpty }

    /// Whether this zone dropped `key` while the library kept it.
    public func hasDropped(_ key: SyncRecordKey) -> Bool {
        heldBackKeys.contains(key) || droppedDuringFetch.contains(key)
    }

    /// Whether `key` stays out of this zone: dropped, or here only through a
    /// trip that was.
    private func isHeld(_ key: SyncRecordKey) -> Bool {
        hasDropped(key) || (restsOnDropped.contains(key) && !state.hasBase(for: key)) || staysFromBeforeTaking(key)
    }

    /// Whether a save waits because the trip it belongs to left the zone: the
    /// person's other device may have stopped sharing it, and this one hears
    /// so later. Asked as a batch leaves, for new records and edits alike, on
    /// whoever's photo: the drop may have come after they were queued.
    private func waitsForDroppedTrip(_ key: SyncRecordKey) -> Bool {
        if dropsUnread, !state.hasBase(for: key) { return true }
        guard space == .shared, key.type.spaces.contains(space), !isHeld(key) else { return false }
        // The rest of the fetch may take out the trip these belong to.
        if hasUnsettledDrops { return true }
        guard hasDroppedTrips, key.type != .trip else { return false }
        if restsOnDropped.contains(key) { return true }
        guard let row = local.record(for: key) else { return false }
        let photo = photoKey(of: row)
        if let trip = tripID(of: row, photo: photo) { return hasDropped(SyncRecordKey(.trip, trip)) }
        // A place, a tag or a note about a day says nothing of its trips: the
        // next scope pass finds out.
        return photo == nil && droppedTripSinceScope && !isPhoneMode
    }

    /// The trip a record is in, by its photo or as a note about the trip.
    private func tripID(of row: SyncRecord, photo: SyncRecordKey?) -> String? {
        if let photo { return (local.record(for: photo) ?? state.base(for: photo)).flatMap { ref($0, "tripID") } }
        return row.type == .collectionMemory && ref(row, "scopeRaw") == "trip" ? ref(row, "scopeKey") : nil
    }

    private func noteDropped(_ key: SyncRecordKey) {
        droppedDuringFetch.insert(key)
        if key.type == .trip { hasDroppedTrips = true; droppedTripSinceScope = true }
    }

    /// Before ``updateSharedKeys(_:)``. The zone dropped a trip that still
    /// counts as shared here: that it no longer is may be on its way. What
    /// `keys` holds for its sake alone waits with it. `included` works out
    /// what the given trips share.
    public func holdWhatRestsOnDroppedTrips(
        in keys: Set<SyncRecordKey>, included: (SharingScope) throws -> Set<SyncRecordKey>
    ) rethrows {
        if !state.isCatchingUpAfterRestore { holdWhatMayHaveBeenDropped(keys) }
        hasDroppedTrips = droppedKeys.contains { $0.type == .trip }
        droppedTripSinceScope = false
        let trips = keys.filter { $0.type == .trip }
        let dropped = trips.filter { hasDropped($0) }
        guard !dropped.isEmpty else { restsOnDropped = []; return }
        let kept = try included(.selectedTrips(Set(trips.subtracting(dropped).map(\.id))))
        // A preview goes by its photo; `keys` may hold some that `included`
        // does not know of.
        restsOnDropped = keys.subtracting(kept).filter { $0.type != .previewAsset }
    }

    /// What this zone took out is not known: whatever it is not known to have
    /// may be that, and stays out until it is shared again. What hangs on no
    /// trip could not be shared again: still queued, it was never dropped.
    func holdWhatMayHaveBeenDropped(_ keys: @autoclosure () -> Set<SyncRecordKey>) {
        guard dropsUnread else { return }
        dropsUnread = false
        heldBackKeys.formUnion(keys().filter { key in
            guard key.type.spaces.contains(space), !isIgnored(key), !state.hasBase(for: key) else { return false }
            guard pending.hasPendingSave(key), key.type != .trip, let row = local.record(for: key) else { return true }
            return photoKey(of: row) != nil || tripID(of: row, photo: nil) != nil
        })
        heldBackDirty = true
        hasDroppedTrips = heldBackKeys.contains { $0.type == .trip }
    }

    /// Releases holds on records that left this zone's scope or left the
    /// local library, so a later return to scope uploads normally. Ignored
    /// records (for example couple rituals while their feature flag is off)
    /// keep their holds until the flag is back on.
    public func releaseHolds(outside scope: Set<SyncRecordKey>) {
        let updated = heldBackKeys.filter { (key: SyncRecordKey) -> Bool in
            isIgnored(key) || (scope.contains(key) && local.record(for: key) != nil)
        }
        if updated != heldBackKeys {
            heldBackKeys = updated
            heldBackDirty = true
        }
        // The same for a drop no fetch has settled yet. What the own zone
        // dropped was deleted, and is still to be told apart.
        if space != .own { droppedDuringFetch = droppedDuringFetch.filter { isIgnored($0) || scope.contains($0) } }
    }

    // MARK: Local changes

    /// This device changed a record. Changes the person may not make (a
    /// partner's memory) are never queued.
    public func localRecordChanged(_ key: SyncRecordKey) {
        guard key.type.spaces.contains(space), !isIgnored(key) else { return }
        guard let record = local.record(for: key) else { return }
        notePrivateWords(record)
        consider(record)
    }

    private func consider(_ record: SyncRecord, authorizingWith live: SyncRecord? = nil) {
        guard record.type.spaces.contains(space), !isHeld(record.key), !isIgnored(record.key) else { return }
        guard holdLocalSave?(record.key) != true, accounts.canEdit(live ?? record), pushOnly?(record) ?? true else { return }
        guard !waitsForCatchUp(record.key) else { return }
        guard let record = keepingOwnersChoices(record) else { return }
        guard !isOnPartnersPrivatePhoto(record), joinSharedSet(record) else {
            deferred.insert(record.key)
            return
        }
        enqueuePendingSave(record.key)
    }

    /// Undoes what this Mac may not do to the other person's photos (a hand
    /// move out of their shared trip, a move into Recently Deleted; see
    /// ``keepingOwnersChoices(_:)``) before the scope is worked out, so the
    /// scope sees each photo where it belongs and nothing that only seemed
    /// to leave with it is taken out of the zone. `records` is the snapshot
    /// the scope will be worked out from. Returns whether anything was put
    /// back: take the snapshot again then.
    @discardableResult
    public func putBackMoves(in records: [SyncRecord]) -> Bool {
        if scaleEnabled && !state.hasNonLocalMedia { return false }
        var putBack = false
        for record in bucketed(records.filter { $0.type == .mediaItem }, key: \.key) {
            if scaleEnabled && !state.isNonLocalMedia(for: record.key) { continue }
            guard let base = state.base(for: record.key),
                  accounts.role(of: base.fields["ownerAccountID"]?.stringValue) != .me else { continue }
            guard ownersChoices(record, keptFrom: base) != record,
                  let live = local.record(for: record.key) else { continue }
            // From this Mac's copy as it is now, so an edit of another
            // field made since the snapshot is kept.
            let kept = ownersChoices(live, keptFrom: base)
            guard kept != live else { continue }
            local.apply(Self.sameApartFromStamp(kept, base) ? base : kept)
            putBack = true
        }
        return putBack
    }

    /// Fields of a photo that only the person who added it decides: which
    /// trip it is in, whether it is deleted, and its immutable daily provenance.
    static let ownerOnlyMediaFields = ["tripID", "deletedAt", "deletedBy", "dailySourceJSON"]

    /// An edit on this Mac that moves the other person's photo out of its
    /// shared trip or into Recently Deleted (new dates, a day taken out, a
    /// moved photo, a merge on the partner's Mac) is undone here and never
    /// sent: each person moves and deletes only their own photos. On the
    /// owner's Mac the photo still follows its trip (``followsItsTrip``).
    /// Returns the record to send, or nil when nothing is left to send.
    private func keepingOwnersChoices(_ record: SyncRecord) -> SyncRecord? {
        guard let base = state.base(for: record.key) else { return record }
        let kept = ownersChoices(record, keptFrom: base)
        if kept != record {
            if Self.sameApartFromStamp(kept, base) {
                local.apply(base)
                phaseRows?[record.key] = base
                return nil
            }
            local.apply(kept)
            phaseRows?[record.key] = kept
        }
        // Her photo left the share with its trip: nothing to send, the scope
        // update takes it out of the zone (``updateSharedKeys(_:)``).
        if leavesTheShare(kept, base: base) { return nil }
        return kept
    }

    /// `record` with the fields only the photo's owner decides as
    /// `reference` (the zone's copy) has them, unless this Mac may change
    /// them (`followingItsTrip`: the photo may follow its trip here).
    /// Anything that is not the other person's photo passes as it is.
    private func ownersChoices(_ record: SyncRecord, keptFrom reference: SyncRecord?, followingItsTrip: Bool = true) -> SyncRecord {
        guard record.type == .mediaItem, let reference,
              accounts.role(of: reference.fields["ownerAccountID"]?.stringValue) != .me else { return record }
        var kept = record
        for name in Self.ownerOnlyMediaFields where kept.fields[name] != reference.fields[name] {
            if name == "tripID", followingItsTrip, followsItsTrip(from: reference) { continue }
            kept.fields[name] = reference.fields[name]
        }
        return kept
    }

    /// On the owner's Mac the other person's photo goes where its trip
    /// goes, but is never moved on its own: it follows its trip into
    /// another trip when that trip is merged away or deleted, and out of the
    /// share when the trip is no longer shared here. While its trip is still
    /// here and shared, it stays in it. Before the first scope after launch
    /// the trips the saved settings share stand in for the scope.
    private func followsItsTrip(from reference: SyncRecord) -> Bool {
        guard database == .privateDatabase, let source = ref(reference, "tripID") else { return false }
        if local.record(for: SyncRecordKey(.trip, source)) == nil { return true }
        return !isSharedTrip(source)
    }

    private func isSharedTrip(_ id: String) -> Bool {
        if let sharedTrips = sharedTripIDs { return sharedTrips.contains(id) }
        switch savedScope {
        case .selectedTrips(let ids): return ids.contains(id)
        case .wholeLibrary: return true
        }
    }

    /// The other person's photo, on the owner's Mac, now in no shared trip.
    private func leavesTheShare(_ record: SyncRecord, base: SyncRecord) -> Bool {
        guard database == .privateDatabase, record.type == .mediaItem, let sharedTrips = sharedTripIDs,
              accounts.role(of: base.fields["ownerAccountID"]?.stringValue) != .me else { return false }
        return ref(record, "tripID").map { !sharedTrips.contains($0) } ?? true
    }

    /// The trips in the shared set, once the scope is known.
    private var sharedTripIDs: Set<String>? {
        scopeKeys.map { keys in Set(keys.filter { $0.type == .trip }.map(\.id)) }
    }

    /// Whether two versions differ only in when and by whom they changed.
    private static func sameApartFromStamp(_ a: SyncRecord, _ b: SyncRecord) -> Bool {
        var left = comparable(a)
        var right = comparable(b)
        let spec = a.type.spec
        for name in [spec.stampField, spec.editorField].compactMap({ $0 }) {
            left.fields[name] = nil
            right.fields[name] = nil
        }
        return left.digest == right.digest
    }

    /// Whether `a` was changed after `b`, by their change times alone. Some
    /// edits keep a record's time (a day taken out of a chapter keeps when
    /// its row was added), so two copies with the same time can't be put in
    /// order: neither counts as later.
    private static func changedLater(_ a: SyncRecord, than b: SyncRecord) -> Bool {
        guard let aStamp = a.stamp else { return false }
        guard let bStamp = b.stamp else { return true }
        // `<` only: some macOS 27.2 seeds lack Date.>= (see scripts/check_date_operators.py).
        return bStamp < aStamp
    }

    /// Trips in the shared zone are the owner's: the partner's Mac never
    /// deletes one. A trip deleted or merged away there comes back.
    private func keepsTripInZone(_ key: SyncRecordKey) -> Bool {
        guard database == .sharedDatabase, key.type == .trip, let base = state.base(for: key) else { return false }
        local.apply(base)
        return true
    }

    /// On the partner's Mac: their own photo that `record` is, or hangs off.
    private func partnersOwnPhoto(of record: SyncRecord) -> SyncRecord? {
        guard database == .sharedDatabase, !isPhoneMode, let key = photoKey(of: record),
              let photo = key == record.key ? record : local.record(for: key),
              accounts.role(of: photo.fields["ownerAccountID"]?.stringValue) == .me, !isOthersPhoto(key) else { return nil }
        return photo
    }

    /// On the partner's Mac: their own photo, or something on it, while the
    /// photo is here in no trip the zone has. The zone may still hold it
    /// until its removal is sent; what is written meanwhile is private.
    private func isOnPartnersPrivatePhoto(_ record: SyncRecord) -> Bool {
        guard let photo = partnersOwnPhoto(of: record) else { return false }
        return ref(photo, "tripID").map { !state.hasBase(for: SyncRecordKey(.trip, $0)) } ?? true
    }

    /// Whether a changed record belongs in the shared zone, adding it to the
    /// shared set when it hangs off something already shared (a new memory,
    /// favorite or tag on a shared photo; a new photo in a shared trip). The
    /// place, tag or chapter it points at is pulled in with it. Anything
    /// else waits for the next full ``updateSharedKeys(_:)``.
    private func joinSharedSet(_ record: SyncRecord) -> Bool {
        guard exitedSaves[record.key] == nil else { return false }
        guard var keys = sharedKeys else { return true }
        if keys.contains(record.key) { return true }
        let anchors = anchorKeys(of: record)
        let joinsByDailyMembership: Bool = {
            guard let dailyBelongsToZone else { return false }
            switch record.type {
            case .dailyMoment:
                return (space == .shared || space == .circle) && dailyBelongsToZone(record)
            case .circleMeta:
                return space == .circle && dailyBelongsToZone(record)
            default:
                return false
            }
        }()
        let joinsAsStandaloneCoupleRitual = space == .shared && coupleRitualsEnabled() && (
            (record.type == .timeCapsule && ref(record, "mediaID") == nil)
            || record.type == .milestoneDate
            || record.type == .wishlistPlace
        )
        guard joinsByDailyMembership || joinsAsStandaloneCoupleRitual || anchors.contains(where: { keys.contains($0) }) else { return false }
        keys.insert(record.key)
        // Direct additions on a selected anchor participate in the next
        // scope diff. Fetch-only additions remain unplaced.
        func include(_ row: SyncRecord) {
            scopeKeys?.insert(row.key)
            if resolvedLinks != nil {
                resolvedLinks?[row.key] = row.type.spec.ownership == .shared ? [:] : Self.scopeLinks(row)
                indexWitnesses(row)
            }
        }
        var selected = ownerShare && (joinsByDailyMembership || joinsAsStandaloneCoupleRitual
            || anchors.contains { scopeKeys?.contains($0) == true })
        if keyOnlyScope, !selected, !anchors.isEmpty {
            // A fetched photo or memory may be a live path to a selected
            // trip without itself having appeared in the last scope diff.
            selected = matchesResolvedScope(record, directAddition: true)
        }
        if selected { include(record) }
        let pulledIn: [SyncRecordType] = [.place, .tag, .userGroup]
        for field in record.type.spec.references {
            guard let target = field.target, pulledIn.contains(target),
                  let id = ref(record, field.name) else { continue }
            var next: SyncRecordKey? = SyncRecordKey(target, id)
            while let key = next, !keys.contains(key), let parent = local.record(for: key) {
                keys.insert(key)
                // Dependencies need the same reverse witnesses and exit
                // accounting as if the resolver had already seen this row.
                if selected { include(parent) }
                if !state.hasBase(for: key), pushOnly?(parent) ?? true, !waitsForCatchUp(key) { enqueuePendingSave(key) }
                next = target == .place ? ref(parent, "parentID").map { SyncRecordKey(.place, $0) } : nil
            }
        }
        sharedKeys = keys
        return true
    }

    /// What a record hangs off: its trip, photo or memory.
    private func anchorKeys(of record: SyncRecord) -> [SyncRecordKey] {
        record.anchorKeys(includingTrip: true)
    }

    private func ref(_ record: SyncRecord, _ field: String) -> String? {
        record.fields[field]?.stringValue
    }

    /// The photo a record is, or hangs off however far down: a comment or
    /// an earlier version under a memory on it, the other person's note
    /// about a place or day made from a photo note. Parents are looked up in
    /// the zone first (every type a reference may point at), then on this
    /// Mac. This person's own note about a place, a day or a trip (and its
    /// earlier versions) is about more than the photo note it came from (a
    /// place note holds all their words about the place): it hangs off no
    /// photo, and follows the rules for their own records.
    private func photoKey(of record: SyncRecord, depth: Int = 0) -> SyncRecordKey? {
        guard depth < 4 else { return nil }
        func up(_ types: [SyncRecordType], _ field: String) -> SyncRecordKey? {
            guard let id = ref(record, field) else { return nil }
            let keys = types.map { SyncRecordKey($0, id) }
            let parent = keys.lazy.compactMap { self.state.base(for: $0) }.first
                ?? keys.lazy.compactMap { self.local.record(for: $0) }.first
            return parent.flatMap { photoKey(of: $0, depth: depth + 1) }
        }
        switch record.type {
        case .mediaItem:
            return record.key
        case .previewAsset, .memory, .mediaTag, .favorite, .userGroupItem, .photoNote, .placeOverride, .faceObservation,
             .timeCapsule, .voiceMemory:
            return ref(record, "mediaID").map { SyncRecordKey(.mediaItem, $0) }
        case .comment, .memoryStamp:
            return up([.memory], "memoryID")
        case .memoryRevision:
            return up([.memory, .photoNote, .placeNote, .collectionMemory, .comment], "memoryID")
        case .placeNote, .collectionMemory:
            if accounts.canEdit(record) { return nil }
            return up([.photoNote], "sourceNoteID")
        case .place, .tag, .trip, .userGroup, .person, .peopleGroup, .knownPlaceBook,
             .circleMeta, .dailyMoment, .dailyReply, .dailyReaction,
             .milestoneDate, .wishlistPlace:
            return nil
        }
    }

    /// The zone's copy of the photo a zone record is, or hangs off.
    private func zonePhoto(of record: SyncRecord) -> SyncRecord? {
        if record.type == .mediaItem { return record }
        return photoKey(of: record).flatMap { state.base(for: $0) }
    }

    /// Whose photo a zone record is, or hangs off, going by the zone's copy
    /// of the photo; nil when the zone holds no such photo. Never this Mac's
    /// own copy: the same file imported on both Macs is the other person's
    /// photo in the zone and this person's own here.
    private func photoOwner(of record: SyncRecord) -> SyncAuthorRole? {
        zonePhoto(of: record).map { accounts.role(of: $0.fields["ownerAccountID"]?.stringValue) }
    }

    /// Whether a zone record is one of this person's photos, or hangs off one.
    private func hangsOffOwnPhoto(_ record: SyncRecord) -> Bool {
        photoOwner(of: record) == .me
    }

    /// The other person's photo, or anything on it: their words and this
    /// person's, tags, chapter rows, its preview. On the owner's Mac these
    /// leave the share with the photo and are set aside (``setAside(_:)``),
    /// never deleted from the zone: the photo's owner takes them out. This
    /// person's words on it stay with the photo on the other Mac (here the
    /// app deletes a photo's memories with it), and come back with it.
    private func isOnOthersPhoto(_ base: SyncRecord) -> Bool {
        if base.type == .mediaItem {
            return accounts.role(of: base.fields["ownerAccountID"]?.stringValue) != .me
        }
        return photoOwner(of: base).map { $0 != .me } ?? false
    }

    /// On the owner's Mac: something of this person's whose chain up to its
    /// photo has lost a link, gone from the zone and from here: the other
    /// person's Mac took their photo (or memory) out of the share, or
    /// deleted it. This Mac cannot tell which, so it never deletes: it
    /// forgets the record and leaves the zone copy, which stays with the
    /// photo on the other Mac. When the other person deleted it for good,
    /// the app has removed it there too, and the zone copy is seen by no one.
    private func lostWhatItHangsOff(_ base: SyncRecord, isHere: (SyncRecordKey) -> Bool) -> Bool {
        guard database == .privateDatabase else { return false }
        var current = base
        for _ in 0..<8 {
            let up = current.anchorKeys(includingTrip: false)
            guard !up.isEmpty else { return false }
            guard let next = up.lazy.compactMap({ self.state.base(for: $0) }).first else {
                // A place or tag gone from the zone is not a photo taken out.
                let takenOut: Set<SyncRecordType> = [.mediaItem, .memory, .photoNote, .collectionMemory, .placeNote, .comment]
                return up.contains { takenOut.contains($0.type) } && !up.contains(where: isHere)
            }
            current = next
        }
        return false
    }

    /// Words or choices this person signs (memories, notes, comments,
    /// favorites, a name for a place), as opposed to shared records.
    private func isOwnWriting(_ record: SyncRecord) -> Bool {
        if case .shared = record.type.spec.ownership { return false }
        return accounts.canEdit(record)
    }

    /// Something that disappeared here together with the other person's
    /// photo it rests on (the photo was purged here, and what was on it
    /// with it): a tag, chapter row or preview, or this person's own words
    /// on it. Like the photo, it stays in the zone, with the photo on the
    /// other Mac.
    private func wentWithOthersPhoto(_ base: SyncRecord, isHere: (SyncRecordKey) -> Bool) -> Bool {
        guard base.type != .mediaItem, photoOwner(of: base).map({ $0 != .me }) ?? false,
              let photo = photoKey(of: base), photo != base.key else { return false }
        return !isHere(photo)
    }

    /// On the owner's Mac: the zone copy of the other person's photo (or
    /// what it rests on) sits in a trip that is no longer shared here.
    private func leftTheShareHere(_ base: SyncRecord) -> Bool {
        guard database == .privateDatabase, let sharedTrips = sharedTripIDs,
              let photo = zonePhoto(of: base), let tripID = ref(photo, "tripID") else { return false }
        return !sharedTrips.contains(tripID)
    }

    /// The other person's photo, or something hanging off it, that left the
    /// scope only because this Mac moved the photo: the zone still has it in
    /// a shared trip, and reconcile puts it back.
    private func hangsOffOthersPhotoStillShared(_ base: SyncRecord, sharedTrips: Set<String>) -> Bool {
        guard let photo = zonePhoto(of: base),
              accounts.role(of: photo.fields["ownerAccountID"]?.stringValue) != .me,
              let tripID = ref(photo, "tripID") else { return false }
        return sharedTrips.contains(tripID)
    }

    /// The other person's photo purged here (with the tags and chapter rows
    /// that went with it), or something set aside on a photo their Mac has
    /// since taken out. Only the photo's owner takes it out of the zone;
    /// this Mac drops its copy and its zone copy.
    private func letGo(_ key: SyncRecordKey) {
        if isOwnText(key) { return leaveInTheZone(key) }
        setAsideKeys.remove(key)
        discardPending(key)
        state.removeBase(key)
        sharedKeys?.remove(key)
        deferred.remove(key)
        local.applyDeletion(key)
    }

    /// Text this person wrote, with its earlier versions, on either person's
    /// devices. When the other person's photo it is on leaves them, it stays in
    /// the library without the photo, unseen, and is on it when it returns
    /// (the library keeps this person's memories the same way,
    /// ``SyncLocalStore/applyDeletion(_:)``). Choices (a favorite, a name for
    /// a place) go with the photo.
    private func isOwnText(_ key: SyncRecordKey) -> Bool {
        let texts: Set<SyncRecordType> = [.memory, .memoryRevision, .photoNote, .comment, .voiceMemory]
        guard space == .shared, texts.contains(key.type), let mine = local.record(for: key) else { return false }
        return isOwnWriting(mine)
    }

    /// On the partner's devices: own text whose photo of the owner's (or
    /// memory on it, or trip a note is about) left the share. It stays in the
    /// zone too, so every deletion of such text there is one made by hand,
    /// and is applied on all of this person's devices. What hangs off this
    /// person's own photo here still leaves, and so do notes about a day or a
    /// place.
    private func lostTheirPhoto(_ base: SyncRecord) -> Bool { missingAbove(base) != nil }

    private static let textTypes: Set<SyncRecordType> = [.memory, .memoryRevision, .photoNote, .comment, .voiceMemory, .collectionMemory]

    /// What such text lost: the owner's photo, or the memory or trip that is
    /// not here.
    private func missingAbove(_ base: SyncRecord) -> SyncRecordKey? {
        guard Self.textTypes.contains(base.type) else { return nil }
        var current = base
        for _ in 0..<8 {
            if current.type == .placeNote { return nil }
            if current.type == .collectionMemory {
                guard ref(current, "scopeRaw") == "trip", let id = ref(current, "scopeKey") else { return nil }
                return local.record(for: SyncRecordKey(.trip, id)) == nil ? SyncRecordKey(.trip, id) : nil
            }
            let up = current.anchorKeys(includingTrip: false)
            guard !up.isEmpty else { return nil }
            guard let next = up.lazy.compactMap({ self.state.base(for: $0) ?? self.local.record(for: $0) }).first else {
                return up.contains(where: ownGone.contains) ? nil : up.first
            }
            if next.type == .mediaItem { return accounts.role(of: next.fields["ownerAccountID"]?.stringValue) != .me ? next.key : nil }
            current = next
        }
        return nil
    }

    /// This person's own photos and texts that left the zone since launch.
    /// What still hangs off one (written offline on another device, or an
    /// earlier wording) did not lose the other person's photo: it leaves too.
    private var ownGone = Set<SyncRecordKey>()

    private func noteOwnGone(_ key: SyncRecordKey) {
        guard space == .shared, database == .sharedDatabase, let base = state.base(for: key) else { return }
        // Asked again when something returns.
        wordsByWhatTheyLost = nil
        let isMine = accounts.canEdit(base) && (key.type == .mediaItem ? !isOthersPhoto(key) : isOwnWriting(base))
        if isMine { ownGone.insert(key) }
    }

    /// On the partner's devices: own texts in the zone, by what they lost.
    /// Read from the last known versions when something returns.
    private var wordsByWhatTheyLost: [SyncRecordKey: [SyncRecordKey]]?
    /// Texts whose photo is back, for the next scope pass (on a Mac, a save
    /// goes out only once a pass has placed it).
    private var returnedWords = Set<SyncRecordKey>()

    /// The zone has something it had not, as far as this device knows. Words
    /// that lost it are sent once more, unchanged: an owner's device holds
    /// back a deletion of words it saw left behind, because a Mac up to 1.2.0
    /// deletes them by itself, and this tells it that the next one is made by
    /// hand. Queued at once, so a relaunch before the next pass keeps it.
    private func resendWords(thatLost key: SyncRecordKey) {
        guard space == .shared, database == .sharedDatabase, [.mediaItem, .memory, .trip].contains(key.type), !state.hasBase(for: key) else { return }
        ownGone.remove(key)
        if wordsByWhatTheyLost == nil {
            var found: [SyncRecordKey: [SyncRecordKey]] = [:]
            for text in state.allBaseKeys() where Self.textTypes.contains(text.type) {
                if let base = state.base(for: text), isOwnWriting(base), let lost = missingAbove(base) { found[lost, default: []].append(text) }
            }
            wordsByWhatTheyLost = found
        }
        for text in wordsByWhatTheyLost?.removeValue(forKey: key) ?? [] where pending.pending(text) == nil && local.record(for: text) != nil {
            returnedWords.insert(text)
            pending.enqueueSave(text)
            pendingDirty = true
            pendingMustFlushImmediately = true
        }
    }

    private func resendReturnedWords(_ keys: Set<SyncRecordKey>) {
        for key in returnedWords.intersection(keys).sorted() where pending.pending(key) == nil && state.hasBase(for: key) {
            enqueuePendingSave(key)
        }
        returnedWords.subtract(keys)
    }

    /// The server's version differs from the last one seen here, though the
    /// words may be the same.
    private func wasSentAgain(_ key: SyncRecordKey, tag: String?, fields: Data?) -> Bool {
        if let tag { return state.baseChangeTag(for: key).map { $0 != tag } ?? false }
        guard let fields, let known = state.baseEntry(for: key)?.systemFields else { return false }
        return fields != known
    }

    /// Own text on the other person's photo that left the share: the
    /// zone keeps it for the photo's return, and so does this Mac, with the
    /// zone's version. So a newer version from another device still comes in,
    /// and its deletion there is one made by hand.
    private func leaveInTheZone(_ key: SyncRecordKey) {
        discardPending(key)
        sharedKeys?.remove(key)
        deferred.remove(key)
        setAsideKeys.remove(key)
    }

    /// Keys this Mac set aside in this session, so later scope updates skip
    /// them. Not saved: after a relaunch they are set aside once more.
    private var setAsideKeys = Set<SyncRecordKey>()

    /// The other person's things that left the share on the owner's Mac
    /// (their trip no longer shared, deleted or merged away here). They are
    /// theirs: their Mac takes them out of the zone and keeps them. This Mac
    /// takes its copy away but keeps the zone copy, so sharing the trip
    /// again, or undoing the delete, before their Mac acts brings them back
    /// (``restoreSetAside(trips:)``). Their Mac's deletion clears the zone
    /// copy here too.
    private func setAside(_ key: SyncRecordKey) {
        if isOwnText(key) { return leaveInTheZone(key) }
        discardPending(key)
        sharedKeys?.remove(key)
        deferred.remove(key)
        setAsideKeys.insert(key)
        // A preview is only a file here: it stays, ready for the photo's
        // return, and goes when the zone copy does.
        if key.type != .previewAsset { local.applyDeletion(key) }
    }

    /// A fetched record this Mac set aside, whose photo is still outside the
    /// trips shared here or gone from the zone. The zone echoing this Mac's
    /// own save, or the photo's owner changing it, does not bring it back.
    private func staysSetAside(_ record: SyncRecord) -> Bool {
        guard setAsideKeys.contains(record.key) else { return false }
        guard let photo = zonePhoto(of: record), let tripID = ref(photo, "tripID") else { return true }
        guard let sharedTrips = sharedTripIDs else { return false }
        return !sharedTrips.contains(tripID)
    }

    /// The other person's photos that were set aside here and came back
    /// with a fetch, into a trip shared here.
    private var photosBack = Set<SyncRecordKey>()

    /// Puts back what was set aside on the other person's photos in trips
    /// shared again here, or on their photos that came back by themselves
    /// (``setAside(_:)``).
    private func restoreSetAside(trips: Set<String>) {
        let photos = photosBack
        photosBack.removeAll()
        guard !trips.isEmpty || !photos.isEmpty else { return }
        var returning: [SyncRecord] = []
        for key in orderedBaseKeys() where !isIgnored(key) {
            guard let base = state.base(for: key), isOnOthersPhoto(base), let photo = zonePhoto(of: base) else { continue }
            let tripID = ref(photo, "tripID")
            guard photos.contains(photo.key) || tripID.map({ trips.contains($0) }) ?? false else { continue }
            returning.append(base)
        }
        // Photos before what hangs off them.
        returning.sort { $0.type.uploadRank < $1.type.uploadRank }
        for base in returning {
            setAsideKeys.remove(base.key)
            if local.record(for: base.key) == nil { local.apply(base) }
        }
    }

    /// This device deleted a record it had synced.
    public func localRecordDeleted(_ key: SyncRecordKey) {
        guard !isIgnored(key) else { return }
        deferred.remove(key)
        guard key.type.spaces.contains(space) else {
            discardPending(key)
            return
        }
        if let deleteGuard = pushOnlyDelete ?? pushOnly, let record = state.base(for: key) ?? savesInFlight[key]?.record, !deleteGuard(record) { return }
        if keepsTripInZone(key) { return }
        if !isPhoneMode, let base = state.base(for: key), isOthersPhoto(key) || wentWithOthersPhoto(base, isHere: { local.record(for: $0) != nil }) {
            if !leftTheShareHere(base) { letGo(key) }
            return
        }
        if state.hasBase(for: key) {
            enqueuePendingDelete(key)
        } else if isPhoneMode, savesInFlight[key] != nil {
            // The first save is already on its way up: leave a delete
            // tombstone so the deletion goes out once the save lands.
            enqueuePendingDelete(key)
        } else if ownerShare, let sent = firstSaves[key] {
            // Its first save was sent and never answered, so a copy may be
            // in the zone. Before the first scope pass the queued save stays
            // as the sign that the library held it (it cannot go out without
            // the record); after that pass the exit checks start right away.
            if scopeKeys != nil {
                discardPending(key)
                exitedSaves[key] = sent
                scopeKeys?.remove(key)
                sharedKeys?.remove(key)
            }
        } else {
            // Never reached the server: forget the unsent save. While
            // catching up after a restore the zone may hold it all the same:
            // its copy does not come back (``restoredKeys``).
            discardPending(key)
        }
    }

    /// The record currently in flight for `key`, if its first save is on its
    /// way up in phone mode.
    func inFlightSaveRecord(for key: SyncRecordKey) -> SyncRecord? {
        savesInFlight[key]?.record
    }

    var inFlightSaveRecords: [SyncRecord] { savesInFlight.values.map(\.record) }

    /// Drops an unsent save without leaving a delete tombstone (for example a
    /// record that left the phone together with a photo it rests on).
    func discardUnsentSave(_ key: SyncRecordKey) {
        deferred.remove(key)
        if !state.hasBase(for: key) {
            discardPending(key)
        }
    }

    /// Queues server-side removal from the owner's `moments-shared` zone only,
    /// leaving `local` and `moments-own` untouched.
    @discardableResult
    public func removeFromSharedZoneOnly(_ keys: Set<SyncRecordKey>) -> Set<SyncRecordKey> {
        guard space == .shared, database == .privateDatabase else { return [] }
        var queued = Set<SyncRecordKey>()
        for key in keys.sorted() where key.type.spaces.contains(.shared) && !isIgnored(key) && state.hasBase(for: key) {
            deferred.remove(key)
            if authorizedZoneRemovals.insert(key).inserted { authorizedZoneRemovalsDirty = true }
            if pending.pending(key)?.operation != .delete { enqueuePendingDelete(key) }
            queued.insert(key)
        }
        return queued
    }

    /// Discards any queued saves or deletes (and in-flight phone saves) for
    /// keys currently ignored by ``ignoresKey``, so turning a feature flag off
    /// never sends stale deletes to the server and never leaves stale saves
    /// wedged in `pending`. Returns whether anything was discarded.
    @discardableResult
    public func discardIgnoredPending() -> Bool {
        var changed = false
        for key in pending.keys(for: .save) + pending.keys(for: .delete) where isIgnored(key) {
            discardPending(key)
            deferred.remove(key)
            savesInFlight.removeValue(forKey: key)
            changed = true
        }
        return changed
    }

    /// Resolves a phone's older-stamped local copy against the zone's newer
    /// copy as a conflict: the zone's words win on the phone and the phone's
    /// words are kept as an earlier version.
    func resolveOlderLocalCopy(_ mine: SyncRecord, against zoneBase: SyncRecord) {
        guard !isIgnored(mine.key) else { return }
        let result = SyncMerger.merge(base: nil, local: mine, server: zoneBase)
        local.apply(result.merged)
        keep(result.keptRevisions)
        if result.needsUpload, pushOnly?(result.merged) ?? true {
            enqueuePendingSave(mine.key)
        }
    }

    /// Compares a full snapshot of this device's records with what the
    /// server last held and queues the differences: records changed or added
    /// since, and records deleted here. The app calls it a moment after its
    /// saves settle (and at launch), so it needs no per-edit hooks and also
    /// catches edits made while sync was off. Records are in local spelling.
    public func reconcile(localRecords: [SyncRecord]) {
        reconcile(localRecords: localRecords, unchanged: nil, previouslyDeferred: [])
    }

    private func reconcile(
        localRecords: [SyncRecord], unchanged: [SyncRecordKey: UInt64]?, previouslyDeferred: Set<SyncRecordKey>
    ) {
        guard !isPhoneMode else { return }
        ownPhotoKeys = [:]
        // This pass sees where the own zone put them.
        if let reads = ownZone?.completedReads() { unsettledPlaces = unsettledPlaces.filter { reads <= $0.value } }
        _ = discardIgnoredPending()
        let localRecords = localRecords.filter { $0.type.spaces.contains(space) && !isIgnored($0.key) }
        if state.isCatchingUpAfterRestore { noteRestoredLibrary(localRecords) }
        var present = Set<SyncRecordKey>()
        present.reserveCapacity(localRecords.count)
        // Presence is still checked for every row, including records restored
        // during the scope update. Only proven matches bypass reconciliation.
        let candidates: [SyncRecord]
        if let unchanged {
            candidates = localRecords.filter { record in
                let key = record.key
                present.insert(key)
                if appliedMoves.contains(key) { return true }
                if let digest = unchanged[key] {
                    return state.baseComparableDigest(for: key) != digest
                }
                // A photo outside the share with no base can only join by
                // its trip. Keep it deferred while both are still outside.
                // Check the current row, so a move into scope is never lost.
                if key.type == .mediaItem, previouslyDeferred.contains(key),
                   sharedKeys?.contains(key) == false, !state.hasBase(for: key),
                   pending.pending(key) == nil, !isHeld(key), !setAsideKeys.contains(key),
                   let trip = record.string("tripID"), sharedKeys?.contains(SyncRecordKey(.trip, trip)) == false {
                    deferred.insert(key)
                    return false
                }
                return true
            }
        } else {
            candidates = localRecords
        }
        for record in bucketed(candidates, key: \.key) {
            if unchanged == nil { present.insert(record.key) }
            let record = appliedMoves.remove(record.key) != nil ? local.record(for: record.key) ?? record : record
            // Set aside by the scope update that ran on this snapshot.
            guard pending.pending(record.key) == nil, !setAsideKeys.contains(record.key) else { continue }
            if scaleEnabled {
                if let baseDigest = state.baseComparableDigest(for: record.key),
                   baseDigest == Self.comparableDigest(record) {
                    continue
                }
            } else if let base = state.base(for: record.key),
                      Self.comparable(record).digest == Self.comparable(base).digest {
                continue
            }
            // Keep the resolved row for membership. Only the current author
            // may authorize it, and only while its scope inputs still match.
            if let resolvedLinks, !keyOnlyScope {
                guard resolvedLinks[record.key] != nil else {
                    deferred.insert(record.key)
                    continue
                }
                guard let live = liveRow(record.key) else { continue }
                consider(record, authorizingWith: live)
            } else {
                consider(record)
            }
        }
        // While catching up after a restore, the zone is not all here yet:
        // whether a record deleted here leaves the zone, or is only let go
        // here (one that rests on the other person's photo), is decided once
        // it is. Until then its zone copy stays out
        // (``fetched(_:recordName:systemFields:)``), and nothing leaves the
        // zone; a delete made here meanwhile goes out then. One made while
        // what it hangs off is here is noted now, so it goes out even when
        // the zone takes that out first (``deletedHere``).
        if state.isCatchingUpAfterRestore {
            noteDeletedHere(present: present)
            return
        }
        // Words edited and then deleted before the edit was sent (it waited
        // for its box, or offline): the queued save has nothing left to send,
        // and must not hide the deletion.
        func isMissing(_ key: SyncRecordKey) -> Bool {
            guard key.type.spaces.contains(space), !isIgnored(key), !present.contains(key) else { return false }
            return pending.pending(key) == nil
                || (pending.hasPendingSave(key) && key.type.spec.fields.contains(where: \.isAuthoredText))
        }
        // In the own zone, never delete server records while a fetch is still
        // under way or before the first fetch after launch has finished: a
        // freshly reset or mid-fetch Mac waits until the whole zone is here.
        if space == .own && !zoneIsComplete {
            if state.allBaseKeys().contains(where: isMissing) { waitedForWholeZone = true }
            return
        }
        // Decided before anything is let go, while every photo is known.
        var deleting: [SyncRecordKey] = []
        var lettingGo: [SyncRecordKey] = []
        let missingKeys = state.allBaseKeys().filter(isMissing)
        for key in bucketed(missingKeys, key: { $0 }) {
            guard exitedSaves[key] == nil, let base = state.base(for: key), accounts.canEdit(base) else { continue }
            if setAsideKeys.contains(key) {
                // Set aside with the other person's photo, which their Mac
                // has since taken out (or deleted): nothing is left to come
                // back to.
                if lostWhatItHangsOff(base, isHere: { present.contains($0) }) { lettingGo.append(key) }
                continue
            }
            // Put back after the snapshot was taken (``restoreSetAside(trips:)``).
            if local.record(for: key) != nil { continue }
            if keepsTripInZone(key) { continue }
            // Only the person who added a photo takes it out of the zone,
            // with the tags and chapter rows that went with it here. What
            // left the share with its trip is set aside, not gone.
            if isOthersPhoto(key) || wentWithOthersPhoto(base, isHere: { present.contains($0) }) {
                if !leftTheShareHere(base) { lettingGo.append(key) }
            } else if lostWhatItHangsOff(base, isHere: { present.contains($0) }) {
                lettingGo.append(key)
            } else {
                deleting.append(key)
            }
        }
        for key in lettingGo { letGo(key) }
        for key in deleting { enqueuePendingDelete(key) }
    }

    /// The zone holds this record as the other person's photo.
    private func isOthersPhoto(_ key: SyncRecordKey) -> Bool {
        guard key.type == .mediaItem, let base = state.base(for: key) else { return false }
        return accounts.role(of: base.fields["ownerAccountID"]?.stringValue) != .me
    }

    /// The scope or the library changed shape: `keys` is
    /// ``SharingScopeResolver/includedKeys(scope:records:)`` over this
    /// device's records. Records that joined are queued for upload. On the
    /// owner's device, records that left are removed from the shared zone;
    /// his own stay on his Mac with what she wrote on them
    /// (``wentWithWhatItIsAbout(_:)``), and her photos leave it (her Mac
    /// keeps them).
    /// The partner's device removes from the zone only her own photos that
    /// left the shared trips, with what hangs off them, and her notes about a
    /// day or a place; what she wrote on his photos stays. Zone records the
    /// resolver never placed (for example a note about a place name the
    /// owner's Mac does not know) are left alone.
    public func updateSharedKeys(_ keys: Set<SyncRecordKey>, wholeLibrary: Bool = false) {
        resolvedLinks = nil
        witnesses.removeAll()
        keyOnlyScope = ownerShare && !wholeLibrary
        if keyOnlyScope {
            // The key-only caller has no snapshot to retain. Capture live
            // edges now, then recheck the same paths before sending.
            resolvedLinks = [:]
            for key in keys {
                guard let row = liveRow(key) else { continue }
                resolvedLinks?[key] = row.type.spec.ownership == .shared ? [:] : Self.scopeLinks(row)
                indexWitnesses(row)
            }
        }
        updateSharedKeys(keys, snapshot: [], memoryChanges: nil, unchanged: nil)
    }

    // Local comparable digests only, never authorization or outgoing payloads.
    // The server may have acknowledged an older version during a local edit,
    // so even an unchanged row must match the current base before skipping.
    private var comparedRows: [SyncRecordKey: UInt64] = [:]


    /// The app passes the snapshot used to resolve these keys. Only named
    /// memory edits (including their photo rows) on a continuous snapshot
    /// may carry comparisons forward. Every other kind of save reads afresh.
    public func reconcileSharedSnapshot(
        _ snapshot: [SyncRecord], keys: Set<SyncRecordKey>, memoryChanges: Set<SyncRecordKey>?,
        wholeLibrary: Bool = false, didResolveScope: () -> Void = {}
    ) {
        resolvedLinks = nil
        witnesses.removeAll()
        keyOnlyScope = false
        if space == .shared && !isPhoneMode && !wholeLibrary {
            var links: [SyncRecordKey: [String: SyncValue]] = [:]
            var ambiguous = Set<SyncRecordKey>()
            var revisionParents = Set<SyncRecordKey>()
            for row in snapshot where keys.contains(row.key) {
                if row.type == .memoryRevision { revisionParents.formUnion(row.anchorKeys()) }
                indexWitnesses(row)
                let shared = row.type.spec.ownership == .shared
                if links.updateValue(shared ? [:] : Self.scopeLinks(row), forKey: row.key) != nil {
                    ambiguous.insert(row.key)
                }
            }
            if !revisionParents.isEmpty {
                var seen = Set<String>()
                var collisions = Set<String>()
                for row in snapshot where revisionParents.contains(row.key) && !seen.insert(row.id).inserted {
                    collisions.insert(row.id)
                }
                // Only the untyped revision link is ambiguous. A comment
                // can still identify its memory by type.
                if !collisions.isEmpty {
                    for row in snapshot where row.type == .memoryRevision {
                        if let id = row.string("memoryID"), collisions.contains(id) { ambiguous.insert(row.key) }
                    }
                }
            }
            for key in ambiguous { links[key] = nil }
            resolvedLinks = links
        }
        if resolvedLinks != nil { phaseRows = [:] }
        defer { phaseRows = nil }
        let previouslyDeferred: Set<SyncRecordKey> = memoryChanges == nil ? [] : deferred
        var matching: [SyncRecordKey: UInt64]?
        updateSharedKeys(keys, snapshot: snapshot, memoryChanges: memoryChanges) { matching = $0 }
        didResolveScope()
        phaseRows?.removeAll()
        reconcile(localRecords: snapshot, unchanged: matching, previouslyDeferred: previouslyDeferred)
    }

    private func updateSharedKeys(
        _ keys: Set<SyncRecordKey>, snapshot: [SyncRecord], memoryChanges: Set<SyncRecordKey>?,
        unchanged report: (([SyncRecordKey: UInt64]) -> Void)?
    ) {
        guard !isPhoneMode else { return }
        if !state.isCatchingUpAfterRestore { holdWhatMayHaveBeenDropped(keys) }
        holdWhatRestsOnPrivate(keys)
        var keys = Set(keys.filter { $0.type.spaces.contains(space) && !isHeld($0) && !isIgnored($0) })
        keys.formUnion(sharedOnTheirCopies(outside: keys))
        let reuse = scaleEnabled && space == .shared && !snapshot.isEmpty && !state.isCatchingUpAfterRestore
        let previous = comparedRows
        comparedRows = [:]
        if state.isCatchingUpAfterRestore {
            // After a restore: the zone is not all here yet, and the restored
            // library may hold what was taken out of it since the backup.
            // Edits to what the zone has shown this Mac go out; nothing else
            // goes in and nothing leaves until the catch-up is done
            // (``finishCatchingUpAfterRestore(localRecords:sharedKeys:saveLibrary:)``).
            // The scope is then worked out afresh against the whole zone, as
            // at launch, so a trip unshared before the restore still leaves.
            if ownerShare { restoringKeys = keys }
            sharedKeys = keys.union(state.allBaseKeys().filter { $0.type.spaces.contains(space) && !isIgnored($0) })
            waitedForWholeZone = true
            return
        }
        if space == .own && !zoneIsComplete {
            // While the own zone is still fetching (or before its first fetch
            // after launch), new local records may queue for upload, but
            // nothing leaves the zone and `scopeKeys` stays untouched so the
            // full diff runs once the whole zone is here.
            let baseKeys = Set(state.allBaseKeys().filter { $0.type.spaces.contains(space) && !isIgnored($0) })
            sharedKeys = keys.union(baseKeys)
            for key in keys where !state.hasBase(for: key) {
                if let record = local.record(for: key), accounts.canEdit(record) {
                    enqueuePendingSave(key)
                }
            }
            for key in deferred where keys.contains(key) {
                if let record = local.record(for: key), accounts.canEdit(record) {
                    enqueuePendingSave(key)
                }
            }
            deferred.removeAll()
            if !baseKeys.subtracting(keys).isEmpty {
                waitedForWholeZone = true
            }
            return
        }
        restoringKeys = nil
        let oldScope = (scopeKeys ?? initialScope(newKeys: keys)).union(recoveredFirstSaves)
        recoveredFirstSaves.removeAll()
        let unplaced = (sharedKeys ?? []).subtracting(oldScope).filter { state.hasBase(for: $0) }
        if ownerShare, scopeKeys == nil {
            // A save sent before this launch was in no scope this session
            // knows, so the diff below cannot find it. A queued delete
            // already takes it out, and so does a version fetched since.
            // With neither the record nor its queued save, the library may
            // never have been saved: the next fetch brings the copy back.
            for (key, sent) in firstSaves
            where !keys.contains(key) && !isIgnored(key) && !state.hasBase(for: key)
                && pending.pending(key)?.operation != .delete
                && (local.record(for: key) != nil || pending.hasPendingSave(key)) {
                discardPending(key)
                exitedSaves[key] = sent
            }
        }
        scopeKeys = keys
        sharedKeys = keys.union(unplaced)
        let diff = SharingScopeResolver.difference(old: oldScope, new: keys)
        let usedByOthers = usedByOthersPhotos(ifAnyOf: exitedSaves.keys)
        for (key, sent) in exitedSaves {
            if keys.contains(key) {
                exitedSaves[key] = nil
                if !state.hasBase(for: key) { firstSaves[key] = sent }
            } else if let server = state.base(for: key), !settleExit(server, inPassWith: usedByOthers) {
                // A deferred destination is now known to be shared.
                local.apply(server)
                appliedMoves.insert(key)
                sharedKeys?.insert(key)
                scopeKeys?.insert(key)
            }
        }
        if reuse {
            let uploads = Set(diff.upload)
            let incremental = memoryChanges.map { changed in
                appliedMoves.isEmpty && diff.removeFromZone.isEmpty && uploads.isSubset(of: changed)
                    && database == .privateDatabase && zoneIsComplete && !state.isRebuildingEmptyLibrary
                    && !state.isConfirmingShareAfterRestore && pushOnly == nil
            } ?? false
            var unchanged: [SyncRecordKey: UInt64] = [:]
            var duplicates = Set<SyncRecordKey>()
            for record in snapshot where keys.contains(record.key) {
                let key = record.key
                // Other types can be derived from decisions or external
                // files independently of the saved rows.
                guard key.type == .mediaItem || key.type == .memory || key.type == .trip else { continue }
                if comparedRows[key] != nil { duplicates.insert(key) }
                if incremental, memoryChanges?.contains(key) == false, let digest = previous[key] {
                    unchanged[key] = digest
                    comparedRows[key] = digest
                } else {
                    comparedRows[key] = Self.comparableDigest(record)
                }
            }
            // Two rows can share an ID. Preserve point lookup semantics
            // and compare both rows whenever the snapshot is ambiguous.
            for key in duplicates {
                comparedRows[key] = nil
                unchanged[key] = nil
            }
            if incremental { report?(unchanged) }
        }
        if phaseRows != nil && diff.upload.count > 1 {
            let ids = diff.upload.compactMap { $0.type == .mediaItem ? $0.id : nil }
            if ids.count > 1 {
                for photo in local.livePhotos(ids: ids) where photo.type == .mediaItem {
                    if phaseRows?.updateValue(photo, forKey: photo.key) != nil {
                        resolvedLinks?[photo.key] = nil
                    }
                }
            }
        }
        for key in diff.upload where !state.hasBase(for: key) {
            if resolvedLinks != nil || local.record(for: key).map(accounts.canEdit) == true {
                enqueuePendingSave(key)
            }
        }
        // Shared again before the partner's Mac took their words out of the
        // zone: that deletion may still come, and must not count as one made
        // by hand now that the photo is there again. Asked before the photo's own
        // removal is withdrawn; one that never went out can't have told them.
        for key in diff.upload where state.base(for: key).map({ wentWithWhatItIsAbout($0, onceSent: true) }) == true { keptWords.insert(key) }
        resendReturnedWords(keys)
        // Back in the scope before its removal went out (a trip shared
        // again, or a delete undone): it stays in the zone.
        var returningTrips = Set(diff.upload.filter { $0.type == .trip }.map(\.id))
        for key in keys where pending.pending(key)?.operation == .delete {
            discardPending(key)
            if space == .shared, maybeSentDeletes.contains(key), let mine = local.record(for: key), accounts.canEdit(mine) {
                // The delete may have landed: a save finds out.
                pending.withdrawnDeletes = (pending.withdrawnDeletes ?? []).union([key])
                enqueuePendingSave(key)
            }
            if key.type == .trip { returningTrips.insert(key.id) }
        }
        if database == .privateDatabase {
            let sharedTrips = Set(keys.filter { $0.type == .trip }.map(\.id))
            // A trip shared again, or a delete undone, before the other
            // person's Mac took their things out of the zone.
            restoreSetAside(trips: returningTrips)
            // What the other person's photos still in a shared trip point at
            // (their places, tags and chapters) stays in the zone, even when
            // this Mac's copy of the photo is gone.
            let stillUsed = usedByOthersPhotos(sharedTrips: sharedTrips)
            // What left the scope, and the other person's photos with what
            // hangs off them, which follow the trip they are in whether or
            // not a scope here placed them.
            var leaving = Set(diff.removeFromZone).subtracting(stillUsed).filter { !isIgnored($0) }
            if !scaleEnabled || state.hasNonLocalMedia {
                let outsideCandidates = state.allBaseKeys().filter { !keys.contains($0) && !setAsideKeys.contains($0) && !isIgnored($0) }
                for key in bucketed(outsideCandidates, key: { $0 }) {
                    if let base = state.base(for: key), photoOwner(of: base).map({ $0 != .me }) ?? false {
                        leaving.insert(key)
                    }
                }
            }
            // Decided before anything changes, while every photo is in the
            // zone copy. The other person's photo that this Mac only moved
            // stays: reconcile puts it back. Their photos, with all that is
            // on them, are set aside; this person's own records leave the
            // zone and stay here. What the other person wrote elsewhere (on
            // this person's photos, about a day or a place) is theirs to
            // take out: their Mac does once no shared trip holds it.
            var deleting: [SyncRecordKey] = []
            var settingAside: [SyncRecordKey] = []
            var lettingGo: [SyncRecordKey] = []
            let orderedLeaving = scaleEnabled ? SyncStateStore.bucketedByShard(Array(leaving), key: { $0 }) : leaving.sorted()
            for key in orderedLeaving where !setAsideKeys.contains(key) {
                if ownerShare, exitedSaves[key] != nil || scopeKeys?.contains(key) == true { continue }
                if let sent = firstSaves[key], !state.hasBase(for: key),
                   pending.hasPendingSave(key) || local.record(for: key) != nil {
                    // The scope decision cancels all local retries, including
                    // edits since dispatch. Only a server response can now
                    // justify deleting this key.
                    discardPending(key)
                    exitedSaves[key] = sent
                    continue
                }
                guard let base = state.base(for: key),
                      !hangsOffOthersPhotoStillShared(base, sharedTrips: sharedTrips) else { continue }
                if pending.pending(key)?.operation == .delete {
                    // Deleted here while it was shared: the delete already
                    // queued goes out, as on the partner's Mac, instead of
                    // waiting in the zone with what it hung off.
                    deleting.append(key)
                } else if isOnOthersPhoto(base) {
                    settingAside.append(key)
                } else if accounts.canEdit(base) {
                    // On the other person's photo (or memory), which their
                    // Mac took out of the share: it stays with it there.
                    if lostWhatItHangsOff(base, isHere: { local.record(for: $0) != nil }) {
                        lettingGo.append(key)
                    } else {
                        deleting.append(key)
                    }
                }
            }
            for key in deleting {
                enqueuePendingDelete(key)
                sharedKeys?.remove(key)
            }
            for key in settingAside { setAside(key) }
            for key in lettingGo { letGo(key) }
        } else {
            // The partner takes out only her own things: her photos that
            // left the shared trips (moved back to one of her trips, a join
            // undone, or his trip no longer shared), with what hangs off
            // them that she may change, and her notes about a day or a place
            // that no shared trip holds any more. What she wrote on his
            // photos stays in the zone (``lostTheirPhoto(_:)``). Checked
            // against the zone itself, so a move made while the app was
            // closed counts too. Nothing leaves while one of his trips is
            // only missing here (reconcile puts it back first), or while
            // the zone is not all here yet (``zoneIsComplete``).
            let aTripIsMissingHere = state.allBaseKeys().contains { $0.type == .trip && local.record(for: $0) == nil }
            var leaving: [SyncRecordKey] = []
            let outsideCandidates = state.allBaseKeys().filter { !keys.contains($0) && !isIgnored($0) && pending.pending($0)?.operation != .delete }
            for key in bucketed(outsideCandidates, key: { $0 }) {
                guard let base = state.base(for: key), accounts.canEdit(base) else { continue }
                if hangsOffOwnPhoto(base) {
                    if onlyItsTripIsMissingHere(base) { continue }
                } else {
                    guard isOwnWriting(base), photoOwner(of: base) == nil else { continue }
                    if aTripIsMissingHere || lostTheirPhoto(base) { continue }
                }
                leaving.append(key)
            }
            if zoneIsComplete {
                for key in leaving { enqueuePendingDelete(key) }
            } else if !leaving.isEmpty {
                // Looked at again once the fetch is done.
                waitedForWholeZone = true
            }
        }
        for key in deferred where keys.contains(key) {
            if resolvedLinks != nil || local.record(for: key).map(accounts.canEdit) == true {
                enqueuePendingSave(key)
            }
        }
        deferred.removeAll()
    }

    // MARK: After a restore

    /// While catching up after a restore, a record the zone has not shown
    /// this Mac waits: it is not sent until the whole zone is here. The zone
    /// may hold a newer copy of it, or the other person may have taken it
    /// out since the backup (``finishCatchingUpAfterRestore(localRecords:sharedKeys:saveLibrary:)``).
    private func waitsForCatchUp(_ key: SyncRecordKey) -> Bool {
        state.isCatchingUpAfterRestore && !state.hasBase(for: key)
    }

    /// While catching up after a restore: the restored copy of each record
    /// both people may change that the zone may hold and has not shown this
    /// Mac yet, as this Mac first saw it, before anything changed it here.
    /// When the zone's copy comes, a change made here meanwhile is merged
    /// over it from this copy, field by field: what was changed here goes
    /// out, and what the other person changed since the backup stays
    /// (``fetched(_:recordName:systemFields:)``). The copies of records
    /// changed meanwhile are kept on disk too, for a catch-up that spans
    /// launches (``SyncStateStore/loadRestoredCopies()``).
    private var restoredCopies: [SyncRecordKey: SyncRecord] = [:]
    /// The records among ``restoredCopies`` changed here since the restore.
    private var changedSinceRestore = Set<SyncRecordKey>()
    private var restoredCopiesLoaded = false
    private var restoredCopiesDirty = false
    /// While catching up after a restore: every record of the share the
    /// restored library held that the zone had not shown this Mac yet, as
    /// the first pass after the restore found them, kept on disk for a
    /// catch-up that spans launches (``SyncStateStore/loadRestoredKeys()``).
    /// One that is gone from here when its zone copy comes was deleted here
    /// since, even just before the app quit (``goneSinceRestore(_:base:)``).
    /// Nil until the first pass, or until read from disk.
    private var restoredKeys: Set<SyncRecordKey>?
    private var restoredKeysDirty = false
    /// While catching up after a restore: what left this Mac when the zone
    /// took records out since the restore, as the library said when their
    /// deletions came (``SyncLocalStore/applyDeletion(_:)``): each record,
    /// unless the app kept it, and what the app deleted with it (a photo's
    /// memories, with their earlier versions). None of it was deleted here.
    /// One the zone shows this Mac again and that is put back here is taken
    /// off: gone again, it was deleted here. Kept on disk for a catch-up
    /// that spans launches (``SyncStateStore/loadTakenOutSinceRestore()``).
    /// Nil until read from disk.
    private var takenOutByTheZone: Set<SyncRecordKey>?
    /// What of ``takenOutByTheZone`` is on disk.
    private var takenOutOnDisk = Set<SyncRecordKey>()
    /// While catching up after a restore: what was deleted here while what
    /// it hangs off was here, as a reconcile found it
    /// (``noteDeletedHere(present:)``). A reconcile with the whole zone
    /// here would have sent its delete then; it goes out once the catch-up
    /// is done, even when the zone has taken out what it hung off since.
    /// Kept on disk for a catch-up that spans launches
    /// (``SyncStateStore/loadDeletedHereSinceRestore()``). Nil until read
    /// from disk.
    private var deletedHere: Set<SyncRecordKey>?
    private var deletedHereDirty = false

    private func takenOut() -> Set<SyncRecordKey> {
        if let takenOutByTheZone { return takenOutByTheZone }
        let loaded: Set<SyncRecordKey> = state.loadTakenOutSinceRestore()
        takenOutByTheZone = loaded
        takenOutOnDisk = loaded
        return loaded
    }

    private func deletedHereSinceRestore() -> Set<SyncRecordKey> {
        if let deletedHere { return deletedHere }
        let loaded: Set<SyncRecordKey> = state.loadDeletedHereSinceRestore()
        deletedHere = loaded
        return loaded
    }

    private func loadRestoredCopies() {
        guard !restoredCopiesLoaded else { return }
        restoredCopiesLoaded = true
        for copy in state.loadRestoredCopies() {
            restoredCopies[copy.key] = copy
            changedSinceRestore.insert(copy.key)
        }
    }

    /// Notes what the library holds of the share that the zone has not
    /// shown this Mac yet: on the first pass after the restore, which
    /// records those are (``restoredKeys``); on every pass, the restored
    /// copy of each record both people may change, not seen before, and
    /// which of those changed since they were (``restoredCopies``). A record
    /// already changed when it is first seen (its time is after the
    /// restore) has no copy: it is merged as a whole, as an edit waiting in
    /// the backup is.
    private func noteRestoredLibrary(_ records: [SyncRecord]) {
        loadRestoredCopies()
        if restoredKeys == nil { restoredKeys = state.loadRestoredKeys() }
        let firstPass = restoredKeys == nil
        var keys = Set<SyncRecordKey>()
        let inTheBackupsShare: Set<SyncRecordKey> = database == .sharedDatabase ? partnersShareInTheBackup(records) : []
        for record in records {
            guard !state.hasBase(for: record.key),
                  sharedKeys.map({ $0.contains(record.key) }) ?? true || inTheBackupsShare.contains(record.key) else { continue }
            if firstPass { keys.insert(record.key) }
            guard record.type.spec.ownership == .shared, record.type != .previewAsset else { continue }
            if let copy = restoredCopies[record.key] {
                if !changedSinceRestore.contains(record.key),
                   Self.comparable(copy).digest != Self.comparable(record).digest {
                    changedSinceRestore.insert(record.key)
                    restoredCopiesDirty = true
                }
            } else if !madeOrChangedSinceRestore(record) {
                restoredCopies[record.key] = record
            }
        }
        if firstPass {
            restoredKeys = keys
            restoredKeysDirty = true
        }
    }

    /// While catching up after a restore, for a record the zone shows that
    /// is not here: it was here and has been deleted here since, so its zone
    /// copy must not come back. Every copy the zone shows this Mac is put in
    /// place, so one with a server version (`base`) that is gone was deleted
    /// here after it came; one without was deleted before, if the restored
    /// library held it. Asked only of what did not leave this Mac with
    /// something the zone took out (``wentWithTheZone(_:)``).
    private func goneSinceRestore(_ server: SyncRecord, base: SyncRecord?) -> Bool {
        if base != nil { return true }
        if restoredKeys == nil { restoredKeys = state.loadRestoredKeys() }
        return restoredKeys?.contains(server.key) ?? false
    }

    /// While catching up after a restore: the zone took a record out, and
    /// `left` is what left this library with it (``takenOutByTheZone``).
    /// Nothing, when the app keeps it: this person's own photo stays, with
    /// what is on it.
    private func noteTakenOutByTheZone(_ left: Set<SyncRecordKey>) {
        guard state.isCatchingUpAfterRestore, !left.isEmpty else { return }
        takenOutByTheZone = takenOut().union(left)
    }

    /// While catching up after a restore, for a record gone from here: it
    /// left this Mac when the zone took it out, or what the app deleted it
    /// with (``takenOutByTheZone``), so it was not deleted here. Not when
    /// what the app deletes it with (the photo a memory is on, the memory an
    /// earlier version is of) is back and has been deleted here since: it
    /// went with that.
    private func wentWithTheZone(_ record: SyncRecord) -> Bool {
        let taken: Set<SyncRecordKey> = takenOut()
        guard taken.contains(record.key) else { return false }
        guard let parent = deletedWith(record), !taken.contains(parent) else { return true }
        return local.record(for: parent) != nil || !wasHereSinceRestore(parent)
    }

    /// What the app deletes a record with here: the photo a memory is on,
    /// the memory an earlier version is of. Nothing else goes with what it
    /// rests on: tags, chapter rows, notes and comments stay.
    private func deletedWith(_ record: SyncRecord) -> SyncRecordKey? {
        switch record.type {
        case .memory: return ref(record, "mediaID").map { SyncRecordKey(.mediaItem, $0) }
        case .memoryRevision: return ref(record, "memoryID").map { SyncRecordKey(.memory, $0) }
        default: return nil
        }
    }

    /// While catching up after a restore: the zone has shown this Mac the
    /// record, or the restored library held it.
    private func wasHereSinceRestore(_ key: SyncRecordKey) -> Bool {
        if state.hasBase(for: key) { return true }
        if restoredKeys == nil { restoredKeys = state.loadRestoredKeys() }
        return restoredKeys?.contains(key) ?? false
    }

    /// While catching up after a restore, on each reconcile: notes what has
    /// been deleted here while what it hangs off is here (``deletedHere``),
    /// as a reconcile with the whole zone here would send its delete now,
    /// whether or not the zone has shown this Mac that photo yet. The other
    /// person's photo is only let go here, and so is what went with it, or
    /// with something the zone took out; one of this person's things whose
    /// photo or memory is not here either is decided once the zone is all
    /// here. What is here again is no longer deleted.
    private func noteDeletedHere(present: Set<SyncRecordKey>) {
        let before: Set<SyncRecordKey> = deletedHereSinceRestore()
        var noted: Set<SyncRecordKey> = before.filter { (key: SyncRecordKey) -> Bool in !present.contains(key) }
        var gone: [SyncRecord] = []
        let candidates = state.allBaseKeys().filter { !present.contains($0) && !noted.contains($0) && !isIgnored($0) }
        for key in bucketed(candidates, key: { $0 }) {
            guard pending.pending(key) == nil, !setAsideKeys.contains(key), !isOthersPhoto(key),
                  let base = state.base(for: key), accounts.canEdit(base), !wentWithTheZone(base) else { continue }
            // His trips stay in the zone her Mac syncs (``keepsTripInZone(_:)``).
            if database == .sharedDatabase, key.type == .trip { continue }
            gone.append(base)
        }
        // What it hangs off before the thing itself.
        gone.sort { (lhs: SyncRecord, rhs: SyncRecord) -> Bool in
            lhs.type.uploadRank != rhs.type.uploadRank ? lhs.type.uploadRank < rhs.type.uploadRank : lhs.key < rhs.key
        }
        for base in gone where hangsOffWhatIsHere(base, present: present, deleted: noted) {
            noted.insert(base.key)
        }
        guard noted != before else { return }
        deletedHere = noted
        deletedHereDirty = true
    }

    /// What a record hangs off (its photo; for a comment or an earlier
    /// version, the memory and then its photo) is here, or was deleted here
    /// while it was (`deleted`), as reconcile asks once the zone is all here
    /// (``lostWhatItHangsOff(_:isHere:)``): here from the backup counts, even
    /// before the zone has shown it. Nothing to hang off counts.
    private func hangsOffWhatIsHere(_ record: SyncRecord, present: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>) -> Bool {
        var current: SyncRecord = record
        for _ in 0..<8 {
            let up: [SyncRecordKey] = current.anchorKeys(includingTrip: false)
            guard !up.isEmpty else { return true }
            if up.contains(where: { (key: SyncRecordKey) -> Bool in deleted.contains(key) }) { return true }
            let next: SyncRecord? = up.lazy.filter { (key: SyncRecordKey) -> Bool in present.contains(key) }
                .compactMap { (key: SyncRecordKey) -> SyncRecord? in self.state.base(for: key) ?? self.local.record(for: key) }.first
            guard let next else { return false }
            current = next
        }
        return false
    }

    /// On the partner's Mac, whose shared set grows only as the zone comes
    /// down: what the restored library held of the share, the owner's trips
    /// (the ones that hold his photos) and what goes with them.
    private func partnersShareInTheBackup(_ records: [SyncRecord]) -> Set<SyncRecordKey> {
        var trips = Set<String>()
        for record in records where record.type == .mediaItem && isPartners(record.fields["ownerAccountID"]?.stringValue) {
            if let trip = ref(record, "tripID") { trips.insert(trip) }
        }
        guard !trips.isEmpty || coupleRitualsEnabled() else { return [] }
        return SharingScopeResolver.includedKeys(
            scope: .selectedTrips(trips),
            records: records,
            coupleRitualsEnabled: coupleRitualsEnabled(),
            voiceMemoriesEnabled: voiceMemoriesEnabled()
        )
    }

    /// The restored copy of a record this Mac has changed since the
    /// restore (`mine`), to merge the change from once the zone's copy has
    /// come. Nil when it is as restored, or was changed before it was seen.
    private func restoredCopy(ofAChanged mine: SyncRecord) -> SyncRecord? {
        loadRestoredCopies()
        guard let copy = restoredCopies[mine.key],
              Self.comparable(copy).digest != Self.comparable(mine).digest else { return nil }
        return copy
    }

    /// The zone's copy of the record is here: its restored copy is done with.
    private func forgetRestoredCopy(_ key: SyncRecordKey) {
        loadRestoredCopies()
        guard restoredCopies.removeValue(forKey: key) != nil else { return }
        if changedSinceRestore.remove(key) != nil { restoredCopiesDirty = true }
    }

    /// Made or changed on this Mac after the restore, by its time (this
    /// Mac's clock stamped both). An edit that keeps a record's time (a day
    /// taken out of a chapter) does not show.
    private func madeOrChangedSinceRestore(_ record: SyncRecord) -> Bool {
        guard let restoredAt = state.restoredAt, let stamp = record.stamp else { return false }
        return restoredAt < stamp
    }

    /// ``madeOrChangedSinceRestore(_:)`` for a record with words, with some
    /// room for a clock that was set back a little after the restore. Words
    /// the backup already held from those minutes count too: at worst they
    /// become an earlier version nobody needed, but none are lost.
    private func hasWordsWrittenSinceRestore(_ record: SyncRecord) -> Bool {
        guard record.type.spec.fields.contains(where: \.isAuthoredText),
              let restoredAt = state.restoredAt, let stamp = record.stamp else { return false }
        return restoredAt.addingTimeInterval(-Self.clockRoomAfterRestore) < stamp
    }

    private static let clockRoomAfterRestore: TimeInterval = 5 * 60

    /// Ends the catch-up after a restore once the whole zone is here
    /// (``zoneIsComplete``); does nothing before. `localRecords` is the
    /// library as it is now, `keys` the scope worked out from it.
    ///
    /// The restored library is as it was when the backup was made; the
    /// zone has what both did since. In the shared set, what the zone no
    /// longer has is let go here, as when its deletion arrives, unless it is
    /// this person's own:
    /// - the other person's photos (deleted, or moved out of the share),
    ///   and on the partner's Mac the owner's trips that hold his photos
    ///   (no longer shared). On the owner's Mac only what is in the scope:
    ///   her photos outside it stay (her photos stay on his Mac when sharing
    ///   stops, and a new share may never hold them);
    /// - a tag or chapter row on a photo the zone still has, unless made
    ///   here since the restore: either person may change those, and the
    ///   zone's copy is the newer;
    /// - what the other person wrote or chose (memories, comments, notes,
    ///   favourites, place names) that the zone no longer has: they took it
    ///   back. On the owner's Mac only what rests on her photos that the
    ///   zone has, and what she wrote or changed while the share now in
    ///   place was on (``SyncStateStore/Settings/sharingSince``): her Mac
    ///   sent that to this share's zone. What she wrote before may be all
    ///   that is left of an earlier share (her Mac lost it when that share
    ///   ended, and his Mac never sends it), so it stays;
    /// - what rests on any of these, however far down, except this person's
    ///   own words and choices (the app keeps a photo of theirs that was
    ///   also the other person's, and what they wrote on it);
    /// - a tag, or a chapter the other person made, that nothing here uses
    ///   once all that is let go, unless made or changed here since the
    ///   restore: the other person deleted it, or took it off every shared
    ///   photo. As when their deletion arrives, a tag still used here (on
    ///   photos outside the share) stays, and so does a chapter this person
    ///   made: the app keeps those, and only their place in the share goes.
    ///
    /// What of it the zone still holds stays there. This person's own
    /// records the zone does not hold stay, and the next reconcile sends
    /// them: their words and photos go back to the backup. What left this
    /// Mac with what the zone took out meanwhile comes back, or is
    /// forgotten here (``wentWithTheZone(_:)``); what was deleted here
    /// while what it hangs off was here leaves the zone (``deletedHere``),
    /// and the next reconcile decides the rest deleted here. What the
    /// library still holds unsaved (a fetch whose save failed) is saved
    /// first: no server version may be saved ahead of it. Then the server
    /// versions and the queue are saved before the library, and both before
    /// the catch-up is marked done, so a crash in between does it again.
    /// On the partner's Mac the share is then still to be confirmed
    /// (``SyncStateStore/isConfirmingShareAfterRestore``). Returns whether
    /// anything was let go (take the snapshot again).
    @discardableResult
    public func finishCatchingUpAfterRestore(
        localRecords: [SyncRecord],
        sharedKeys keys: Set<SyncRecordKey>,
        saveLibrary: () throws -> Void = {}
    ) throws -> Bool {
        guard state.isCatchingUpAfterRestore, zoneIsComplete else { return false }
        // Changes from the zone the library could not save yet go first:
        // the server versions saved below would otherwise be ahead of
        // them, and a relaunch would read them as deleted or changed here.
        try saveLibrary()
        let localRecords = localRecords.filter { !isIgnored($0.key) }
        let keys = keys.filter { !isIgnored($0) }
        let sharingSince: Date? = database == .privateDatabase ? state.loadAccountSettings().sharingSince : nil
        var lettingGo = Set<SyncRecordKey>()
        var theirTrips = Set<String>()
        for record in localRecords {
            let theirPhoto: Bool = record.type == .mediaItem && isPartners(record.fields["ownerAccountID"]?.stringValue)
            if theirPhoto, let trip = ref(record, "tripID") { theirTrips.insert(trip) }
            guard !state.hasBase(for: record.key) else { continue }
            if theirPhoto {
                if database == .sharedDatabase || keys.contains(record.key) { lettingGo.insert(record.key) }
            } else if keys.contains(record.key),
                      takenOffAPhotoTheZoneHas(record) || takenBackByThem(record, sharingSince: sharingSince) {
                lettingGo.insert(record.key)
            }
        }
        let here = Set(localRecords.lazy.map(\.key))
        // What left this Mac with something the zone took out meanwhile
        // and that the zone still has (``wentWithTheZone(_:)``): a
        // memory the app deleted with the other person's photo, which they
        // took out of the share and put back. It was not deleted here, so it
        // does not leave the zone: it comes back as the zone has it once what
        // it rests on is here again, and otherwise this Mac forgets it, as
        // when that photo leaves between two syncs.
        let putBack: [SyncRecord] = putBackWhatWentWithTheZone(here: here, lettingGo: &lettingGo)
        // What was deleted here while what it hangs off was here leaves the
        // zone now, as it would have then (``deletedHere``), even when the
        // zone has taken out what it hung off since: this person's words
        // they deleted on the other person's photo do not wait in the zone
        // for that photo.
        for key in deletedHereSinceRestore().sorted() where !here.contains(key) && !isIgnored(key) && pending.pending(key) == nil {
            guard let base = state.base(for: key), !wentWithTheZone(base) else { continue }
            enqueuePendingDelete(key)
        }
        if database == .sharedDatabase {
            // The owner's trips are the ones that hold his photos. One that
            // now holds only hers can't be told from her own, and stays.
            for record in localRecords where record.type == .trip && theirTrips.contains(record.id) && !state.hasBase(for: record.key) {
                lettingGo.insert(record.key)
            }
        }
        // Then all that rests on them, however far down.
        var grew = !lettingGo.isEmpty
        while grew {
            grew = false
            for record in localRecords where !lettingGo.contains(record.key) && !isOwnWriting(record) {
                guard restsOn(record).contains(where: { lettingGo.contains($0) }) else { continue }
                lettingGo.insert(record.key)
                grew = true
            }
        }
        // Then the tags, and the other person's chapters, that nothing here
        // uses any more.
        var used = Set<SyncRecordKey>()
        for record in localRecords + putBack where !lettingGo.contains(record.key) {
            if record.type == .mediaTag, let id = ref(record, "tagID") { used.insert(SyncRecordKey(.tag, id)) }
            if record.type == .userGroupItem, let id = ref(record, "groupID") { used.insert(SyncRecordKey(.userGroup, id)) }
        }
        for record in localRecords where record.type == .tag || record.type == .userGroup {
            guard keys.contains(record.key), !state.hasBase(for: record.key),
                  !used.contains(record.key), !madeOrChangedSinceRestore(record) else { continue }
            if record.type == .userGroup, !isPartners(record.fields["ownerAccountID"]?.stringValue) { continue }
            lettingGo.insert(record.key)
        }
        // What rests on something before the thing itself.
        let ordered = lettingGo.sorted { lhs, rhs in
            lhs.type.uploadRank != rhs.type.uploadRank ? lhs.type.uploadRank > rhs.type.uploadRank : lhs < rhs
        }
        for key in ordered { letGo(key) }
        restoredCopies.removeAll()
        changedSinceRestore.removeAll()
        restoredCopiesDirty = false
        restoredKeys = nil
        restoredKeysDirty = false
        // What the zone took out is saved first: a catch-up done again
        // (the library could not be saved) puts back what went with it.
        try flush(force: true)
        takenOutByTheZone = nil
        takenOutOnDisk.removeAll()
        deletedHere = nil
        deletedHereDirty = false
        try saveLibrary()
        try state.finishCatchingUpAfterRestore(confirmingShare: database == .sharedDatabase)
        return !lettingGo.isEmpty || !putBack.isEmpty
    }

    /// See ``finishCatchingUpAfterRestore(localRecords:sharedKeys:saveLibrary:)``:
    /// puts back what has a server version, is not here, and went with
    /// something the zone took out meanwhile, when what it rests on is here;
    /// adds the rest of it to `lettingGo`. Returns what was put back.
    private func putBackWhatWentWithTheZone(here: Set<SyncRecordKey>, lettingGo: inout Set<SyncRecordKey>) -> [SyncRecord] {
        var wentWithIt: [SyncRecord] = []
        for key in takenOut() where !here.contains(key) && !isIgnored(key) {
            if let base = state.base(for: key), wentWithTheZone(base) { wentWithIt.append(base) }
        }
        // What rests on something after the thing itself.
        wentWithIt.sort { lhs, rhs in
            lhs.type.uploadRank != rhs.type.uploadRank ? lhs.type.uploadRank < rhs.type.uploadRank : lhs.key < rhs.key
        }
        var putBack: [SyncRecord] = []
        for base in wentWithIt {
            let up: [SyncRecordKey] = restsOn(base)
            // An earlier version names its memory or note under every type
            // it may be; the others are not here.
            let isHere: (SyncRecordKey) -> Bool = { self.local.record(for: $0) != nil }
            let restsOnWhatIsHere: Bool = base.type == .memoryRevision ? up.contains(where: isHere) : !up.isEmpty && up.allSatisfy(isHere)
            if restsOnWhatIsHere {
                local.apply(base)
                if local.record(for: base.key) != nil {
                    putBack.append(base)
                    continue
                }
            }
            lettingGo.insert(base.key)
        }
        return putBack
    }

    /// The other person on the share, once known: with nobody on it yet,
    /// nothing in the library is theirs to let go.
    private func isPartners(_ account: String?) -> Bool {
        guard let account, accounts.partnerAccountID != nil else { return false }
        return accounts.role(of: account) == .partner
    }

    /// A tag or chapter row on a photo the zone has, which the zone no
    /// longer has: taken off since the backup. Either person may change
    /// those, so the zone's copy wins, as for any newer copy.
    private func takenOffAPhotoTheZoneHas(_ record: SyncRecord) -> Bool {
        guard record.type == .mediaTag || record.type == .userGroupItem, let mediaID = ref(record, "mediaID"),
              !madeOrChangedSinceRestore(record) else { return false }
        return state.hasBase(for: SyncRecordKey(.mediaItem, mediaID))
    }

    /// What the other person wrote or chose that the zone no longer has:
    /// their Mac would have sent it again had they kept it. On the owner's
    /// Mac only what rests on her photos that the zone has, or what she
    /// wrote or changed since `sharingSince`, when the share now in place
    /// was made (see ``finishCatchingUpAfterRestore(localRecords:sharedKeys:saveLibrary:)``).
    private func takenBackByThem(_ record: SyncRecord, sharingSince: Date?) -> Bool {
        guard isPartners(writer(of: record)) else { return false }
        if database == .sharedDatabase { return true }
        // Kept when their photo left the share: their Mac may not have it any
        // more, also when the trip is shared again.
        if keptWords.contains(record.key) { return false }
        // Her Mac stamped it, the server stamped the share: `<` only (see
        // ``changedLater(_:than:)``).
        if let sharingSince, let stamp = record.stamp, !(stamp < sharingSince) { return true }
        guard let photo = photoKey(of: record), photo != record.key,
              let zoneCopy = state.base(for: photo) else { return false }
        return isPartners(zoneCopy.fields["ownerAccountID"]?.stringValue)
    }

    /// Whose words or choices a record is: its author, its person, or for
    /// an earlier version who wrote it. Nil for what both may change.
    private func writer(of record: SyncRecord) -> String? {
        switch record.type.spec.ownership {
        case .shared:
            return nil
        case .appendOnly:
            return record.editor
        case .perAccount(let field), .authored(let field):
            return record.fields[field]?.stringValue
        }
    }

    /// Whether `key` belongs to V13 couple rituals gated by ``CoupleRitualsFlag``
    /// (couple-ritual record types plus the `moments.capsule.openedIDs` decision).
    public static func isCoupleRitualKey(_ key: SyncRecordKey) -> Bool {
        if key.type.isCoupleRitualType { return true }
        if key.type == .peopleGroup, key.id == SyncMerger.capsuleOpenedIDsRecordID { return true }
        return false
    }

    /// The records a record rests on and goes with: a photo for what is on
    /// it, a memory for its comments and earlier versions, a comment for its
    /// replies, a chapter for its rows. Not a photo's trip or place, and not
    /// the photo note this person's own note about a place or day came from
    /// (it is about more than that photo, see ``photoKey(of:depth:)``).
    private func restsOn(_ record: SyncRecord) -> [SyncRecordKey] {
        var keys: [SyncRecordKey] = []
        switch record.type {
        case .previewAsset, .memory, .mediaTag, .favorite, .photoNote, .placeOverride, .faceObservation, .voiceMemory:
            if let id = ref(record, "mediaID") { keys.append(SyncRecordKey(.mediaItem, id)) }
        case .userGroupItem:
            if let id = ref(record, "mediaID") { keys.append(SyncRecordKey(.mediaItem, id)) }
            if let id = ref(record, "groupID") { keys.append(SyncRecordKey(.userGroup, id)) }
        case .comment:
            if let id = ref(record, "memoryID") { keys.append(SyncRecordKey(.memory, id)) }
            if let id = ref(record, "parentCommentID") { keys.append(SyncRecordKey(.comment, id)) }
        case .memoryStamp:
            if let id = ref(record, "memoryID") { keys.append(SyncRecordKey(.memory, id)) }
        case .timeCapsule:
            if let id = ref(record, "mediaID") { keys.append(SyncRecordKey(.mediaItem, id)) }
        case .dailyReply:
            if let id = ref(record, "dailyMomentID") { keys.append(SyncRecordKey(.dailyMoment, id)) }
            if let id = ref(record, "parentReplyID") { keys.append(SyncRecordKey(.dailyReply, id)) }
        case .dailyReaction:
            if let id = ref(record, "dailyMomentID") { keys.append(SyncRecordKey(.dailyMoment, id)) }
        case .memoryRevision:
            if let id = ref(record, "memoryID") {
                keys += [SyncRecordType.memory, .photoNote, .placeNote, .collectionMemory, .comment].map { SyncRecordKey($0, id) }
            }
        case .placeNote, .collectionMemory:
            if !accounts.canEdit(record), let id = ref(record, "sourceNoteID") { keys.append(SyncRecordKey(.photoNote, id)) }
        case .mediaItem, .place, .tag, .trip, .userGroup, .person, .peopleGroup, .knownPlaceBook,
             .circleMeta, .dailyMoment,
             .milestoneDate, .wishlistPlace:
            break
        }
        return keys
    }

    /// On the partner's Mac: her photo still sits in a trip the zone holds,
    /// and only this Mac's copy of that trip is missing, which reconcile
    /// puts back. That is not a photo taken out.
    private func onlyItsTripIsMissingHere(_ record: SyncRecord) -> Bool {
        guard let photo = zonePhoto(of: record), let tripID = ref(photo, "tripID") else { return false }
        let trip = SyncRecordKey(.trip, tripID)
        guard state.hasBase(for: trip), local.record(for: trip) == nil,
              let mine = local.record(for: photo.key) else { return false }
        return ref(mine, "tripID") == tripID
    }

    /// The first scope after launch: what the zone holds, as far as the
    /// scope rules decide it, so a trip unshared just before the app quit
    /// still leaves the zone. The other person's records follow what they
    /// hang off: one whose photo (or memory) is still shared stays, with the
    /// places, tags and chapters it points at; one whose anchor left the
    /// scope leaves too, as during a session. Their records the scope never
    /// placed (no anchor this Mac knows) are left alone.
    private func initialScope(newKeys: Set<SyncRecordKey>) -> Set<SyncRecordKey> {
        guard database == .privateDatabase else { return [] }
        var bases: [SyncRecordKey: SyncRecord] = [:]
        for key in orderedBaseKeys() where !isIgnored(key) {
            if let base = state.base(for: key) { bases[key] = base }
        }
        var seed = Set<SyncRecordKey>()
        var protected = Set<SyncRecordKey>()
        for (key, base) in bases {
            // Something the other person put on a photo of this person's
            // that this Mac never shared (the same file on both Macs) is
            // theirs to keep in the zone, like their own records below. A
            // photo whose first save was sent was shared, fetched or not.
            let onUnsharedPhoto = photoKey(of: base).map { $0 != key && bases[$0] == nil && firstSaves[$0] == nil } ?? false
            if accounts.canEdit(base), !onUnsharedPhoto {
                seed.insert(key)
                continue
            }
            let anchors = anchorKeys(of: base)
            let stillShared = anchors.contains { newKeys.contains($0) }
            let neverPlaced = !anchors.contains { bases[$0] != nil }
            guard stillShared || neverPlaced || onUnsharedPhoto else {
                seed.insert(key)
                continue
            }
            protected.formUnion(pointedAt(by: base))
        }
        return seed.subtracting(protected)
    }

    private static let pulledInTypes: Set<SyncRecordType> = [.place, .tag, .userGroup]

    /// The places (with the places they lie in), tags and chapters a zone
    /// record points at.
    private func pointedAt(by record: SyncRecord) -> Set<SyncRecordKey> {
        var found = Set<SyncRecordKey>()
        for field in record.type.spec.references {
            guard let target = field.target, Self.pulledInTypes.contains(target),
                  let id = ref(record, field.name) else { continue }
            var next: SyncRecordKey? = SyncRecordKey(target, id)
            while let current = next, found.insert(current).inserted {
                next = current.type == .place ? state.base(for: current).flatMap { ref($0, "parentID") }.map { SyncRecordKey(.place, $0) } : nil
            }
        }
        return found
    }

    // MARK: Sending

    /// The Mac can invalidate the current selection from outside the
    /// engine actor while a new snapshot is still being prepared.
    public var ownerScopeIsCurrent: (() -> Bool)?

    private var awaitingOwnerScope: Bool {
        ownerShare && (ownerSaveKeys == nil || ownerScopeIsCurrent?() == false)
    }

    private func sendableChanges(limit: Int, now: Date, deletesOnly: Bool) -> [SyncPendingChange] {
        let held = removalWriter?.heldRemovalSaves
        let waiting = awaitingOwnerScope
        // Scope checks below can hold a whole prefix. Count only eligible
        // owner operations against the limit so a delete behind it can run.
        let unsaved = unsavedExitMerges
        // What waits for the own zone is left out by the callers, one by one
        // until their batch is full: telling reads the library.
        return pending.nextBatch(limit: ownerShare || ownZone != nil ? .max : limit, holding: {
            deletesOnly || (waiting && $0.type.spaces.contains(space) && !isHeld($0))
                || waitsForCatchUp($0) || holdLocalSave?($0) == true || held?.contains($0) == true
                || unfinishedWords?.holds($0, now: now) == true
        }).filter { $0.operation == .save || (unsaved[$0.key] == nil && !needsRemovalRead($0)) }
    }

    /// Selected owner saves require live ancestry even for registration.
    /// No path needs wire encoding here.
    public func pendingRecordNames(limit: Int = 500, now: Date = Date(), deletesOnly: Bool = false) -> [PendingRecordRegistration] {
        guard !state.isRebuildingEmptyLibrary else { return [] }
        if let formats, formats.writeFormat(now: now) == nil { return [] }
        _ = discardIgnoredPending()
        var queued = sendableChanges(limit: limit, now: now, deletesOnly: deletesOnly)
        if isPhoneMode {
            let saves = queued.filter { $0.operation == .save }.sorted { PhoneWriteRule.wordsFirst($0.key, $1.key) }
            queued = saves + queued.filter { $0.operation == .delete }
        }
        if ownerShare, resolvedLinks != nil { phaseRows = [:] }
        defer { phaseRows = nil }
        var result: [PendingRecordRegistration] = []
        result.reserveCapacity(min(queued.count, max(0, limit)))
        for change in queued {
            if result.count >= limit { break }
            if waitsForOwnZone(change.key, deleting: change.operation == .delete) { continue }
            let valid = change.key.type.spaces.contains(space) && !isIgnored(change.key)
                && (change.operation == .delete || !isHeld(change.key))
            guard valid else { discardPending(change.key); continue }
            if ownerShare, change.operation == .save {
                guard !awaitingOwnerScope, ownerSaveKeys?.contains(change.key) == true else { continue }
                if resolvedLinks != nil {
                    guard let live = liveRow(change.key), accounts.canEdit(live), matchesResolvedScope(live) else { continue }
                }
            }
            let name = state.baseRecordName(for: change.key)
                ?? makeRecordName(type: change.key.type, wireID: accounts.wireID(change.key.id, type: change.key.type))
            result.append(change.operation == .save ? .save(recordName: name) : .delete(recordName: name))
        }
        if awaitingOwnerScope {
            result.removeAll { if case .save = $0 { return true }; return false }
        }
        return result
    }

    public func outgoingBatch(
        limit: Int = 200,
        now: Date = Date(),
        markInFlight: Bool = true,
        deletesOnly: Bool = false
    ) -> [SyncOutgoing] {
        guard !state.isRebuildingEmptyLibrary else { return [] }
        removalWriter?.refreshRemovals(force: false)
        // Persist a server-learned boundary before a retry can be handed back
        // to the transport and mistaken for first-upload ownership evidence.
        do { try removalWriter?.flushRemovalEvidence() } catch {
            unwrittenSendRecord = (error, atDispatch: false)
            return []
        }
        // Nothing leaves before the zone's formats are known, or once this
        // device met one it cannot read: what waits stays queued.
        var format: Int?
        if let formats {
            guard let writes = formats.writeFormat(now: now) else { return [] }
            format = writes
        }
        var batch: [SyncOutgoing] = []
        var sending: [(SyncPendingChange, SyncRecord)] = []
        // A save waiting for the catch-up after a restore stays queued
        // (``waitsForCatchUp(_:)``). When `deletesOnly` is true (e.g., iCloud
        // storage is full), saves stay held while deletes still go out so the
        // person can free iCloud space. In phone mode, words go before comments
        // and earlier versions so re-checking the rule drops children whose
        // parent is no longer allowed either.
        _ = discardIgnoredPending()
        var queued = sendableChanges(limit: limit, now: now, deletesOnly: deletesOnly)
        if isPhoneMode {
            let saves = queued.filter { $0.operation == .save }.sorted { PhoneWriteRule.wordsFirst($0.key, $1.key) }
            let deletes = queued.filter { $0.operation == .delete }
            queued = saves + deletes
        }
        if resolvedLinks != nil { phaseRows = [:] }
        defer { phaseRows = nil }
        for change in queued {
            if batch.count >= limit { break }
            if waitsForOwnZone(change.key, deleting: change.operation == .delete) { continue }
            switch change.operation {
            case .save:
                guard change.key.type.spaces.contains(space), !isHeld(change.key), !isIgnored(change.key) else {
                    discardPending(change.key)
                    continue
                }
                // A queued first upload may have outlived the selected-trip
                // scope that originally authorized it.
                if awaitingOwnerScope { continue }
                if ownerShare, ownerSaveKeys?.contains(change.key) != true {
                    discardPending(change.key)
                    continue
                }
                guard var record = liveRow(change.key) else {
                    discardPendingSaveIfCurrent(change)
                    // His trip vanished here with an edit still queued: it comes back.
                    _ = keepsTripInZone(change.key)
                    continue
                }
                guard record.type.spaces.contains(space) else {
                    discardPending(change.key)
                    continue
                }
                // Checked again as it leaves: a move of the other person's
                // photo made after the save was queued never goes out.
                if let base = state.base(for: change.key) {
                    let kept = ownersChoices(record, keptFrom: base)
                    if kept != record {
                        if Self.sameApartFromStamp(kept, base) {
                            local.apply(base)
                            phaseRows?[change.key] = base
                            discardPending(change.key)
                            continue
                        }
                        local.apply(kept)
                        phaseRows?[change.key] = kept
                        record = kept
                    }
                }
                // Queued while its photo was in a shared trip, which it left.
                if isOnPartnersPrivatePhoto(record) {
                    // An upload may have landed: keep where it put the photo.
                    let sent = firstSaves[change.key]
                    discardPending(change.key)
                    firstSaves[change.key] = sent
                    deferred.insert(change.key)
                    continue
                }
                // The author or parent can change after queueing. A key-only
                // decision cannot settle a changed relationship. Keep that
                // edit for the next resolver pass.
                if !isPhoneMode, space == .shared {
                    guard accounts.canEdit(record) else {
                        discardPendingSaveIfCurrent(change)
                        continue
                    }
                    guard matchesResolvedScope(record) else {
                        if !keyOnlyScope && !awaitingOwnerScope { discardPendingSaveIfCurrent(change) }
                        continue
                    }
                }
                // In phone mode, re-check the rule as the batch leaves: what
                // the words rested on may have left the zone since they were
                // queued. The words stay on the phone, unsent.
                if isPhoneMode, let pushOnly, !pushOnly(record) {
                    discardPending(change.key)
                    continue
                }
                guard holdLocalSave?(change.key) != true else { continue }
                // Asked again after the words were read: writing may have
                // started since the queue was looked through.
                if unfinishedWords?.holds(change.key, now: now) == true { continue }
                let wire = accounts.toWire(record)
                var named = wire
                named.fields[SyncSchema.idField] = .string(wire.id)
                if let format { named = SyncFormat.stamped(named, format: format) }
                let entry = state.baseEntry(for: change.key)
                if isPhoneMode, markInFlight { sending.append((change, record)) }
                batch.append(.save(
                    named,
                    recordName: entry?.recordName ?? makeRecordName(type: wire.type, wireID: wire.id),
                    systemFields: entry?.systemFields,
                    change: change
                ))
            case .delete:
                guard change.key.type.spaces.contains(space), !isIgnored(change.key) else {
                    discardPending(change.key)
                    continue
                }
                if isPhoneMode {
                    let allowedByZoneRemoval = space == .shared && database == .privateDatabase && authorizedZoneRemovals.contains(change.key)
                    if allowedByZoneRemoval && !zoneIsComplete { continue }
                    if let record = state.base(for: change.key) ?? savesInFlight[change.key]?.record {
                        let allowedByRule = (pushOnlyDelete ?? pushOnly)?(record) ?? true
                        if !allowedByRule && !allowedByZoneRemoval {
                            discardPending(change.key)
                            continue
                        }
                    } else if pushOnlyDelete != nil, case .shared = change.key.type.spec.ownership, !change.key.type.isCoupleRitualType, !allowedByZoneRemoval {
                        discardPending(change.key)
                        continue
                    }
                }
                let wireID = accounts.wireID(change.key.id, type: change.key.type)
                let recordName = state.baseRecordName(for: change.key)
                    ?? makeRecordName(type: change.key.type, wireID: wireID)
                batch.append(.delete(
                    change.key.type,
                    recordName: recordName,
                    change: change
                ))
            }
        }
        if batch.contains(where: { if case .delete = $0 { return true }; return false }) {
            // The cleanup intent must reach disk before a deletion can reach
            // CloudKit, even when this callback is the first observed flush.
            do { try removalWriter?.flushRemovalEvidence() } catch {
                unwrittenSendRecord = (error, atDispatch: false)
                return []
            }
        }
        if !sending.isEmpty {
            // A failed write leaves the queue intact and nothing in flight.
            do { try removalWriter?.recordDispatch(sending) } catch {
                unwrittenSendRecord = (error, atDispatch: true)
                return []
            }
            for (change, record) in sending {
                savesInFlight[change.key] = (sequence: change.sequence, record: record)
            }
        }
        if awaitingOwnerScope { batch.removeAll { $0.change.operation == .save } }
        var deletesHeld = false
        if ownerShare, markInFlight,
           batch.contains(where: { $0.change.operation == .delete && !savedDeletes.contains($0.change.key) }) {
            do { try saveDeletes() } catch {
                unwrittenSendRecord = (error, atDispatch: true)
                deletesHeld = true
                batch.removeAll { $0.change.operation == .delete }
            }
        }
        if markInFlight {
            for item in batch {
                guard case .delete(_, _, let change) = item else { continue }
                maybeSentDeletes.insert(change.key)
                // Sent again only after another read.
                removalReads[change.key] = nil
            }
        }
        if recordsFirstSaves, markInFlight {
            // Later versions of a first save whose answer is not on disk yet.
            var later: [SyncRecordKey: SyncPendingQueue.FirstWrite] = [:]
            let sentBefore = firstSaves
            for item in batch {
                if case .save(let wire, _, _, let change) = item,
                   ownerShare ? scopeKeys?.contains(change.key) == true : change.key.type == .mediaItem {
                    let answered = state.hasBase(for: change.key)
                    if answered, writtenFirstSaves[change.key] == nil { continue }
                    let record = accounts.fromWire(decodeID(wire))
                    let anchor = anchorKeys(of: record).first
                    let digest = Self.comparableDigest(SyncSchema.sanitized(record))
                    if answered {
                        later[change.key] = writtenFirstSaves[change.key]?.retry(
                            sequence: change.sequence, anchor: anchor, digest: digest
                        )
                        continue
                    }
                    firstSaves[change.key] = firstSaves[change.key]?.retry(
                        sequence: change.sequence, anchor: anchor, digest: digest
                    ) ?? .init(sequence: change.sequence, anchor: anchor, digest: digest)
                }
            }
            // The answer may never come, so nothing leaves without a record.
            // Entries already written stay until ``flush(force:)`` has saved
            // what replaces them.
            let evidence = writtenFirstSaves
                .merging(firstSaves.filter { !state.hasBase(for: $0.key) }) { _, new in new }
                .merging(later) { _, new in new }
            if evidence != writtenFirstSaves {
                do {
                    try state.saveFirstSaves(evidence)
                    writtenFirstSaves = evidence
                } catch {
                    // These saves stay here, so nothing may count them as
                    // sent. Deletes need no such record, only the queue on
                    // disk: what left the share still leaves the zone, as
                    // when iCloud is full.
                    firstSaves = sentBefore
                    unwrittenSendRecord = (error, atDispatch: true)
                    if deletesOnly { return batch }
                    return outgoingBatch(limit: limit, now: now, markInFlight: true, deletesOnly: true)
                }
            }
        }
        // Saves held for the next scope pass tried no write, so they do not
        // show that it is over.
        let tried = markInFlight && !deletesOnly && !awaitingOwnerScope && !deletesHeld
        if tried || unwrittenSendRecord?.atDispatch == false { unwrittenSendRecord = nil }
        return batch
    }

    /// Puts the queued deletes on disk before they leave. One answered since
    /// the last ``flush(force:)`` stays listed: its version is still on disk.
    private func saveDeletes() throws {
        var queue = pending
        for key in savedDeletes where queue.pending(key) == nil && !state.hasBase(for: key) { queue.enqueueDelete(key) }
        try state.savePending(queue)
        savedDeletes = Set(queue.keys(for: .delete))
    }

    /// The server stored the record. `serverRecord` is what it now holds.
    public func didSave(_ change: SyncPendingChange, serverRecord: SyncRecord, recordName: String, systemFields: Data?, recordChangeTag: String? = nil) {
        if let removed = removedWrites[change.key], change.sequence <= removed.write.sequence { return }
        // Re-selection alone cannot retire the old version. Only a newer
        // send establishes fresh system fields, even for identical content.
        let accepted = accounts.fromWire(decodeID(serverRecord))
        _ = settleWithdrawnDelete(change.key)
        if accepted.key == change.key { removedWrites[change.key] = nil }
        if firstSaves[change.key]?.sequence == change.sequence { firstSaves.removeValue(forKey: change.key) }
        if let sent = savesInFlight[change.key], sent.sequence == change.sequence {
            // Only this phone's confirmed edit may advance a pinned removal.
            // A fetch or conflict must still pass the original version check.
            if removalWriter != nil, let expected = removalLinks.dependencyVersions?[change.key],
               accepted.key == change.key, let base = state.base(for: change.key),
               Self.comparableDigest(base) == expected,
               Self.comparableDigest(SyncSchema.sanitized(sent.record)) == Self.comparableDigest(accepted) {
                removalLinks.dependencyVersions?[change.key] = Self.comparableDigest(accepted)
                removalLinksDirty = true
            }
            savesInFlight.removeValue(forKey: change.key)
            removalWriter?.recordSaveAcknowledged(change.key)
        }
        removalWriter?.noteRemovalInput(change.key, record: serverRecord)
        markPendingSent(change, allowThrottle: true)
        // A delayed acknowledgement must not supersede a different version
        // already learned from a fetch while its destination is unresolved.
        if let sent = exitedSaves[change.key], let current = state.base(for: change.key),
           !sent.matches(anchor: anchorKeys(of: current).first,
                         digest: Self.comparableDigest(SyncSchema.sanitized(current))) { return }
        noteWhosePhoto(accepted)
        state.setBase(accepted, recordName: recordName, systemFields: systemFields, recordChangeTag: recordChangeTag)
        if accepted.key == change.key { _ = settleExit(accepted) }
    }

    public func didDelete(_ change: SyncPendingChange) {
        maybeSentDeletes.remove(change.key)
        photosWithPrivateWords.remove(change.key)
        if pending.pending(change.key) == change {
            firstSaves.removeValue(forKey: change.key)
            if let sent = exitedSaves[change.key] {
                removedWrites[change.key] = RemovedWrite(sent, base: state.baseEntry(for: change.key))
                exitedSaves[change.key] = nil
            }
        }
        savesInFlight.removeValue(forKey: change.key)
        removalWriter?.recordConfirmedRemoval(change.key)
        if authorizedZoneRemovals.contains(change.key) {
            removalWriter?.recordRemovedPhoto(change.key)
        }
        markPendingSent(change, allowThrottle: false)
        noteOwnGone(change.key)
        state.removeBase(change.key)
        forgetRemovalLink(change.key)
    }

    /// Records this device has a server version of, i.e. what is in the zone
    /// as far as this device knows. Callers check membership with it.
    public func isInZone(_ key: SyncRecordKey) -> Bool {
        state.hasBase(for: key)
    }

    /// The server holds a newer version than the one this device edited.
    /// Merge, keep the losing words, and queue the result again.
    @discardableResult
    public func saveConflicted(_ change: SyncPendingChange, serverRecord: SyncRecord, recordName: String, systemFields: Data?, recordChangeTag: String? = nil) -> SyncMergeResult? {
        if let removed = removedWrites[change.key], change.sequence <= removed.write.sequence { return nil }
        removalWriter?.noteRemovalInput(change.key, record: serverRecord)
        if isIgnored(change.key) {
            if savesInFlight[change.key]?.sequence == change.sequence {
                savesInFlight.removeValue(forKey: change.key)
            }
            discardPending(change.key)
            return nil
        }
        guard serverRecord.type.spaces.contains(space) else {
            discardPending(change.key)
            return nil
        }
        // The server's copy is in a format this build cannot read: nothing
        // is merged, and the change stays queued for the updated build.
        if let formats, !formats.admits(serverRecord) { return nil }
        if savesInFlight[change.key]?.sequence == change.sequence {
            savesInFlight.removeValue(forKey: change.key)
        }
        let server = accounts.fromWire(decodeID(serverRecord))
        // Only while no common version says who moved it.
        let sent = state.hasBase(for: change.key) ? nil : firstSaves[change.key]
        if firstSaves[change.key]?.sequence == change.sequence { firstSaves.removeValue(forKey: change.key) }
        guard server.key == change.key else {
            // Another record holds this name; never merge two different
            // records. Drop the change rather than resend it forever.
            markPendingSent(change, allowThrottle: false)
            return nil
        }
        removedWrites[change.key] = nil
        knowsOnlyPart = true
        if space == .own { placeBoard?.noteKnowsOnlyPart() }
        noteUnsettledPlace(server)
        if unsettledPlaces[change.key] != nil { removalReads[change.key] = nil }
        _ = settleWithdrawnDelete(change.key)
        removalWriter?.recordServerLearned(server)
        let base = state.base(for: change.key)
        let late = takeLateChange(server)
        if untakenLateChanges.remove(change.key) != nil {
            removalReads[change.key] = nil
            return nil
        }
        state.setBase(late ? leavingBase(server) : server, recordName: recordName, systemFields: systemFields, recordChangeTag: recordChangeTag)
        if late { return nil }
        if exitedSaves[change.key] != nil {
            markPendingSent(change, allowThrottle: false)
            if settleExit(server) { return nil }
        }
        if pending.pending(change.key)?.operation == .delete {
            // Deleted while the save was on its way up: keep the delete queued.
            return nil
        }
        guard let mine = local.record(for: change.key) else {
            local.apply(server)
            discardPending(change.key)
            return nil
        }
        let result = merged(base: base, local: mine, server: server, sent: sent)
        local.apply(result.merged)
        keep(result.keptRevisions)
        if result.needsUpload {
            enqueuePendingSave(change.key)
        } else {
            markPendingSent(change, allowThrottle: false)
        }
        return result
    }

    /// The three-way merge, with the fields only the photo's owner decides
    /// taken from the server unless this Mac may change them. A restored
    /// copy merged while catching up after a restore follows no trip of its
    /// own: where the other person's photo is, and whether it is deleted,
    /// is as the zone has it (the backup's copy may predate their move).
    /// `sent`: what this Mac sent without an answer, to tell with no common
    /// version who moved it (``staysWhereItIsHere(_:server:sent:)``).
    /// `lastSeen`: the version seen here before, when the words are merged
    /// without it: it still says who moved the record.
    private func merged(
        base: SyncRecord?, local mine: SyncRecord, server: SyncRecord, sent: SyncPendingQueue.FirstWrite? = nil,
        lastSeen: SyncRecord? = nil
    ) -> SyncMergeResult {
        var result = SyncMerger.merge(base: base, local: mine, server: server)
        let restored = base == nil && state.isCatchingUpAfterRestore
        var kept = ownersChoices(result.merged, keptFrom: server, followingItsTrip: !restored)
        if let place = settledPlace(mine, server: server, base: base) {
            Self.keepPlace(of: place, in: &kept)
        } else if let sent {
            if staysWhereItIsHere(mine, server: server, sent: sent) { Self.keepPlace(of: mine, in: &kept) }
        } else if let base = base ?? lastSeen {
            if staysWhereItIsHere(mine, server: server, base: base) {
                Self.keepPlace(of: mine, in: &kept)
            } else if space == .own, movedOnBothSides(mine, server: server, base: base), isPrivate(server, butMaybeNot: mine) {
                // The other device moved it out of the share. Were the move
                // here kept, the words written there would follow it back in.
                Self.keepPlace(of: server, in: &kept)
            }
        } else if keepsPrivatePlace(mine, against: server) {
            Self.keepPlace(of: mine, in: &kept)
        }
        // On the owner's own photo, existing immutable provenance wins over any
        // conflicting server value (a partner may never overwrite it).
        if mine.type == .mediaItem,
           accounts.role(of: mine.fields["ownerAccountID"]?.stringValue) == .me,
           let ownSource = mine.fields["dailySourceJSON"] {
            kept.fields["dailySourceJSON"] = ownSource
        }
        if kept != result.merged {
            result.merged = Self.sameApartFromStamp(kept, server) ? server : kept
            result.needsUpload = Self.comparable(result.merged).digest != Self.comparable(server).digest
        }
        return result
    }

    /// The server refused the change for good (not a network or rate-limit
    /// problem). Drop it from the queue so it is not retried forever; the
    /// next edit of the record queues it again.
    public func sendRefused(_ change: SyncPendingChange) {
        // Keep the privacy guard, but never regenerate a permanently refused
        // removal from the cached server copy on a later scope pass.
        if change.operation == .delete, pending.pending(change.key) == change,
           var sent = exitedSaves[change.key] {
            sent.removalRefused = true
            exitedSaves[change.key] = sent
        }
        // An earlier version may still have landed.
        if let sent = firstSaves[change.key], sent.sequence == change.sequence, sent.earlier == nil {
            firstSaves.removeValue(forKey: change.key)
        }
        if savesInFlight[change.key]?.sequence == change.sequence {
            savesInFlight.removeValue(forKey: change.key)
        }
        markPendingSent(change, allowThrottle: true)
    }

    /// The record is gone on the server. Never re-create it: an offline
    /// device must not bring back what the other person deleted. If this
    /// device had unsynced authored text edits on the record, preserve those
    /// words locally as a `MemoryRevision` so offline writing is never lost.
    public func saveFailedBecauseRecordIsGone(_ change: SyncPendingChange) {
        // An excluded first upload is already absent. Keep the private row.
        if let removed = removedWrites[change.key], change.sequence <= removed.write.sequence { return }
        if finishExit(change.key) { return }
        if isIgnored(change.key) {
            savesInFlight.removeValue(forKey: change.key)
            discardPending(change.key)
            return
        }
        if local.record(for: change.key) != nil, settleWithdrawnDelete(change.key) {
            // This device's own delete got there first; the queued save now
            // puts the record in the zone again.
            state.removeBase(change.key)
            return
        }
        let base = state.base(for: change.key)
        let rescuedEdits = unsyncedAuthoredTextRevisions(for: change.key, base: base)
        savesInFlight.removeValue(forKey: change.key)
        if let ownZone, ownZone.version(change.key) != nil, let photo = ownPhoto(of: change.key) {
            // Another of this person's devices took it out of the share, not
            // out of their library. Their own zone says whether it is still
            // shared: the save waits for that, and the next scope drops it
            // if it is not. No fetch brings its deletion again, so it is noted
            // here: until the zone has it once more, it is not sent anew.
            state.removeBase(change.key)
            noteDropped(change.key)
            unsettledPlaces[photo.key] = ownZone.completedReads()
            return
        }
        discardPending(change.key)
        state.removeBase(change.key)
        if let row = local.record(for: change.key), space == .own ? becomesTheirs(row) : otherZonesHold?(change.key) == true {
            // As when a fetch says so (``fetchedDeletion(type:recordName:)``):
            // taken out of this zone, it is not deleted from the library.
            // Gone from the own zone, it was: that zone holds the library.
            sharedKeys?.remove(change.key)
            noteDropped(change.key)
            if heldBackKeys.insert(change.key).inserted { heldBackDirty = true }
            onDropped?(change.key)
            return
        }
        let left = local.applyDeletion(change.key)
        noteTakenOutByTheZone(left)
        if left.contains(change.key) || local.record(for: change.key) == nil {
            for revision in rescuedEdits where local.record(for: revision.key) == nil {
                local.apply(revision)
            }
        }
    }

    // MARK: Receiving

    /// A photo imported from a folder is named by its file's checksum, so
    /// two people who imported the same file (one sent it to the other)
    /// hold two records with one ID.
    /// The other person's record never overwrites this person's own copy
    /// that was never shared: it would become theirs, leave its trip and
    /// take what was written on it into the share. The incoming record is
    /// left out on this Mac, which already has the photo. If this person
    /// later adds their copy to a shared trip, the two meet on the server
    /// and merge as one photo.
    private func landsOnOwnUnsharedPhoto(_ incoming: SyncRecord) -> Bool {
        guard incoming.type == .mediaItem,
              !state.hasBase(for: incoming.key),
              !pending.hasPendingSave(incoming.key),
              let mine = local.record(for: incoming.key),
              accounts.role(of: mine.fields["ownerAccountID"]?.stringValue) == .me else { return false }
        return accounts.role(of: incoming.fields["ownerAccountID"]?.stringValue) != .me
    }

    /// A photo's owner never changes, so this is no change of the photo that
    /// was here: it left the zone, and the other person shared the same file.
    private func remadeByTheOther(_ incoming: SyncRecord) -> Bool {
        guard incoming.type == .mediaItem, space == .shared, !state.isCatchingUpAfterRestore, let base = state.base(for: incoming.key) else { return false }
        return accounts.role(of: base.fields["ownerAccountID"]?.stringValue) == .me
            && accounts.role(of: incoming.fields["ownerAccountID"]?.stringValue) != .me
    }

    /// Whoever removed it: a removal still queued was for this person's own
    /// copy, and would take the other person's out.
    private func noteOwnCopyLeft(_ key: SyncRecordKey) {
        if let change = pending.pending(key), change.operation == .delete { didDelete(change) }
        state.removeBase(key)
        // The zone has the photo, as theirs.
        ownGone.remove(key)
    }

    /// On the phone: this person's own photo is here in a trip that is not
    /// shared, or in none, and the zone's copy is in another one. That copy
    /// can be from before the photo was taken out of the share, however late
    /// something else on it changed, and private words written since would go
    /// back in with it. Their own zone says where the photo is now.
    func staysPrivateHere(_ zoneCopy: SyncRecord) -> Bool {
        guard isPhoneMode, zoneCopy.type == .mediaItem, !state.isCatchingUpAfterRestore,
              otherZonesHold?(zoneCopy.key) == true,
              accounts.role(of: zoneCopy.fields["ownerAccountID"]?.stringValue) == .me,
              let mine = local.record(for: zoneCopy.key), accounts.canEdit(mine) else { return false }
        guard let trip = mine.string("tripID") else { return zoneCopy.string("tripID") != nil }
        return trip != zoneCopy.string("tripID")
            && (!isInZone(SyncRecordKey(.trip, trip)) || removalWriter?.isRemoving(tripID: trip) == true)
    }

    /// Whether a record about to be passed to ``fetched(_:recordName:systemFields:)``
    /// is new words from the other person worth a notification. Call it
    /// first: after `fetched` the record is known. For an undelivered
    /// candidate, bypass only that key's existence check. Always evaluate
    /// visibility, authorship and sealed content from this server version.
    public func arrival(
        of serverRecord: SyncRecord,
        circleID: String? = nil,
        circleName: String? = nil,
        retryingKey: SyncRecordKey? = nil
    ) -> SyncArrival? {
        guard serverRecord.type.spaces.contains(space) else { return nil }
        // Words this build cannot read yet are announced by the updated one.
        if let formats, SyncFormat.format(of: serverRecord) > formats.reads { return nil }
        let record = accounts.fromWire(decodeID(serverRecord))
        if isIgnored(record.key) { return nil }
        let known = retryingKey != record.key
            && (state.hasBase(for: record.key) || local.record(for: record.key) != nil)
        if record.type == .dailyMoment || record.type == .dailyReply {
            let memberNames: [String: String] = circleID.map { id in
                let raw = local.record(for: SyncRecordKey(.circleMeta, id))?.fields["memberNamesJSON"]?.stringValue
                return CircleMemberMap.decodeMemberNames(raw)
            } ?? [:]
            return SyncArrivalNotices.dailyArrival(
                of: record,
                known: known,
                accounts: accounts,
                circleName: circleName,
                isCircle: space == .circle,
                circleMemberName: { memberNames[$0] },
                isParentMomentDeleted: { momentID in
                    self.local.record(for: SyncRecordKey(.dailyMoment, momentID))?.fields["deletedAt"] != nil
                }
            )
        }
        return SyncArrivalNotices.arrival(of: record, known: known, accounts: accounts) { key in
            guard let found = self.local.record(for: key) else { return nil }
            return .some(found.fields["authorAccountID"]?.stringValue)
        }
    }

    /// Reads the stored display name of a circle from its local `CircleMeta` record, if present.
    public func localCircleName(id circleID: String) -> String? {
        let raw = local.record(for: SyncRecordKey(.circleMeta, circleID))?.fields["name"]?.stringValue
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    /// True when the local store still has a `CircleMeta` record for `circleID`
    /// (left or dissolved circles must never announce late arrivals).
    public func hasLocalCircle(id circleID: String) -> Bool {
        local.record(for: SyncRecordKey(.circleMeta, circleID)) != nil
    }

    /// A record changed on the server (sent by the other person or by this
    /// person's other device).
    @discardableResult
    public func fetched(_ serverRecord: SyncRecord, recordName: String, systemFields: Data?, recordChangeTag: String? = nil) -> SyncMergeResult? {
        guard serverRecord.type.spaces.contains(space) else { return nil }
        // A format this build cannot read is never applied; the registry
        // remembers it, and the updated build fetches it again.
        if let formats, !formats.admits(serverRecord) { return nil }
        let server = accounts.fromWire(decodeID(serverRecord))
        let key = server.key
        if let removed = removedWrites[key],
           removed.write.matches(anchor: anchorKeys(of: server).first, digest: Self.comparableDigest(SyncSchema.sanitized(server))) {
            // An identical replacement can land without an acknowledgement.
            // Only a later exit and a distinct server version justify cleanup.
            guard let exit = exitedSaves[key], exit.sequence > removed.write.sequence,
                  removed.differs(from: recordChangeTag, fields: systemFields) else { return nil }
        }
        removalWriter?.noteRemovalInput(key, record: server)
        removalWriter?.recordServerLearned(server)
        if isIgnored(key) { return nil }
        // In the zone again, changed there, or sent again by the partner
        // (``resendWords(thatLost:)``): from here on its deletion is one made
        // by hand. The same copy read twice says nothing.
        if keptWords.contains(key), state.base(for: key).map({ Self.comparable($0).digest != Self.comparable(server).digest }) ?? true
            || wasSentAgain(key, tag: recordChangeTag, fields: systemFields) {
            keptWords.remove(key)
        }
        noteWhosePhoto(server)
        resendWords(thatLost: key)
        if heldBackKeys.remove(key) != nil { heldBackDirty = true }
        noteUnsettledPlace(server)
        // An earlier read by name did not see this move.
        if unsettledPlaces[key] != nil { removalReads[key] = nil }
        // In the zone again: a late save's drop no longer holds.
        droppedDuringFetch.remove(key)
        unreadPhotos.remove(key)
        // Shared itself, so it may go out again; it says nothing about others.
        if !takenCopies.isEmpty, key.type != .mediaItem, accounts.canEdit(server), let photo = photoWrittenOn(server), takenCopies.contains(photo),
           var copy = theirCopies[photo], copy.shared.insert(key).inserted {
            setTheirCopy(copy, for: photo)
        }
        if remadeByTheOther(server) { noteOwnCopyLeft(key) }
        let removingFromShare = ownerShare && exitedSaves[key] == nil && pending.pending(key)?.operation == .delete
            && sharedKeys?.contains(key) == false
        if !followsMoveOnPhone(server), takeLateChange(server) || settleExit(server) || removingFromShare {
            if untakenLateChanges.remove(key) != nil {
                removalReads[key] = nil
                return nil
            }
            state.setBase(leavingBase(server), recordName: recordName, systemFields: systemFields, recordChangeTag: recordChangeTag)
            return nil
        }
        if isDeletedFirstSave(server) {
            // Applying it would bring back what was deleted here.
            state.setBase(server, recordName: recordName, systemFields: systemFields, recordChangeTag: recordChangeTag)
            firstSaves.removeValue(forKey: key)
            enqueuePendingDelete(key)
            return nil
        }
        let base = state.base(for: key)
        // The zone sending back what this device already holds as the
        // server's copy (most often its own save, echoed by the next fetch):
        // only the server's bookkeeping is new. Nothing here is read or
        // written: an edit made here since is still different from the
        // base, so the next reconcile queues it as before. Without this,
        // every record of a first sync came back through the store one by
        // one on the next fetch.
        if let base, pending.pending(key) == nil, !setAsideKeys.contains(key),
           Self.comparable(server).digest == Self.comparable(base).digest {
            state.setBase(server, recordName: recordName, systemFields: systemFields, recordChangeTag: recordChangeTag)
            sharedKeys?.insert(key)
            return nil
        }
        if landsOnOwnUnsharedPhoto(server) {
            setTheirCopy(.init(record: server, recordName: recordName, systemFields: systemFields, changeTag: recordChangeTag), for: key)
            if database == .privateDatabase { sameFileAsTheirs.insert(key) }
            removalWriter?.recordPartnerPhoto(server, recordName: recordName)
            return nil
        }
        if base == nil, pending.pending(key) == nil, staysPrivateHere(server) {
            state.setBase(server, recordName: recordName, systemFields: systemFields, recordChangeTag: recordChangeTag)
            sharedKeys?.insert(key)
            return nil
        }
        // A zone-only removal is not a local deletion. Let a remote move
        // update an unchanged phone copy through the normal fetch path.
        // The writer rechecks the new membership before the next send.
        if followsMoveOnPhone(server) { discardPending(key) }
        let catchingUp = state.isCatchingUpAfterRestore
        let mine: SyncRecord? = catchingUp ? local.record(for: key) : nil
        // Gone from here with something the zone took out while catching
        // up, and in the zone again: it comes back, and once here it counts
        // as anything else here (``wentWithTheZone(_:)``).
        let comingBack: Bool = catchingUp && wentWithTheZone(server)
        // Deleted here while catching up after a restore: the zone's copy
        // becomes the server version and stays out, even when the other
        // person changed it meanwhile. Once the whole zone is here, the
        // reconcile that ends the catch-up takes it out of the zone as any
        // delete made here (or only forgets it, when it is not this
        // person's to delete).
        if catchingUp, mine == nil, !comingBack, goneSinceRestore(server, base: base) {
            state.setBase(server, recordName: recordName, systemFields: systemFields, recordChangeTag: recordChangeTag)
            sharedKeys?.insert(key)
            forgetRestoredCopy(key)
            return nil
        }
        defer { if comingBack, local.record(for: key) != nil { takenOutByTheZone?.remove(key) } }
        // After a restore from a backup this device knows no server
        // versions yet, and its copy of a record is the backup's. Most often
        // the zone's copy is newer, made from this one: it replaces it, and
        // nothing is kept as an earlier version. When this copy changed later
        // (an edit still waiting to be sent when the backup was made), it is
        // merged like an edit made here: its words win and the zone's are
        // kept, instead of the zone's copy simply replacing it. With the same
        // change time the zone's copy wins: an edit that keeps the time (a
        // day taken out of a chapter) may be the other person's, made since.
        // A change made here since the restore is merged from the restored
        // copy (``restoredCopies``): only what it changed goes over the
        // zone's copy.
        // Words have no restored copy: written here since the restore, they
        // are merged even when the zone's are later, and kept as an earlier
        // version (``hasWordsWrittenSinceRestore(_:)``).
        var mergeBase: SyncRecord? = base
        // A local edit needs a merge even when its live parent no longer
        // authorizes a save. Keep the value independent of queue admission.
        var localEdit: SyncRecord?
        if base == nil, catchingUp {
            if pending.pending(key) == nil,
               let mine, accounts.canEdit(mine), pushOnly?(mine) ?? true,
               Self.comparable(mine).digest != Self.comparable(server).digest {
                if let restored = restoredCopy(ofAChanged: mine) {
                    mergeBase = restored
                    localEdit = mine
                } else if Self.changedLater(mine, than: server) || hasWordsWrittenSinceRestore(mine) {
                    localEdit = mine
                }
            }
            forgetRestoredCopy(key)
        }
        // Edited here but not queued yet (reconcile runs a moment after
        // saves settle): treat it as a pending edit, so the fetch merges
        // instead of overwriting it. Checked against the zone's copy from
        // before this fetch, like any other edit.
        if pending.pending(key) == nil, let base,
           let mine = local.record(for: key), accounts.canEdit(mine),
           Self.comparable(mine).digest != Self.comparable(base).digest {
            let kept = ownersChoices(mine, keptFrom: base)
            if !Self.sameApartFromStamp(kept, base) {
                if kept != mine { local.apply(kept) }
                localEdit = kept
            }
        }
        // Older than the version last seen here: words that had left the zone
        // were put back by a device with an old copy. That is no edit of
        // them, so the later words stay and the older ones are kept.
        if !catchingUp, let base, Self.changedLater(base, than: server), key.type.spec.fields.contains(where: \.isAuthoredText),
           let mine = local.record(for: key), accounts.canEdit(mine) {
            mergeBase = nil
            if pending.pending(key) == nil { localEdit = localEdit ?? mine }
        }
        // No save is queued for what is private here (``consider``), so the
        // first copy the zone shows of it must not simply replace it. Also
        // when the photo's own copy came first and put it back in the share.
        if base == nil, !catchingUp, pending.pending(key) == nil, let mine = local.record(for: key),
           accounts.canEdit(mine), partnersOwnPhoto(of: mine) != nil, Self.comparable(mine).digest != Self.comparable(server).digest {
            localEdit = mine
        }
        // The zone's copy is one this Mac sent and never got an answer for,
        // and the words here changed later: they are an edit of it.
        let sent = recordsFirstSaves && base == nil ? firstSaves[key] : nil
        let ownFirstSave = sent?.matches(
            anchor: anchorKeys(of: server).first, digest: Self.comparableDigest(SyncSchema.sanitized(server))
        ) == true
        if ownFirstSave, pending.pending(key) == nil, !catchingUp,
           let mine = local.record(for: key), accounts.canEdit(mine), Self.changedLater(mine, than: server) {
            mergeBase = server
            localEdit = mine
        }
        // So is a move made here, also when the queue was lost and another
        // field changed elsewhere.
        var movedHere = false
        if let sent, !catchingUp, let mine = local.record(for: key), accounts.canEdit(mine),
           staysWhereItIsHere(mine, server: server, sent: sent) {
            movedHere = true
            if pending.pending(key) == nil { localEdit = mine }
        }
        // Words can reach the phone's library without being queued here (the
        // phone's rule holds them back), so a zone's first copy of them can
        // be older than what is here. Where a photo is, the own zone says:
        // what is here may be the shared zone's copy from before a move.
        if isPhoneMode, !(space == .own && key.type == .mediaItem), base == nil, !catchingUp, localEdit == nil, pending.pending(key) == nil,
           let mine = local.record(for: key), accounts.canEdit(mine), Self.changedLater(mine, than: server) {
            localEdit = mine
        }
        // Or be from another edit of the same version, while the one made here
        // still waits for the own zone: both are kept.
        if space == .shared, base == nil, !catchingUp, localEdit == nil, pending.pending(key) == nil,
           key.type.spec.fields.contains(where: \.isAuthoredText), let known = ownZone?.version(key),
           let mine = local.record(for: key), accounts.canEdit(mine), Self.comparable(mine).digest != Self.comparable(known).digest {
            if !Self.changedLater(known, than: server) { mergeBase = known }
            localEdit = mine
        }
        // Shared for the first time by this person's other device, and
        // changed here since their own zone last had it: an edit of that
        // version, not something for the shared copy to replace.
        var editedInOwnZone = false
        if ownerShare, base == nil, sent == nil, !catchingUp, pending.pending(key) == nil,
           let known = ownZoneVersion?(key), let mine = local.record(for: key), accounts.canEdit(mine), accounts.canEdit(known) {
            // A shared copy older than the own zone's is no change of it (say,
            // of where a photo was before): then the later version counts.
            let edited = Self.comparable(mine).digest != Self.comparable(known).digest
            if edited || Self.changedLater(mine, than: server) {
                mergeBase = edited && !Self.changedLater(known, than: server) ? known : nil
                localEdit = mine
                editedInOwnZone = true
            }
        }
        // Moved here before the own zone first showed the photo.
        if space == .own, base == nil, !catchingUp, localEdit == nil, pending.pending(key) == nil,
           let mine = local.record(for: key), accounts.canEdit(mine), let was = sharedZoneVersion?(key),
           settledPlace(mine, server: server, base: nil) != nil, ref(was, "tripID") != ref(mine, "tripID") {
            localEdit = mine
        }
        if ownFirstSave || movedHere || editedInOwnZone, scopeKeys?.contains(key) == false { recoveredFirstSaves.insert(key) }
        state.setBase(server, recordName: recordName, systemFields: systemFields, recordChangeTag: recordChangeTag)
        if staysSetAside(server) { return nil }
        sharedKeys?.insert(key)
        // Its photo is in a trip shared here again (the other person moved
        // it there): it comes back, and the next scope update brings back
        // what was set aside with it.
        if setAsideKeys.remove(key) != nil, key.type == .mediaItem { photosBack.insert(key) }
        if let localEdit, pushOnly?(localEdit) ?? true { enqueuePendingSave(key) }
        if let mine = localEdit ?? (pending.hasPendingSave(key) ? local.record(for: key) : nil) {
            let result = merged(base: mergeBase, local: mine, server: server, sent: sent, lastSeen: base)
            local.apply(result.merged)
            if pending.hasPendingSave(key) {
                keep(result.keptRevisions)
                if !result.needsUpload, pending.withdrawnDeletes?.contains(key) != true { discardPending(key) }
            } else {
                // The next inclusive reconciliation can reconsider both the
                // merged row and its history. Neither is authorized here.
                for revision in result.keptRevisions where local.record(for: revision.key) == nil {
                    local.apply(revision)
                }
            }
            return result
        }
        if pending.pending(key)?.operation == .delete {
            // This device deleted it meanwhile; the delete still goes out.
            return nil
        }
        var taken = server
        if let mine = local.record(for: key), keepsPrivatePlace(mine, against: server) { Self.keepPlace(of: mine, in: &taken) }
        if !local.applyCheckingPresence(taken) {
            // The local store could not take it. Forget the server version,
            // or the next reconcile would read the gap as a local delete.
            state.removeBase(key)
            recoveredFirstSaves.remove(key)
        }
        return nil
    }

    /// A record was deleted from the zone. When this device has no server
    /// version of it, the deletion is this device's own (a delete it sent, or
    /// a trip the owner stopped sharing) and the local record stays.
    public func fetchedDeletion(type: SyncRecordType, recordName: String) {
        guard type.spaces.contains(space) else { return }
        if type == .mediaItem { removalWriter?.forgetPartnerPhoto(recordName: recordName) }
        if type == .mediaItem, !theirCopies.isEmpty,
           let photo = localKey(type: type, recordName: recordName) ?? theirCopies.first(where: { $0.value.recordName == recordName })?.key,
           var copy = theirCopies[photo] {
            if copy.takenAt == nil {
                // The own zone may tell only later that it had become theirs.
                copy.isGone = true
                setTheirCopy(copy, for: photo)
            }
            if waitingCopies.contains(photo) { takeOverTheirCopies([photo]) }
        }
        guard let key = localKey(type: type, recordName: recordName), !isIgnored(key) else { return }
        if finishExit(key) || settleOwnDeletion(key) { return }
        firstSaves.removeValue(forKey: key)
        guard state.hasBase(for: key) else { return }
        noteOwnGone(key)
        forgetRemovalLink(key)
        let base = state.base(for: key)
        if let base, key.type == .mediaItem, database == .privateDatabase, isOnOthersPhoto(base) { sameFileAsTheirs.insert(key) }
        defer { if sameFileAsTheirs.contains(key), local.record(for: key) == nil { sameFileAsTheirs.remove(key) } }
        if let base, wentWithWhatItIsAbout(base) || (keptWords.contains(key) && local.record(for: key) != nil) {
            keptWords.insert(key)
            state.removeBase(key)
            sharedKeys?.remove(key)
            return
        }
        let rescuedEdits: [SyncRecord]
        if pending.hasPendingSave(key) || base != nil {
            rescuedEdits = unsyncedAuthoredTextRevisions(for: key, base: base)
        } else {
            rescuedEdits = []
        }
        discardPending(key)
        savesInFlight.removeValue(forKey: key)
        state.removeBase(key)
        sharedKeys?.remove(key)
        setAsideKeys.remove(key)
        if let row = local.record(for: key), otherZonesHold?(key) == true || becomesTheirs(row) {
            noteDropped(key)
            onDropped?(key)
            return
        }
        if heldBackKeys.remove(key) != nil { heldBackDirty = true }
        // Deleting a photo in SwiftData cascades to its memories (and a memory
        // to its earlier versions). Snapshot any queued saves of this person's
        // own words first on both Mac and iPhone, and put back any that went
        // with it so unsent words are never lost when a fetch runs before a send.
        let rescued: [SyncRecord] = pendingSavesToRescue(excluding: key)
        let left: Set<SyncRecordKey> = local.applyDeletion(key)
        var restoredKeys = Set<SyncRecordKey>()
        for record in rescued where left.contains(record.key) || local.record(for: record.key) == nil {
            local.apply(record)
            restoredKeys.insert(record.key)
        }
        if left.contains(key) || local.record(for: key) == nil {
            for revision in rescuedEdits where local.record(for: revision.key) == nil {
                local.apply(revision)
            }
        }
        noteTakenOutByTheZone(left.subtracting(restoredKeys))
    }

    /// In the own zone: a photo it no longer has stays here to become the other
    /// person's (``theirCopyWaits``), unless it was in Recently Deleted.
    private func becomesTheirs(_ row: SyncRecord) -> Bool {
        space == .own && row.type == .mediaItem && row.fields["deletedAt"] == nil && theirCopyWaits?(row.key) == true
    }

    /// On the owner's devices: words or choices of the other person that lost
    /// what they hang off (this person's photo or memory, or the trip a note
    /// is about) in the shared zone, while it is still here. The owner took
    /// it out of the share, and the partner's Mac takes the words out of the
    /// zone after it (``updateSharedKeys(_:)``): here they stay, as the app
    /// says when a trip is no longer shared. While it is all in the zone, the
    /// deletion was made by hand. Goes by the zone, not by the settings: a
    /// device may not know yet that the trip left the share. Notes about a
    /// day or a place still go: nothing here tells who took their photos out.
    /// `onceSent`: a removal still queued counts only if it may have gone out.
    private func wentWithWhatItIsAbout(_ base: SyncRecord, onceSent: Bool = false) -> Bool {
        guard space == .shared, database == .privateDatabase, writer(of: base) != nil, !accounts.canEdit(base),
              local.record(for: base.key) != nil else { return false }
        var current = base
        for _ in 0..<8 {
            let isTripNote = current.type == .collectionMemory && ref(current, "scopeRaw") == "trip"
            let up = isTripNote ? ref(current, "scopeKey").map { [SyncRecordKey(.trip, $0)] } ?? [] : current.anchorKeys(includingTrip: false)
            guard let next = up.first(where: { state.hasBase(for: $0) || local.record(for: $0) != nil }), next.type != .place else { return false }
            if !state.hasBase(for: next) || (pending.pending(next)?.operation == .delete && (!onceSent || maybeSentDeletes.contains(next))) {
                // Their own photo, which they took out: their words go too.
                return local.record(for: next) != nil && !sameFileAsTheirs.contains(next)
            }
            guard next.type != .mediaItem, next.type != .trip, let parent = state.base(for: next) else { return false }
            current = parent
        }
        return false
    }

    /// The own zone may tell only later that the photo or memory was deleted,
    /// not taken out of the share: what the partner wrote there goes too.
    private func letGoOfWordsOnWhatWasDeleted() {
        guard !state.isCatchingUpAfterRestore else { return }
        for key in keptWords where !state.hasBase(for: key) {
            guard let words = local.record(for: key) else { continue }
            let up = words.anchorKeys(includingTrip: false)
            guard !up.isEmpty, up.allSatisfy({ local.record(for: $0) == nil }) else { continue }
            local.applyDeletion(key)
            keptWords.remove(key)
        }
    }

    /// The zone has this photo as this person's own.
    private func noteWhosePhoto(_ server: SyncRecord) {
        guard sameFileAsTheirs.contains(server.key), accounts.role(of: server.fields["ownerAccountID"]?.stringValue) == .me else { return }
        sameFileAsTheirs.remove(server.key)
    }

    /// A fetch may list its deletions in any order. Photos and trips go first,
    /// so that words taken out after them are seen as such
    /// (``wentWithWhatItIsAbout(_:)``); the rest keeps its order.
    public static func photosFirst<Deletion>(_ deletions: [Deletion], type: (Deletion) -> SyncRecordType?) -> [Deletion] {
        let types = deletions.map(type)
        func only(_ matches: (SyncRecordType?) -> Bool) -> [Deletion] { zip(deletions, types).filter { matches($0.1) }.map(\.0) }
        return only { $0 == .mediaItem } + only { $0 == .trip } + only { $0 != .mediaItem && $0 != .trip }
    }

    /// Snapshots any unsynced local authored text (`Memory`, `CollectionMemory`,
    /// `PlaceNote`, `PhotoNote`, `Comment`) that differs from the last synced
    /// server version so a colliding remote deletion never silently destroys
    /// newly written text.
    private func unsyncedAuthoredTextRevisions(for key: SyncRecordKey, base: SyncRecord?) -> [SyncRecord] {
        guard let mine = local.record(for: key), accounts.canEdit(mine) else { return [] }
        var revisions: [SyncRecord] = []
        for field in mine.type.spec.fields where field.isAuthoredText {
            guard let text = mine.fields[field.name]?.stringValue,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if base?.fields[field.name]?.stringValue == text { continue }
            revisions.append(SyncMerger.deletedEditRevision(of: mine, text: text))
        }
        return revisions
    }

    private func pendingSavesToRescue(excluding deletedKey: SyncRecordKey) -> [SyncRecord] {
        let keys: [SyncRecordKey] = pending.keys(for: .save)
            .filter { $0 != deletedKey }
            .sorted(by: PhoneWriteRule.wordsFirst)
        return keys.compactMap { (candidate: SyncRecordKey) -> SyncRecord? in
            guard let record = local.record(for: candidate), accounts.canEdit(record) else { return nil }
            return record
        }
    }

    /// The local key for a record name from the server.
    public func localKey(type: SyncRecordType, recordName: String) -> SyncRecordKey? {
        if let id = SyncRecordName.id(fromPlain: recordName, type: type) {
            return SyncRecordKey(type, accounts.localID(id, type: type))
        }
        if let key = state.key(type: type, hashedRecordName: recordName) { return key }
        // A deletion can arrive before the first base created a name mapping.
        return exitedSaves.keys.first { key in
            key.type == type && makeRecordName(type: type, wireID: accounts.wireID(key.id, type: type)) == recordName
        }
    }

    /// While catching up after a restore: saves what left this Mac with
    /// what the zone took out (``noteTakenOutByTheZone(_:)``). Call after a
    /// fetch, before saving the library that no longer holds it, so that
    /// after a crash between the two it never reads as deleted here. That
    /// some of it came back is saved only once the library holds it
    /// (``flush()``): until then it still counts as gone with the zone.
    public func saveWhatTheZoneTookOut() throws {
        guard let takenOutByTheZone, !takenOutByTheZone.isSubset(of: takenOutOnDisk) else { return }
        let onDisk: Set<SyncRecordKey> = takenOutOnDisk.union(takenOutByTheZone)
        try state.saveTakenOutSinceRestore(onDisk)
        takenOutOnDisk = onDisk
    }

    /// Persist the queue and merge bases. Call after saving the library,
    /// before saving engine state.
    public func flush(force: Bool = false) throws {
        removalWriter?.refreshRemovals(force: false)
        try removalWriter?.flushRemovalEvidence()
        try formats?.flush()
        // Before the server versions: after a crash between the two, what
        // left with what the zone took out never reads as deleted here.
        if let takenOutByTheZone, takenOutByTheZone != takenOutOnDisk {
            try state.saveTakenOutSinceRestore(takenOutByTheZone)
            takenOutOnDisk = takenOutByTheZone
        }
        if deletedHereDirty, let deletedHere {
            try state.saveDeletedHereSinceRestore(deletedHere)
            deletedHereDirty = false
        }
        // Save the provenance before a queue or base write can lose the
        // last photo linking its place, tag or group to the removed chapter.
        if removalLinksDirty {
            try state.savePhoneRemovalLinks(removalLinks)
            removalLinksDirty = false
        }
        // Before the server versions: without one, nothing else says why
        // these are here.
        if keptWords != savedKeptWords {
            try state.saveKeptWords(keptWords)
            savedKeptWords = keptWords
        }
        if sameFileAsTheirs != savedSameFileAsTheirs {
            try state.saveSameFileAsTheirs(sameFileAsTheirs)
            savedSameFileAsTheirs = sameFileAsTheirs
        }
        if theirCopiesDirty {
            try state.saveTheirCopies(theirCopies)
            theirCopiesDirty = false
        }
        if !droppedDuringFetch.isSubset(of: state.droppedOnDisk.keys) {
            try state.saveDropped(.init(keys: state.droppedOnDisk.keys.union(droppedDuringFetch), unread: dropsUnread || state.droppedOnDisk.unread))
        }
        try state.flushBases()
        if !landings.isEmpty {
            for key in landings { if let copy = theirCopies[key], copy.isLanding { settleLanding(copy, for: key) } }
            landings.removeAll()
            if theirCopiesDirty {
                try state.saveTheirCopies(theirCopies)
                theirCopiesDirty = false
            }
        }
        if authorizedZoneRemovalsDirty {
            try state.saveAuthorizedZoneRemovals(authorizedZoneRemovals)
            authorizedZoneRemovalsDirty = false
        }
        if shouldWritePending(force: force) {
            try state.savePending(pending)
            savedDeletes = Set(pending.keys(for: .delete))
            pendingDirty = false
            pendingMustFlushImmediately = false
            pendingDrainedSinceFlush = 0
            lastPendingFlushAt = now()
            pendingFlushWriteCount += 1
        }
        if heldBackDirty {
            try state.saveHeldBackKeys(heldBackKeys)
            heldBackDirty = false
        }
        // Only now: what was settled is on record as held back.
        let dropped = SyncStateStore.Dropped(keys: droppedDuringFetch, unread: dropsUnread)
        if dropped != state.droppedOnDisk { try state.saveDropped(dropped) }
        if restoredCopiesDirty {
            let copies: [SyncRecord] = changedSinceRestore.compactMap { restoredCopies[$0] }.sorted { $0.key < $1.key }
            try state.saveRestoredCopies(copies)
            restoredCopiesDirty = false
        }
        if restoredKeysDirty, let restoredKeys {
            try state.saveRestoredKeys(restoredKeys)
            restoredKeysDirty = false
        }
        // Only after the bases and the queue: an answered save is then on
        // record there, and an excluded one has moved into the queue.
        if recordsFirstSaves, firstSaves != writtenFirstSaves {
            try state.saveFirstSaves(firstSaves)
            writtenFirstSaves = firstSaves
        }
    }

    private func shouldWritePending(force: Bool) -> Bool {
        guard scaleEnabled else { return true }
        guard pendingDirty else { return false }
        if force || pendingMustFlushImmediately || pending.isEmpty { return true }
        if pending.count <= Self.pendingThrottleMinCount { return true }
        if pendingDrainedSinceFlush >= Self.pendingThrottleMaxDrained { return true }
        guard let last = lastPendingFlushAt else { return true }
        let elapsed = now().timeIntervalSince(last)
        return elapsed < 0 || !(elapsed < Self.pendingThrottleInterval)
    }

    private func keep(_ revisions: [SyncRecord]) {
        for revision in revisions where local.record(for: revision.key) == nil {
            local.apply(revision)
            if pushOnly?(revision) ?? true, !ownerShare || joinSharedSet(revision) {
                enqueuePendingSave(revision.key)
            }
        }
    }

    /// A record as reconcile compares it: dates to the millisecond, and an
    /// empty "this device's person" field the same as `local-me`.
    static func comparable(_ record: SyncRecord) -> SyncRecord {
        var copy = record.normalized
        for field in record.type.spec.accountFields where field.nilMeansLocal && copy.fields[field.name] == nil {
            copy.fields[field.name] = .string(SyncAccountMap.localAlias)
        }
        return copy
    }

    /// 64-bit FNV-1a digest of `comparable(record)` (exact numeric equivalent of
    /// `comparable(record).digest`), cached in `SyncStateStore.BaseMeta`.
    static func comparableDigest(_ record: SyncRecord) -> UInt64 {
        let norm = comparable(record)
        let text = norm.fields.keys.sorted().map { "\($0)=\(norm.fields[$0]!.canonicalText)" }.joined(separator: "\u{1F}")
        return SyncDigest.value(norm.type.rawValue + "\u{1E}" + norm.id + "\u{1E}" + text)
    }

    /// Restores the Moments ID from ``SyncSchema/idField`` and drops it.
    func decodeID(_ record: SyncRecord) -> SyncRecord {
        var copy = record
        if let id = record.fields[SyncSchema.idField]?.stringValue { copy.id = id }
        copy.fields[SyncSchema.idField] = nil
        return copy
    }
}

/// A dictionary-backed ``SyncLocalStore`` for tests and previews.
public final class InMemorySyncLocalStore: SyncLocalStore {
    public private(set) var records: [SyncRecordKey: SyncRecord] = [:]
    /// A deletion from the server takes along what the app's does: a
    /// photo's memories with their earlier versions, a memory's earlier
    /// versions. Off unless a test asks for it.
    public var deletesAlongAsTheAppDoes = false
    /// As the app does with one partner: a photo of the other person
    /// leaves this person's own memories on it here.
    public var keepsOwnMemoriesWithoutPhoto = false
    /// Photos this person imported here too (the same file as the other
    /// person's): a deletion from the server keeps them, as theirs, with
    /// what is on them, as the app does.
    public var ownImports = Set<String>()

    public init(_ records: [SyncRecord] = []) {
        for record in records { self.records[record.key] = record }
    }

    public func record(for key: SyncRecordKey) -> SyncRecord? { records[key] }
    public func apply(_ record: SyncRecord) { records[record.key] = record }

    @discardableResult
    public func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        if key.type == .mediaItem, ownImports.contains(key.id), var kept = records[key] {
            kept.fields["ownerAccountID"] = nil
            records[key] = kept
            return []
        }
        guard let photo = records.removeValue(forKey: key) else { return [] }
        guard deletesAlongAsTheAppDoes else { return [key] }
        var memoryIDs: Set<String> = key.type == .memory ? [key.id] : []
        if key.type == .mediaItem {
            // This person's own on the other person's photo stay without it.
            let theirs: Bool = keepsOwnMemoriesWithoutPhoto && photo.fields["ownerAccountID"]?.stringValue.map { $0 != SyncAccountMap.localAlias } ?? false
            for record in records.values where record.type == .memory && record.fields["mediaID"]?.stringValue == key.id
                && !(theirs && [nil, SyncAccountMap.localAlias].contains(record.fields["authorAccountID"]?.stringValue)) {
                memoryIDs.insert(record.id)
            }
        }
        var left: Set<SyncRecordKey> = [key]
        for record in records.values {
            let memoryID: String? = record.type == .memoryRevision ? record.fields["memoryID"]?.stringValue : nil
            let goes: Bool = record.type == .memory ? memoryIDs.contains(record.id) : memoryID.map { memoryIDs.contains($0) } ?? false
            if goes { left.insert(record.key) }
        }
        for other in left { records[other] = nil }
        return left
    }

    /// A local edit, as the app would make it.
    public func write(_ record: SyncRecord) { records[record.key] = record }
    public func remove(_ key: SyncRecordKey) { records[key] = nil }
}
