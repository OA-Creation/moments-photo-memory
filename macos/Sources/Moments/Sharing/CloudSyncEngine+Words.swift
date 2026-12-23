// high-risk: sharing: says which words are still on their way to the other person
import Foundation
import MomentsCore

extension CloudSyncEngine {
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
