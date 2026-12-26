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
        /// device's copy), or the list of what others brought. This may last,
        /// so the app has to say it.
        case unreadableLedger
        /// Ends when each of these people's zones was read to its end once on
        /// this device (``SyncStateStore/wasReadToItsEnd``): what they made is
        /// not known before. This may last too, so the app has to say whom it
        /// waits for. A closed zone, one that is gone from iCloud and one
        /// this person was taken out of are not waited for.
        case zones(of: Set<String>)
    }

    /// Whether `moments-shared` exists and was not read once here either. It
    /// and the guests' zones are all read at once, whatever any of them waits
    /// for, so no two can wait for each other.
    private var isPartnersZoneUnread = false
    private var unread = Set<String>()

    /// Whether the zone shared with this person gets nothing new yet: what
    /// somebody else made may not be known here. It is read, and what leaves
    /// it leaves at once.
    func holdsBack(from account: String?) -> Bool {
        isPartnersZoneUnread || unread.contains { $0 != account }
    }

    /// A person who shares with today's partner alone.
    public static let none = KnownGuests(ledgers: [], hosts: [], ownZone: .notRead, isFlagOn: false, isListRead: true, unread: [], isPartnersZoneUnread: false)

    /// How the own zone answered since the app started.
    public enum OwnZone: Sendable { case notRead, readToItsEnd, doesNotExist }

    /// `ledgers` are the rows of all guest zones, the closed ones too, nil for
    /// one that cannot be read; `hosts` the owners of the zones this person
    /// is, or was, a guest in. With none of either and `isFlagOn` false, this
    /// person shares with nobody else: nothing waits and nothing is hidden.
    /// `isListRead`: ``BroughtByOthers/isReadable``. `unread`: the people,
    /// guests and hosts, whose open zone was not read to its end once here.
    public init(ledgers: [GuestLedger?], hosts: Set<String>, ownZone: OwnZone, isFlagOn: Bool, isListRead: Bool, unread: Set<String>, isPartnersZoneUnread: Bool) {
        (self.unread, self.isPartnersZoneUnread) = (unread, isPartnersZoneUnread)
        accountIDs = ledgers.reduce(into: hosts) { $0.formUnion($1?.everyoneEverIn ?? []) }
        guard isFlagOn || !ledgers.isEmpty || !hosts.isEmpty else { return }
        if !isListRead || ledgers.contains(where: { $0 == nil }) {
            waitsFor = .unreadableLedger
        } else if ownZone == .notRead {
            waitsFor = .ownZone
        } else if !unread.isEmpty {
            waitsFor = .zones(of: unread)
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
public final class PartnerZoneView: SharedZoneView {
    public init(
        library: SyncLocalStore,
        currentAccountID: String,
        partnerAccountID: String?,
        guests: KnownGuests,
        isOthersTrip: @escaping (String) -> Bool = { _ in false },
        brought: BroughtByOthers,
        everything: @escaping () -> [SyncRecord]
    ) throws {
        // Today's partner alone never waits for the list.
        try super.init(library: library, currentAccountID: currentAccountID, otherAccountID: partnerAccountID, isOthersTrip: isOthersTrip, guests: guests, brought: brought, everything: everything, isAlone: guests.accountIDs.isEmpty)
        brought.isShared(withPartner: partnerAccountID)
        if !guests.accountIDs.isEmpty { brought.guestsBegan() }
    }

    /// Whether another device of this person deleted a record, by the own zone
    /// (``SyncCoordinator/hasDropped(_:)``). It then goes from their photo in
    /// another's chapter too.
    public var ownZoneDropped: (SyncRecordKey) -> Bool = { _ in false }
    private var othersPlaces = Set<String>()
    public override var guests: KnownGuests {
        didSet { if !guests.accountIDs.isEmpty { brought.guestsBegan() } }
    }
    private var hidesNothing: Bool { guests.accountIDs.isEmpty }

    public override var keepsLaterWords: Bool { !hidesNothing }

    // MARK: Reading

    /// A whole snapshot as this zone sees it, for the scope and reconcile.
    /// `sharedTrips`: on the owner's side the chapters the partner was given.
    public func visible(_ look: LibraryLook, sharedTrips: Set<String>? = nil) -> [SyncRecord] {
        if hidesNothing { return look.records }
        // Places, with those they lie in, where only guests' photos are.
        let photos = Dictionary(grouping: look.records.filter { $0.type == .mediaItem }) { look.people[$0.key]?.contains(where: isGuest) == true }
        func places(_ photos: [SyncRecord]?) -> Set<String> {
            var found = Set<String>(), next = photos?.compactMap { $0.string("placeID") } ?? []
            while let id = next.popLast() {
                if found.insert(id).inserted, let parent = look.byKey[SyncRecordKey(.place, id)]?.string("parentID") { next.append(parent) }
            }
            return found
        }
        othersPlaces = places(photos[true]).subtracting(places(photos[false]))
        return show(look, sharedTrips: sharedTrips)
    }

    override func shownHere(_ record: SyncRecord) -> SyncRecord? {
        if hidesNothing { return record }
        if movedToOthers(record) { return nil }
        return isHidden(record) ? zone(record.key) : cleaned(record)
    }

    override func isThird(_ account: String?) -> Bool { isGuest(account) }

    private func isGuest(_ account: String?) -> Bool {
        guard let account, !isMe(account), !isOther(account) else { return false }
        return account == BroughtByOthers.aHost || guests.accountIDs.contains(account)
    }

    /// This person's own photo, now in a chapter of someone whose guest they
    /// are, and what is on it: like one in a private chapter it leaves the zone.
    private func movedToOthers(_ record: SyncRecord) -> Bool {
        photo(of: record, here).map { isMe($0.maker) && $0.tripIDs.contains(where: isOthersTrip) } == true
    }

    /// Whether a guest is behind the record. An account that is no guest's (a
    /// former partner, a friend from a small group) goes on as before, and so
    /// does a tag nobody knows the maker of.
    private func isHidden(_ record: SyncRecord) -> Bool {
        let people = people(behind: record)
        if people.contains(where: isGuest) { return true }
        if people.contains(BroughtByOthers.doubt) { return true }
        return record.type == .place && othersPlaces.contains(record.id)
    }

    /// The record without what points at a guest. A pointer the zone has
    /// already stays: it was there before.
    private func cleaned(_ record: SyncRecord) -> SyncRecord {
        let left = pointers(in: record)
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
    private func pointers(in record: SyncRecord) -> [String: SyncValue?] {
        var left: [String: SyncValue?] = [:]
        func isHiddenHere(_ key: SyncRecordKey) -> Bool { here(key).map(isHidden) ?? brought.has(key, by: isGuest) }
        /// One that is gone may have been anybody's, unless it is noted as the partner's.
        func mayBeNamed(_ photo: SyncRecordKey) -> Bool {
            zone(photo) != nil || here(photo).map { !isHidden($0) } ?? brought.wasOnly(photo, of: otherAccountID)
        }
        // A date, a wish or a letter goes without the other person's chapter it names.
        if [.milestoneDate, .wishlistPlace, .timeCapsule].contains(record.type) {
            for field in record.type.spec.references where field.target == .trip {
                if let id = record.string(field.name), isHiddenHere(SyncRecordKey(.trip, id)) || isOthersTrip(id) { left.updateValue(nil, forKey: field.name) }
            }
        }
        // Names, words and replies of a small group, without an account: any
        // of them may be a guest's.
        if record.fields["dailySourceJSON"] != nil { left.updateValue(nil, forKey: "dailySourceJSON") }
        if record.type == .trip {
            if let other = record.string("mergeOverrideID"), isOthersTrip(other) { left.updateValue(nil, forKey: "mergeOverrideID") }
            let days = record.string(Self.coverField)
            if GuestZoneView.cover(days, mayName: { mayBeNamed(SyncRecordKey(.mediaItem, $0)) }) != days { left.updateValue(nil, forKey: Self.coverField) }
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

    /// With no guest there is no other copy.
    public override func isSettledLater(_ key: SyncRecordKey) -> Bool { !hidesNothing && super.isSettledLater(key) }
    public override func isHere(_ key: SyncRecordKey) -> Bool { library.record(for: key) != nil }

    /// True for a record that is kept as it is here: the zone's copy stays
    /// known as the zone's (``record(for:)``).
    public override func applyCheckingPresence(_ incoming: SyncRecord) -> Bool {
        noteArrival(incoming, from: .partner)
        if hidesNothing { return library.applyCheckingPresence(incoming) }
        if isSecondCopy(incoming) || isKept(incoming.key) { return true }
        if isMe(incoming.maker), GuestZoneView.restsOn(incoming).contains(where: { isOther(zone($0)?.maker) }) { brought.note([incoming.key], by: otherAccountID) }
        return library.applyCheckingPresence(restored(incoming))
    }

    @discardableResult
    public override func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        if !hidesNothing, let mine = library.record(for: key), staysWithAnotherCopy(mine) || isKept(key, deleting: true) { return [] }
        return library.applyDeletion(key)
    }

    /// What is hidden from the zone is not the zone's to change or delete.
    /// So a guest's copy of a file the partner has too stays the guest's, the
    /// person's words on it stay, and so does their own photo in another's
    /// chapter. Only what the partner made is theirs to change all the same,
    /// and the person's own words, edited on another device, are taken while
    /// they are here as the zone had them.
    private func isKept(_ key: SyncRecordKey, deleting: Bool = false) -> Bool {
        guard let mine = library.record(for: key), movedToOthers(mine) && !(deleting && ownZoneDropped(key)) || isHidden(mine), !isOther(mine.maker) else { return false }
        guard !deleting, isMe(mine.maker), let zone = zone(key) else { return true }
        return zone.fields != mine.fields
    }

    /// The library never loses what this view left out: a field that comes
    /// back as it was shown was not changed by anyone.
    private func restored(_ incoming: SyncRecord) -> SyncRecord {
        guard !hidesNothing, let raw = library.record(for: incoming.key) else { return incoming }
        var copy = incoming
        let left = pointers(in: raw)
        guard !left.isEmpty else { return copy }
        let shown = cleaned(raw)
        for field in left.keys where incoming.fields[field] == shown.fields[field] { copy.fields[field] = raw.fields[field] }
        if left.keys.contains(Self.coverField) {
            copy.set(Self.coverField, Self.joined(Self.parts(incoming.string(Self.coverField)).days, Self.parts(raw.string(Self.coverField)).cover))
        }
        return copy
    }
}
