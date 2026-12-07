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
///   shared memory, a note about a shared chapter, day or place.
/// - It deletes from a zone only what its person deleted by hand, with the
///   earlier versions SwiftData deletes with a memory
///   (``deletionsToSend(_:in:)``): their own record that the zone holds,
///   unless it left the phone with something they may not take out of the
///   zone (a photo leaving the phone takes its memories with it, and those
///   stay in the zone).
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
    }

    public let accounts: SyncAccountMap
    public let zone: Zone

    public init(accounts: SyncAccountMap, zone: Zone) {
        self.accounts = accounts
        self.zone = zone
    }

    /// The order the phone considers records in: words on other words (a
    /// comment, an earlier version) after the words they rest on, so both
    /// go in the same pass.
    static func wordsFirst(_ a: SyncRecordKey, _ b: SyncRecordKey) -> Bool {
        func onWords(_ key: SyncRecordKey) -> Int {
            key.type == .comment || key.type == .memoryRevision ? 1 : 0
        }
        return (onWords(a), a) < (onWords(b), b)
    }

    /// Words or a choice this device's person made: the only records the
    /// phone ever sends or deletes.
    public func isOwnWords(_ record: SyncRecord) -> Bool {
        switch record.type.spec.ownership {
        case .shared: return false
        case .authored, .perAccount, .appendOnly: return accounts.canEdit(record)
        }
    }

    /// Whether the phone may send `record` to the zone: a save of it, or,
    /// with the zone's copy, its deletion. A record the zone holds must be
    /// this person's there too, so a copy on the phone that lost its author
    /// never sends the other person's words as theirs.
    public func maySend(_ record: SyncRecord, in zoneCopy: SyncZoneCopy) -> Bool {
        guard isOwnWords(record) else { return false }
        if let held = zoneCopy.zoneRecord(for: record.key) { return isOwnWords(held) }
        if zoneCopy.isQueuedToSave(record.key) { return true }
        switch zone {
        case .own(let belongs): return belongs(record)
        case .shared: return restsOnSharedRecord(record, in: zoneCopy)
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
            if depth < 8, let base = zoneCopy.zoneRecord(for: key), isOwnWords(base) {
                result = restsOn(base).allSatisfy { (anchor: SyncRecordKey) -> Bool in
                    !deleted.contains(anchor) || sends(anchor, depth: depth + 1)
                }
            }
            decided[key] = result
            return result
        }
        return deleted.filter { sends($0, depth: 0) }.sorted()
    }

    // MARK: Where a record rests

    /// What a record hangs off, as the sharing rules see it
    /// (``SharingScopeResolver``): the photo under a memory, note, favorite
    /// or personal place name; the memory under a comment or an earlier
    /// version. Notes about a place, a day or a chapter rest on no record.
    func restsOn(_ record: SyncRecord) -> [SyncRecordKey] {
        func ref(_ field: String) -> String? { record.fields[field]?.stringValue }
        switch record.type {
        case .memory, .photoNote, .favorite, .mediaTag, .userGroupItem, .previewAsset:
            return ref("mediaID").map { [SyncRecordKey(.mediaItem, $0)] } ?? []
        case .placeOverride:
            if let mediaID = ref("mediaID") { return [SyncRecordKey(.mediaItem, mediaID)] }
            return ref("placeID").map { [SyncRecordKey(.place, $0)] } ?? []
        case .comment:
            return ref("memoryID").map { [SyncRecordKey(.memory, $0)] } ?? []
        case .memoryRevision:
            let types: [SyncRecordType] = [.memory, .photoNote, .placeNote, .collectionMemory]
            return ref("memoryID").map { (id: String) -> [SyncRecordKey] in types.map { SyncRecordKey($0, id) } } ?? []
        case .place, .tag, .trip, .mediaItem, .userGroup, .placeNote, .collectionMemory:
            return []
        }
    }

    /// Whether the shared zone holds what the sharing rules hang this
    /// record off, so the Mac that shares the chapter would put it there
    /// too (``SharingScopeResolver/includedKeys(scope:records:)``). What
    /// this phone has queued to save counts: it passed this rule, and goes
    /// up in the same pass (``SyncRecordType/uploadRank``; an earlier
    /// version can go just before its place note, and the Macs link
    /// versions by ID). Only words count that way: a photo or chapter is
    /// never the phone's to send.
    private func restsOnSharedRecord(_ record: SyncRecord, in zoneCopy: SyncZoneCopy) -> Bool {
        func there(_ key: SyncRecordKey) -> Bool {
            if zoneCopy.isInZone(key) { return true }
            if case .shared = key.type.spec.ownership { return false }
            return zoneCopy.isQueuedToSave(key)
        }
        func ref(_ field: String) -> String? { record.fields[field]?.stringValue }
        func fromNote() -> Bool {
            ref("sourceNoteID").map { there(SyncRecordKey(.photoNote, $0)) } ?? false
        }
        switch record.type {
        case .memoryRevision:
            return restsOn(record).contains(where: there)
        case .collectionMemory:
            let key = ref("scopeKey") ?? ""
            switch ref("scopeRaw") {
            case "trip": return zoneCopy.isInZone(SyncRecordKey(.trip, key))
            case "day": return zoneCopy.zoneDayKeys().contains(key)
            default: return fromNote()
            }
        case .placeNote:
            if fromNote() { return true }
            return ref("placeKey").map { zoneCopy.zonePlaceNoteKeys().contains($0) } ?? false
        default:
            let anchors = restsOn(record)
            return !anchors.isEmpty && anchors.allSatisfy(there)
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

    private func zoneRecords(of type: SyncRecordType) -> [SyncRecord] {
        state.allBaseKeys().filter { $0.type == type }.compactMap { self.state.base(for: $0) }
    }
}

/// How the iPhone app syncs one zone under ``PhoneWriteRule``: the only
/// calls it makes about what to send. Making one installs the rule on the
/// coordinator, so an edit the coordinator meets on its own (a fetch
/// merging an edit made here) follows the rule too.
///
/// The app hands over what its person's own actions saved
/// (``saved(_:deleted:)``), never what sync applied, and catches up after
/// each fetch and at launch (``catchUp(localRecords:)``). It never calls
/// ``SyncCoordinator/reconcile(localRecords:)`` or
/// ``SyncCoordinator/updateSharedKeys(_:)``.
///
/// Not ready for the app yet: nothing in the app syncs through it until
/// part 2 of S3 (the coordinator's phone guard) turns round every
/// `testKnownGap…` test in `PhoneWriteRuleModelTests`.
public final class PhoneSyncWriter {
    public let rule: PhoneWriteRule
    public let coordinator: SyncCoordinator
    /// The zone's days and places for one pass, so a pass over many notes
    /// reads the zone copy once. A pass queues saves and deletions of words
    /// and may let go of the zone copy of words; the zone's photos and
    /// places stay as they were until the next fetch.
    private var pass: PassZoneView?

    public init(coordinator: SyncCoordinator, zone: PhoneWriteRule.Zone) {
        let rule = PhoneWriteRule(accounts: coordinator.accounts, zone: zone)
        self.rule = rule
        self.coordinator = coordinator
        coordinator.pushOnly = { [unowned coordinator, weak self] (record: SyncRecord) -> Bool in
            rule.maySend(record, in: self?.pass ?? coordinator)
        }
    }

    /// What this person's own actions saved since the last pass: records
    /// written or changed, and records deleted, as the save notifications
    /// list them. Never pass what sync applied (a deletion from the zone
    /// takes a photo's memories with it on the phone too): only the person
    /// acted here. Parents go first, so words written together with what
    /// they rest on go up together.
    ///
    /// Known gaps that part 2 closes, each pinned by a `testKnownGap…`
    /// model test: a deletion of words whose first save is on its way up
    /// is dropped; words queued before the Mac stops sharing what they rest
    /// on still go up, or, when the fetch comes first, are lost with the
    /// photo; a hand deletion of words on a photo the phone does not hold
    /// is dropped; an edit stamped before the zone's words (a clock behind)
    /// is held back by ``catchUp(localRecords:)``.
    public func saved(_ saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>) {
        inPass {
            for key in saved.sorted(by: PhoneWriteRule.wordsFirst) where !deleted.contains(key) {
                coordinator.localRecordChanged(key)
            }
            let sent = Set(rule.deletionsToSend(deleted, in: coordinator))
            for key in deleted.sorted() {
                if sent.contains(key) {
                    coordinator.localRecordDeleted(key)
                } else if !coordinator.isInZone(key) {
                    // Never reached the zone: forget an unsent save.
                    coordinator.localRecordDeleted(key)
                }
            }
        }
    }

    /// After a fetch, and at launch: this person's own words on the phone
    /// that the zone lacks or holds in another version, and that the rule
    /// now lets out (a note about a day the zone did not hold when it was
    /// written, an edit made while sync was off), are queued. Like a
    /// reconcile, but it only ever sends: nothing missing on the phone is
    /// read as deleted. A copy older than the zone's (a phone store older
    /// than its sync state) is not sent over newer words.
    public func catchUp(localRecords: [SyncRecord]) {
        inPass {
            let ordered = localRecords.sorted { (a: SyncRecord, b: SyncRecord) -> Bool in
                PhoneWriteRule.wordsFirst(a.key, b.key)
            }
            for record in ordered where rule.isOwnWords(record) {
                guard coordinator.pending.pending(record.key) == nil else { continue }
                if let base = coordinator.state.base(for: record.key) {
                    if SyncCoordinator.comparable(record).digest == SyncCoordinator.comparable(base).digest { continue }
                    if Self.isOlder(record, than: base) { continue }
                }
                coordinator.localRecordChanged(record.key)
            }
        }
    }

    private static func isOlder(_ record: SyncRecord, than base: SyncRecord) -> Bool {
        let field = record.type.spec.stampField
        guard let mine = record.fields[field]?.dateValue,
              let zones = base.fields[field]?.dateValue else { return false }
        return mine < zones
    }

    private func inPass(_ work: () -> Void) {
        pass = PassZoneView(coordinator)
        defer { pass = nil }
        work()
    }
}

/// The coordinator's zone copy, with its days and places read once.
private final class PassZoneView: SyncZoneCopy {
    private unowned let coordinator: SyncCoordinator
    private lazy var days: Set<String> = coordinator.zoneDayKeys()
    private lazy var places: Set<String> = coordinator.zonePlaceNoteKeys()

    init(_ coordinator: SyncCoordinator) {
        self.coordinator = coordinator
    }

    func isInZone(_ key: SyncRecordKey) -> Bool { coordinator.isInZone(key) }
    func zoneRecord(for key: SyncRecordKey) -> SyncRecord? { coordinator.zoneRecord(for: key) }
    func isQueuedToSave(_ key: SyncRecordKey) -> Bool { coordinator.isQueuedToSave(key) }
    func zoneDayKeys() -> Set<String> { days }
    func zonePlaceNoteKeys() -> Set<String> { places }
}
