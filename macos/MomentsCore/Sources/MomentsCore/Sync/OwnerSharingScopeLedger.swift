// high-risk: sharing: cross-device owner sharing scope ledger
import Foundation

/// Per-trip LWW ledger for the owner's sharing scope, synced across Mac and
/// iPhone via `moments-own` (`OwnPeopleGroup`, zero CloudKit schema change).
public struct OwnerSharingScopeLedger: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var shared: Bool
        public var updatedAt: Date
        public init(shared: Bool, updatedAt: Date) { self.shared = shared; self.updatedAt = updatedAt }
    }

    public var shareEpoch: Int64
    public var entries: [String: Entry]

    public init(shareEpoch: Int64 = 0, entries: [String: Entry] = [:]) {
        self.shareEpoch = shareEpoch; self.entries = entries
    }

    public static func shareEpoch(from sharingSince: Date?) -> Int64 {
        sharingSince.map { Int64(floor($0.timeIntervalSince1970)) } ?? 0
    }

    public var sharedTripIDs: Set<String> { Set(entries.compactMap { $0.value.shared ? $0.key : nil }) }
    public var sharingScope: SharingScope { .selectedTrips(sharedTripIDs) }

    /// How often this app wrote the list into the library by itself, not
    /// from a zone. Whoever does so calls ``noteWrite()`` right after the
    /// save: a sync in between already reads the new list.
    static var writes: Int { writeCount.lock.withLock { writeCount.value } }
    public static func noteWrite() { writeCount.lock.withLock { writeCount.value += 1 } }
    private final class WriteCount: @unchecked Sendable {
        let lock = NSLock()
        var value = 0
    }
    private static let writeCount = WriteCount()

    /// Whether a device that knows only `older` would still take a trip for
    /// shared that no longer is.
    func ends(sharingIn older: OwnerSharingScopeLedger?) -> Bool {
        guard let older else { return entries.contains { !$0.value.shared } }
        if !older.sharedTripIDs.isSubset(of: sharedTripIDs) { return true }
        return entries.contains { !$0.value.shared && older.entries[$0.key] == nil }
    }

    public mutating func record(tripID: String, shared: Bool, at updatedAt: Date) {
        if let existing = entries[tripID] {
            if existing.updatedAt < updatedAt {
                entries[tripID] = Entry(shared: shared, updatedAt: updatedAt)
            } else if existing.shared != shared {
                entries[tripID] = Entry(shared: shared, updatedAt: existing.updatedAt.addingTimeInterval(0.001))
            }
        } else {
            entries[tripID] = Entry(shared: shared, updatedAt: updatedAt)
        }
    }

    public mutating func record(tripIDs: Set<String>, shared: Bool, at updatedAt: Date) {
        for tripID in tripIDs { record(tripID: tripID, shared: shared, at: updatedAt) }
    }

    /// Fallback when the owner's Mac fetches a shared `Trip` before `moments-own`
    /// syncs the ledger: adopts it unless a strictly newer `shared == false` tombstone exists.
    @discardableResult
    public mutating func adoptRemoteSharedTrip(_ tripID: String, updatedAt: Date) -> Bool {
        if let existing = entries[tripID] {
            if (!existing.shared && updatedAt < existing.updatedAt) || (existing.shared && !(existing.updatedAt < updatedAt)) {
                return false
            }
        }
        entries[tripID] = Entry(shared: true, updatedAt: updatedAt)
        return true
    }

    public static func from(scope: SharingScope, sharingSince: Date?, updatedAt: Date) -> OwnerSharingScopeLedger {
        let epoch = shareEpoch(from: sharingSince)
        guard case .selectedTrips(let ids) = scope else { return OwnerSharingScopeLedger(shareEpoch: epoch) }
        var ledger = OwnerSharingScopeLedger(shareEpoch: epoch)
        ledger.record(tripIDs: ids, shared: true, at: updatedAt)
        return ledger
    }

    public static func merge(_ lhs: OwnerSharingScopeLedger, _ rhs: OwnerSharingScopeLedger) -> OwnerSharingScopeLedger {
        if lhs.shareEpoch != rhs.shareEpoch { return lhs.shareEpoch > rhs.shareEpoch ? lhs : rhs }
        var merged = lhs.entries
        for (tripID, rhsEntry) in rhs.entries {
            merged[tripID] = merged[tripID].map { preferred($0, rhsEntry) } ?? rhsEntry
        }
        return OwnerSharingScopeLedger(shareEpoch: lhs.shareEpoch, entries: merged)
    }

    public func merged(with other: OwnerSharingScopeLedger) -> OwnerSharingScopeLedger { Self.merge(self, other) }

    public func applied(to scope: SharingScope) -> SharingScope {
        if case .wholeLibrary = scope { return .wholeLibrary }
        return .selectedTrips(sharedTripIDs)
    }

    private static func preferred(_ a: Entry, _ b: Entry) -> Entry {
        if a.updatedAt < b.updatedAt { return b }
        if b.updatedAt < a.updatedAt { return a }
        return (a.shared || !b.shared) ? a : b
    }
}
