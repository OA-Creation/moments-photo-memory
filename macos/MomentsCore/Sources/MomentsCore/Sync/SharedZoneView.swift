// high-risk: sharing: what one shared zone sees of the library, whoever it is shared with
import Foundation

/// The library as the coordinator of one shared zone sees it, once this
/// person shares with more people than one. ``PartnerZoneView`` and
/// ``GuestZoneView`` say what may be seen; this is what both know.
///
/// The rule sits between the coordinator and the library, so no path in the
/// coordinator (scope, send, conflict, restore) can go around it.
public class SharedZoneView: SyncLocalStore {
    typealias Lookup = (SyncRecordKey) -> SyncRecord?

    let library: SyncLocalStore, currentAccountID: String
    /// The one other person in the zone. Nil while nobody joined.
    let otherAccountID: String?
    /// Chapters that came from the zone of someone whose guest this person is.
    let isOthersTrip: (String) -> Bool
    /// After a change, reconcile a whole snapshot (`memoryChanges: nil`):
    /// other records show, though none of them changed.
    public var guests: KnownGuests
    let brought: BroughtByOthers
    /// The whole library. Asked once in a fetch that takes another person's
    /// photo away: words nobody looked at yet are on that copy.
    let everything: () -> [SyncRecord]
    /// The zone's version of a record, as this device last saw it.
    public var zoneVersion: (SyncRecordKey) -> SyncRecord? = { _ in nil }
    private var changing: (key: SyncRecordKey, old: SyncRecord?)?
    /// While a whole snapshot is being shown.
    private var look: LibraryLook?
    /// This person's words that left the zone since the last whole snapshot.
    private var leaving = Set<SyncRecordKey>()
    /// Photos whose copy in the zone went since then.
    private var withdrawn = Set<String>()
    /// From the last whole snapshot. A place note carries its place's name as text.
    var placeNames: GuestZoneView.PlaceNames?

    init(library: SyncLocalStore, currentAccountID: String, otherAccountID: String?, isOthersTrip: @escaping (String) -> Bool, guests: KnownGuests, brought: BroughtByOthers, everything: @escaping () -> [SyncRecord]) {
        (self.library, self.currentAccountID, self.otherAccountID) = (library, currentAccountID, otherAccountID)
        (self.isOthersTrip, self.guests, self.brought, self.everything) = (isOthersTrip, guests, brought, everything)
    }

    public func zoneWillChange(_ key: SyncRecordKey, from old: SyncRecord?) { changing = (key, old) }
    public func zoneDidChange() { changing = nil }

    func zone(_ key: SyncRecordKey) -> SyncRecord? {
        if let changing, changing.key == key { return changing.old }
        return zoneVersion(key)
    }

    func isMe(_ account: String?) -> Bool { account == nil || account == SyncAccountMap.localAlias || account == currentAccountID }
    /// Neither of the two, and to be kept from this zone.
    func isThird(_ account: String?) -> Bool { !isMe(account) && !isOther(account) }
    func isOther(_ account: String?) -> Bool { account != nil && account == otherAccountID }

    /// The library, or the moment of it that is being shown.
    func here(_ key: SyncRecordKey) -> SyncRecord? { look.map { $0.byKey[key] } ?? library.record(for: key) }

    func people(behind record: SyncRecord) -> Set<String> {
        if let look { return look.people[record.key] ?? [] }
        return brought.people(behind: record, me: currentAccountID, isOthersTrip: isOthersTrip, lookup: library.record(for:))
    }

    // MARK: Reading

    func shownHere(_ record: SyncRecord) -> SyncRecord? { record }

    func show(_ look: LibraryLook, isHidden: (SyncRecord) -> Bool) -> [SyncRecord] {
        let gone = leaving.filter { key in look.byKey[key].flatMap { photo(of: $0) { look.byKey[$0] } }.map { zone($0.key) != nil && !withdrawn.contains($0.id) } == true }
        for key in gone { library.applyDeletion(key) }
        (leaving, withdrawn) = ([], [])
        self.look = look
        defer { self.look = nil }
        placeNames = GuestZoneView.placeNames(in: look.records, isHidden: isHidden)
        return look.records.compactMap { gone.contains($0.key) ? nil : shownHere($0) }
    }

    public func record(for key: SyncRecordKey) -> SyncRecord? { library.record(for: key).flatMap(shownHere) }
    public func livePhotos(ids: [String]) -> [SyncRecord] { library.livePhotos(ids: ids).compactMap(shownHere) }
    public func shown(_ row: SyncRecord) -> SyncRecord? { shownHere(row) }

    // MARK: Changes from the zone

    public func apply(_ record: SyncRecord) { _ = applyCheckingPresence(record) }
    public func applyCheckingPresence(_ incoming: SyncRecord) -> Bool { library.applyCheckingPresence(incoming) }
    @discardableResult
    public func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> { library.applyDeletion(key) }
    public func isWithdrawn(_ key: SyncRecordKey) -> Bool { false }
    public func isHere(_ key: SyncRecordKey) -> Bool { record(for: key) != nil }

    public func settlesCopies(of key: SyncRecordKey) -> Bool {
        key.type == .mediaItem && !guests.accountIDs.isEmpty && library.record(for: key).map { !isMe($0.maker) } == true
    }

    /// The photo a record is on, or nil.
    func photo(of record: SyncRecord, _ lookup: Lookup) -> SyncRecord? {
        var current = record, seen = Set<SyncRecordKey>()
        while seen.insert(current.key).inserted {
            if current.type == .mediaItem { return current }
            guard let next = current.anchorKeys(includingTrip: false).lazy.compactMap(lookup).first else { return nil }
            current = next
        }
        return nil
    }

    /// The other person's copy of a file that is here as a third person's:
    /// the row stays, and becomes this one when that person's goes.
    func isSecondCopy(_ incoming: SyncRecord) -> Bool {
        guard incoming.type == .mediaItem, isOther(incoming.maker), let row = library.record(for: incoming.key),
              isThird(row.maker) else { return false }
        brought.keep(incoming, of: incoming.id, from: otherAccountID)
        return true
    }

    /// Whether something that leaves the zone stays here, because the photo
    /// is here as another person's copy too. This person's words on the copy
    /// that goes stay with the photo, bound to who had it.
    func staysWithAnotherCopy(_ row: SyncRecord) -> Bool {
        if row.type == .mediaItem {
            brought.keep(nil, of: row.id, from: otherAccountID)
            if withdrawn.isEmpty { _ = brought.look(everything(), me: currentAccountID, isOthersTrip: isOthersTrip) }
            withdrawn.insert(row.id)
            // This person's own copy does not go with the other's.
            guard isOther(row.maker) else { return isThird(row.maker) || isOther(zone(row.key)?.maker) }
            guard let next = brought.nextCopy(of: row.id) else { return false }
            library.apply(next)
            return true
        }
        guard isMe(row.maker), let photo = photo(of: row, library.record(for:)), otherAccountID.map(people(behind: row).contains) == true,
              !isOther(photo.maker) || brought.nextCopy(of: photo.id) != nil else { return false }
        // Deleted by this person, if the copy is still there when all is read.
        leaving.insert(row.key)
        return true
    }
}
