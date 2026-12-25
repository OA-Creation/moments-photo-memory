// high-risk: sharing: debug builds only; tells the sharing lab what still waits to be sent
#if DEBUG
import Foundation
import MomentsCore

/// What one zone still has to send, for the sharing lab: kinds of record and
/// error codes only, never a record name, a field or an account.
struct LabUnsent: Equatable, Sendable {
    let zone: String
    /// "save MediaItem" → how many.
    let kinds: [String: Int]
}

extension CloudSyncEngine {
    func labUnsent() -> [LabUnsent] {
        slotsByZoneID.values.map { (slot: ZoneSlot) -> LabUnsent in
            var kinds: [String: Int] = [:]
            for key in slot.coordinator.pending.keys(for: .save) { kinds["save \(key.type.rawValue)", default: 0] += 1 }
            for key in slot.coordinator.pending.keys(for: .delete) { kinds["delete \(key.type.rawValue)", default: 0] += 1 }
            return LabUnsent(zone: Self.labName(of: slot.kind), kinds: kinds)
        }.sorted { $0.zone < $1.zone }
    }

    private static func labName(of kind: ZoneSlotKind) -> String {
        switch kind {
        case .own: "own"
        case .ownPreviews: "ownPreviews"
        case .partnerShared: "shared"
        case .circle: "circle"
        case .guest: "guest"
        }
    }

    /// `sync-failed` logs a partial failure as CKError 2 only; this adds a
    /// line for each code inside it.
    func labNoteFailure(_ error: any Error) {
        labLastFailure = DiagnosticSanitizer.errorChain(of: error)
        for inner in Self.labInnerFailures(of: error) {
            MomentsLog.error(.sharing, "sync-failed-inside", error: NSError(domain: inner.domain, code: inner.code), count: inner.count)
        }
    }

    static func labInnerFailures(of error: any Error) -> [(domain: String, code: Int, count: Int)] {
        let items = ((error as NSError).userInfo["CKPartialErrors"] as? [AnyHashable: Any])?.values
            .compactMap { (item: Any) -> (any Error)? in item as? any Error } ?? []
        let codes = items.map { (item: any Error) -> NSError in item as NSError }
        return Dictionary(grouping: codes) { "\($0.domain)/\($0.code)" }
            .sorted { $0.key < $1.key }
            .map { (domain: $0.value[0].domain, code: $0.value[0].code, count: $0.value.count) }
    }
}
#endif
