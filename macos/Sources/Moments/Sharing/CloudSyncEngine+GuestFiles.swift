// high-risk: sharing: where the pictures of one more person's zone are written
import CloudKit
import Foundation
import MomentsCore

extension CloudSyncEngine {
    /// A file from the zone of one more person. It is never written outside
    /// that zone's own folder. What the zone holds is noted all the same.
    func storeGuestAsset(at url: URL, type: SyncRecordType, recordID: String, of record: CKRecord, slot: ZoneSlot, guest: GuestSlot) -> SyncAssetRef? {
        guard type == .previewAsset || type == .voiceMemory, let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let arrived = SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
        // A voice the library does not take (``takesVoice(_:of:slot:guest:)``).
        guard type == .previewAsset else { return arrived }
        let named: String? = CloudKitRecordCoding.stringField("mediaID", in: record, type: .previewAsset, space: slot.space)
        guard let photo = SwiftDataSyncStore.mediaID(previewID: recordID), named == photo,
              !SharedPreview.isOnDemandMediaKey(photo) else { return arrived }
        do {
            try guest.pictures?.write(data, mediaID: photo, isShown: guest.local.isOthersPhotoHere(photo))
            guest.changedPictures.insert(photo)
            return arrived
        } catch {
            assetWriteFailedInBatch = true
            noteLocalFailure(error, applying: true)
            return nil
        }
    }

    /// Whether a voice memory's file may be written. Files are kept by the
    /// voice memory's ID, whoever sent them, so the library is asked first: it
    /// takes only words of the two people of this zone, never one under an ID
    /// that somebody else's already has.
    func takesVoice(_ recordID: String, of record: CKRecord, slot: ZoneSlot, guest: GuestSlot) -> Bool {
        guard isVoiceMemoriesEnabled,
              var incoming = CloudKitRecordCoding.syncRecord(from: record, expectedSpace: slot.space, storeAsset: { _, _, _ in nil })
        else { return false }
        incoming.id = recordID
        incoming.fields[SyncSchema.idField] = nil
        return guest.local.takes(guest.accounts.fromWire(incoming))
    }

    /// Shows the pictures of the photos that just came, and puts aside those
    /// whose photo is somebody else's. Call once the photos are in the library.
    func settleGuestPictures(of photos: Set<String>) {
        guard !photos.isEmpty else { return }
        for slot in slots {
            guard let guest = slot.guest else { continue }
            settle(photos, of: guest) { guest.local.isOthersPhotoHere($0) }
        }
        announceGuestPictures()
    }

    /// The same for all the zone holds, also for photos that left.
    func settleGuestPictures(in slot: ZoneSlot, records: [SyncRecord]) {
        guard let guest = slot.guest, guest.pictures != nil else { return }
        let held = photosWithPreview(in: slot)
        dropPicturesNotInZone(slot, guest, held: held)
        guard !held.isEmpty else { return }
        let theirs = Set(records.lazy.filter { $0.type == .mediaItem && guest.local.isOthersPhoto($0) }.map(\.id))
        settle(held, of: guest) { theirs.contains($0) }
        announceGuestPictures()
    }

    /// A picture can leave the zone without this device hearing of it in so many
    /// words: a lost answer, or another device that was faster. Only once the
    /// zone was read to its end is it known what it holds.
    private func dropPicturesNotInZone(_ slot: ZoneSlot, _ guest: GuestSlot, held: Set<String>) {
        guard let pictures = guest.pictures, !slot.isShut, !slot.owesRead, slot.coordinator.zoneIsComplete,
              !slot.state.isCatchingUpAfterRestore, !libraryOwesASave else { return }
        do { try pictures.keepOnly(held) } catch { noteLocalFailure(error) }
    }

    private func photosWithPreview(in slot: ZoneSlot) -> Set<String> {
        Set(slot.state.allBaseKeys().compactMap { (key: SyncRecordKey) -> String? in
            key.type == .previewAsset ? SwiftDataSyncStore.mediaID(previewID: key.id) : nil
        })
    }

    /// The zone is forgotten, and its files with it, also those that wait to be
    /// sent. Before its state goes, which knows what the files were.
    func removeGuestPictures(of slot: ZoneSlot) {
        guard let guest = slot.guest else { return }
        guestPictures.wanted[slot.zoneID] = nil
        guest.changedPictures.formUnion(photosWithPreview(in: slot))
        do { try guest.pictures?.removeAll() } catch { noteLocalFailure(error) }
        do { try guest.made?.removeAll() } catch { noteLocalFailure(error) }
        announceGuestPictures(of: [slot])
    }

    /// This device took a picture out of the zone: its file goes as well, as it
    /// does when another device took it out.
    func forgetGuestPicture(_ key: SyncRecordKey, in slot: ZoneSlot) {
        guard let guest = slot.guest, key.type == .previewAsset, let photo = SwiftDataSyncStore.mediaID(previewID: key.id) else { return }
        guest.local.applyDeletion(key)
        guest.changedPictures.insert(photo)
    }

    private func settle(_ photos: Set<String>, of guest: GuestSlot, isShown: (String) -> Bool) {
        guard let pictures = guest.pictures else { return }
        for photo in photos {
            do {
                if try pictures.settle(mediaID: photo, isShown: isShown(photo)) { guest.changedPictures.insert(photo) }
            } catch {
                // Tried again in the next pass.
                noteLocalFailure(error)
            }
        }
    }

    /// The thumbnails look at these pictures again. The store never knows of them.
    func announceGuestPictures(of changed: [ZoneSlot]? = nil) {
        var photos = Set<String>()
        for slot in changed ?? slots {
            guard let guest = slot.guest, !guest.changedPictures.isEmpty else { continue }
            photos.formUnion(guest.changedPictures)
            guest.changedPictures.removeAll()
        }
        guard !photos.isEmpty, previews.isStandardFolder else { return }
        let shown = photos.union(photos.map { ZonePictures.thumbnailID($0) })
        Task { @MainActor in
            await ThumbnailCache.shared.invalidatePreviews(for: shown)
        }
    }

    /// Films and moving pictures use the preview type under names of their
    /// own. No app puts them into a guest zone, so nothing is taken from one.
    func isFilmOrMotion(_ record: CKRecord) -> Bool {
        guard slotsByZoneID[record.recordID.zoneID]?.guest != nil, record.recordType == SyncRecordType.previewAsset.rawValue else { return false }
        let name: String? = CloudKitRecordCoding.stringField("mediaID", in: record, type: .previewAsset, space: .shared)
        return name.map { SharedPreview.isOnDemandMediaKey($0) } ?? false
    }
}
