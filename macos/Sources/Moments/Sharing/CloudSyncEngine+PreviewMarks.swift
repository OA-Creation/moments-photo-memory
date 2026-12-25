// high-risk: sharing: another person's picture never goes out, and which zone keeps the picture it has
import CloudKit
import Foundation
import MomentsCore

/// The preview folder holds one file for each photo, whoever sent it. Each
/// file says whether it is another person's (``SharedPreviewFiles/Origin``),
/// and such a file never goes out: not into any zone, whoever owns the photo.
/// Its maker's devices send it. For a photo of this person's a picture is
/// made from their own file, and takes its place.
extension CloudSyncEngine {
    /// Whose picture `slot` brings. With a photo of this person's it is from
    /// another device of theirs. A zone may name a picture before its photo:
    /// that one is held as another's until the photo is there.
    func origin(of photo: String, in slot: ZoneSlot) -> SharedPreviewFiles.Origin {
        guard slot.kind == .partnerShared else { return .another }
        guard let zones = slot.state.base(for: SyncRecordKey(.mediaItem, photo)) else { return .undecided }
        return isMine(zones) ? .own : .another
    }

    /// A zone's copy of a photo that says it is this person's. One that names
    /// nobody does not count.
    func isMine(_ photo: SyncRecord) -> Bool {
        photo.string("ownerAccountID").map { accounts.role(of: $0) == .me } ?? false
    }

    /// `photo` has come from `slot`: a picture that came before it is known now.
    func settlePicture(of photo: SyncRecordKey, in slot: ZoneSlot) {
        guard photo.type == .mediaItem, slot.kind == .partnerShared,
              let zones = slot.state.base(for: photo), isMine(zones) else { return }
        previews.settleAsOwn(mediaID: photo.id)
    }

    /// Whether the zone keeps the preview it has, or goes without: the file
    /// here is another person's, or the zone has a picture from the photo's
    /// maker, who may have the same file as this person.
    func keepsItsPreview(_ key: SyncRecordKey, in slot: ZoneSlot) -> Bool {
        guard key.type == .previewAsset, let photo = SwiftDataSyncStore.mediaID(previewID: key.id),
              !SharedPreview.isOnDemandMediaKey(photo) else { return false }
        if previews.isFromAnother(mediaID: photo) { return true }
        guard slot.kind == .partnerShared, let zones = slot.state.base(for: SyncRecordKey(.mediaItem, photo)), !isMine(zones),
              case .asset(let picture)? = slot.state.base(for: key)?.fields["preview"] else { return false }
        return picture.byteCount > 0
    }

    /// The record to send; nil refuses the save as a whole.
    func outgoingRecord(_ record: SyncRecord, name: String, systemFields: Data?, in slot: ZoneSlot) -> CKRecord? {
        if keepsItsPreview(record.key, in: slot) {
            slot.keptPreviews.insert(record.key)
            return nil
        }
        // Sent without its file, a preview would empty the zone's.
        if record.type == .previewAsset, case .asset(let picture)? = record.fields["preview"],
           resolveAssetFileURL(for: record, fieldName: "preview", asset: picture) == nil { return nil }
        return CloudKitRecordCoding.ckRecord(
            from: record, space: slot.space, recordName: name, zoneID: slot.zoneID, systemFields: systemFields,
            currentAccountID: accounts.currentAccountID,
            assetFileByField: { fieldName, asset in self.resolveAssetFileURL(for: record, fieldName: fieldName, asset: asset) }
        )
    }

    /// What was refused is not queued again: the zone's own copy stands in for
    /// it, neither written nor deleted, for as long as the reason holds.
    func withKeptPreviews(_ records: [SyncRecord], keys: inout Set<SyncRecordKey>, in slot: ZoneSlot) -> [SyncRecord] {
        slot.keptPreviews = slot.keptPreviews.filter { keepsItsPreview($0, in: slot) }
        let kept = slot.keptPreviews.intersection(keys)
        guard !kept.isEmpty else { return records }
        var result = records.filter { !kept.contains($0.key) }
        for key in kept {
            if let base = slot.state.base(for: key) { result.append(base) } else { keys.remove(key) }
        }
        return result
    }
}
