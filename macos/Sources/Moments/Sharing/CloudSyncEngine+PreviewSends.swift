// high-risk: sharing: in today's shared zone the picture of somebody else's photo stays theirs
import CloudKit
import Foundation
import MomentsCore

/// Two people who imported the same file have a photo with the same ID, and
/// the zone holds one preview for both. It belongs to whoever's photo the
/// zone holds; the other one's picture neither replaces it nor is replaced by it.
extension CloudSyncEngine {
    /// Whether the zone's preview is, or may be, of somebody else's photo. A
    /// zone with a preview but no photo known here has one that was left out,
    /// or not fetched yet. Without a preview known here the save is a new
    /// one: where the zone has one after all, the server refuses it, and the
    /// zone's photo is known the next time.
    func keepsItsPreview(_ key: SyncRecordKey, in slot: ZoneSlot) -> Bool {
        guard key.type == .previewAsset, slot.kind == .partnerShared, slot.state.hasBase(for: key),
              let photo = SwiftDataSyncStore.mediaID(previewID: key.id), !SharedPreview.isOnDemandMediaKey(photo) else { return false }
        guard let zones = slot.state.base(for: SyncRecordKey(.mediaItem, photo)) else { return true }
        return accounts.role(of: zones.string("ownerAccountID")) != .me
    }

    /// Whether a preview that arrives in `slot` leaves the file here alone:
    /// the photo here is this person's and the zone's is not known to be.
    func leavesOwnPicture(of photo: String, in slot: ZoneSlot) -> Bool {
        let key = SyncRecordKey(.mediaItem, photo)
        guard slot.kind == .partnerShared, !SharedPreview.isOnDemandMediaKey(photo),
              SharedPreviewFiles.isNonEmptyFile(at: previews.url(mediaID: photo)),
              let mine = store.record(for: key), accounts.role(of: mine.string("ownerAccountID")) == .me else { return false }
        guard let zones = slot.state.base(for: key) else { return true }
        return accounts.role(of: zones.string("ownerAccountID")) != .me
    }

    /// The record to send; nil refuses the save as a whole.
    func outgoingRecord(_ record: SyncRecord, name: String, systemFields: Data?, in slot: ZoneSlot) -> CKRecord? {
        if keepsItsPreview(record.key, in: slot) {
            slot.keptPreviews.insert(record.key)
            return nil
        }
        return CloudKitRecordCoding.ckRecord(
            from: record, space: slot.space, recordName: name, zoneID: slot.zoneID, systemFields: systemFields,
            currentAccountID: accounts.currentAccountID,
            assetFileByField: { fieldName, asset in self.resolveAssetFileURL(for: record, fieldName: fieldName, asset: asset) }
        )
    }

    /// What was refused is not queued again: the zone's own copy stands in
    /// for it for as long as the reason holds.
    func withKeptPreviews(_ records: [SyncRecord], keys: Set<SyncRecordKey>, in slot: ZoneSlot) -> [SyncRecord] {
        slot.keptPreviews = slot.keptPreviews.filter { keepsItsPreview($0, in: slot) }
        let kept = slot.keptPreviews.intersection(keys)
        guard !kept.isEmpty else { return records }
        return records.map { kept.contains($0.key) ? slot.state.base(for: $0.key) ?? $0 : $0 }
    }
}
