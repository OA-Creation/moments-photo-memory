// high-risk: sharing: says which words are still on their way to the other person
import Foundation
import MomentsCore

extension CloudSyncEngine {
    /// What a zone still has to send, for its status: words still being written
    /// are counted apart, as nothing is wrong with them.
    func notePending(_ slot: ZoneSlot) {
        let written = slot.coordinator.savesBeingWritten()
        slot.status.pendingCount = slot.coordinator.pending.count - written.count
        slot.status.beingWrittenCount = written.count
        slot.status.pendingMemoryIDs = pendingIDs(.memory, in: slot).subtracting(written.map(\.id))
        slot.status.pendingCommentIDs = pendingIDs(.comment, in: slot)
    }

    /// The records of one type a zone still has to send.
    func pendingIDs(_ type: SyncRecordType, in slot: ZoneSlot) -> Set<String> {
        Set(slot.coordinator.pending.keys(for: .save).filter { $0.type == type }.map(\.id))
    }

    /// iCloud confirmed this record in a zone other people read. The
    /// person's own zone does not count.
    func hasDelivered(_ key: SyncRecordKey) -> Bool {
        slotsByZoneID.values.contains { ($0.space == .shared || $0.space == .circle) && $0.state.hasBase(for: key) }
    }
}
