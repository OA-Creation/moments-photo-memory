// high-risk: sharing: deletes what an ended share of somebody else's brought, and keeps this person's words
import Foundation
import MomentsCore
import SwiftData

extension EndedHostZone {
    /// Takes out of the library, in one save, what this zone brought and
    /// nobody else holds, and then the files. A second run finds the files a
    /// first one left. Returns what waits for another zone. The zone's own
    /// folder goes once nothing waits: until then a photo that stays may show
    /// a picture from it, and only those of the photos that go are taken out.
    @MainActor
    func remove(
        from container: ModelContainer,
        previews: SharedPreviewFiles? = SharedPreviewFiles.standard,
        voiceAudioRoot: URL? = VoiceAudioStore.shared.rootFolder,
        removeThumbnails: Bool = true,
        thumbnailCache: ThumbnailCache? = nil
    ) throws -> Set<SyncRecordKey> {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        // Deleting asks no account who somebody is.
        let accounts = SyncAccountMap(currentAccountID: "_ended-zone")
        let orphans = SyncOrphanLinks(file: nil)
        let store = SwiftDataSyncStore(context: context, accounts: accounts, orphans: orphans)
        let records: [SyncRecord] = try store.allRecordsWithoutPreviews()

        let photos: [MediaItem] = try context.fetch(FetchDescriptor<MediaItem>())
        var originals = Set<String>()
        var days: [String: String] = [:]
        // Now: a deleted row must not be read any more.
        let everyPhoto = Set(photos.map(\.id))
        for photo in photos {
            if !SyncModelCoding.isFromZone(photo) { originals.insert(photo.id) }
            days[photo.id] = PhotoNoteDay.key(for: photo)
        }
        let leaving: Leaving = self.leaving(records, originals: originals) { (record: SyncRecord) -> String? in days[record.id] }

        // A deleted photo takes its memories along, so those that stay are
        // taken off it first. They are linked again if it returns.
        for photo in photos where leaving.records.contains(SyncRecordKey(.mediaItem, photo.id)) {
            for memory in Array(photo.memories) where !leaving.records.contains(SyncRecordKey(.memory, memory.id)) {
                memory.mediaID = photo.id
                memory.mediaItem = nil
            }
        }
        let applier = SyncModelApplier(context: context, accounts: accounts, orphans: orphans)
        // What rests on a photo before the photo, and chapters last.
        func order(_ key: SyncRecordKey) -> Int { key.type == .trip ? 2 : key.type == .mediaItem ? 1 : 0 }
        for key in leaving.records.sorted(by: { (a: SyncRecordKey, b: SyncRecordKey) -> Bool in (order(a), a) < (order(b), b) }) {
            try applier.delete(key)
        }
        for key in leaving.mineAgain { try applier.delete(key) }
        let removedPhotos: Set<String> = Set(leaving.records.filter { $0.type == .mediaItem }.map(\.id))
        if !removedPhotos.isEmpty {
            for scan in try context.fetch(FetchDescriptor<FaceScanRecord>()) where removedPhotos.contains(scan.id) {
                context.delete(scan)
            }
        }
        try context.save()

        let removedVoices: Set<String> = Set(leaving.records.filter { $0.type == .voiceMemory }.map(\.id))
        let photoRows = everyPhoto.subtracting(removedPhotos)
        let voiceRows = Set(records.filter { $0.type == .voiceMemory }.map(\.id)).subtracting(removedVoices)
        let photoIDs: Set<String> = removedPhotos.union(photosWithoutRow(photoRows))
        let voiceIDs: Set<String> = removedVoices.union(voicesWithoutRow(voiceRows))
        for id in photoIDs { previews?.remove(mediaID: id) }
        if let previews { ZonePictures.remove(photoIDs.subtracting(photosPicturedElsewhere), in: previews) }
        if let voiceAudioRoot, !voiceIDs.isEmpty {
            VoiceAudioStore.removeAudioFiles(voiceIDs: Array(voiceIDs), bucket: nil, in: voiceAudioRoot)
        }
        let thumbnails: ThumbnailCache? = removeThumbnails ? thumbnailCache ?? ThumbnailCache.shared : nil
        thumbnails?.removeFiles(for: photoIDs.union(photoIDs.map { ZonePictures.thumbnailID($0) }))
        if leaving.waitsFor.isEmpty, let previews {
            // All of them: what the zone held may be forgotten by now, and a
            // photo from it may be this person's own again.
            thumbnails?.removeZonePictureFiles()
            // Thrown, so that the zone is not called cleared and this runs again.
            try ZonePictures.remove(zoneID: id, in: previews)
        }
        return leaving.waitsFor
    }
}
