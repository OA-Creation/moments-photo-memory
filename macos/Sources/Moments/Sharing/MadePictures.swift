// high-risk: sharing: the only pictures that go into the zone of one more person
import Foundation
import MomentsCore

/// The pictures of this person's own photos that wait to go into the zone of
/// one more person, in a folder of that zone's own. The zone's coordinator
/// knows no other picture of this device: whatever lies in the common folder
/// is never sent there. Only `CloudSyncEngine.keepGuestPictures` writes here.
///
/// A file goes again once the zone has the picture, or the photo is not to go
/// there any more.
final class MadePictures {
    private let files: SharedPreviewFiles
    /// By file name, so that the disk is not asked for every photo in the library.
    private var known: [String: SyncRecord?]?

    init(zoneID: String, in common: SharedPreviewFiles) {
        files = SharedPreviewFiles(folder: common.madeFolder.appending(path: zoneID, directoryHint: .isDirectory))
    }

    private func name(_ photo: String) -> String { files.url(mediaID: photo).lastPathComponent }

    private func names() -> [String: SyncRecord?] {
        if let known { return known }
        let found = (try? FileManager.default.contentsOfDirectory(atPath: files.folder.path)) ?? []
        let names = Dictionary(uniqueKeysWithValues: found.map { ($0, SyncRecord?.none) })
        known = names
        return names
    }

    func url(of photo: String) -> URL? {
        let url = files.url(mediaID: photo)
        return SharedPreviewFiles.isNonEmptyFile(at: url) ? url : nil
    }

    /// The preview record of a picture that waits here.
    func record(of photo: String) -> SyncRecord? {
        guard let entry = names()[name(photo)] else { return nil }
        if let entry { return entry }
        guard let data = files.data(mediaID: photo), !data.isEmpty else { return nil }
        let asset = SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
        let record = SharedPreview.record(mediaID: photo, asset: asset, updatedAt: Date(timeIntervalSince1970: 0))
        known?[name(photo)] = .some(record)
        return record
    }

    func write(_ data: Data, of photo: String) throws {
        _ = try files.write(data, mediaID: photo)
        _ = names()
        known?.updateValue(nil, forKey: name(photo))
    }

    /// Removes every picture but those of `photos`.
    func keepOnly(_ photos: Set<String>) throws {
        let here = names()
        guard !here.isEmpty else { return }
        let kept = Set(photos.map { name($0) })
        for file in here.keys where !kept.contains(file) {
            let url = files.folder.appending(path: file)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            known?.removeValue(forKey: file)
        }
    }

    /// The zone is over, and no engine runs that could still use its folder.
    static func remove(zoneID: String, in common: SharedPreviewFiles) throws {
        try MadePictures(zoneID: zoneID, in: common).removeAll()
    }

    func removeAll() throws {
        known = nil
        if FileManager.default.fileExists(atPath: files.folder.path) { try FileManager.default.removeItem(at: files.folder) }
    }
}
