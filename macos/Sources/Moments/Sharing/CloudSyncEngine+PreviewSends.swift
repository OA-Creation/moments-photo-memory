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
    ///
    /// The zone of one more person keeps the first picture it has, whoever's:
    /// one that arrived while a save waited must not be replaced by it.
    func keepsItsPreview(_ key: SyncRecordKey, in slot: ZoneSlot) -> Bool {
        if slot.guest != nil { return key.type == .previewAsset && slot.state.hasBase(for: key) }
        guard key.type == .previewAsset, slot.kind == .partnerShared, slot.state.hasBase(for: key),
              let photo = SwiftDataSyncStore.mediaID(previewID: key.id), !SharedPreview.isOnDemandMediaKey(photo) else { return false }
        guard let zones = slot.state.base(for: SyncRecordKey(.mediaItem, photo)) else { return true }
        return accounts.role(of: zones.string("ownerAccountID")) != .me
    }

    enum Arrival { case take, setAside, leave }

    /// What a preview that arrives in today's zone does to the file here. The
    /// photo of this person, or of one more person, takes only a picture of
    /// that same person's photo. Until the zone's photo is known, it waits.
    func arrival(of photo: String, in slot: ZoneSlot) -> Arrival {
        let key = SyncRecordKey(.mediaItem, photo)
        guard slot.kind == .partnerShared, !SharedPreview.isOnDemandMediaKey(photo),
              let photoHere = store.record(for: key) else { return .take }
        let here = photoHere.string("ownerAccountID")
        guard accounts.role(of: here) != .partner else { return .take }
        guard let zones = slot.state.base(for: key) else { return .setAside }
        let owner = zones.string("ownerAccountID")
        let isSame = accounts.role(of: here) == .me ? accounts.role(of: owner) == .me : owner == here
        return isSame ? .take : .leave
    }

    private var waitingShared: SharedPreviewFiles { ZonePictures(zoneID: SyncStateStore.defaultZoneName, in: previews).aside }

    func setAside(_ data: Data, of photo: String) throws { _ = try waitingShared.write(data, mediaID: photo) }

    /// The zone's photo is known now: its picture is taken, as if both had
    /// come together, so this device has nothing newer to send; or it goes.
    func settleWaitingPreviews(of photos: Set<String>) {
        guard let slot = sharedSlot, FileManager.default.fileExists(atPath: waitingShared.folder.path) else { return }
        for photo in photos {
            guard let data = waitingShared.data(mediaID: photo) else { continue }
            let answer = arrival(of: photo, in: slot)
            if answer == .setAside { continue }
            let zones = slot.state.base(for: SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: photo)))
            if answer == .take, case .asset(let ref)? = zones?["preview"], ref.sha256 == SharedPreview.sha256(data) {
                do {
                    _ = try previews.write(data, mediaID: photo)
                    verifiedPreviewReadyMediaIDs.remove(photo)
                    batchWrittenPreviewMediaIDs.insert(photo)
                } catch {
                    noteLocalFailure(error)
                    continue
                }
            }
            waitingShared.remove(mediaID: photo)
        }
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
