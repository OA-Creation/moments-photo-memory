// high-risk: sharing: keeps what guests made out of the zone of today's partner
import Foundation

/// Who else this person shares with, or ever did.
public struct KnownGuests: Equatable, Sendable {
    /// Everyone who ever was a guest, and everyone whose guest this person
    /// ever was. What they made may stay in the library for good, so nobody
    /// is taken off when a zone closes.
    public private(set) var accountIDs: Set<String>
    /// Until every ledger is read nobody knows which accounts are guests',
    /// so `moments-shared` stays shut: no coordinator runs for it. It starts
    /// from disk once this is nil, as in an app that was closed; a restored
    /// library is noted meanwhile (``SyncCoordinator/noteRestoredLibrary(_:sharedKeys:accounts:state:database:)``).
    public private(set) var waitsFor: Wait?

    public enum Wait: Equatable, Sendable {
        /// Ends with the first pass that reads the own zone, or that hears
        /// from iCloud that there is none.
        case ownZone
        /// Ends when the ledger can be read again (an update, or another
        /// device's copy). This may last, so the app has to say it.
        case unreadableLedger
    }

    /// A person who shares with today's partner alone.
    public static let none = KnownGuests(ledgers: [], ownZone: .notRead, isFlagOn: false)

    /// How the own zone answered since the app started.
    public enum OwnZone: Sendable { case notRead, readToItsEnd, doesNotExist }

    /// `ledgers` are the rows of all guest zones, the closed ones too, nil for
    /// one that cannot be read; `hosts` the owners of the zones this person
    /// is, or was, a guest in. With none of either and `isFlagOn` false, this
    /// person shares with nobody else: nothing waits and nothing is hidden.
    public init(ledgers: [GuestLedger?], hosts: Set<String> = [], ownZone: OwnZone, isFlagOn: Bool) {
        accountIDs = ledgers.reduce(into: hosts) { $0.formUnion($1?.everyoneEverIn ?? []) }
        if ledgers.contains(where: { $0 == nil }) {
            waitsFor = .unreadableLedger
        } else if ownZone == .notRead, isFlagOn || !ledgers.isEmpty || !hosts.isEmpty {
            waitsFor = .ownZone
        }
    }
}

/// The library as the coordinator of `moments-shared` sees it once this
/// person shares with others too: without what those others made, and without
/// what rests on it. ``GuestZoneView`` does the same for the guests' zones.
///
/// With no guest it changes nothing. What is hidden from the zone, the zone
/// does not touch here either. What it holds of that already is shown as it
/// has it: neither sent again nor taken out.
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
    private var changing: (key: SyncRecordKey, old: SyncRecord?)?
    /// From the last whole snapshot. A place note carries its place's name as text.
    private var placeNames: GuestZoneView.PlaceNames?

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

    private var hidesNothing: Bool { guests.accountIDs.isEmpty }

    public func zoneWillChange(_ key: SyncRecordKey, from old: SyncRecord?) { changing = (key, old) }
    public func zoneDidChange() { changing = nil }

    private func zone(_ key: SyncRecordKey) -> SyncRecord? {
        if let changing, changing.key == key { return changing.old }
        return zoneVersion(key)
    }

    // MARK: Reading

    /// A whole snapshot as this zone sees it, for the scope and reconcile.
    public func visible(_ records: [SyncRecord]) -> [SyncRecord] {
        guard !hidesNothing else { return records }
        let byKey = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        placeNames = GuestZoneView.placeNames(in: records) { isHidden($0, lookup: { byKey[$0] }) }
        return records.compactMap { shown($0) { byKey[$0] } }
    }

    public func record(for key: SyncRecordKey) -> SyncRecord? {
        library.record(for: key).flatMap { shown($0, lookup: library.record(for:)) }
    }

    public func livePhotos(ids: [String]) -> [SyncRecord] {
        library.livePhotos(ids: ids).compactMap { shown($0, lookup: library.record(for:)) }
    }

    public func shown(_ row: SyncRecord) -> SyncRecord? { shown(row, lookup: library.record(for:)) }

    private func shown(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?) -> SyncRecord? {
        guard !hidesNothing else { return record }
        if movedToOthers(record, lookup: lookup) { return nil }
        return isHidden(record, lookup: lookup) ? zone(record.key) : cleaned(record, lookup: lookup)
    }

    private func isGuest(_ account: String?) -> Bool {
        guard let account, !isMe(account), account != partnerAccountID else { return false }
        return guests.accountIDs.contains(account)
    }

    private func isMe(_ account: String?) -> Bool { account == nil || account == SyncAccountMap.localAlias || account == currentAccountID }

    /// This person's own photo, now in a chapter of someone whose guest they
    /// are, and what is on it: like one in a private chapter it leaves the zone.
    private func movedToOthers(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?) -> Bool {
        var current = record
        for _ in 0..<8 {
            if current.type == .mediaItem { return isMe(maker(of: current)) && tripIDs(of: current).contains(where: isOthersTrip) }
            guard let next = current.anchorKeys(includingTrip: false).lazy.compactMap(lookup).first else { return false }
            current = next
        }
        return false
    }

    /// Whether a guest made the record or something it rests on. An account
    /// that is no guest's (a former partner, a friend from a small group) and
    /// a tag or place without a maker's name go on as before.
    /// `sending`: also what is about something that is gone stays out. The zone
    /// may take such a thing away here all the same.
    private func isHidden(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?, sending: Bool = true, depth: Int = 0) -> Bool {
        guard depth < 64 else { return true }
        if isGuest(maker(of: record)) { return true }
        // The partner's photo stays in its chapter, whatever was done here
        // (``SyncCoordinator/putBackMoves(in:)``).
        let isPartnersMove = record.type == .mediaItem && maker(of: record) == partnerAccountID && zone(record.key) != nil
        if !isPartnersMove, tripIDs(of: record).contains(where: isOthersTrip) { return true }
        let rests = GuestZoneView.restsOn(record)
        // It may have been a guest's.
        if sending, zone(record.key) == nil {
            if rests.contains(where: { lookup($0) == nil }) { return true }
            if record.type != .trip, record.type != .mediaItem, tripIDs(of: record).contains(where: { lookup(SyncRecordKey(.trip, $0)) == nil }) { return true }
            if record.type == .placeNote, GuestZoneView.namesHiddenPlace(record, placeNames) { return true }
        }
        return rests.contains { key in
            lookup(key).map { isHidden($0, lookup: lookup, sending: sending, depth: depth + 1) } ?? false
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

    /// The record without what points at a guest. A pointer the zone has
    /// already stays: it was there before.
    private func cleaned(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?) -> SyncRecord {
        let left = pointers(in: record, lookup: lookup)
        guard !left.isEmpty else { return record }
        let zone = zone(record.key)
        var copy = record
        for (field, value) in left where zone?.fields[field] != record.fields[field] {
            copy.fields[field] = value
            if field == Self.coverField {
                copy.set(field, Self.joined(Self.parts(record.string(field)).days, Self.parts(zone?.string(field)).cover))
            }
        }
        return copy
    }

    /// The fields that point at a guest, with what the partner gets instead.
    private func pointers(in record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?) -> [String: SyncValue?] {
        var left: [String: SyncValue?] = [:]
        // Also what is gone: it may have been a guest's.
        func isHiddenHere(_ key: SyncRecordKey) -> Bool { lookup(key).map { isHidden($0, lookup: lookup) } ?? true }
        if record.type == .mediaItem || record.type == .place {
            for field in ["placeID", "parentID"] {
                if let id = record.string(field), isHiddenHere(SyncRecordKey(.place, id)) { left.updateValue(nil, forKey: field) }
            }
        }
        // Names, words and replies of a small group, without an account: any
        // of them may be a guest's.
        if record.fields["dailySourceJSON"] != nil { left.updateValue(nil, forKey: "dailySourceJSON") }
        if record.type == .trip {
            if let other = record.string("mergeOverrideID"), isOthersTrip(other) { left.updateValue(nil, forKey: "mergeOverrideID") }
            let days = record.string(Self.coverField)
            if GuestZoneView.cover(days, mayName: { !isHiddenHere(SyncRecordKey(.mediaItem, $0)) }) != days { left.updateValue(nil, forKey: Self.coverField) }
        }
        for field in record.type.spec.accountFields where isGuest(record.string(field.name)) {
            left.updateValue(.string(SyncAccountMap.localAlias), forKey: field.name)
        }
        return left
    }

    // While a chapter's cover choice names a guest's photo, the two sides each
    // keep the choice they have. A part of it would come back as the partner's.
    private static let coverField = "splitOverrideDayKeys"

    private static func parts(_ raw: String?) -> (days: String?, cover: String?) {
        guard let raw, let marker = raw.range(of: "#moments.cover=", options: .backwards) else { return (raw, nil) }
        let days = raw[..<marker.lowerBound]
        return (days.isEmpty ? nil : String(days.hasSuffix("\n") ? days.dropLast() : days), String(raw[marker.lowerBound...]))
    }

    private static func joined(_ days: String?, _ cover: String?) -> String? {
        let parts = [days, cover].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    // MARK: Changes from the zone

    public func apply(_ record: SyncRecord) {
        if !isKept(record.key) { library.apply(restored(record)) }
    }

    /// True for a record that is kept as it is here: the zone's copy stays
    /// known as the zone's (``record(for:)``).
    public func applyCheckingPresence(_ incoming: SyncRecord) -> Bool {
        isKept(incoming.key) || library.applyCheckingPresence(restored(incoming))
    }

    @discardableResult
    public func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        isKept(key, deleting: true) ? [] : library.applyDeletion(key)
    }

    /// What is hidden from the zone is not the zone's to change or delete.
    /// So a guest's copy of a file the partner has too stays the guest's, the
    /// person's words on it stay, and so does their own photo in another's
    /// chapter. Only what the partner made is theirs to change all the same,
    /// and the person's own words, edited on another device, are taken while
    /// they are here as the zone had them.
    private func isKept(_ key: SyncRecordKey, deleting: Bool = false) -> Bool {
        guard !hidesNothing, let mine = library.record(for: key),
              movedToOthers(mine, lookup: library.record(for:)) || isHidden(mine, lookup: library.record(for:), sending: false) else { return false }
        let maker = maker(of: mine)
        if let maker, maker == partnerAccountID { return false }
        guard !deleting, maker == SyncAccountMap.localAlias || maker == currentAccountID, let zone = zone(key) else { return true }
        return zone.fields != mine.fields
    }

    /// The library never loses what this view left out: a field that comes
    /// back as it was shown was not changed by anyone.
    private func restored(_ incoming: SyncRecord) -> SyncRecord {
        guard !hidesNothing, let raw = library.record(for: incoming.key) else { return incoming }
        var copy = incoming
        // A place the zone never had was held back, also when the library now
        // has another one (after a restore). It was not taken off the photo.
        if incoming.type == .mediaItem, incoming.string("placeID") == nil, let zone = zone(incoming.key), zone.string("placeID") == nil {
            copy.fields["placeID"] = raw.fields["placeID"]
        }
        let left = pointers(in: raw, lookup: library.record(for:))
        guard !left.isEmpty else { return copy }
        let shown = cleaned(raw, lookup: library.record(for:))
        for field in left.keys where incoming.fields[field] == shown.fields[field] { copy.fields[field] = raw.fields[field] }
        if left.keys.contains(Self.coverField) {
            copy.set(Self.coverField, Self.joined(Self.parts(incoming.string(Self.coverField)).days, Self.parts(raw.string(Self.coverField)).cover))
        }
        return copy
    }
}
