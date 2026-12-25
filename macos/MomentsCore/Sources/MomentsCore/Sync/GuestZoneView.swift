// high-risk: sharing: what one guest zone sees of the library, and what it may change in it
import Foundation

/// The library as one guest zone's coordinator sees it.
///
/// A guest zone holds what its owner and its one guest wrote, and nothing of
/// anyone else the owner shares with: no words, no photos, no account ID.
/// The rule sits between the coordinator and the library, so no path in the
/// coordinator (scope, send, conflict, restore) can go around it.
public final class GuestZoneView: SyncLocalStore {
    public enum Side: Sendable { case owner, guest }

    private let library: SyncLocalStore
    private let side: Side
    private let currentAccountID: String
    /// The guest on the owner's side, the owner on the guest's. Nil while
    /// nobody joined.
    private let otherAccountID: String?
    /// Chapters that came from another person's zone: not this person's to share.
    private let isOthersTrip: (String) -> Bool
    /// A place or tag without a maker's name that is surely this person's,
    /// because it was never in a zone someone else writes to.
    private let isSurelyOwn: (SyncRecordKey) -> Bool
    /// The zone's version of a record, as this device last saw it.
    public var zoneVersion: (SyncRecordKey) -> SyncRecord? = { _ in nil }
    private var changing: (key: SyncRecordKey, old: SyncRecord?)?
    /// From the last whole snapshot. A place note carries its place's name as text.
    private var placeNames: PlaceNames?
    private var sharedTrips: Set<String>?
    private let brought: BroughtByOthers

    public init(
        library: SyncLocalStore,
        side: Side,
        currentAccountID: String,
        otherAccountID: String?,
        isOthersTrip: @escaping (String) -> Bool = { _ in false },
        isSurelyOwn: @escaping (SyncRecordKey) -> Bool = { _ in false },
        brought: BroughtByOthers = BroughtByOthers()
    ) {
        self.library = library
        self.side = side
        self.currentAccountID = currentAccountID
        self.otherAccountID = otherAccountID
        self.isOthersTrip = isOthersTrip
        self.isSurelyOwn = isSurelyOwn
        self.brought = brought
    }

    // MARK: Reading

    /// A whole snapshot as this zone sees it, for the scope and reconcile.
    /// `sharedTrips`: on the owner's side the chapters this guest was given,
    /// as the scope has them. Without them a chapter counts until it is out
    /// of the zone, so words written before that could still follow it.
    public func visible(_ records: [SyncRecord], sharedTrips: Set<String>? = nil) -> [SyncRecord] {
        self.sharedTrips = sharedTrips
        let byKey = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        brought.note(records, me: currentAccountID) { byKey[$0] }
        placeNames = Self.placeNames(in: records) { allowed($0, lookup: { byKey[$0] }, depth: 0) == nil }
        return records.compactMap { shown($0) { byKey[$0] } }
    }

    public func record(for key: SyncRecordKey) -> SyncRecord? {
        library.record(for: key).flatMap { shown($0, lookup: library.record(for:)) }
    }

    public func zoneWillChange(_ key: SyncRecordKey, from old: SyncRecord?) { changing = (key, old) }
    public func zoneDidChange() { changing = nil }

    private func zone(_ key: SyncRecordKey) -> SyncRecord? {
        if let changing, changing.key == key { return changing.old }
        return zoneVersion(key)
    }

    public func livePhotos(ids: [String]) -> [SyncRecord] {
        library.livePhotos(ids: ids).compactMap { shown($0, lookup: library.record(for:)) }
    }

    /// What the coordinator may compare with the zone and send. Each side
    /// sends only what its person made. For everything else, and where the
    /// zone holds the other's record under the same ID (the same file in two
    /// libraries, a place both named), it shows what the zone holds, so there
    /// is no difference to send and the two sides never overwrite each other
    /// in turns.
    private func shown(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?) -> SyncRecord? {
        let zone = zone(record.key)
        if maker(of: record, inZone: true, lookup: lookup) != .me || zone.map({ maker(of: $0, inZone: true, lookup: lookup) != .me }) == true { return zone }
        return allowed(record, lookup: lookup, depth: 0)
    }

    private func isMe(_ account: String?) -> Bool {
        account == nil || account == SyncAccountMap.localAlias || account == currentAccountID
    }

    private func isOther(_ account: String?) -> Bool { account != nil && account == otherAccountID }

    private func belongs(_ account: String?) -> Bool { isMe(account) || isOther(account) }

    private enum Maker { case me, other, stranger, unknown }

    /// Whose record it is. The app did not always note who made a tag or a
    /// place, and a partner's arrives without a name too: that one is unknown.
    private func maker(of record: SyncRecord, inZone: Bool = false, lookup: (SyncRecordKey) -> SyncRecord?) -> Maker {
        func who(_ account: String?) -> Maker { isMe(account) ? .me : isOther(account) ? .other : .stranger }
        switch record.type {
        case .trip: return side == .owner ? .me : .other
        case .previewAsset:
            // The same file in two libraries: each has a preview of its own.
            let photo = record.string("mediaID").map { SyncRecordKey(.mediaItem, $0) }
            guard let photo = photo.flatMap({ inZone ? zone($0) ?? lookup($0) : lookup($0) }) else { return .unknown }
            return who(photo.string("ownerAccountID"))
        case .place, .tag, .mediaTag, .userGroupItem:
            if record.editor == nil { return isSurelyOwn(record.key) ? .me : .unknown }
            return who(record.editor)
        default:
            return who(record.maker)
        }
    }

    /// The record as it may stand in this zone, or nil when it has to stay out.
    private func allowed(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?, depth: Int) -> SyncRecord? {
        // Daily moments and the couple's rituals stay in `moments-shared`.
        switch record.type {
        case .dailyMoment, .dailyReply, .dailyReaction, .circleMeta: return nil
        default: break
        }
        guard record.type.spaces.contains(.shared), !record.type.isCoupleRitualType,
              depth < 64 else { return nil }
        switch maker(of: record, lookup: lookup) {
        case .stranger: return nil
        case .unknown: if record.type != .previewAsset { return nil }
        case .me, .other: break
        }
        if record.type == .trip, side == .owner, isOthersTrip(record.id) { return nil }

        // What hangs off something hidden is hidden: a reply to words the
        // guest can't see would tell that someone else wrote them.
        let rests = Self.restsOn(record)
        let isMine = maker(of: record, lookup: lookup) == .me
        if isMine, zone(record.key) == nil {
            // About something of a third person's that is gone. An answer to
            // words nobody knows any more goes nowhere new either.
            if rests.contains(where: { lookup($0) == nil && (brought.has($0) { !belongs($0) } || $0.type == record.type) }) { return nil }
            if record.type == .placeNote, Self.namesHiddenPlace(record, placeNames, { brought.has(placeNamed: $0) { !belongs($0) } }) { return nil }
        }
        for key in rests {
            guard let anchor = lookup(key) else { continue }
            if isMine, isPrivateCopy(anchor, lookup: lookup) { return nil }
            if allowed(anchor, lookup: lookup, depth: depth + 1) == nil { return nil }
        }

        var copy = record
        // Friends' names and replies kept with a photo that came from a small group.
        if record.type == .mediaItem { copy.fields["dailySourceJSON"] = nil }
        // A place somebody else named stays out; the photo keeps its position.
        for field in ["placeID", "parentID"] {
            if record.type == .mediaItem || record.type == .place, let id = record.string(field),
               let place = lookup(SyncRecordKey(.place, id)), allowed(place, lookup: lookup, depth: depth + 1) == nil {
                copy.fields[field] = nil
            }
        }
        if record.type == .trip {
            copy.set("splitOverrideDayKeys", Self.cover(record.string("splitOverrideDayKeys")) { id in
                lookup(SyncRecordKey(.mediaItem, id)).map { allowed($0, lookup: lookup, depth: depth + 1) != nil } ?? false
            })
        }
        // The owner's own chapter or photo that somebody else edited
        // goes out as the owner's.
        for field in record.type.spec.accountFields {
            if let account = copy.string(field.name), !belongs(account) {
                copy.fields[field.name] = .string(SyncAccountMap.localAlias)
            }
        }
        // Everything in a guest zone says who made it. Without a name, the
        // other side would take it for its own person's.
        return naming(SyncAccountMap.localAlias, in: copy)
    }

    /// This person's own photo, where the zone has the other's copy of the
    /// same file and not the chapter this one is in. That the other has the
    /// file does not show them what this person added to theirs.
    private func isPrivateCopy(_ photo: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?) -> Bool {
        guard photo.type == .mediaItem, maker(of: photo, lookup: lookup) == .me,
              let zones = zone(photo.key), maker(of: zones, inZone: true, lookup: lookup) != .me else { return false }
        guard let trip = photo.string("tripID") else { return true }
        return sharedTrips.map { !$0.contains(trip) } ?? (zone(SyncRecordKey(.trip, trip)) == nil)
    }

    /// What this person added to their own copy while its chapter was shared
    /// leaves the zone with the chapter, though the other's copy stays.
    public func isWithdrawn(_ key: SyncRecordKey) -> Bool {
        guard zone(key) != nil, var current = library.record(for: key) else { return false }
        for _ in 0..<8 {
            guard maker(of: current, lookup: library.record(for:)) == .me else { return false }
            let anchors = current.anchorKeys(includingTrip: false).compactMap(library.record(for:))
            if anchors.contains(where: { isPrivateCopy($0, lookup: library.record(for:)) }) { return true }
            guard let next = anchors.first else { return false }
            current = next
        }
        return false
    }

    /// What a record hangs off, its trip and place aside.
    static func restsOn(_ record: SyncRecord) -> [SyncRecordKey] {
        var rests = record.anchorKeys(includingTrip: false)
        for (field, type) in [("parentCommentID", SyncRecordType.comment), ("tagID", .tag), ("groupID", .userGroup), ("sourceNoteID", .photoNote)] {
            if let id = record.string(field) { rests.append(SyncRecordKey(type, id)) }
        }
        return rests
    }

    /// The names of places in a snapshot, by whether the zone may know them.
    struct PlaceNames { var open = Set<String>(), hidden = Set<String>() }

    static func placeNames(in records: [SyncRecord], isHidden: (SyncRecord) -> Bool) -> PlaceNames {
        var names = PlaceNames()
        for place in records where place.type == .place {
            guard let name = place.string("name").map(SharingScopeResolver.placeNoteKey) else { continue }
            if isHidden(place) { names.hidden.insert(name) } else { names.open.insert(name) }
        }
        return names
    }

    /// Whether a place note names a place that stays out, or that did, or
    /// may do so because no snapshot was seen yet.
    static func namesHiddenPlace(_ note: SyncRecord, _ names: PlaceNames?, _ wasHidden: (String) -> Bool) -> Bool {
        guard let names else { return true }
        return ["placeKey", "placeName"].compactMap { note.string($0).map(SharingScopeResolver.placeNoteKey) }
            .contains { !names.open.contains($0) && (names.hidden.contains($0) || wasHidden($0)) }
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

    public func apply(_ record: SyncRecord) {
        guard let taken = taken(record) else { return }
        note(taken)
        library.apply(taken)
    }

    public func applyCheckingPresence(_ incoming: SyncRecord) -> Bool {
        guard let taken = taken(incoming) else { return record(for: incoming.key) != nil }
        note(taken)
        return library.applyCheckingPresence(taken)
    }

    /// Before the library has it.
    private func note(_ taken: SyncRecord) {
        brought.note([taken], me: currentAccountID, lookup: library.record(for:))
        if side == .guest, taken.type == .trip { brought.note([taken.key], by: otherAccountID) }
    }

    /// The zone takes out only what comes through it. A photo's preview may
    /// outlive the photo by a moment and still goes.
    @discardableResult
    public func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        guard let mine = library.record(for: key) else {
            // The preview's file stays when its row is gone; the app removes it.
            return key.type == .previewAsset ? library.applyDeletion(key) : []
        }
        guard comesThroughHere(mine) else { return [] }
        let gone = library.applyDeletion(key)
        // Also this person's words that went along: others may rest on them.
        brought.note(gone, by: otherAccountID)
        return gone
    }

    /// The record as the library takes it, or nil to leave the library as it is.
    private func taken(_ arrived: SyncRecord) -> SyncRecord? {
        let lookup = library.record(for:)
        // This app names the maker of all it sends, so what has no name is
        // not this person's.
        let incoming = naming(otherAccountID, in: arrived)
        guard allowed(incoming, lookup: lookup, depth: 0) != nil || isReplyAhead(incoming) else { return nil }
        // An edit of this person's words by the other is not theirs to make.
        if maker(of: incoming, lookup: lookup) == .me, !isMe(incoming.editor) { return nil }
        if let existing = library.record(for: incoming.key) {
            guard maker(of: existing, lookup: lookup) == maker(of: incoming, lookup: lookup), comesThroughHere(existing) else { return nil }
            return incoming
        }
        // A version kept from a conflict is new and replaces nothing. A tag of
        // one's own may be used only on the other person's photo.
        let isNewAndHarmless = incoming.type == .memoryRevision || incoming.type == .tag
        return comesThroughHere(incoming) || isNewAndHarmless ? incoming : nil
    }

    /// This person's reply that arrived before what it answers.
    private func isReplyAhead(_ record: SyncRecord) -> Bool {
        guard record.type == .comment, let parent = record.string("parentCommentID") else { return false }
        return library.record(for: SyncRecordKey(.comment, parent)) == nil
    }

    /// Whether this zone is the way the record reaches this person's devices:
    /// what the other made, and one's own words resting on it. Everything
    /// else of one's own comes through the own zone alone, so nothing the
    /// other person does to it in this zone, not even merged into a later
    /// edit of one's own, reaches the library.
    private func comesThroughHere(_ record: SyncRecord, depth: Int = 0) -> Bool {
        switch maker(of: record, lookup: library.record(for:)) {
        case .other: return true
        case .stranger: return false
        case .unknown: return record.type == .previewAsset
        case .me: break
        }
        var rests = record.anchorKeys(includingTrip: false)
        if let parent = record.string("parentCommentID") { rests.append(SyncRecordKey(.comment, parent)) }
        if record.type == .collectionMemory, record.string("scopeRaw") == "trip", let trip = record.string("scopeKey") {
            rests.append(SyncRecordKey(.trip, trip))
        }
        if record.type == .comment, isReplyAhead(record) { return true }
        let here = rests.compactMap { library.record(for: $0) }
        // Not here yet: the own zone would have brought it, or it is the other's.
        if here.isEmpty { return !rests.isEmpty }
        return depth < 64 && here.contains { comesThroughHere($0, depth: depth + 1) }
    }
}
