// high-risk: sharing: the pictures one person's zone brought, apart from everything that is sent
import Foundation
import os

/// The previews that the zone of one more person brought, in a folder of
/// that zone's own. Whatever sends, saves or hands on a picture reads the
/// common folder and never learns of this one; only screens ask for it, with
/// ``urlForScreensOnly(mediaID:in:)``.
///
/// A file is only shown while the photo in the library is the other person's.
/// Until then, and after the photo left, it lies aside.
struct ZonePictures {
    let shown: SharedPreviewFiles
    let aside: SharedPreviewFiles

    init(zoneID: String, in common: SharedPreviewFiles) {
        let folder = common.zonesFolder.appending(path: zoneID, directoryHint: .isDirectory)
        shown = SharedPreviewFiles(folder: folder)
        aside = SharedPreviewFiles(folder: folder.appending(path: "aside", directoryHint: .isDirectory))
    }

    func write(_ data: Data, mediaID: String, isShown: Bool) throws {
        _ = try (isShown ? shown : aside).write(data, mediaID: mediaID)
        (isShown ? aside : shown).remove(mediaID: mediaID)
    }

    /// Puts the file where it belongs now. True when that changed something.
    func settle(mediaID: String, isShown: Bool) throws -> Bool {
        let from = isShown ? aside : shown, to = isShown ? shown : aside
        guard let data = from.data(mediaID: mediaID) else { return false }
        _ = try to.write(data, mediaID: mediaID)
        from.remove(mediaID: mediaID)
        return true
    }

    func remove(mediaID: String) {
        shown.remove(mediaID: mediaID)
        aside.remove(mediaID: mediaID)
    }

    /// Removes every picture but those of `photos`.
    func keepOnly(_ photos: Set<String>) throws {
        let kept = Set(photos.map { shown.url(mediaID: $0).lastPathComponent })
        for files in [shown, aside] {
            let here = (try? FileManager.default.contentsOfDirectory(atPath: files.folder.path)) ?? []
            for name in here where name.hasSuffix(".jpg") && !kept.contains(name) {
                try FileManager.default.removeItem(at: files.folder.appending(path: name))
                SharedPreviewFiles.presence.clearCache()
            }
        }
    }

    /// The zone is over, and no engine runs that could still use its folder.
    static func remove(zoneID: String, in common: SharedPreviewFiles) throws {
        try ZonePictures(zoneID: zoneID, in: common).removeAll()
    }

    /// Pictures of photos that left the library, from zones that are over but
    /// whose folder stays for the photos that stay. Not from one that runs: it
    /// may still have a picture whose photo did not come yet.
    static func remove(_ photos: Set<String>, zoneIDs: Set<String>, in common: SharedPreviewFiles) {
        for zone in zoneIDs {
            let pictures = ZonePictures(zoneID: zone, in: common)
            for photo in photos { pictures.remove(mediaID: photo) }
        }
    }

    func removeAll() throws {
        if FileManager.default.fileExists(atPath: shown.folder.path) { try FileManager.default.removeItem(at: shown.folder) }
        SharedPreviewFiles.presence.clearCache()
    }
}

// MARK: For screens only

/// A picture found here may be drawn on this device's screen and nothing else:
/// not sent, not given to an AI, not saved to Photos, not exported.
/// `tests/test_zone_picture_callers.py` lists the files that may ask.
extension ZonePictures {
    static func urlForScreensOnly(mediaID: String, in common: SharedPreviewFiles? = .standard) -> URL? {
        guard let common, !SharedPreview.isOnDemandMediaKey(mediaID),
              let zones = try? FileManager.default.contentsOfDirectory(at: common.zonesFolder, includingPropertiesForKeys: nil) else { return nil }
        return zones.lazy.map { SharedPreviewFiles(folder: $0).url(mediaID: mediaID) }
            .first { SharedPreviewFiles.isReadableImageFile(at: $0) }
    }

    /// For the photo of somebody else; one's own never borrows a picture.
    static func urlForScreensOnly(_ item: MediaItem) -> URL? {
        guard SyncModelCoding.isFromZone(item), !SyncModelCoding.isOwnPhoto(item) else { return nil }
        return urlForScreensOnly(mediaID: item.id)
    }

    /// The thumbnail cache keeps these pictures under an ID of their own, so
    /// that a thumbnail made for a screen is never found by anything else.
    static func thumbnailID(_ mediaID: String) -> String { thumbnailPrefix + mediaID }
    static let thumbnailPrefix = "zone-picture:"

    /// Whether any was asked for since launch: without guests, nothing looks twice.
    static let isInUse = OSAllocatedUnfairLock(initialState: false)
}

extension ThumbnailSource {
    /// This source, or the zone's picture where the photo has none otherwise.
    static func forScreensOnly(_ source: ThumbnailSource) -> ThumbnailSource {
        guard source.isSyncedPhoto, !source.isOwnPhoto, source.sharedPreview == nil,
              source.photosLocalIdentifier == nil, source.bookmark == nil,
              let picture = ZonePictures.urlForScreensOnly(mediaID: source.id) else { return source }
        ZonePictures.isInUse.withLock { $0 = true }
        return ThumbnailSource(id: ZonePictures.thumbnailID(source.id), sharedPreview: picture, isSyncedPhoto: true, isOwnPhoto: false)
    }
}
