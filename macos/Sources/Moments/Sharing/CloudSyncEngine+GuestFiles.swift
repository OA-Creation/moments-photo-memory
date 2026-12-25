// high-risk: sharing: whose picture or voice file came from a zone, before it is written
import CloudKit
import Foundation
import MomentsCore

/// Files are kept by the photo's or the voice memory's ID, whoever sent them.
/// So whose file it is, is asked before it is written: else one person's
/// picture could replace the owner's, and go on from there to someone else.
extension CloudSyncEngine {
    enum IncomingFile {
        case write
        /// Not written now. What the zone holds is noted all the same; nil
        /// where that cannot be told.
        case leave(SyncAssetRef?)
    }

    func incomingFile(at url: URL, type: SyncRecordType, recordID: String, of record: CKRecord, slot: ZoneSlot) -> IncomingFile {
        if let guest = slot.guest {
            switch type {
            case .previewAsset: return guestPreview(at: url, recordID: recordID, of: record, slot: slot, guest: guest)
            case .voiceMemory: return guestVoice(at: url, recordID: recordID, of: record, slot: slot, guest: guest)
            default: return .leave(nil)
            }
        }
        // Without a guest `moments-shared` goes on as before.
        guard type == .previewAsset || type == .voiceMemory, let view = slot.partnerView, view.guests != KnownGuests.none else { return .write }
        let photo: String? = type == .previewAsset
            ? SwiftDataSyncStore.mediaID(previewID: recordID)
            : CloudKitRecordCoding.stringField("mediaID", in: record, type: type, space: slot.space)
        guard let photo, !SharedPreview.isOnDemandMediaKey(photo) else { return .write }
        let key = SyncRecordKey(.mediaItem, photo)
        guard let known = store.record(for: key) else { return .write }
        // The same question as for records: what is hidden from the zone is
        // not written by it either.
        // The view answers with the zone's copy where a guest and the partner
        // have the same file, so a guest's photo is asked for by its maker.
        let maker: String? = known.string("ownerAccountID")
        let isGuests: Bool = maker.map { view.guests.accountIDs.contains($0) } ?? false
        let isHidden: Bool = isGuests || view.record(for: key) == nil
        // A picture of this person's photo may go to a guest. It is taken only
        // from this person's other devices: where the zone's photo is theirs too.
        let isMine: Bool = type == .previewAsset && accounts.role(of: maker) == .me
        let zonesIsMine: Bool = slot.state.base(for: key).map { accounts.role(of: $0.string("ownerAccountID")) == .me } ?? false
        guard isHidden || (isMine && !zonesIsMine) else { return .write }
        return .leave(Self.fileRef(at: url)?.ref)
    }

    private static func fileRef(at url: URL) -> (data: Data, ref: SyncAssetRef)? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return (data, SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0))
    }

    private func guestPreview(at url: URL, recordID: String, of record: CKRecord, slot: ZoneSlot, guest: GuestSlot) -> IncomingFile {
        guard let file = Self.fileRef(at: url) else { return .leave(nil) }
        let named: String? = CloudKitRecordCoding.stringField("mediaID", in: record, type: .previewAsset, space: slot.space)
        guard let photo = SwiftDataSyncStore.mediaID(previewID: recordID), named == photo,
              !SharedPreview.isOnDemandMediaKey(photo) else { return .leave(file.ref) }
        switch guest.local.previewAnswer(photo: photo) {
        case .write:
            guest.waiting.remove(mediaID: photo)
            return .write
        case .leave:
            guest.waiting.remove(mediaID: photo)
            return .leave(file.ref)
        case .wait:
            do {
                _ = try guest.waiting.write(file.data, mediaID: photo)
                dropReplacedPicture(of: photo, recordID: recordID, in: slot)
                return .leave(file.ref)
            } catch {
                assetWriteFailedInBatch = true
                noteLocalFailure(error, applying: true)
                return .leave(nil)
            }
        }
    }

    /// The photo is away and the zone has a newer picture of it. The older one
    /// goes from the common folder: once the zone's record is the newer one,
    /// nobody could tell any more whose the older one was.
    private func dropReplacedPicture(of photo: String, recordID: String, in slot: ZoneSlot) {
        let key = SyncRecordKey(.previewAsset, recordID)
        guard let old = Self.fileRef(at: previews.url(mediaID: photo)) else { return }
        func holds(_ zone: ZoneSlot) -> Bool {
            guard case .asset(let held)? = zone.state.base(for: key)?.fields["preview"] else { return false }
            return held.sha256 == old.ref.sha256
        }
        guard holds(slot), !slots.contains(where: { (other: ZoneSlot) -> Bool in other !== slot && holds(other) }) else { return }
        previews.remove(mediaID: photo)
        verifiedPreviewReadyMediaIDs.remove(photo)
    }

    private func guestVoice(at url: URL, recordID: String, of record: CKRecord, slot: ZoneSlot, guest: GuestSlot) -> IncomingFile {
        guard isVoiceMemoriesEnabled,
              var incoming = CloudKitRecordCoding.syncRecord(from: record, expectedSpace: slot.space, storeAsset: { _, _, _ in nil })
        else { return .leave(nil) }
        incoming.id = recordID
        incoming.fields[SyncSchema.idField] = nil
        if guest.local.takes(guest.accounts.fromWire(incoming)) { return .write }
        return .leave(Self.fileRef(at: url)?.ref)
    }

    /// Previews whose photo came after them: written now, or thrown away when
    /// the photo turned out to be somebody else's. Call once the photos of a
    /// batch are in the library.
    @discardableResult
    func settleWaitingPreviews() -> Set<String> {
        var written = Set<String>()
        for slot in slots {
            guard let guest = slot.guest,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: guest.waiting.folder.path), !names.isEmpty else { continue }
            var done = Set(names)
            for key in slot.state.allBaseKeys() where key.type == .previewAsset {
                guard let photo = SwiftDataSyncStore.mediaID(previewID: key.id) else { continue }
                let name: String = guest.waiting.url(mediaID: photo).lastPathComponent
                guard done.contains(name) else { continue }
                switch guest.local.previewAnswer(photo: photo) {
                case .wait: done.remove(name)
                case .leave: break
                case .write:
                    do {
                        let data = try Data(contentsOf: guest.waiting.url(mediaID: photo))
                        _ = try previews.write(data, mediaID: photo)
                        verifiedPreviewReadyMediaIDs.remove(photo)
                        written.insert(photo)
                    } catch {
                        // Kept for the next pass.
                        done.remove(name)
                        noteLocalFailure(error)
                    }
                }
            }
            for name in done {
                try? FileManager.default.removeItem(at: guest.waiting.folder.appending(path: name))
            }
        }
        batchWrittenPreviewMediaIDs.formUnion(written)
        return written
    }

    /// The picture of a photo of this person's is always made from their own
    /// file. Another person's stays in the common folder when their photo
    /// leaves, for its return; if this person imports the same file by then,
    /// it goes, and the stream makes a new one. Asked before anything is worked
    /// out to send, and before a batch changes what the zones hold.
    func dropOthersPicturesOfOwnPhotos() {
        guard slots.contains(where: { $0.guest != nil }) else { return }
        for slot in slots where slot.guest != nil || slot === sharedSlot {
            for key in slot.state.allBaseKeys() where key.type == .previewAsset {
                guard let photo = SwiftDataSyncStore.mediaID(previewID: key.id), !SharedPreview.isOnDemandMediaKey(photo) else { continue }
                let photoKey = SyncRecordKey(.mediaItem, photo)
                let zones: SyncRecord? = slot.state.base(for: photoKey)
                if let zones, accounts.role(of: zones.string("ownerAccountID")) == .me { continue }
                guard let mine = store.record(for: photoKey), accounts.role(of: mine.string("ownerAccountID")) == .me else {
                    remadePictures.remove(photo)
                    continue
                }
                guard !remadePictures.contains(photo), let file = Self.fileRef(at: previews.url(mediaID: photo)),
                      case .asset(let theirs)? = slot.state.base(for: key)?.fields["preview"], theirs.sha256 == file.ref.sha256 else { continue }
                // Once: the new one may have the same bytes.
                remadePictures.insert(photo)
                previews.remove(mediaID: photo)
                verifiedPreviewReadyMediaIDs.remove(photo)
                store.refreshPreviews(mediaIDs: [photo])
            }
        }
    }

    // MARK: One preview stream for all zones

    /// The photos the zone may hold; nil for a zone the stream has nothing to do with.
    func previewPhotos(of slot: ZoneSlot) -> Set<String>? {
        guard !slot.phonePushOnly else { return nil }
        return slot === sharedSlot ? latestSharedMediaIDs : slot.guest?.previewPhotos
    }

    /// What any zone still wants. Without a guest zone, what `moments-shared` wants.
    var wantedPreviewIDs: Set<String> {
        slots.reduce(into: latestSharedMediaIDs) { (all: inout Set<String>, slot: ZoneSlot) in
            if let guest = slot.guest { all.formUnion(guest.previewPhotos) }
        }
    }

    /// Previews to make for guest zones too, each photo once.
    func addingGuestSources(to sources: [SharedPreviewProducer.Source]) -> [SharedPreviewProducer.Source] {
        var all = sources
        var known = Set(sources.map(\.mediaID))
        for slot in slots {
            guard let guest = slot.guest else { continue }
            for source in guest.missingPreviews where known.insert(source.mediaID).inserted { all.append(source) }
        }
        return all
    }

    /// Whether a preview just made has to go into the zone. A guest zone that
    /// may not send yet works it out itself in the next pass, and one that has
    /// a picture of the photo keeps it.
    func wantsPreview(_ key: SyncRecordKey, in slot: ZoneSlot) -> Bool {
        if slot.guest != nil, slot.holdsSends { return false }
        guard slot.state.hasBase(for: key), let base = slot.state.base(for: key) else { return true }
        let current: SyncRecord? = slot.guest?.local.record(for: key) ?? store.previewRecord(id: key.id)
        guard let current else { return true }
        return base.fields["preview"] != current.fields["preview"]
    }
}
