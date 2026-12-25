// high-risk: sharing: makes the pictures that go into the zone of one more person
import CloudKit
import Foundation
import MomentsCore
import SwiftData

/// Making the pictures for guest zones, one after the other.
struct GuestPictureWork {
    /// Per zone, the photos that lack a picture there and may have one.
    var wanted: [CKRecordZone.ID: Set<String>] = [:]
    var task: Task<Void, Never>?
    /// Zones of somebody else that got pictures in this run. What may be in
    /// such a zone is worked out only by a pass, so one more is asked for.
    var owePass: Set<CKRecordZone.ID> = []
    /// Brings a preview from the own zone, for a photo whose original is not
    /// on this device. The zone is written by this person's devices only.
    var fetchFromOwnZone: (@Sendable (String) async -> Data?)?
    /// Photos without a picture anywhere so far, and when to ask again.
    var askAgain: [String: Date] = [:]
    static let batchSize = 20
    static let wait: TimeInterval = 600
}

extension CloudSyncEngine {
    /// Where the picture of a photo comes from if its original is not here.
    /// Without this, only what can be made from an original goes to a guest.
    func setOwnPreviewFetch(_ fetch: (@Sendable (String) async -> Data?)?) {
        guestPictures.fetchFromOwnZone = fetch
        guestPictures.askAgain.removeAll()
    }

    /// Whether the picture of this photo is certainly this person's. A photo
    /// kept from somebody's daily moment counts as one's own, but its picture
    /// is theirs.
    private static func hasOwnPicture(_ item: MediaItem) -> Bool {
        SyncModelCoding.isOwnPhoto(item) && item.dailySourceJSON == nil && item.deletedAt == nil
            && !SharedPreview.isOnDemandMediaKey(item.id)
    }

    /// Works out which photos of `photos`, all that the zone may hold, still
    /// need a picture there, and removes the others' files.
    func chooseGuestPictures(for slot: ZoneSlot, _ guest: GuestSlot, photos: Set<String>) {
        guard let made = guest.made else { return }
        let lacking = photos.filter { (photo: String) -> Bool in
            guard !slot.state.hasBase(for: SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: photo))) else { return false }
            // The guest has the same file: the picture there is theirs to add.
            let zones = slot.state.base(for: SyncRecordKey(.mediaItem, photo))
            return zones.map { guest.accounts.role(of: $0.string("ownerAccountID")) == .me } ?? true
        }
        let items = ChunkedFetch.items(withIDs: lacking, context: store.context)
        let wanted = Set(items.filter(Self.hasOwnPicture).map(\.id))
        guestPictures.wanted[slot.zoneID] = wanted
        do { try made.keepOnly(wanted) } catch { noteLocalFailure(error) }
    }

    private func mayTake(_ photo: String, in slot: ZoneSlot) -> Bool {
        guard let guest = slot.guest, guest.made != nil, !guest.owesScope, !slot.isShut else { return false }
        return guestPictures.wanted[slot.zoneID]?.contains(photo) == true
    }

    /// Starts making what is wanted and not here yet. One run at a time; what
    /// comes up meanwhile is found in the next pass.
    func makeGuestPictures() {
        guard !forgotten, guestPictures.task == nil, !guestPictures.wanted.isEmpty else { return }
        let missing = photosToMake()
        guard !missing.isEmpty else { return }
        let sources = ChunkedFetch.items(withIDs: missing, context: store.context)
            .sorted { ($0.captureDate ?? .distantPast, $0.id) > ($1.captureDate ?? .distantPast, $1.id) }
            .map { (item: MediaItem) -> SharedPreviewProducer.Source in
                SharedPreviewProducer.Source(
                    mediaID: item.id, photosLocalIdentifier: item.photosLocalIdentifier, bookmark: item.originalBookmarkData,
                    pixelWidth: item.width, pixelHeight: item.height)
            }
        let fetch = guestPictures.fetchFromOwnZone
        guestPictures.task = Task { [weak self] in
            for start in stride(from: 0, to: sources.count, by: GuestPictureWork.batchSize) {
                var made: [String: Data] = [:]
                var without = Set<String>()
                for source in sources[start..<min(start + GuestPictureWork.batchSize, sources.count)] {
                    guard !Task.isCancelled else { return }
                    var data = await SharedPreviewProducer.render(source)
                    if data == nil, let fetch { data = await fetch(source.mediaID) }
                    if let data, !data.isEmpty { made[source.mediaID] = data } else { without.insert(source.mediaID) }
                }
                guard !Task.isCancelled, let self else { return }
                await self.keepGuestPictures(made, without: without)
            }
            await self?.guestPicturesDone()
        }
    }

    private func photosToMake() -> Set<String> {
        let now = Date.now
        var missing = Set<String>()
        for slot in slots {
            guard let made = slot.guest?.made, let wanted = guestPictures.wanted[slot.zoneID] else { continue }
            missing.formUnion(wanted.filter { mayTake($0, in: slot) && made.record(of: $0) == nil })
        }
        return missing.filter { (photo: String) -> Bool in !(guestPictures.askAgain[photo].map { $0 > now } ?? false) }
    }

    private func guestPicturesDone() {
        // A cancelled run must not end the one after it.
        guard !Task.isCancelled else { return }
        guestPictures.task = nil
        for slot in slots where guestPictures.owePass.contains(slot.zoneID) { slot.guest?.owesScope = true }
        guestPictures.owePass.removeAll()
        scheduleOwnZoneRead()
    }

    /// The one place that writes into ``MadePictures``. Everything may have
    /// changed while the pictures were made, so each photo is asked about anew.
    private func keepGuestPictures(_ pictures: [String: Data], without: Set<String>) {
        // Cancelled together with the task, but that may have come too late.
        guard !forgotten, !Task.isCancelled else { return }
        for photo in without { guestPictures.askAgain[photo] = Date.now.addingTimeInterval(GuestPictureWork.wait) }
        let own = Set(ChunkedFetch.items(withIDs: Set(pictures.keys), context: store.context).filter(Self.hasOwnPicture).map(\.id))
        for slot in slots {
            guard let made = slot.guest?.made else { continue }
            var written: [String] = []
            for photo in own.sorted() where mayTake(photo, in: slot) {
                guard let data = pictures[photo], made.record(of: photo) == nil else { continue }
                do {
                    try made.write(data, of: photo)
                    written.append(photo)
                } catch {
                    noteLocalFailure(error)
                }
            }
            guard !written.isEmpty else { continue }
            for photo in written {
                slot.coordinator.localRecordChanged(SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: photo)))
            }
            if scope == .sharedDatabase { guestPictures.owePass.insert(slot.zoneID) }
            // The library first: what a zone's state says on disk must never
            // be ahead of it, or a record not saved here looks deleted.
            _ = saveLocal()
            publish(slot: slot)
            mirrorPendingIntoEngine(for: slot)
        }
    }

    /// Nothing more is written after this: what still runs is asked in vain.
    func cancelGuestPictures() {
        guestPictures.task?.cancel()
        guestPictures.task = nil
        guestPictures.wanted.removeAll()
        guestPictures.owePass.removeAll()
        // A Mac's next pass chooses anew; the iPhone's only where one is owed.
        noteOwnZoneChanged()
    }

    /// True when it waited. What was made is then ready to be sent.
    @discardableResult
    func waitForGuestPictures() async -> Bool {
        guard let task = guestPictures.task else { return false }
        await task.value
        return true
    }

    /// The record to send; nil refuses the save as a whole. A guest zone gets
    /// a picture only from ``MadePictures``, and only while it has none: one
    /// that arrived while the save waited is not replaced.
    func outgoingRecord(_ record: SyncRecord, name: String, systemFields: Data?, in slot: ZoneSlot) -> CKRecord? {
        var picture: URL?
        if let guest = slot.guest, record.type == .previewAsset {
            guard !slot.state.hasBase(for: record.key), let photo = SwiftDataSyncStore.mediaID(previewID: record.id),
                  let url = guest.made?.url(of: photo) else { return nil }
            picture = url
        }
        return CloudKitRecordCoding.ckRecord(
            from: record, space: slot.space, recordName: name, zoneID: slot.zoneID, systemFields: systemFields,
            currentAccountID: accounts.currentAccountID,
            assetFileByField: { fieldName, asset in
                picture ?? self.resolveAssetFileURL(for: record, fieldName: fieldName, asset: asset)
            }
        )
    }
}
