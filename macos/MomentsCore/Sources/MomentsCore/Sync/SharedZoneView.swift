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
    /// The chapters the other person was given, on the owner's side.
    private(set) var sharedTrips: Set<String>?
    /// The restored library is being compared with the zone.
    private(set) var isCatchingUp: () -> Bool = { false }
    /// Since the app started.
    private(set) var wasRead = false
    /// Photos the zone took out in this read. One may be in it again.
    private var wentInThisRead = Set<String>()

    init(library: SyncLocalStore, currentAccountID: String, otherAccountID: String?, isOthersTrip: @escaping (String) -> Bool, guests: KnownGuests, brought: BroughtByOthers, everything: @escaping () -> [SyncRecord], isAlone: Bool = false) throws {
        (self.library, self.currentAccountID, self.otherAccountID) = (library, currentAccountID, otherAccountID)
        (self.isOthersTrip, self.guests, self.brought, self.everything) = (isOthersTrip, guests, brought, everything)
        do { try brought.add(self) } catch { if !isAlone { throw error } }
    }

    public func zoneWillChange(_ key: SyncRecordKey, from old: SyncRecord?) { changing = (key, old) }
    public func zoneDidChange() { changing = nil }
    public func runs(on state: SyncStateStore) {
        zoneVersion = { state.base(for: $0) }
        isCatchingUp = { state.isCatchingUpAfterRestore }
    }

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
        let people = everybody(behind: record)
        guard people.contains(BroughtByOthers.doubt), let otherAccountID else { return people }
        return brought.people(behind: record, me: currentAccountID, isOthersTrip: isOthersTrip, for: (otherAccountID, zone), lookup: here)
    }

    /// The same without asking what this zone has already.
    func everybody(behind record: SyncRecord) -> Set<String> {
        if let look { return look.people[record.key] ?? [] }
        return brought.people(behind: record, me: currentAccountID, isOthersTrip: isOthersTrip, lookup: library.record(for:))
    }

    // MARK: Reading

    func shownHere(_ record: SyncRecord) -> SyncRecord? { record }

    func show(_ look: LibraryLook, sharedTrips: Set<String>?) -> [SyncRecord] {
        self.sharedTrips = sharedTrips
        self.look = look
        defer { self.look = nil }
        return look.records.compactMap(shownHere)
    }

    public func record(for key: SyncRecordKey) -> SyncRecord? { library.record(for: key).flatMap(shownHere) }
    public func livePhotos(ids: [String]) -> [SyncRecord] { library.livePhotos(ids: ids).compactMap(shownHere) }
    public func shown(_ row: SyncRecord) -> SyncRecord? { shownHere(row) }

    // MARK: Changes from the zone

    public func apply(_ record: SyncRecord) { _ = applyCheckingPresence(record) }
    public func applyCheckingPresence(_ incoming: SyncRecord) -> Bool { library.applyCheckingPresence(incoming) }
    @discardableResult
    public func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> { library.applyDeletion(key) }
    public func holdsSaves() -> Bool { false }
    public func isWithdrawn(_ key: SyncRecordKey) -> Bool { false }
    public func stored(_ key: SyncRecordKey) -> SyncRecord? { library.record(for: key) }
    public var keepsLaterWords: Bool { true }
    public func isOnMissingPhoto(_ held: SyncRecord) -> Bool { false }
    public func isHere(_ key: SyncRecordKey) -> Bool { record(for: key) != nil }

    public func settlesCopies(of key: SyncRecordKey) -> Bool {
        guard key.type == .mediaItem, let row = library.record(for: key), !isMe(row.maker) else { return false }
        return brought.isElsewhere(key, than: self)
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

    // MARK: Two people's copies of one file

    /// The zone's version of a photo, if it is the other person's and in a
    /// chapter they still have.
    func theirCopy(of photo: String) -> SyncRecord? {
        guard let copy = zone(SyncRecordKey(.mediaItem, photo)), isOther(copy.maker) else { return nil }
        guard let sharedTrips else { return copy }
        return copy.string("tripID").map(sharedTrips.contains) == true ? copy : nil
    }

    /// Whether this is the other person's copy of a file that is here as a
    /// third person's. The row stays; the zone's version is on disk.
    func isSecondCopy(_ incoming: SyncRecord) -> Bool {
        incoming.type == .mediaItem && isOther(incoming.maker) && library.record(for: incoming.key).map { isThird($0.maker) } == true
    }

    /// Words of this person from this zone say nothing of whom they rest on:
    /// their own zone does.
    func noteArrival(_ incoming: SyncRecord, from origin: WordMark.Origin) {
        if isMe(incoming.maker) { brought.arrived(incoming, mark: nil, from: origin, here: library.record(for: incoming.key)) }
    }

    /// Whether the other person is behind a record. While that is in doubt,
    /// what this zone brought counts as resting on something of theirs.
    func isBehind(_ row: SyncRecord) -> Bool {
        guard let otherAccountID else { return false }
        let people = everybody(behind: row)
        return people.contains(otherAccountID) || !people.isDisjoint(with: [BroughtByOthers.doubt, BroughtByOthers.old]) && brought.has(row.key) { $0 == otherAccountID }
    }

    func isOnlyHereMine(_ photo: SyncRecordKey) -> Bool {
        photo.type == .mediaItem && library.record(for: photo).map { isMe($0.maker) } == true && zone(photo).map { !isMe($0.maker) } ?? true
    }

    /// Whether something that leaves the zone stays here, because the photo
    /// is here as another person's copy too. This person's words on the copy
    /// that goes stay with the photo, bound to who had it.
    func staysWithAnotherCopy(_ row: SyncRecord) -> Bool {
        if row.type != .mediaItem { return isOnOneOfTwoCopies(row) }
        wentInThisRead.insert(row.id)
        // This person's own copy does not go with the other's.
        guard isOther(row.maker) else { return isThird(row.maker) || isOther(zone(row.key)?.maker) }
        guard let next = brought.otherCopies(of: row.id, than: self).first else { return false }
        library.apply(next)
        return true
    }

    /// This person's words on their own copy of a file that is here as another
    /// person's. Whom that copy is shared with, only a device that has it knows.
    func isOnAbsentOwnCopy(_ row: SyncRecord) -> Bool {
        guard WordMark.isMarked(row.type), !WordMark.grows(row.type), !WordMark.isPutOn(row.type), isMe(row.maker), everybody(behind: row).isEmpty, let photo = photo(of: row, here) else { return false }
        return !isMe(photo.maker)
    }

    /// This person's words on the other's copy.
    private func isOnTheirCopy(_ row: SyncRecord) -> Bool {
        guard row.type != .mediaItem, isMe(row.maker), isBehind(row), let photo = photo(of: row, library.record(for:)) else { return false }
        // Or it only answers the other's words on this person's own photo.
        return !isMe(photo.maker) || isOther(zone(photo.key)?.maker) || wentInThisRead.contains(photo.id)
    }

    private func isOnOneOfTwoCopies(_ row: SyncRecord) -> Bool {
        guard isOnTheirCopy(row), let photo = photo(of: row, library.record(for:)) else { return false }
        return !isOther(photo.maker) || !brought.otherCopies(of: photo.id, than: self).isEmpty
    }

    public func awaitsOthers() -> Bool { brought.isAnyUnread(but: self) }
    public func readToItsEnd() { (wasRead, wentInThisRead) = (true, []) }

    public func isSettledLater(_ key: SyncRecordKey) -> Bool {
        guard let row = library.record(for: key) else { return false }
        if key.type == .mediaItem {
            guard isOther(row.maker), awaitsOthers(), brought.otherCopies(of: key.id, than: self).isEmpty else { return false }
            wentInThisRead.insert(key.id)
            return true
        }
        guard isOnOneOfTwoCopies(row) || isOnTheirCopy(row) && awaitsOthers() else { return false }
        // What is noted now holds when that copy is gone.
        brought.note([key], by: otherAccountID)
        return true
    }

    public func settle(_ key: SyncRecordKey) -> Set<SyncRecordKey>? {
        guard let row = library.record(for: key) else { return nil }
        if key.type == .mediaItem {
            guard isOther(row.maker), zone(key) == nil, !awaitsOthers() || settlesCopies(of: key) else { return nil }
            return applyDeletion(key)
        }
        guard isOnTheirCopy(row), let photo = photo(of: row, library.record(for:)) else { return nil }
        // The photo is there and the words are not: this person deleted them.
        if isOther(zone(photo.key)?.maker), !wentInThisRead.contains(photo.id) { return library.applyDeletion(key) }
        if awaitsOthers() { return nil }
        return isOnOneOfTwoCopies(row) ? [] : library.applyDeletion(key)
    }
}
