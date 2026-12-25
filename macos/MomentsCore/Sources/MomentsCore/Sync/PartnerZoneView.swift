// high-risk: sharing: keeps what guests made out of the zone of today's partner
import Foundation

/// Who else this person shares with, as far as this device knows.
public struct KnownGuests: Equatable, Sendable {
    /// Everyone who ever was a guest, and everyone whose guest this person
    /// ever was. What they made may stay in the library for good, so nobody
    /// is taken off when a zone closes.
    public private(set) var accountIDs: Set<String>
    /// What this device still has to know. Until then an account it does not
    /// know may be a guest's, and what that account made waits.
    public private(set) var waitsFor: Wait?

    public enum Wait: Equatable, Sendable {
        /// Ends with the first pass that reads the own zone, or that hears
        /// from iCloud that there is none.
        case ownZone
        /// A ledger that cannot be read hides who its guest is. Ends when the
        /// row can be read again (an update, or another device's copy). This
        /// may last, so the app has to say it: never wait in silence.
        case unreadableLedger
    }

    /// How the own zone answered since the app started.
    public enum OwnZone: Sendable { case notRead, readToItsEnd, doesNotExist }

    public var isComplete: Bool { waitsFor == nil }

    /// Nobody, and sure of it: `moments-shared` goes on as before.
    public static let none = KnownGuests(ledgers: [], ownZone: .doesNotExist)

    /// `ledgers` are the rows of all guest zones, the closed ones too, nil for
    /// one that cannot be read; `hosts` the owners of the zones this person
    /// is, or was, a guest in.
    public init(ledgers: [GuestLedger?], hosts: Set<String> = [], ownZone: OwnZone) {
        accountIDs = ledgers.reduce(into: hosts) { $0.formUnion($1?.everyoneEverIn ?? []) }
        waitsFor = ledgers.contains { $0 == nil } ? .unreadableLedger : ownZone == .notRead ? .ownZone : nil
    }
}

/// The library as the coordinator of `moments-shared` sees it once this
/// person shares with others too: without what those others made, and without
/// what rests on it. ``GuestZoneView`` does the same for the guests' zones.
///
/// Without a guest it changes nothing (``KnownGuests/none``). What the zone
/// already holds is shown as the zone has it: neither sent again nor taken out.
public final class PartnerZoneView: SyncLocalStore {
    private let library: SyncLocalStore
    private let currentAccountID: String
    private let partnerAccountID: String?
    /// After a change, reconcile a whole snapshot (`memoryChanges: nil`):
    /// other records show, though none of them changed.
    public var guests: KnownGuests
    /// Chapters that came from the zone of someone whose guest this person is.
    private let isOthersTrip: (String) -> Bool
    /// The zone's version of a record, as this device last saw it.
    public var zoneVersion: (SyncRecordKey) -> SyncRecord? = { _ in nil }

    public init(
        library: SyncLocalStore,
        currentAccountID: String,
        partnerAccountID: String?,
        guests: KnownGuests,
        isOthersTrip: @escaping (String) -> Bool = { _ in false }
    ) {
        self.library = library
        self.currentAccountID = currentAccountID
        self.partnerAccountID = partnerAccountID
        self.guests = guests
        self.isOthersTrip = isOthersTrip
    }

    private var hidesNothing: Bool { guests == .none }

    // MARK: Reading

    /// A whole snapshot as this zone sees it, for the scope and reconcile.
    public func visible(_ records: [SyncRecord]) -> [SyncRecord] {
        guard !hidesNothing else { return records }
        let byKey = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        return records.compactMap { shown($0) { byKey[$0] } }
    }

    public func record(for key: SyncRecordKey) -> SyncRecord? {
        library.record(for: key).flatMap { shown($0, lookup: library.record(for:)) }
    }

    public func livePhotos(ids: [String]) -> [SyncRecord] {
        library.livePhotos(ids: ids).compactMap { shown($0, lookup: library.record(for:)) }
    }

    private func shown(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?) -> SyncRecord? {
        guard !hidesNothing else { return record }
        return isHidden(record, lookup: lookup) ? zoneVersion(record.key) : cleaned(record, lookup: lookup)
    }

    private func isGuest(_ account: String?) -> Bool {
        guard let account, account != SyncAccountMap.localAlias, account != currentAccountID, account != partnerAccountID else { return false }
        return !guests.isComplete || guests.accountIDs.contains(account)
    }

    /// Whether a guest made the record or something it rests on. A tag or
    /// place without a maker's name goes on as before: most were made before
    /// the app noted it.
    private func isHidden(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?, depth: Int = 0) -> Bool {
        guard depth < 64 else { return true }
        if isGuest(maker(of: record)) { return true }
        if record.type == .trip, isOthersTrip(record.id) { return true }
        if record.type == .mediaItem, let trip = record.string("tripID"), isOthersTrip(trip) { return true }
        if record.type == .collectionMemory, record.string("scopeRaw") == "trip", let trip = record.string("scopeKey"), isOthersTrip(trip) { return true }
        // An answer to words that are gone: they may have been a guest's.
        if record.type == .comment, let parent = record.string("parentCommentID"),
           lookup(SyncRecordKey(.comment, parent)) == nil, zoneVersion(record.key) == nil { return true }
        return GuestZoneView.restsOn(record).contains { key in
            lookup(key).map { isHidden($0, lookup: lookup, depth: depth + 1) } ?? false
        }
    }

    private func maker(of record: SyncRecord) -> String? {
        switch record.type.spec.ownership {
        case .authored(let field), .perAccount(let field): return record.string(field)
        case .appendOnly: return record.editor
        case .shared:
            switch record.type {
            case .mediaItem, .userGroup: return record.string("ownerAccountID")
            case .place, .tag, .mediaTag, .userGroupItem: return record.editor
            // A chapter is its owner's, whoever typed in it last; a preview
            // rests on its photo.
            default: return nil
            }
        }
    }

    /// The record without what points at a guest.
    private func cleaned(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?) -> SyncRecord {
        var copy = record
        func isHiddenHere(_ key: SyncRecordKey) -> Bool { lookup(key).map { isHidden($0, lookup: lookup) } ?? false }
        if record.type == .mediaItem || record.type == .place {
            for field in ["placeID", "parentID"] {
                if let id = record.string(field), isHiddenHere(SyncRecordKey(.place, id)) { copy.fields[field] = nil }
            }
        }
        if let source = record.string("dailySourceJSON"), guests.accountIDs.contains(where: { isGuest($0) && source.contains($0) }) {
            copy.fields["dailySourceJSON"] = nil
        }
        if record.type == .trip, let days = record.string("splitOverrideDayKeys") {
            copy.set("splitOverrideDayKeys", GuestZoneView.cover(days) { !isHiddenHere(SyncRecordKey(.mediaItem, $0)) })
        }
        for field in record.type.spec.accountFields where isGuest(copy.string(field.name)) {
            copy.fields[field.name] = .string(SyncAccountMap.localAlias)
        }
        return copy
    }

    // MARK: Changes from the zone

    public func apply(_ record: SyncRecord) { library.apply(restored(record)) }

    public func applyCheckingPresence(_ incoming: SyncRecord) -> Bool {
        library.applyCheckingPresence(restored(incoming))
    }

    /// A deletion here is not about a guest's record under the same ID.
    @discardableResult
    public func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        if !hidesNothing, let mine = library.record(for: key), isHidden(mine, lookup: library.record(for:)) { return [] }
        return library.applyDeletion(key)
    }

    /// The library never loses what this view left out: a field that comes
    /// back as it was shown was not changed by anyone.
    private func restored(_ incoming: SyncRecord) -> SyncRecord {
        guard !hidesNothing, let raw = library.record(for: incoming.key), !isHidden(raw, lookup: library.record(for:)) else { return incoming }
        let shown = cleaned(raw, lookup: library.record(for:))
        var copy = incoming
        for field in Set(raw.fields.keys).union(shown.fields.keys) where raw.fields[field] != shown.fields[field] && incoming.fields[field] == shown.fields[field] {
            copy.fields[field] = raw.fields[field]
        }
        return copy
    }
}
