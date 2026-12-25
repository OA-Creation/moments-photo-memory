// high-risk: sharing: local changes waiting to be sent
import Foundation

/// A local change waiting to be sent.
public struct SyncPendingChange: Hashable, Sendable, Codable {
    public enum Operation: String, Hashable, Sendable, Codable {
        case save
        case delete
    }

    public var key: SyncRecordKey
    public var operation: Operation
    /// Increases every time the record changes again, so a send that
    /// finishes after a newer edit does not clear the newer edit.
    public var sequence: Int

    public init(key: SyncRecordKey, operation: Operation, sequence: Int) {
        self.key = key
        self.operation = operation
        self.sequence = sequence
    }
}

/// The durable list of records this device still has to send.
///
/// One entry per record: a later change replaces an earlier one (save then
/// delete is a delete; delete then save is a save of the record as it is
/// now). Batches send parents before children and delete children before
/// parents. The queue is `Codable`; ``SyncStateStore`` writes it atomically.
public struct SyncPendingQueue: Equatable, Sendable, Codable {
    private var entries: [SyncRecordKey: SyncPendingChange] = [:]
    private var nextSequence = 1

    /// An unresolved first write is evidence, never a transport operation.
    /// Optional so queues written before this field still decode.
    struct FirstWrite: Equatable, Sendable, Codable {
        let sequence: Int
        let anchor: SyncRecordKey?
        let digest: UInt64

        // A retry can read a new payload even under the same queue sequence.
        // Keep distinct earlier versions, never the words or asset bytes.
        // After the record left the share, also those merged in from elsewhere.
        struct Version: Hashable, Sendable, Codable {
            let anchor: SyncRecordKey?
            let digest: UInt64
        }
        var earlier: Set<Version>?
        var removalRefused: Bool?

        func retry(sequence: Int, anchor: SyncRecordKey?, digest: UInt64) -> Self {
            var versions = earlier ?? []
            versions.insert(Version(anchor: self.anchor, digest: self.digest))
            return Self(sequence: sequence, anchor: anchor, digest: digest,
                        earlier: versions.isEmpty ? nil : versions)
        }

        func matches(anchor: SyncRecordKey?, digest: UInt64) -> Bool {
            (self.anchor == anchor && self.digest == digest)
                || earlier?.contains(Version(anchor: anchor, digest: digest)) == true
        }

        /// Whether a version this Mac knows hangs off `anchor`.
        func knows(anchor: SyncRecordKey?) -> Bool {
            self.anchor == anchor || earlier?.contains(where: { $0.anchor == anchor }) == true
        }

        /// Whether a version this Mac knows hangs off anything but `anchor`.
        func knowsAnother(than anchor: SyncRecordKey?) -> Bool {
            self.anchor != anchor || earlier?.contains(where: { $0.anchor != anchor }) == true
        }
    }
    var exitedWrites: [SyncRecordKey: FirstWrite]?
    /// Records shared again after their deletion may have reached the server.
    /// Until a save says what the zone holds, their deletion there is this
    /// device's own. Optional so queues written before this field still decode.
    var withdrawnDeletes: Set<SyncRecordKey>?

    public init() {}

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }

    public func pending(_ key: SyncRecordKey) -> SyncPendingChange? { entries[key] }

    public mutating func enqueueSave(_ key: SyncRecordKey) {
        enqueue(key, .save)
    }

    public mutating func enqueueDelete(_ key: SyncRecordKey) {
        enqueue(key, .delete)
    }

    private mutating func enqueue(_ key: SyncRecordKey, _ operation: SyncPendingChange.Operation) {
        entries[key] = SyncPendingChange(key: key, operation: operation, sequence: nextSequence)
        nextSequence += 1
    }

    /// The next changes to send: all saves first, parents before children,
    /// then deletes, children before parents. Saves of records that
    /// `holding` names stay queued and take no room in the batch, so they
    /// never keep other changes back; `holdingDeletes` does the same for
    /// deletes.
    public func nextBatch(
        limit: Int = 200,
        holding: (SyncRecordKey) -> Bool = { _ in false },
        holdingDeletes: (SyncRecordKey) -> Bool = { _ in false }
    ) -> [SyncPendingChange] {
        let saves = entries.values.filter { $0.operation == .save && !holding($0.key) }.sorted { $0.key < $1.key }
        let deletes = entries.values.filter { $0.operation == .delete && !holdingDeletes($0.key) }.sorted { lhs, rhs in
            if lhs.key.type.uploadRank != rhs.key.type.uploadRank {
                return lhs.key.type.uploadRank > rhs.key.type.uploadRank
            }
            return lhs.key < rhs.key
        }
        return Array((saves + deletes).prefix(max(0, limit)))
    }

    /// The server accepted this change. Returns false (and keeps the entry)
    /// when the record changed again while the send was in flight.
    @discardableResult
    public mutating func markSent(_ change: SyncPendingChange) -> Bool {
        guard let current = entries[change.key], current.sequence == change.sequence else { return false }
        entries[change.key] = nil
        return true
    }

    /// Drops a change that must not be retried (the record is gone on the
    /// server, or this person may not change it).
    public mutating func discard(_ key: SyncRecordKey) {
        entries[key] = nil
    }

    /// A record arrived from the server that this device also changed.
    /// The caller merges; the entry stays so the merged result is sent.
    public func hasPendingSave(_ key: SyncRecordKey) -> Bool {
        entries[key]?.operation == .save
    }

    /// Keys currently queued for `operation`.
    public func keys(for operation: SyncPendingChange.Operation) -> [SyncRecordKey] {
        entries.values.filter { $0.operation == operation }.map(\.key)
    }

    /// Forget everything, for example after the person signs out of iCloud.
    public mutating func removeAll() {
        entries.removeAll()
        exitedWrites = nil
        withdrawnDeletes = nil
    }
}
