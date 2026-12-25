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

    fileprivate let library: SyncLocalStore
    private let side: Side
    private let currentAccountID: String
    /// The guest on the owner's side, the owner on the guest's. Nil while
    /// nobody joined.
    private let otherAccountID: String?
    /// Chapters that came from another person's zone: not this person's to share.
    private let isOthersTrip: (String) -> Bool
    /// The zone's version of a record, as this device last saw it.
    public var zoneVersion: (SyncRecordKey) -> SyncRecord? = { _ in nil }
    /// Removes the picture this zone brought for a photo. It is kept apart
    /// from the library's own previews, which this zone never touches.
    public var removePicture: (String) -> Void = { _ in }
    /// The picture made on this device for a photo of one's own, for this
    /// zone. Only such a one is sent; the library's previews never are.
    public var madePicture: (String) -> SyncRecord? = { _ in nil }
    /// Whether iCloud says that this person sent the zone's record. False when
    /// that is not known.
    public var isSentByMe: (SyncRecordKey) -> Bool = { _ in false }
    private var changing: (key: SyncRecordKey, old: SyncRecord?)?
    /// Names of places that stay out, from the last whole snapshot. A place
    /// note carries its place's name as text.
    private var hiddenPlaceNames: Set<String>?

    public init(
        library: SyncLocalStore,
        side: Side,
        currentAccountID: String,
        otherAccountID: String?,
        isOthersTrip: @escaping (String) -> Bool = { _ in false }
    ) {
        self.library = library
        self.side = side
        self.currentAccountID = currentAccountID
        self.otherAccountID = otherAccountID
        self.isOthersTrip = isOthersTrip
    }

    // MARK: Reading

    /// A whole snapshot as this zone sees it, for the scope and reconcile.
    public func visible(_ library: [SyncRecord]) -> [SyncRecord] {
        let records = withMadePictures(library)
        let byKey = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        hiddenPlaceNames = Self.placeNames(onlyHiddenIn: records) { allowed($0, lookup: { byKey[$0] }, depth: 0) == nil }
        return records.compactMap { shown($0) { byKey[$0] } }
    }

    /// For ``SyncCoordinator/finishCatchingUpAfterRestore(localRecords:sharedKeys:saveLibrary:)``:
    /// also what the other person made and the zone does not hold. They took
    /// it out since the backup, or it came from it and has to go.
    public func visibleAfterRestore(_ library: [SyncRecord]) -> [SyncRecord] {
        let records = withMadePictures(library)
        let byKey = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        return records.compactMap { record in
            if let seen = shown(record, lookup: { byKey[$0] }) { return seen }
            guard record.type.spaces.contains(.shared), zoneVersion(record.key) == nil else { return nil }
            return maker(of: record, lookup: { byKey[$0] }) == .other ? record : nil
        }
    }

    private func withMadePictures(_ records: [SyncRecord]) -> [SyncRecord] {
        records.filter { $0.type != .previewAsset } + records.compactMap { $0.type == .mediaItem ? madePicture($0.id) : nil }
    }

    public func record(for key: SyncRecordKey) -> SyncRecord? {
        if key.type == .previewAsset {
            let photo = Self.photo(ofPreview: key.id)
            guard library.record(for: SyncRecordKey(.mediaItem, photo)) != nil else { return nil }
            return zone(key) ?? madePicture(photo).flatMap { shown($0, lookup: library.record(for:)) }
        }
        return library.record(for: key).flatMap { shown($0, lookup: library.record(for:)) }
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
        // The first picture in the zone stays. Whose photo it belongs to may not
        // be known yet, and one's own devices would replace each other's in turns.
        if record.type == .previewAsset, let zone { return zone }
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
            if record.editor == nil { return Self.isNamedByTheApp(record) ? .me : .unknown }
            return who(record.editor)
        default:
            return who(authorField(of: record.type).flatMap { record.string($0) })
        }
    }

    /// A place from an import made before the app noted who imported it. Its
    /// name was looked up from a position, and nobody wrote it: what a person
    /// types is a pin of theirs, with their name, or an override.
    private static func isNamedByTheApp(_ record: SyncRecord) -> Bool {
        record.type == .place && record.editor == nil && !record.id.hasPrefix(ManualLocation.placeIDPrefix)
    }

    private func authorField(of type: SyncRecordType) -> String? {
        switch type.spec.ownership {
        case .authored(let field), .perAccount(let field): return field
        case .appendOnly: return type.spec.editorField
        case .shared:
            switch type {
            case .mediaItem, .userGroup: return "ownerAccountID"
            case .place, .tag, .mediaTag, .userGroupItem: return type.spec.editorField
            default: return nil
            }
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
        // An answer to words that are gone: nobody can say any more whose they
        // were. It stays where it already is, and goes nowhere new.
        if record.type == .comment, isMe(record.string("authorAccountID")), let parent = record.string("parentCommentID"),
           lookup(SyncRecordKey(.comment, parent)) == nil, zone(record.key) == nil { return nil }
        if record.type == .placeNote, isMe(record.string("authorAccountID")), zone(record.key) == nil,
           Self.names(hiddenPlaceNames, record) { return nil }
        for key in rests {
            if let anchor = lookup(key), allowed(anchor, lookup: lookup, depth: depth + 1) == nil { return nil }
        }

        var copy = record
        // Friends' names and replies kept with a photo that came from a small group.
        if record.type == .mediaItem { copy.fields["dailySourceJSON"] = nil }
        // A place says who named it, not whose photos it was made for. That may
        // be another person, so it goes without its position. A photo has its own.
        if record.type == .place {
            for field in ["latitude", "longitude", "mapLink"] { copy.fields[field] = nil }
        }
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

    /// What a record hangs off, its trip and place aside.
    static func restsOn(_ record: SyncRecord) -> [SyncRecordKey] {
        var rests = record.anchorKeys(includingTrip: false)
        for (field, type) in [("parentCommentID", SyncRecordType.comment), ("tagID", .tag), ("groupID", .userGroup), ("sourceNoteID", .photoNote)] {
            if let id = record.string(field) { rests.append(SyncRecordKey(type, id)) }
        }
        return rests
    }

    /// Names that only places which stay out have.
    static func placeNames(onlyHiddenIn records: [SyncRecord], isHidden: (SyncRecord) -> Bool) -> Set<String> {
        var hidden = Set<String>(), open = Set<String>()
        for place in records where place.type == .place {
            guard let name = place.string("name").map(SharingScopeResolver.placeNoteKey) else { continue }
            if isHidden(place) { hidden.insert(name) } else { open.insert(name) }
        }
        return hidden.subtracting(open)
    }

    /// Whether a place note carries one of these names, or may do so because
    /// no snapshot was seen yet.
    static func names(_ hidden: Set<String>?, _ note: SyncRecord) -> Bool {
        guard let hidden else { return true }
        return ["placeKey", "placeName"].compactMap(note.string).map(SharingScopeResolver.placeNoteKey).contains(where: hidden.contains)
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
        for field in [authorField(of: record.type), record.type.spec.editorField].compactMap({ $0 }) where copy.string(field) == nil {
            copy.set(field, account)
        }
        return copy
    }

    // MARK: Changes from the zone

    /// Whether the library would take the record. Asked before a voice
    /// memory's file is written.
    public func takes(_ incoming: SyncRecord) -> Bool { taken(incoming) != nil }

    public func apply(_ record: SyncRecord) {
        guard record.type != .previewAsset else { return }
        if let taken = taken(record) { library.apply(taken) }
    }

    public func applyCheckingPresence(_ incoming: SyncRecord) -> Bool {
        // A preview is only a file, kept apart. What the zone holds stays known.
        if incoming.type == .previewAsset { return true }
        guard let taken = taken(incoming) else { return record(for: incoming.key) != nil }
        return library.applyCheckingPresence(taken)
    }

    static func photo(ofPreview id: String) -> String {
        id.hasPrefix("preview:") ? String(id.dropFirst("preview:".count)) : id
    }

    /// Whether a photo in the library is the other person's, so that the
    /// picture this zone brought may be shown for it.
    public func isOthersPhoto(_ photo: SyncRecord) -> Bool { maker(of: photo, lookup: library.record(for:)) == .other }

    public func isOthersPhotoHere(_ id: String) -> Bool {
        library.record(for: SyncRecordKey(.mediaItem, id)).map { isOthersPhoto($0) } ?? false
    }

    /// The zone takes out only what comes through it.
    @discardableResult
    public func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        if key.type == .previewAsset {
            removePicture(Self.photo(ofPreview: key.id))
            return []
        }
        guard let mine = library.record(for: key) else { return [] }
        return comesThroughHere(mine) ? library.applyDeletion(key) : []
    }

    /// A guest takes out no photo and no picture of somebody else. A picture
    /// whose photo is not known may be the owner's: it stays, unless iCloud
    /// says that it is this person's.
    public func mayTakeOut(_ key: SyncRecordKey, held: SyncRecord?) -> Bool {
        guard side == .guest, key.type == .mediaItem || key.type == .previewAsset else { return true }
        let photo = key.type == .mediaItem ? key : SyncRecordKey(.mediaItem, Self.photo(ofPreview: key.id))
        guard let known = (key.type == .mediaItem ? held : nil) ?? zone(photo) ?? library.record(for: photo) else {
            return key.type == .mediaItem || isSentByMe(key)
        }
        return isMe(known.string("ownerAccountID"))
    }

    /// The record as the library takes it, or nil to leave the library as it is.
    private func taken(_ arrived: SyncRecord) -> SyncRecord? {
        let lookup = library.record(for:)
        // The app trims these before it names the file or finds the photo, so
        // it would be another voice's file, or a photo that was not asked about.
        if arrived.type == .voiceMemory, [arrived.id, arrived.string("mediaID") ?? ""].contains(where: {
            $0 != $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }) { return nil }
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
        case .unknown: return false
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

extension SyncCoordinator {
    /// Pictures the zone has that a snapshot of ``GuestZoneView`` lacks and
    /// that still belong to it: their file is not on this device, which says
    /// nothing about a deletion. `listed` are the pictures in the snapshot,
    /// `keys` what the zone may hold.
    ///
    /// That is so for photos in `keys`, and for a picture that came before its
    /// photo. The zone does not send it twice, so it stays known until the
    /// photo comes or the zone deletes it. One this device is taking out goes.
    public func picturesStillInZone(besides listed: Set<SyncRecordKey>, keys: Set<SyncRecordKey>) -> [SyncRecord] {
        state.allBaseKeys().compactMap { (key: SyncRecordKey) -> SyncRecord? in
            guard key.type == .previewAsset, !listed.contains(key), let held = state.base(for: key),
                  let photo = held.string("mediaID").map({ SyncRecordKey(.mediaItem, $0) }) else { return nil }
            if keys.contains(photo) { return held }
            guard !state.hasBase(for: photo), local.record(for: photo) == nil,
                  pending.pending(key)?.operation != .delete, !isLeftBehind(key) else { return nil }
            return held
        }
    }

    /// Takes out the pictures this person sent whose photo is not in the zone
    /// and is not to go there: its row never got there, or another device took
    /// it out before the picture went up. Nothing else would, as what hangs off
    /// a photo leaves with the photo's row. Before a snapshot is reconciled.
    public func takeOutPicturesLeftBehind(keys: Set<SyncRecordKey>) {
        notePicturesAhead()
        for (key, found) in picturesAhead where !keys.contains(key) {
            guard let photo = found.picture.string("mediaID"), !keys.contains(SyncRecordKey(.mediaItem, photo)),
                  pending.pending(key)?.operation != .delete, isLeftBehind(key) else { continue }
            localRecordDeleted(key)
        }
    }

    /// Finds the pictures the zone has without their photo. In every pass over
    /// the zone, before ``isLeftBehind(_:)`` is asked. The reads are counted
    /// anew when the own zone says something else: it may have been emptied,
    /// and earlier reads that named the photo say nothing about that.
    func notePicturesAhead() {
        var ahead: [SyncRecordKey: PictureAhead] = [:]
        for key in state.allBaseKeys() where key.type == .previewAsset {
            // By name first: a picture is only read when its photo is not there.
            let photo = SyncRecordKey(.mediaItem, GuestZoneView.photo(ofPreview: key.id))
            guard !state.hasBase(for: photo), let picture = state.base(for: key), picture.string("mediaID") == photo.id else { continue }
            let there = ownZone?.version(photo)
            if let found = picturesAhead[key], found.picture == picture, found.isNamed == (there != nil), found.tripID == there?.string("tripID") {
                ahead[key] = found
            } else {
                ahead[key] = PictureAhead(
                    picture: picture, isNamed: there != nil, tripID: there?.string("tripID"), reads: ownZone?.completedReads() ?? 0)
            }
        }
        picturesAhead = ahead
    }

    /// For a photo the zone does not have. One's own is in the own zone before
    /// anything of it goes to others, so a read of that zone begun after the
    /// picture was here tells a late photo from one that is not to come. The
    /// first read to end since may have begun before; the second did not.
    /// The caller knows that the photo is in nothing this zone may see.
    func isLeftBehind(_ key: SyncRecordKey) -> Bool {
        guard let view = local as? GuestZoneView, view.isSentByMe(key), let ownZone, !ownZone.isMissing(),
              let found = picturesAhead[key], found.picture == state.base(for: key),
              let photo = found.picture.string("mediaID").map({ SyncRecordKey(.mediaItem, $0) }),
              ownZone.completedReads() >= found.reads + 2,
              !ownZone.knowsOnlyPart(), !ownZone.isUnread(photo), !ownZone.missesUnknownRecords() else { return false }
        // Gone from both, or in both at the same place, which this zone may
        // not see. Otherwise one of them has yet to follow the other.
        let there = ownZone.version(photo), here = view.library.record(for: photo)
        guard (there != nil) == found.isNamed, there?.string("tripID") == found.tripID else { return false }
        return found.isNamed == (here != nil) && found.tripID == here?.string("tripID")
    }
}
