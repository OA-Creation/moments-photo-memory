// high-risk: sharing: says which words were written on the person's own photo
import Foundation

/// Says that these words were typed by this person on their own photo, and
/// that everything they answer was too. Only words with a mark that fits go
/// to guests (``Projection``).
///
/// It is needed because two people who share one file can still share one
/// record for it: words changed on the partner's copy, words the AI made and
/// answers to the partner land in the same rows as words typed on one's own
/// photo. The mark is a digest of what was said, so words changed later in
/// any other way no longer fit it. No mark means no.
public struct OnMineMark: Equatable, Sendable, Codable {
    let digest: String

    public enum Source: Sendable {
        case typed
        /// An AI made or changed the words.
        case ai
        /// Taken over from a daily moment; what it answered isn't recorded.
        case daily
    }

    /// The mark for a record just written, in the same save. The only place
    /// that makes one.
    ///
    /// `before` is the record as it was with its mark: words without a mark
    /// stay without one when edited, since the edit keeps some of them.
    public static func written(
        _ record: SyncRecord,
        _ source: Source,
        before: ConfirmedOwnZone.Row?,
        accounts: SyncAccountMap,
        find: (SyncRecordKey) -> ConfirmedOwnZone.Row?
    ) -> OnMineMark? {
        guard source == .typed, let digest = digest(of: record), accounts.wrote(record) else { return nil }
        if let before, hasWords(before.record), !before.isMarked { return nil }
        let anchors: [SyncRecordKey] = record.anchorKeys() + parent(of: record)
        guard !anchors.isEmpty else { return nil }
        for key in anchors {
            guard let anchor = find(key) else { return nil }
            if key.type == .mediaItem {
                guard accounts.isOwnPhoto(anchor.record) else { return nil }
            } else if !anchor.isMarked {
                return nil
            }
        }
        return OnMineMark(digest: digest)
    }

    func fits(_ record: SyncRecord) -> Bool { Self.digest(of: record) == digest }

    private static func parent(of record: SyncRecord) -> [SyncRecordKey] {
        guard record.type == .comment, let id = record.string("parentCommentID") else { return [] }
        return [SyncRecordKey(.comment, id)]
    }

    private static func hasWords(_ record: SyncRecord) -> Bool {
        let text: String = record.string("text") ?? record.string("transcript") ?? ""
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func digest(of record: SyncRecord) -> String? {
        let said: [String]
        switch record.type {
        case .memory: said = ["mediaID", "text"]
        case .comment: said = ["memoryID", "parentCommentID", "text"]
        case .favorite: said = ["mediaID", "isFavorite", "changedAt"]
        case .voiceMemory: said = ["mediaID", "audioSHA256", "transcript"]
        default: return nil
        }
        var words = SyncRecord(type: record.type, id: record.id)
        for field in said { words[field] = record[field] }
        return words.normalized.digest
    }
}

extension SyncAccountMap {
    /// This person's own, said outright: a missing account is no answer here.
    private func isMe(_ account: String?) -> Bool { account != nil && role(of: account) == .me }

    func wrote(_ record: SyncRecord) -> Bool {
        isMe(record.string(record.type == .favorite ? "accountID" : "authorAccountID"))
    }

    /// Not somebody else's daily moment kept in the library either.
    func isOwnPhoto(_ record: SyncRecord) -> Bool {
        record.type == .mediaItem && isMe(record.string("ownerAccountID")) && record["dailySourceJSON"] == nil
    }
}
