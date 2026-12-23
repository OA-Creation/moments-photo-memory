// high-risk: sharing: says when changes wait because this device's disk refuses a write
import CloudKit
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

    /// Logs each kind of failed record in a send once, by record type and
    /// CloudKit error code only (never a record name or field), so a send
    /// that keeps failing says which records fail and why.
    static func logFailedRecords(
        saves: [(recordType: String, code: CKError.Code)],
        deletes: [(recordType: String, code: CKError.Code)]
    ) {
        for (failures, deleting) in [(saves, false), (deletes, true)] {
            var counts: [String: Int] = [:]
            var kinds: [(recordType: String, code: CKError.Code)] = []
            for failure in failures {
                let key = "\(failure.recordType)/\(failure.code.rawValue)"
                if counts[key] == nil { kinds.append(failure) }
                counts[key, default: 0] += 1
            }
            for kind in kinds {
                let count = counts["\(kind.recordType)/\(kind.code.rawValue)"] ?? 1
                if deleting {
                    MomentsLog.error(.sharing, "send-delete-failed", error: CKError(kind.code), id: kind.recordType, count: count)
                } else {
                    MomentsLog.error(.sharing, "send-save-failed", error: CKError(kind.code), id: kind.recordType, count: count)
                }
            }
        }
    }
}
