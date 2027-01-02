// high-risk: sharing: which small copies show a photo as it was before it was edited in Apple Photos
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore

/// The app's memory of photos edited in Apple Photos (`EditedLook` has the
/// rules). An earlier copy counts as one to make again
/// (`SharedPreviewProducer.previewFileStatus`), so the next sync replaces it
/// and sends the new one. It stays in place until then: nothing goes missing,
/// and a failure half way is tried again.
///
/// One small file per edited photo in a folder beside the copies, so it lives
/// and moves with them. Never synced.
enum SharedPreviewLooks {
    typealias Picture = (image: CGImage, isCurrent: Bool)

    struct Edit: Sendable, Equatable {
        let mediaID: String
        let photosLocalIdentifier: String
        let width: Int
        let height: Int
        /// Edited in Photos and not back to the original.
        let hasAdjustments: Bool
        /// Photos said that the picture changed. While Moments was closed it
        /// only says that something did.
        let isNewPicture: Bool
    }

    static let folderName = "EditedLooks"

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        /// By the path of the copy.
        var looks: [String: EditedLook] = [:]
        var readFolders: Set<String> = []
        /// Edits this session by the path of the copy: a picture read from
        /// Photos before an edit must not be written after it.
        var edits: [String: Int] = [:]
        /// Checksums by path, reused while the file's size and date are the same.
        var checksums: [String: (size: Int, modified: Date, sha256: String)] = [:]
    }

    private static let state = State()

    // MARK: Edits

    /// Notes the edits that gave a photo another look, before Photos' changes
    /// count as followed. False when one could not be written down: followed
    /// again later. `load` reads a photo from Photos, without downloading.
    static func follow(
        _ edits: [Edit], in files: SharedPreviewFiles,
        load: @Sendable (Edit) async -> Picture? = { await SharedPreviewProducer.picture(inPhotos: $0.photosLocalIdentifier) }
    ) async -> Bool {
        var allKept = true
        for edit in edits {
            guard await hasNewLook(edit, in: files, load: load) else { continue }
            if !note(edit, in: files) { allKept = false }
        }
        return allKept
    }

    private static func hasNewLook(_ edit: Edit, in files: SharedPreviewFiles, load: @Sendable (Edit) async -> Picture?) async -> Bool {
        let url = files.url(mediaID: edit.mediaID)
        let (isKnown, checksum): (Bool, String?) = state.lock.withLock {
            readIfNeeded(url)
            return (state.looks[key(url)] != nil, Self.checksum(url))
        }
        let size = pixelSize(url)
        let otherShape = size.map { !EditedLook.sameShape($0.width, $0.height, edit.width, edit.height) } ?? false
        if otherShape { return true }
        guard edit.hasAdjustments || isKnown else {
            // Back to the original, or Photos updated a photo nobody edited.
            guard edit.isNewPicture else { return false }
            // Without a copy here only the one in iCloud could tell.
            guard checksum != nil else { return true }
            guard let now = await load(edit) else { return false }
            return showsAnother(now.image, than: url)
        }
        // Only the current picture can tell that nothing changed.
        guard !edit.isNewPicture, let checksum, let now = await load(edit), now.isCurrent else { return true }
        return SharedPreview.render(now.image)?.asset.sha256 != checksum
    }

    private static func note(_ edit: Edit, in files: SharedPreviewFiles) -> Bool {
        let url = files.url(mediaID: edit.mediaID)
        let path = key(url)
        let size = pixelSize(url)
        let isNewShape = size.map { !EditedLook.sameShape($0.width, $0.height, edit.width, edit.height) } ?? false
        let kept: Bool = state.lock.withLock {
            readIfNeeded(url)
            state.edits[path, default: 0] += 1
            var look = state.looks[path] ?? EditedLook(mediaID: edit.mediaID, width: edit.width, height: edit.height)
            look.edited(width: edit.width, height: edit.height, isNewShape: isNewShape)
            state.looks[path] = look
            return write(look, beside: url)
        }
        SharedPreviewFiles.presence.forget(mediaID: edit.mediaID)
        return kept
    }

    /// Whether the copy at `url` shows an earlier look. Every sync asks for
    /// every photo: `path` is its standardized path, and only the copy of an
    /// edited photo is read.
    static func isOld(at url: URL, path: String) -> Bool {
        state.lock.withLock {
            if !state.readFolders.contains((path as NSString).deletingLastPathComponent) { readIfNeeded(url) }
            guard let look = state.looks[path], let current = checksum(url) else { return false }
            return look.isOld(current)
        }
    }

    /// Whether a new copy is still to be made, also when there is none here.
    /// Until then nothing here may replace a copy in iCloud.
    static func isOwed(mediaID: String, in files: SharedPreviewFiles) -> Bool {
        let url = files.url(mediaID: mediaID)
        return state.lock.withLock {
            readIfNeeded(url)
            return state.looks[key(url)]?.owed == true
        }
    }

    // MARK: Making the new copy

    /// Ask before reading the picture from Photos, and hand it to `store`.
    static func editCount(mediaID: String, in files: SharedPreviewFiles) -> Int {
        let path = key(files.url(mediaID: mediaID))
        return state.lock.withLock { state.edits[path] ?? 0 }
    }

    /// Writes a copy just made, unless the photo was edited meanwhile or the
    /// picture may still be the one from before the edit.
    static func store(_ made: SharedPreview.Rendered, of picture: Picture, mediaID: String, in files: SharedPreviewFiles, editCount: Int) -> Bool {
        let url = files.url(mediaID: mediaID)
        let path = key(url)
        return state.lock.withLock {
            readIfNeeded(url)
            guard (state.edits[path] ?? 0) == editCount else { return false }
            if var look = state.looks[path] {
                let old = checksum(url)
                guard look.takes(
                    made.asset.sha256, width: made.asset.pixelWidth, height: made.asset.pixelHeight,
                    isCurrent: picture.isCurrent, replacing: old,
                    differs: old == nil ? nil : showsAnother(picture.image, than: url)
                ) else { return false }
                guard old == made.asset.sha256 || (try? files.write(made.data, mediaID: mediaID)) != nil else { return false }
                state.looks[path] = look
                _ = write(look, beside: url)
                return true
            }
            return (try? files.write(made.data, mediaID: mediaID)) != nil
        }
    }

    // MARK: The person's own zone

    /// The photos of `mediaIDs` whose new copy is here but not known to be in
    /// the own zone, which otherwise only asks whether a copy is there.
    static func owedToOwnZone(_ mediaIDs: Set<String>, in files: SharedPreviewFiles) -> Set<String> {
        state.lock.withLock {
            readIfNeeded(files.url(mediaID: ""))
            var owed = Set<String>()
            for (path, look) in state.looks where mediaIDs.contains(look.mediaID) {
                let url = files.url(mediaID: look.mediaID)
                guard key(url) == path, let current = checksum(url), look.owesOwnZone(current) else { continue }
                owed.insert(look.mediaID)
            }
            return owed
        }
    }

    static func ownZoneHas(_ checksum: String, mediaID: String, in files: SharedPreviewFiles) {
        let url = files.url(mediaID: mediaID)
        let path = key(url)
        state.lock.withLock {
            guard var look = state.looks[path], look.inOwnZone != checksum else { return }
            look.ownZoneHas(checksum)
            state.looks[path] = look
            _ = write(look, beside: url)
        }
    }

    #if DEBUG
    /// As after a relaunch: only what is on disk is known.
    static func forgetMemoryForTesting() {
        state.lock.withLock {
            state.looks = [:]
            state.readFolders = []
            state.edits = [:]
            state.checksums = [:]
        }
    }
    #endif

    // MARK: Pictures

    private static func pixelSize(_ url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), // design-allow: image-decode 仅读取预览文件头尺寸元数据
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    private static func showsAnother(_ image: CGImage, than url: URL) -> Bool {
        guard let copy = ImageDecoding.image(at: url),
              EditedLook.sameShape(copy.width, copy.height, image.width, image.height),
              let first = sketch(image), let second = sketch(copy) else { return true }
        return EditedLook.showsAnother(first, second)
    }

    private static func sketch(_ image: CGImage) -> [UInt8]? {
        let side = EditedLook.sketchSide
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                    data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                    space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? pixels : nil
    }

    // MARK: Files (the lock is held)

    private static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    private static func notes(beside url: URL) -> URL {
        url.deletingLastPathComponent().appending(path: folderName, directoryHint: .isDirectory)
    }

    private static func readIfNeeded(_ url: URL) {
        let folder = url.deletingLastPathComponent()
        guard state.readFolders.insert(key(folder)).inserted else { return }
        let found = (try? FileManager.default.contentsOfDirectory(at: notes(beside: url), includingPropertiesForKeys: nil)) ?? []
        for file in found where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let look = try? JSONDecoder().decode(EditedLook.self, from: data) else {
                MomentsLog.notice(.sharing, "edited-look-unreadable")
                continue
            }
            let copy = folder.appending(path: file.deletingPathExtension().lastPathComponent)
            state.looks[key(copy)] = look
        }
    }

    private static func write(_ look: EditedLook, beside url: URL) -> Bool {
        let folder = notes(beside: url)
        let file = folder.appending(path: url.lastPathComponent + ".json")
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "SharedPreviewLooks")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            SharedPreviewFiles.excludeFromBackup(folder)
            try JSONEncoder().encode(look).write(to: file, options: .atomic)
            return true
        } catch {
            MomentsLog.error(.sharing, "edited-look-not-saved", error: error)
            return false
        }
    }

    private static func checksum(_ url: URL) -> String? {
        let path = key(url)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        if let known = state.checksums[path], known.size == size, known.modified == modified { return known.sha256 }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let sha256 = SharedPreview.sha256(data)
        state.checksums[path] = (size, modified, sha256)
        return sha256
    }
}
