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

    /// Names of places only guests named, from the last whole snapshot. A
    /// place note carries its place's name as text.
    private var guestsPlaceNames: Set<String>?

    private var hidesNothing: Bool { guests == .none }

    // MARK: Reading

    /// A whole snapshot as this zone sees it, for the scope and reconcile.
    public func visible(_ records: [SyncRecord]) -> [SyncRecord] {
        guard !hidesNothing else { return records }
        let byKey = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var hidden = Set<String>(), open = Set<String>()
        for place in records where place.type == .place {
            guard let name = place.string("name").map(SharingScopeResolver.placeNoteKey) else { continue }
            if isHidden(place, lookup: { byKey[$0] }) { hidden.insert(name) } else { open.insert(name) }
        }
        guestsPlaceNames = hidden.subtracting(open)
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

    private func isSomeoneElse(_ account: String?) -> Bool {
        account != nil && account != SyncAccountMap.localAlias && account != currentAccountID && account != partnerAccountID
    }

    private func isGuest(_ account: String?) -> Bool {
        isSomeoneElse(account) && account.map(guests.accountIDs.contains) == true
    }

    /// Whether a guest made the record or something it rests on. While the
    /// ledgers are unread, what an unknown account made counts too, unless
    /// the zone has it: that was shared before, and goes on as it did. A tag
    /// or place without a maker's name also goes on as before: most were made
    /// before the app noted it.
    private func isHidden(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?, depth: Int = 0) -> Bool {
        guard depth < 64 else { return true }
        func isNew() -> Bool { zoneVersion(record.key) == nil }
        let maker = maker(of: record)
        if isGuest(maker) || (!guests.isComplete && isSomeoneElse(maker) && isNew()) { return true }
        if tripIDs(of: record).contains(where: isOthersTrip) { return true }
        // An answer to words that are gone: they may have been a guest's.
        if record.type == .comment, let parent = record.string("parentCommentID"),
           lookup(SyncRecordKey(.comment, parent)) == nil, isNew() { return true }
        if record.type == .placeNote, isNew(), let name = record.string("placeKey") ?? record.string("placeName") {
            guard let guestsPlaceNames, !guestsPlaceNames.contains(SharingScopeResolver.placeNoteKey(name)) else { return true }
        }
        return GuestZoneView.restsOn(record).contains { key in
            lookup(key).map { isHidden($0, lookup: lookup, depth: depth + 1) } ?? false
        }
    }

    /// The chapters a record is, is in, or is about.
    private func tripIDs(of record: SyncRecord) -> [String] {
        if record.type == .trip { return [record.id] }
        if record.type == .collectionMemory { return record.string("scopeRaw") == "trip" ? [record.string("scopeKey")].compactMap { $0 } : [] }
        return record.type.spec.references.filter { $0.target == .trip }.compactMap { record.string($0.name) }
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

    /// The record without what points at a guest. What the zone has of it
    /// already is left as it is there.
    private func cleaned(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?) -> SyncRecord {
        var copy = record
        lazy var zone = zoneVersion(record.key)
        func isHiddenHere(_ key: SyncRecordKey) -> Bool { lookup(key).map { isHidden($0, lookup: lookup) } ?? false }
        if record.type == .mediaItem || record.type == .place {
            for field in ["placeID", "parentID"] {
                if let id = record.string(field), isHiddenHere(SyncRecordKey(.place, id)) { copy.fields[field] = zone?.fields[field] }
            }
        }
        // Names, words and replies of a small group, without an account: any
        // of them may be a guest's.
        if record.fields["dailySourceJSON"] != nil { copy.fields["dailySourceJSON"] = zone?.fields["dailySourceJSON"] }
        if record.type == .trip {
            if let other = record.string("mergeOverrideID"), isOthersTrip(other) { copy.fields["mergeOverrideID"] = zone?.fields["mergeOverrideID"] }
            let days = record.string("splitOverrideDayKeys")
            let shown = GuestZoneView.cover(days) { !isHiddenHere(SyncRecordKey(.mediaItem, $0)) }
            if shown != days, zone?.string("splitOverrideDayKeys") != days { copy.set("splitOverrideDayKeys", shown) }
        }
        for field in record.type.spec.accountFields.map(\.name) {
            let account = record.string(field)
            guard isGuest(account) || (!guests.isComplete && isSomeoneElse(account)), account != zone?.string(field) else { continue }
            copy.fields[field] = .string(SyncAccountMap.localAlias)
        }
        return copy
    }

    // MARK: Changes from the zone

    public func apply(_ record: SyncRecord) {
        if !keepsItsOwn(record.key) { library.apply(restored(record)) }
    }

    /// True for a guest's record this zone has too: the zone's copy stays
    /// known as the zone's (``record(for:)``).
    public func applyCheckingPresence(_ incoming: SyncRecord) -> Bool {
        keepsItsOwn(incoming.key) || library.applyCheckingPresence(restored(incoming))
    }

    @discardableResult
    public func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        keepsItsOwn(key) ? [] : library.applyDeletion(key)
    }

    /// A guest and the partner may have the same file, and photos imported
    /// from a folder then have the same ID. The library keeps the guest's:
    /// with the partner's in its place, what was written for the guest would
    /// go to the partner, and leave with the partner's photo.
    private func keepsItsOwn(_ key: SyncRecordKey) -> Bool {
        guard !hidesNothing, let mine = library.record(for: key) else { return false }
        if mine.type == .previewAsset, let photo = mine.string("mediaID") { return keepsItsOwn(SyncRecordKey(.mediaItem, photo)) }
        return isGuest(maker(of: mine)) || (mine.type == .trip && isOthersTrip(mine.id))
    }

    /// The library never loses what this view left out: a field that comes
    /// back as it was shown was not changed by anyone.
    private func restored(_ incoming: SyncRecord) -> SyncRecord {
        let lookup = library.record(for:)
        guard !hidesNothing, let raw = library.record(for: incoming.key), !isHidden(raw, lookup: lookup) else { return incoming }
        let shown = cleaned(raw, lookup: lookup)
        var copy = incoming
        for field in Set(raw.fields.keys).union(shown.fields.keys) where raw.fields[field] != shown.fields[field] {
            if incoming.fields[field] == shown.fields[field] {
                copy.fields[field] = raw.fields[field]
            } else if field == "splitOverrideDayKeys" {
                copy.set(field, GuestZoneView.cover(incoming.string(field), keepingFrom: raw.string(field)) { id in
                    lookup(SyncRecordKey(.mediaItem, id)).map { !isHidden($0, lookup: lookup) } ?? true
                })
            }
        }
        return copy
    }
}
