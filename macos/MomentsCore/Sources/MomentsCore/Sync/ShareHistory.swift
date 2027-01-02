// high-risk: sharing: with whom a person shared and when, which decides whom a couple's own things may go to
import Foundation

/// With whom this person has shared, and when. It answers whom a thing made at
/// some time belongs to, for what two people share whatever chapters are
/// chosen: posts to "Just us", letters without a photo, dates and places to
/// go. Those go again to the person they were shared with, and to nobody else.
///
/// Entries are only ever added and never change, so the devices of one person
/// can put theirs together in any order.
public struct ShareHistory: Equatable, Sendable {
    public struct Entry: Hashable, Sendable, Codable {
        public enum Kind: String, Sendable {
            case start
            /// Two devices may note the same end at different times: one ended
            /// the share, another heard of it later. The first one counts.
            case end
        }

        public var kind: Kind
        /// An opaque digest of the other person's account, or ``unknownPartner``.
        public var partner: String
        public var at: Date

        public init(_ kind: Kind, partner: String, at: Date) {
            self.kind = kind
            self.partner = partner
            // The key says it in milliseconds.
            self.at = Date(timeIntervalSince1970: (at.timeIntervalSince1970 * 1000).rounded() / 1000)
        }

        public var key: String {
            "\(ShareHistory.keyPrefix)\(kind.rawValue).\(partner).\(Int64((at.timeIntervalSince1970 * 1000).rounded()))"
        }

        public init?(key: String) {
            guard key.hasPrefix(ShareHistory.keyPrefix) else { return nil }
            let parts = key.dropFirst(ShareHistory.keyPrefix.count).split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3, let kind = Kind(rawValue: String(parts[0])), !parts[1].isEmpty,
                  let milliseconds = Int64(parts[2]) else { return nil }
            self.init(kind, partner: String(parts[1]), at: Date(timeIntervalSince1970: Double(milliseconds) / 1000))
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            guard let entry = Entry(key: try container.decode(String.self)) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "not an entry")
            }
            self = entry
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(key)
        }
    }

    public static let keyPrefix = "moments.shareHistory."
    /// Somebody was in the share, but nobody can tell who any more.
    public static let unknownPartner = "unknown"
    /// The one date every couple has under the same ID: written again, it is
    /// the next couple's.
    public static let reusedDateID = "couple:together-start"

    public private(set) var entries: Set<Entry>

    public init(_ entries: some Sequence<Entry> = []) {
        self.entries = Set(entries)
    }

    private func isEarlier(_ lhs: Entry, _ rhs: Entry) -> Bool { (lhs.at, lhs.partner) < (rhs.at, rhs.partner) }

    private func lastStart(of partner: String) -> Entry? {
        entries.filter { $0.kind == .start && $0.partner == partner }.max(by: isEarlier)
    }

    private func end(after start: Entry) -> Date? {
        entries.filter { $0.kind == .end && $0.partner == start.partner && !($0.at < start.at) }.map(\.at).min()
    }

    private func isOpen(_ start: Entry, at date: Date) -> Bool {
        guard !(date < start.at) else { return false }
        guard let end = end(after: start) else { return true }
        return !(end < date)
    }

    /// Whom something made at `date` was shared with: the partner at that
    /// time or, made while there was none, the next one. Nil: nobody yet.
    public func partner(at date: Date) -> String? {
        // A device that couldn't tell who it was gives way to one that could.
        func preferred(_ starts: [Entry]) -> [Entry] {
            let known: [Entry] = starts.filter { $0.partner != Self.unknownPartner }
            return known.isEmpty ? starts : known
        }
        let starts: [Entry] = entries.filter { $0.kind == .start }
        if let current = preferred(starts.filter { isOpen($0, at: date) }).max(by: isEarlier) { return current.partner }
        return preferred(starts.filter { date < $0.at }).min(by: isEarlier)?.partner
    }

    /// What a device writes down that just saw `partner` in the share. `own`
    /// is what it wrote down before, without what its person's other devices
    /// know.
    public func joining(_ partner: String, now: Date, own: ShareHistory) -> Set<Entry> {
        guard self.partner(at: now) == partner, let start = lastStart(of: partner) else {
            return [Entry(.start, partner: partner, at: now)]
        }
        return own.entries.contains(start) ? [] : [start]
    }

    /// What a device writes down when the share with `partner` is over, which
    /// it may hear of late: what another device knows about a later share
    /// with the same person stays as it is.
    public func ending(_ partner: String, now: Date, own: ShareHistory) -> Set<Entry> {
        guard let last = lastStart(of: partner) else {
            // From before this was kept: everything so far.
            return [Entry(.start, partner: partner, at: Date(timeIntervalSince1970: 0)), Entry(.end, partner: partner, at: now)]
        }
        let ours: Entry = own.lastStart(of: partner) ?? last
        return end(after: ours) == nil ? [ours, Entry(.end, partner: partner, at: now)] : []
    }

    /// Whether the last share with `partner` is over.
    public func hasEnded(_ partner: String) -> Bool {
        lastStart(of: partner).map { end(after: $0) != nil } ?? false
    }

    /// Whether somebody joined, or left, the share made at `date`. What a
    /// device writes down late about the share before it doesn't count.
    public func hadSomebody(since date: Date) -> Bool {
        entries.contains { start in
            guard start.kind == .start else { return false }
            return !(start.at < date) || end(after: start).map { !($0 < date) } ?? false
        }
    }

    /// The person whose share is not over as far as this device wrote down.
    public var openPartner: String? {
        entries.filter { $0.kind == .start && end(after: $0) == nil }.max(by: isEarlier)?.partner
    }

    /// Whether something made at `date` may not go to `partner`. Nil: nobody
    /// has joined yet, or it is not known who did.
    public func holds(madeAt date: Date, from partner: String?) -> Bool {
        guard !entries.isEmpty, let owner = self.partner(at: date) else { return false }
        return owner != partner || owner == Self.unknownPartner
    }

    /// Nothing is held from the only person there ever was.
    public func concernsOnly(_ partner: String?) -> Bool {
        entries.allSatisfy { $0.partner == partner && $0.partner != Self.unknownPartner }
    }

    /// The time that counts for `record`, when it is one of the things this is
    /// about.
    public static func date(of record: SyncRecord) -> Date? {
        switch record.type {
        case .dailyMoment, .wishlistPlace:
            return record.date("createdAt")
        case .timeCapsule:
            return record.string("mediaID") == nil ? record.date("createdAt") : nil
        case .milestoneDate:
            return record.date(record.id == reusedDateID ? "updatedAt" : "createdAt")
        default:
            return nil
        }
    }

    /// The account that made `record`, when it is one of these things.
    public static func author(of record: SyncRecord) -> String? {
        switch record.type {
        case .dailyMoment, .timeCapsule: return record.string("authorAccountID")
        case .milestoneDate: return record.string("createdByAccountID")
        case .wishlistPlace: return record.string("proposedByAccountID")
        default: return nil
        }
    }

    /// Whom a library from before this was kept was shared with, when
    /// something says there was a share that is over: the one other person
    /// whose things are still in it. `hadShare`: this device has traces of a
    /// share.
    public static func formerPartner(among others: Set<String>, hadShare: Bool) -> String? {
        if others.count == 1 { return others.first }
        return others.isEmpty && !hadShare ? nil : unknownPartner
    }
}
