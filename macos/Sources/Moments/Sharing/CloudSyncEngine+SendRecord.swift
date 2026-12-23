// high-risk: sharing: says when changes wait because this device's disk refuses a write
import Foundation
import MomentsCore

extension CloudSyncEngine {
    /// After each batch asked for: the page says when changes wait because
    /// what must be on disk first could not be written, the app tries again
    /// by itself, and both end once that write goes through.
    func noteSendRecord(for slot: ZoneSlot) {
        let error = slot.coordinator.sendBlockedByDisk
        let code = error.map { DiagnosticSanitizer.errorChain(of: $0) }
        guard slot.troubles.sendRecord(blocked: error != nil, code: code) else { return }
        if let error {
            MomentsLog.error(.sharing, "send-record-not-written", error: error, count: slot.coordinator.pending.count)
        }
        publish(slot: slot)
    }
}
