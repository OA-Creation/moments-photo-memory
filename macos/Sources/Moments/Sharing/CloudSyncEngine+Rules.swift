// high-risk: sharing: decides when a failed send is retried, when a zone is created and which zones are fetched
import CloudKit
import Foundation
import MomentsCore

/// The engine's rules that depend on nothing but what they are given.
extension CloudSyncEngine {
    enum SendFailureDisposition: Equatable, Sendable {
        case retry
        case halveBatchAndRetry
        case quotaExceeded
        case refuse
    }

    /// Classifies a `CKError.Code` from a record save/delete failure into
    /// retryable vs permanent refusal so transient transport/batch errors never
    /// silently drop local edits from `SyncPendingQueue`.
    nonisolated static func sendFailureDisposition(for code: CKError.Code) -> SendFailureDisposition {
        switch code {
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited,
             .zoneBusy, .notAuthenticated, .accountTemporarilyUnavailable, .operationCancelled,
             .serverResponseLost, .batchRequestFailed, .assetFileModified:
            return .retry
        case .limitExceeded:
            return .halveBatchAndRetry
        case .quotaExceeded:
            return .quotaExceeded
        default:
            return .refuse
        }
    }

    /// Whether a fetched change is this zone's share record. Its
    /// participants change when the partner joins or leaves.
    static func isShare(recordType: CKRecord.RecordType, zoneID: CKRecordZone.ID, of ours: CKRecordZone.ID) -> Bool {
        recordType == CKRecord.SystemType.share && zoneID == ours
    }

    /// Computes the `CKSyncEngine.FetchChangesOptions.Scope` for a fetch pass,
    /// always excluding `excludedZoneIDs` (such as `moments-own-previews`).
    static func fetchChangesScope(
        requested: CKSyncEngine.FetchChangesOptions.Scope,
        excludedZoneIDs: Set<CKRecordZone.ID>
    ) -> CKSyncEngine.FetchChangesOptions.Scope {
        guard !excludedZoneIDs.isEmpty else { return requested }
        switch requested {
        case .all:
            return .allExcluding(Array(excludedZoneIDs))
        case .allExcluding(let existing):
            return .allExcluding(Array(Set(existing).union(excludedZoneIDs)))
        case .zoneIDs(let ids):
            return .zoneIDs(ids.filter { !excludedZoneIDs.contains($0) })
        @unknown default:
            return .allExcluding(Array(excludedZoneIDs))
        }
    }

    /// Mac's test for a record the shared zone dropped while the own zone
    /// still holds it: a link on a photo (a tag on it, its row in a chapter)
    /// whose photo (and chapter) the shared zone still holds was deleted by
    /// someone; anything else may only have left the shared zone.
    nonisolated static func linkWasDeleted(_ record: SyncRecord, zoneHolds: (SyncRecordKey) -> Bool) -> Bool {
        func holds(_ type: SyncRecordType, _ field: String) -> Bool {
            guard let id = record.fields[field]?.stringValue else { return false }
            return zoneHolds(SyncRecordKey(type, id))
        }
        switch record.type {
        case .mediaTag:
            return holds(.mediaItem, "mediaID")
        case .userGroupItem:
            return holds(.mediaItem, "mediaID") && holds(.userGroup, "groupID")
        default:
            return false
        }
    }

    /// Whether `start()` should queue a save of a zone. Only on the private
    /// database, only when there is no saved engine state yet, never on a
    /// push-only iPhone, and never while a deletion of the zone is pending.
    static func shouldQueueZoneSave(
        scope: SyncDatabaseScope,
        hasSavedEngineState: Bool,
        zonePendingDeletion: Bool,
        phonePushOnly: Bool = false
    ) -> Bool {
        !phonePushOnly && scope == .privateDatabase && !hasSavedEngineState && !zonePendingDeletion
    }

    /// Q5 A: creates `moments-own` on `.zoneNotFound` for explicit non-partner
    /// `phonePushOnly` `pendingSaves` only.
    static func shouldCreateOwnZoneOnZoneNotFound(
        scope: SyncDatabaseScope,
        phonePushOnly: Bool,
        hasSavedBases: Bool,
        zonePendingDeletion: Bool,
        hasPendingSaves: Bool,
        isPartner: Bool = false
    ) -> Bool {
        scope == .privateDatabase
            && !hasSavedBases
            && !zonePendingDeletion
            && (!phonePushOnly || (!isPartner && hasPendingSaves))
    }
}
