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
    public func visible(_ records: [SyncRecord]) -> [SyncRecord] {
        let byKey = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        return records.compactMap { shown($0) { byKey[$0] } }
    }

    public func record(for key: SyncRecordKey) -> SyncRecord? {
        library.record(for: key).flatMap { shown($0, lookup: library.record(for:)) }
    }

    public func livePhotos(ids: [String]) -> [SyncRecord] {
        library.livePhotos(ids: ids).compactMap { shown($0, lookup: library.record(for:)) }
    }

    /// Whether this device may send the record. The guest adds their own
    /// photos, words and tags; the owner's chapters, dates and places are
    /// the owner's to change.
    public func maySend(_ record: SyncRecord) -> Bool {
        guard side == .guest, case .shared = record.type.spec.ownership else { return true }
        switch record.type {
        case .trip: return false
        case .mediaItem: return isMe(record.string("ownerAccountID"))
        case .previewAsset:
            return record.string("mediaID").flatMap { library.record(for: SyncRecordKey(.mediaItem, $0)) }
                .map { isMe($0.string("ownerAccountID")) } ?? false
        case .userGroup: return isMe(record.string("ownerAccountID"))
        default: return isMe(record.editor)
        }
    }

    private func isMe(_ account: String?) -> Bool {
        account == nil || account == SyncAccountMap.localAlias || account == currentAccountID
    }

    private func isOther(_ account: String?) -> Bool { account != nil && account == otherAccountID }

    private func belongs(_ account: String?) -> Bool { isMe(account) || isOther(account) }

    /// The account a record belongs to. Nil is this person, and also a
    /// chapter, place or preview, which carries no owner of its own.
    private func author(of record: SyncRecord) -> String? {
        authorField(of: record.type).flatMap { record.string($0) }
    }

    private func authorField(of type: SyncRecordType) -> String? {
        switch type.spec.ownership {
        case .authored(let field), .perAccount(let field): return field
        case .appendOnly: return type.spec.editorField
        case .shared:
            switch type {
            case .mediaItem, .userGroup: return "ownerAccountID"
            case .tag, .mediaTag, .userGroupItem: return type.spec.editorField
            default: return nil
            }
        }
    }

    private func shown(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?) -> SyncRecord? {
        shown(record, lookup: lookup, depth: 0)
    }

    private func shown(_ record: SyncRecord, lookup: (SyncRecordKey) -> SyncRecord?, depth: Int) -> SyncRecord? {
        // Daily moments and the couple's rituals stay in `moments-shared`.
        switch record.type {
        case .dailyMoment, .dailyReply, .dailyReaction, .circleMeta: return nil
        default: break
        }
        guard record.type.spaces.contains(.shared), !record.type.isCoupleRitualType,
              depth < 64, belongs(author(of: record)) else { return nil }
        if record.type == .trip, side == .owner, isOthersTrip(record.id) { return nil }

        // What hangs off something hidden is hidden: a reply to words the
        // guest can't see would tell that someone else wrote them.
        var rests = record.anchorKeys(includingTrip: false)
        for (field, type) in [("parentCommentID", SyncRecordType.comment), ("tagID", .tag), ("groupID", .userGroup), ("sourceNoteID", .photoNote)] {
            if let id = record.string(field) { rests.append(SyncRecordKey(type, id)) }
        }
        for key in rests {
            if let anchor = lookup(key), shown(anchor, lookup: lookup, depth: depth + 1) == nil { return nil }
        }

        var copy = record
        // Friends' names and replies kept with a photo that came from a small group.
        if record.type == .mediaItem { copy.fields["dailySourceJSON"] = nil }
        // The owner's own chapter, photo or place that somebody else edited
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

    private func naming(_ account: String?, in record: SyncRecord) -> SyncRecord {
        var copy = record
        for field in [authorField(of: record.type), record.type.spec.editorField].compactMap({ $0 }) where copy.string(field) == nil {
            copy.set(field, account)
        }
        return copy
    }

    // MARK: Changes from the zone

    public func apply(_ record: SyncRecord) {
        if let taken = taken(record) { library.apply(taken) }
    }

    public func applyCheckingPresence(_ incoming: SyncRecord) -> Bool {
        guard let taken = taken(incoming) else { return record(for: incoming.key) != nil }
        return library.applyCheckingPresence(taken)
    }

    /// On the owner's side only what the guest added can be taken out by the
    /// zone: what the owner deleted arrives through their own zone.
    @discardableResult
    public func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        if side == .owner {
            guard let mine = library.record(for: key), isOther(author(of: mine)) else { return [] }
        }
        return library.applyDeletion(key)
    }

    /// The record as the library takes it, or nil to leave the library as it is.
    private func taken(_ arrived: SyncRecord) -> SyncRecord? {
        // This app names the maker of all it sends, so what has no name is
        // not this person's.
        let incoming = naming(otherAccountID, in: arrived)
        guard shown(incoming, lookup: library.record(for:)) != nil else { return nil }
        let existing = library.record(for: incoming.key)
        // Hidden here, so not this zone's to change.
        if let existing, shown(existing, lookup: library.record(for:)) == nil { return nil }
        if side == .owner, case .shared = incoming.type.spec.ownership, !mayChange(incoming, existing: existing) { return nil }
        guard let existing else { return incoming }
        // Only the spelling differs: keep who really made the last edit.
        if shown(existing, lookup: library.record(for:)) == shown(incoming, lookup: library.record(for:)) { return nil }
        var result = incoming
        if incoming.type == .mediaItem { result.fields["dailySourceJSON"] = existing.fields["dailySourceJSON"] }
        return result
    }

    /// Whether a change of the owner's library may come from this zone: made
    /// by the owner on another device, or by the guest to what the guest added.
    private func mayChange(_ incoming: SyncRecord, existing: SyncRecord?) -> Bool {
        switch incoming.type {
        case .mediaItem, .userGroup:
            let owner = (existing ?? incoming).string("ownerAccountID")
            return isOther(owner) || (incoming.type == .mediaItem ? isMe(incoming.editor) : existing == nil)
        case .previewAsset:
            let photo = incoming.string("mediaID").flatMap { library.record(for: SyncRecordKey(.mediaItem, $0)) }
            return isMe(incoming.editor) || isOther(photo?.string("ownerAccountID"))
        case .trip:
            return isMe(incoming.editor)
        default:
            return isMe(incoming.editor) || existing.map { isOther($0.editor) } ?? true
        }
    }
}
