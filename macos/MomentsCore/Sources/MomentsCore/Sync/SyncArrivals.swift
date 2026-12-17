// high-risk: sharing: what the other person wrote that this Mac has not shown yet
import Foundation

/// Something the other person wrote that this device is seeing for the
/// first time: a new memory, a comment on one of this person's memories, or
/// a reply to one of this person's comments. The app turns these into Mac
/// notifications (issue #28); edits to text already here never are one.
public struct SyncArrival: Equatable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        /// The other person wrote a new memory.
        case memory
        /// The other person commented on this person's memory.
        case comment
        /// The other person replied to this person's comment.
        case reply
        /// Someone shared a new daily photo in the couple or a friend circle.
        case dailyMoment
        /// Someone replied on a daily photo.
        case dailyReply
    }

    public let kind: Kind
    public let recordID: String
    /// The memory the arrival belongs to (the memory itself for `.memory`).
    public let memoryID: String?
    /// The words, trimmed (always empty when ``isSealed`` is `true` so blind-box
    /// text cannot leak into notifications or translation prewarm).
    public let text: String
    /// Whether this partner memory is sealed as a blind box ("write before revealing together").
    public let isSealed: Bool
    /// The daily moment a click/tap should open (for `.dailyMoment` / `.dailyReply`).
    public let dailyMomentID: String?
    /// Display name sent on the daily record, if any.
    public let authorName: String?
    /// Circle display name for non-couple circle arrivals, if known.
    public let circleName: String?

    public init(
        kind: Kind,
        recordID: String,
        memoryID: String?,
        text: String,
        isSealed: Bool = false,
        dailyMomentID: String? = nil,
        authorName: String? = nil,
        circleName: String? = nil
    ) {
        self.kind = kind
        self.recordID = recordID
        self.memoryID = memoryID
        self.text = isSealed ? "" : text
        self.isSealed = isSealed
        self.dailyMomentID = dailyMomentID
        self.authorName = authorName
        self.circleName = circleName
    }
}

/// How the arrivals of one fetch are announced: one notice each while there
/// are few, one summary when many came at once, so a long offline stretch
/// never fills the screen.
public enum SyncArrivalNotices {
    public static let individualLimit = 3

    public enum Notice: Equatable, Sendable {
        case single(SyncArrival)
        case summary(count: Int)
    }

    public static func notices(for arrivals: [SyncArrival]) -> [Notice] {
        var seen = Set<String>()
        let unique = arrivals.filter { seen.insert($0.recordID).inserted }
        guard !unique.isEmpty else { return [] }
        if unique.count > individualLimit { return [.summary(count: unique.count)] }
        return unique.map(Notice.single)
    }

    /// Decides whether a record from the server is an arrival. `known` tells
    /// whether this device already had it (a server version or a local copy);
    /// `author` looks up who wrote a memory or comment already on this device.
    static func arrival(
        of record: SyncRecord,
        known: Bool,
        accounts: SyncAccountMap,
        author: (SyncRecordKey) -> String??
    ) -> SyncArrival? {
        guard !known, record.type == .memory || record.type == .comment else { return nil }
        guard accounts.role(of: record.fields["authorAccountID"]?.stringValue) == .partner else { return nil }
        let text = (record.fields["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if record.type == .memory {
            let isSealed = record.bool("sealedUntilBothWritten") == true
            return SyncArrival(
                kind: .memory,
                recordID: record.id,
                memoryID: record.id,
                text: isSealed ? "" : text,
                isSealed: isSealed
            )
        }
        let memoryID = record.fields["memoryID"]?.stringValue
        let kind: SyncArrival.Kind
        let about: SyncRecordKey
        if let parent = record.fields["parentCommentID"]?.stringValue {
            kind = .reply
            about = SyncRecordKey(.comment, parent)
        } else if let memoryID {
            kind = .comment
            about = SyncRecordKey(.memory, memoryID)
        } else {
            return nil
        }
        // Only words aimed at this person: their memory, their comment. An
        // unknown parent (not here yet) stays quiet.
        guard let found = author(about), accounts.role(of: found) == .me else { return nil }
        return SyncArrival(kind: kind, recordID: record.id, memoryID: memoryID, text: text)
    }

    /// Decides whether a daily record (`.dailyMoment` or `.dailyReply`) from the
    /// server is an arrival from someone else worth notifying.
    public static func dailyArrival(
        of record: SyncRecord,
        known: Bool,
        accounts: SyncAccountMap,
        circleName: String? = nil
    ) -> SyncArrival? {
        guard !known, record.type == .dailyMoment || record.type == .dailyReply else { return nil }
        guard record.fields["deletedAt"] == nil else { return nil }
        guard let authorID = record.fields["authorAccountID"]?.stringValue,
              !authorID.isEmpty,
              accounts.role(of: authorID) != .me else {
            return nil
        }
        let rawName = record.fields["authorDisplayName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let authorName = (rawName?.isEmpty == false) ? rawName : nil
        let trimmedCircle = circleName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCircle = (trimmedCircle?.isEmpty == false) ? trimmedCircle : nil

        let isSealed = record.bool("sealedUntilBothWritten") == true
        if record.type == .dailyMoment {
            let text = (record.fields["remarkText"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return SyncArrival(
                kind: .dailyMoment,
                recordID: record.id,
                memoryID: nil,
                text: isSealed ? "" : text,
                isSealed: isSealed,
                dailyMomentID: record.id,
                authorName: authorName,
                circleName: resolvedCircle
            )
        }
        let text = (record.fields["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              let dailyMomentID = record.fields["dailyMomentID"]?.stringValue,
              !dailyMomentID.isEmpty else {
            return nil
        }
        return SyncArrival(
            kind: .dailyReply,
            recordID: record.id,
            memoryID: nil,
            text: isSealed ? "" : text,
            isSealed: isSealed,
            dailyMomentID: dailyMomentID,
            authorName: authorName,
            circleName: resolvedCircle
        )
    }
}
