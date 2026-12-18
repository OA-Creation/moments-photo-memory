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
    /// True when the arrival came from a non-couple friend circle (even if its name is unknown),
    /// so notifications never fall back to the partner's name.
    public let isCircle: Bool

    public var isDaily: Bool {
        kind == .dailyMoment || kind == .dailyReply
    }

    public init(
        kind: Kind,
        recordID: String,
        memoryID: String?,
        text: String,
        isSealed: Bool = false,
        dailyMomentID: String? = nil,
        authorName: String? = nil,
        circleName: String? = nil,
        isCircle: Bool? = nil
    ) {
        self.kind = kind
        self.recordID = recordID
        self.memoryID = memoryID
        self.text = isSealed ? "" : text
        self.isSealed = isSealed
        self.dailyMomentID = dailyMomentID
        self.authorName = authorName
        self.circleName = circleName
        self.isCircle = isCircle ?? (circleName != nil)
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
        case dailySummary(count: Int)
    }

    private struct ArrivalKey: Hashable {
        let kind: SyncArrival.Kind
        let recordID: String
    }

    public static func notices(for arrivals: [SyncArrival]) -> [Notice] {
        var seen = Set<ArrivalKey>()
        let unique = arrivals.filter { seen.insert(ArrivalKey(kind: $0.kind, recordID: $0.recordID)).inserted }
        guard !unique.isEmpty else { return [] }
        if unique.count <= individualLimit {
            return unique.map(Notice.single)
        }
        let partnerCount = unique.count { !$0.isDaily }
        let dailyCount = unique.count - partnerCount
        var result: [Notice] = []
        if partnerCount > 0 { result.append(.summary(count: partnerCount)) }
        if dailyCount > 0 { result.append(.dailySummary(count: dailyCount)) }
        return result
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

    /// Sanitizes an author or circle display name for lock-screen notifications
    /// and translation glossaries: collapses newlines, rejects raw CloudKit account
    /// IDs (`_<hex>`), `local-me`, `__defaultOwner__`, and known account IDs, and
    /// clamps length via `PromotedDailySource.sanitizedDisplayName`.
    public static func sanitizedNotificationName(
        _ raw: String?,
        forbiddenAccountIDs: Set<String> = []
    ) -> String? {
        guard let raw else { return nil }
        let singleLine = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
        let cleaned = PromotedDailySource.sanitizedDisplayName(singleLine, forbiddenAccountIDs: forbiddenAccountIDs)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Decides whether a daily record (`.dailyMoment` or `.dailyReply`) from the
    /// server is an arrival from someone else worth notifying.
    public static func dailyArrival(
        of record: SyncRecord,
        known: Bool,
        accounts: SyncAccountMap,
        circleName: String? = nil,
        isCircle: Bool? = nil,
        circleMemberName: ((String) -> String?)? = nil,
        isParentMomentDeleted: ((String) -> Bool)? = nil
    ) -> SyncArrival? {
        guard !known, record.type == .dailyMoment || record.type == .dailyReply else { return nil }
        guard record.fields["deletedAt"] == nil else { return nil }
        guard let authorID = record.fields["authorAccountID"]?.stringValue,
              !authorID.isEmpty,
              accounts.role(of: authorID) != .me else {
            return nil
        }
        var forbidden: Set<String> = [authorID]
        if !accounts.currentAccountID.isEmpty { forbidden.insert(accounts.currentAccountID) }
        if let partnerID = accounts.partnerAccountID, !partnerID.isEmpty { forbidden.insert(partnerID) }

        let authorName = sanitizedNotificationName(
            record.fields["authorDisplayName"]?.stringValue,
            forbiddenAccountIDs: forbidden
        ) ?? sanitizedNotificationName(
            circleMemberName?(authorID),
            forbiddenAccountIDs: forbidden
        )
        let resolvedCircle = sanitizedNotificationName(circleName, forbiddenAccountIDs: forbidden)
        let resolvedIsCircle = isCircle ?? (resolvedCircle != nil)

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
                circleName: resolvedCircle,
                isCircle: resolvedIsCircle
            )
        }
        let text = (record.fields["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              let dailyMomentID = record.fields["dailyMomentID"]?.stringValue,
              !dailyMomentID.isEmpty else {
            return nil
        }
        if isParentMomentDeleted?(dailyMomentID) == true { return nil }
        return SyncArrival(
            kind: .dailyReply,
            recordID: record.id,
            memoryID: nil,
            text: isSealed ? "" : text,
            isSealed: isSealed,
            dailyMomentID: dailyMomentID,
            authorName: authorName,
            circleName: resolvedCircle,
            isCircle: resolvedIsCircle
        )
    }
}

/// Rate-limits notification bursts across consecutive sync batches and engines
/// (private + shared) so offline catch-up never triggers a notification storm.
public struct SyncArrivalBurstLimiter: Sendable {
    public let window: TimeInterval
    public let maxIndividualPerWindow: Int

    private struct ArrivalKey: Hashable, Sendable {
        let kind: SyncArrival.Kind
        let recordID: String
    }

    private var windowStart: Date?
    private var emittedIndividualCount = 0
    private var seenKeys = Set<ArrivalKey>()

    public init(
        window: TimeInterval = 30,
        maxIndividualPerWindow: Int = SyncArrivalNotices.individualLimit
    ) {
        self.window = window
        self.maxIndividualPerWindow = maxIndividualPerWindow
    }

    public mutating func consume(_ arrivals: [SyncArrival], now: Date = Date()) -> [SyncArrivalNotices.Notice] {
        if let start = windowStart, now.timeIntervalSince(start) >= window {
            windowStart = nil
            emittedIndividualCount = 0
            seenKeys.removeAll(keepingCapacity: true)
        }
        var fresh: [SyncArrival] = []
        for arrival in arrivals {
            let key = ArrivalKey(kind: arrival.kind, recordID: arrival.recordID)
            if seenKeys.insert(key).inserted {
                fresh.append(arrival)
            }
        }
        guard !fresh.isEmpty else { return [] }
        if windowStart == nil { windowStart = now }

        let remainingIndividual = max(0, maxIndividualPerWindow - emittedIndividualCount)
        if fresh.count <= remainingIndividual {
            emittedIndividualCount += fresh.count
            return fresh.map(SyncArrivalNotices.Notice.single)
        }
        emittedIndividualCount = maxIndividualPerWindow
        let partnerCount = fresh.count { !$0.isDaily }
        let dailyCount = fresh.count - partnerCount
        var result: [SyncArrivalNotices.Notice] = []
        if partnerCount > 0 { result.append(.summary(count: partnerCount)) }
        if dailyCount > 0 { result.append(.dailySummary(count: dailyCount)) }
        return result
    }

    public mutating func reset() {
        windowStart = nil
        emittedIndividualCount = 0
        seenKeys.removeAll(keepingCapacity: false)
    }
}
