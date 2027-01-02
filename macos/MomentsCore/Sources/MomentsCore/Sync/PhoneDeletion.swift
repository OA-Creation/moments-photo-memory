// high-risk: sharing: which deletions made by hand on the iPhone still have to reach the zones
import Foundation

/// A record the person deleted by hand on the iPhone, as the library notes it
/// in the same save that deletes the record. The note is the only thing that
/// makes a missing record a deletion (``PhoneWriteRule``), and it stays until
/// every zone that can hold the record has the deletion in its saved queue.
public struct PhoneDeletion: Hashable, Sendable {
    public static let keyPrefix = "moments.phone.deleted."

    public let key: SyncRecordKey
    /// When. A record deleted again after it came back has a note of its own.
    public let at: Date

    public init(_ key: SyncRecordKey, at: Date) {
        self.key = key
        self.at = at
    }

    /// The name the library keeps the note under.
    public var storedKey: String { Self.storedKey(key) }

    public static func storedKey(_ key: SyncRecordKey) -> String { "\(keyPrefix)\(key.type.rawValue).\(key.id)" }

    public init?(storedKey: String, at: Date) {
        guard storedKey.hasPrefix(Self.keyPrefix) else { return nil }
        let name = storedKey.dropFirst(Self.keyPrefix.count)
        // No type has a dot in its name; an id may.
        guard let dot = name.firstIndex(of: "."), let type = SyncRecordType(rawValue: String(name[..<dot])) else { return nil }
        let id = String(name[name.index(after: dot)...])
        guard !id.isEmpty else { return nil }
        self.init(SyncRecordKey(type, id), at: at)
    }

    /// What came of handing notes to the zones of one engine.
    public struct Pass: Equatable, Sendable {
        /// The zones whose queue is on disk with the deletions in it.
        public var took: Set<SyncSpace> = []
        /// Records that are in the library again: nothing of them is deleted.
        public var here: Set<SyncRecordKey> = []

        public init() {}
    }

    /// Queues the deletions in each writer's zone and saves the queues. What
    /// may leave a zone is the write rule's decision, as for every deletion.
    /// A record that is here again takes a queued deletion back. Handing over
    /// the same notes twice changes nothing. Save the library before: a zone's
    /// state never gets ahead of it.
    public static func take(
        _ notes: Set<PhoneDeletion>,
        isHere: (SyncRecordKey) throws -> Bool,
        writers: [PhoneSyncWriter]
    ) throws -> Pass {
        var pass = Pass()
        guard !notes.isEmpty else { return pass }
        let keys = Set(notes.map(\.key))
        pass.here = try keys.filter(isHere)
        let gone = keys.subtracting(pass.here)
        for writer in writers {
            let coordinator = writer.coordinator
            let new = gone.filter { key in
                if let queued = coordinator.pending.pending(key) {
                    // One that is on its way keeps its place in the queue. One
                    // that only leaves with its chapter is not the person's.
                    return queued.operation != .delete || coordinator.authorizedZoneRemovals.contains(key)
                }
                // One that is gone from the zone already must not hold back
                // what rested on it.
                return coordinator.isInZone(key) || coordinator.inFlightSaveRecord(for: key) != nil
                    || coordinator.mayHaveSentFirstSave(key)
            }
            for key in new { coordinator.takeBackFirstSave(key) }
            let back = pass.here.filter {
                coordinator.pending.pending($0)?.operation == .delete && !coordinator.authorizedZoneRemovals.contains($0)
            }
            if !new.isEmpty || !back.isEmpty { writer.saved(back, deleted: new) }
            try coordinator.flush()
            pass.took.insert(coordinator.space)
        }
        return pass
    }

    /// The notes that have done their work.
    public static func settled(_ notes: Set<PhoneDeletion>, by passes: [Pass], hasShare: Bool) -> Set<PhoneDeletion> {
        let here = passes.reduce(into: Set<SyncRecordKey>()) { $0.formUnion($1.here) }
        let took = passes.reduce(into: Set<SyncSpace>()) { $0.formUnion($1.took) }
        let zones: Set<SyncSpace> = hasShare ? [.own, .shared] : [.own]
        return notes.filter { note in
            here.contains(note.key) || Set(note.key.type.spaces).intersection(zones).isSubset(of: took)
        }
    }
}
