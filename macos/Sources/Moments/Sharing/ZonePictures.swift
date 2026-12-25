// high-risk: sharing: the pictures one person's zone brought, apart from everything that is sent
import Foundation

/// The previews that the zone of one more person brought, in a folder of
/// that zone's own. Everything that is sent, to anyone, is read from the
/// common folder, so nothing in here can go out. The screens look here after
/// the common folder (``SharedPreviewFiles/shownURL(mediaID:)``).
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

    func removeAll() throws {
        if FileManager.default.fileExists(atPath: shown.folder.path) { try FileManager.default.removeItem(at: shown.folder) }
        SharedPreviewFiles.presence.clearCache()
    }
}
