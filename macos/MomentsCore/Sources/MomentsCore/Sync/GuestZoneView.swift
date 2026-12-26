// high-risk: sharing: what one guest zone sees of the library, and what it may change in it
import Foundation

/// The library as one guest zone's coordinator sees it.
///
/// A guest zone holds what its owner and its one guest wrote, and nothing of
/// anyone else the owner shares with: no words, no photos, no account ID.
public final class GuestZoneView: SharedZoneView {
    public enum Side: Sendable { case owner, guest }

    private let side: Side

    /// `otherAccountID`: the guest on the owner's side, the owner on the guest's.
    public init(
        library: SyncLocalStore,
        side: Side,
        currentAccountID: String,
        otherAccountID: String?,
        guests: KnownGuests,
        isOthersTrip: @escaping (String) -> Bool = { _ in false },
        brought: BroughtByOthers,
        everything: @escaping () -> [SyncRecord]
    ) throws {
        self.side = side
        try super.init(library: library, currentAccountID: currentAccountID, otherAccountID: otherAccountID, isOthersTrip: isOthersTrip, guests: guests, brought: brought, everything: everything)
        brought.guestsBegan()
    }

    // MARK: What goes to no guest

    /// Descriptions of places and chapters, and their earlier versions, go
    /// into no guest's zone, by their type and whatever they say: such a text
    /// grows from notes on several people's photos. Letting them in takes
    /// more than this line: ``WordMark`` keeps for them only what today's
    /// partner's zone needs.
    static func isForNoGuest(_ record: SyncRecord, _ lookup: Lookup) -> Bool {
        WordMark.grows(record.type) || record.type == .memoryRevision && restsOn(record).contains { WordMark.grows($0.type) && lookup($0) != nil }
    }

    // MARK: Reading

    /// A whole snapshot as this zone sees it, for the scope and reconcile.
    /// `sharedTrips`: on the owner's side the chapters this guest was given,
    /// as the scope has them. Without them a chapter counts until it is out
    /// of the zone, so words written before that could still follow it.
    public func visible(_ look: LibraryLook, sharedTrips: Set<String>? = nil) -> [SyncRecord] {
        show(look, sharedTrips: sharedTrips)
    }

    /// What the coordinator may compare with the zone and send. Each side
    /// sends only what its person made, and the places their photos are at,
    /// whoever named them. For everything else, and where the
    /// zone holds the other's record under the same ID (the same file in two
    /// libraries, a place both named), it shows what the zone holds, so there
    /// is no difference to send and the two sides never overwrite each other
    /// in turns.
    override func shownHere(_ record: SyncRecord) -> SyncRecord? {
        // Of an earlier version whose words are gone nobody knows what it is one of.
        if Self.isForNoGuest(record, here) || record.type == .memoryRevision && !Self.restsOn(record).contains(where: { here($0) != nil }) { return nil }
        let zone = zone(record.key)
        // What the zone lacks after a restore, the other person took back: the
        // coordinator lets go of it, if it sees it.
        if zone == nil, maker(of: record) == .other, isCatchingUp(), mayLieHere(record) { return record }
        if maker(of: record) != .me || zone.map({ maker(of: $0) != .me }) == true {
            // A place goes with a photo whoever named it, but only once: else
            // two apps that each took over the other's name would swap forever.
            guard record.type == .place, zone == nil else { return zone }
        }
        if !mayLieHere(record) || isOnPrivateCopy(record) { return nil }
        guard isOnlyOurs(record), !isOnAbsentOwnCopy(record) else { return zone }
        // An answer to words nobody knows any more goes nowhere new.
        if zone == nil, Self.restsOn(record).contains(where: { $0.type == record.type && here($0) == nil }) { return nil }
        // A place only the other's photos are at is in no own zone, so this
        // person's devices may each have named it: the last name stays.
        if record.type == .place, let zone, let held = zone.stamp, let mine = record.stamp, held > mine { return zone }
        return cleaned(record)
    }

    /// The edit is seen, so that one from another device meets it. It waits.
    public override func holdsSaves() -> Bool { guests.holdsBack(from: otherAccountID) }

    private func belongs(_ account: String?) -> Bool { isMe(account) || isOther(account) }

    /// Nobody else is behind it.
    private func isOnlyOurs(_ record: SyncRecord) -> Bool { people(behind: record).isSubset(of: [otherAccountID].compactMap { $0 }) }

    private enum Maker { case me, other, stranger, unknown }

    /// Whose record it is. The app did not always note who made a tag or a
    /// place, and a partner's arrives without a name too: that one is unknown.
    private func maker(of record: SyncRecord) -> Maker {
        func who(_ account: String?) -> Maker { isMe(account) ? .me : isOther(account) ? .other : .stranger }
        switch record.type {
        case .trip: return side == .owner ? .me : .other
        case .previewAsset:
            // The same file in two libraries: each has a preview of its own.
            let photo = record.string("mediaID").map { SyncRecordKey(.mediaItem, $0) }
            guard let photo = photo.flatMap({ zone($0) ?? here($0) }) else { return .unknown }
            return who(photo.maker)
        case .place, .tag, .mediaTag, .userGroupItem: return record.maker == nil ? .unknown : who(record.maker)
        default: return who(record.maker)
        }
    }

    /// Daily moments and the couple's rituals stay in `moments-shared`.
    private func mayLieHere(_ record: SyncRecord) -> Bool {
        switch record.type {
        case .dailyMoment, .dailyReply, .dailyReaction, .circleMeta: return false
        case .trip: return side == .guest || !isOthersTrip(record.id)
        default: return record.type.spaces.contains(.shared) && !record.type.isCoupleRitualType
        }
    }

    private func cleaned(_ record: SyncRecord) -> SyncRecord {
        var copy = record
        // Friends' names and replies kept with a photo that came from a small group.
        if record.type == .mediaItem { copy.fields["dailySourceJSON"] = nil }
        // A choice the zone has already stays. This person's devices may not
        // agree whose copy of a file it names, and would take turns.
        if record.type == .trip, zone(record.key)?.fields["splitOverrideDayKeys"] != record.fields["splitOverrideDayKeys"] {
            copy.set("splitOverrideDayKeys", Self.cover(record.string("splitOverrideDayKeys")) { photo in
                let key = SyncRecordKey(.mediaItem, photo)
                return zone(key) != nil || here(key).map(isOnlyOurs) == true
            })
        }
        if record.type == .trip, let other = record.string("mergeOverrideID"), isOthersTrip(other) { copy.fields["mergeOverrideID"] = nil }
        // The owner's own chapter or photo that somebody else edited, and a
        // place somebody else named, go out as the owner's.
        for field in record.type.spec.accountFields {
            if let account = copy.string(field.name), !belongs(account) {
                copy.fields[field.name] = .string(SyncAccountMap.localAlias)
            }
        }
        // Everything in a guest zone says who made it. Without a name, the
        // other side would take it for its own person's.
        return naming(SyncAccountMap.localAlias, in: copy)
    }

    /// On this person's own copy of a photo, where the zone has the other's
    /// copy of the same file and not the chapter this one is in. That the
    /// other has the file does not show them what this person added to theirs.
    private func isOnPrivateCopy(_ record: SyncRecord) -> Bool {
        guard record.type != .mediaItem, let photo = photo(of: record, here), isMe(photo.maker),
              let zones = zone(photo.key), !isMe(zones.maker),
              // Their tag on it says nothing about whose copy it was put on.
              [.mediaTag, .userGroupItem].contains(record.type) || everybody(behind: record).isEmpty else { return false }
        guard let trip = photo.string("tripID") else { return true }
        return sharedTrips.map { !$0.contains(trip) } ?? (zone(SyncRecordKey(.trip, trip)) == nil)
    }

    /// What this person added to their own copy while its chapter was shared
    /// leaves the zone with the chapter, though the other's copy stays.
    public override func isWithdrawn(_ key: SyncRecordKey) -> Bool {
        guard zone(key) != nil, let mine = library.record(for: key), maker(of: mine) == .me else { return false }
        return isOnPrivateCopy(mine)
    }

    /// A host's zone holds what this person wrote on their own photo there.
    /// The photo may be on its way here, or deleted on this device alone.
    public override func isOnMissingPhoto(_ held: SyncRecord) -> Bool {
        guard side == .guest, held.type != .mediaItem, held.anchorKeys(includingTrip: false).contains(where: { [.mediaItem, .memory, .comment, .photoNote].contains($0.type) }) else { return false }
        return photo(of: held) { self.library.record(for: $0) ?? ($0.type == .mediaItem ? nil : self.zone($0)) } == nil
    }

    /// What a record is about. The chapter it is in or points at is not that.
    static func restsOn(_ record: SyncRecord) -> [SyncRecordKey] {
        var rests = record.anchorKeys(includingTrip: false)
        for (field, type) in [("parentCommentID", SyncRecordType.comment), ("tagID", .tag), ("groupID", .userGroup), ("sourceNoteID", .photoNote)] {
            if let id = record.string(field) { rests.append(SyncRecordKey(type, id)) }
        }
        if record.type == .collectionMemory { rests += record.tripIDs.map { SyncRecordKey(.trip, $0) } }
        return rests
    }

    /// A chapter's cover choice names photos (`CrossDeviceCoverSync` in the
    /// app): only those this zone may see stay in it.
    static func cover(_ raw: String?, mayName: (String) -> Bool) -> String? {
        guard let raw, let marker = raw.range(of: "#moments.cover=", options: .backwards) else { return raw }
        let days = raw[..<marker.lowerBound].trimmingCharacters(in: .newlines)
        let plain = days.isEmpty ? nil : days
        guard var choice = (try? JSONSerialization.jsonObject(with: Data(raw[marker.upperBound...].utf8))) as? [String: Any] else { return plain }
        let focus = choice["focus"] as? [String: Any] ?? [:]
        if (choice["coverID"] as? String).map(mayName) != false, focus.keys.allSatisfy(mayName) { return raw }
        if let id = choice["coverID"] as? String, !mayName(id) { choice["coverID"] = nil }
        choice["focus"] = focus.filter { mayName($0.key) }
        guard let data = try? JSONSerialization.data(withJSONObject: choice, options: .sortedKeys) else { return plain }
        return (plain.map { $0 + "\n" } ?? "") + "#moments.cover=" + String(decoding: data, as: UTF8.self)
    }

    private func naming(_ account: String?, in record: SyncRecord) -> SyncRecord {
        var copy = record
        for field in [SyncRecord.makerField(of: record.type), record.type.spec.editorField].compactMap({ $0 }) where copy.string(field) == nil {
            copy.set(field, account)
        }
        return copy
    }

    // MARK: Changes from the zone

    public override func applyCheckingPresence(_ incoming: SyncRecord) -> Bool {
        // This app names the maker of all it sends, so what has no name is
        // not this person's.
        let incoming = naming(otherAccountID, in: incoming)
        if isSecondCopy(incoming) { return true }
        // Not taken, the zone's version is known all the same: what is deleted
        // or withdrawn here has to leave the zone, also while it is held back.
        guard isTaken(incoming) else { return library.record(for: incoming.key) != nil }
        // Before the library has it. Whatever else has the photo here, in this
        // zone the words are on this person's or the other's.
        noteArrival(incoming, from: .guest)
        if comesThroughHere(incoming) { brought.note([incoming.key], by: otherAccountID) }
        return library.applyCheckingPresence(incoming)
    }

    /// The zone takes out only what comes through it. A photo's preview may
    /// outlive the photo by a moment and still goes.
    @discardableResult
    public override func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        guard let mine = library.record(for: key) else {
            // The preview's file stays when its row is gone; the app removes it.
            return key.type == .previewAsset ? library.applyDeletion(key) : []
        }
        // This person's words on nothing but their own come and go with the own zone.
        if WordMark.isMarked(key.type), maker(of: mine) == .me, everybody(behind: mine).isEmpty { return [] }
        guard !staysWithAnotherCopy(mine), comesThroughHere(mine) else { return [] }
        // One person can be this one's host and guest: it stays while their other zone has it.
        if mine.type != .mediaItem, brought.isInOtherZone(of: otherAccountID, key, than: self) { return [] }
        let gone = library.applyDeletion(key)
        // Also this person's words that went along: others may rest on them.
        brought.note(gone, by: otherAccountID)
        return gone
    }

    /// Whether the library takes a record. If not, it stays as it is.
    private func isTaken(_ incoming: SyncRecord) -> Bool {
        if incoming.type == .previewAsset { return comesThroughHere(incoming) }
        if Self.isForNoGuest(incoming, library.record(for:)) { return false }
        let maker = maker(of: incoming)
        guard maker == .me || maker == .other, mayLieHere(incoming) else { return false }
        // An edit of this person's words by the other is not theirs to make.
        if maker == .me, !isMe(incoming.editor) { return false }
        if let existing = library.record(for: incoming.key) {
            return self.maker(of: existing) == maker && comesThroughHere(existing) && (maker == .other || isOnlyOurs(existing) && !isOnPrivateCopy(existing) && !isOnAbsentOwnCopy(existing))
        }
        // A version kept from a conflict is new and replaces nothing. A tag of
        // one's own may be used only on the other person's photo.
        return comesThroughHere(incoming) || Self.restsOn(incoming).contains(where: isOnlyHereMine) || incoming.type == .memoryRevision || incoming.type == .tag
    }

    /// Whether this zone is the way the record reaches this person's devices:
    /// what the other made, and one's own words resting on it. Everything
    /// else of one's own comes through the own zone alone, so nothing the
    /// other person does to it in this zone, not even merged into a later
    /// edit of one's own, reaches the library.
    private func comesThroughHere(_ record: SyncRecord) -> Bool {
        // A preview is the copy's that is here.
        if record.type == .previewAsset { return photo(of: record, library.record(for:)).map { isOther($0.maker) } ?? true }
        var next = [record], seen = Set<SyncRecordKey>()
        while let record = next.popLast() {
            switch maker(of: record) {
            case .other: return true
            case .me: break
            // The other has the file too, and their copy did not arrive yet.
            case .stranger: if record.type == .mediaItem { return true } else { continue }
            case .unknown: continue
            }
            var rests = record.anchorKeys(includingTrip: false)
            if let parent = record.string("parentCommentID") { rests.append(SyncRecordKey(.comment, parent)) }
            if record.type == .collectionMemory { rests += record.tripIDs.map { SyncRecordKey(.trip, $0) } }
            let there = rests.compactMap(library.record(for:))
            // Not here yet: the own zone would have brought it, or it is the other's.
            if there.isEmpty && !rests.isEmpty || record.type == .comment && there.count < rests.count { return true }
            if rests.contains(where: { $0.type == .mediaItem && isOther(zone($0)?.maker) }) { return true }
            next += there.filter { seen.insert($0.key).inserted }
        }
        return false
    }
}
