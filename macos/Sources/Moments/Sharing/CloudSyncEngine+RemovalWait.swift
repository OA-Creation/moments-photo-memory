// high-risk: sharing: says how long removals from the share have waited
import Foundation
import MomentsCore

extension CloudSyncEngine {
    /// Before each status goes out: since when the oldest removal in the
    /// shared zone's queue has waited. Only reads the queue.
    func noteRemovals(_ slot: ZoneSlot) {
        guard slot.space == .shared else { return }
        slot.status.removalsSince = slot.removals.oldest(in: slot.coordinator.pending, now: .now)
    }
}
