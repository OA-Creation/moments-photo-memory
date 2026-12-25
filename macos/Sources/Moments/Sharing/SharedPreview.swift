// high-risk: sharing: the small copy of a photo that goes to the other person's Mac
import CoreGraphics
import CryptoKit
import Foundation
import os
import ImageIO
import MomentsCore
import UniformTypeIdentifiers

/// The small copy of a photo that goes to the other person's Mac. Originals
/// never leave this Mac; the preview is redrawn from pixels, so it carries
/// no EXIF, GPS or camera data.
enum SharedPreview {
    /// Long edge in pixels: sharp on a Retina screen in the large viewer,
    /// about 300 to 600 KB as JPEG.
    static let maxPixelSize = 2048
    static let jpegQuality = 0.8

    struct Rendered: Equatable {
        let data: Data
        let asset: SyncAssetRef
    }

    /// Downscales (never upscales) and re-encodes as JPEG without metadata.
    /// When `stripMetadata` is `false` (the default for legacy couple previews
    /// and avatars), output bytes match `main` identically so existing `sha256`
    /// hashes never churn when `DailyCirclesFlag` is off. Daily-share paths pass
    /// `stripMetadata: true` to strip all non-whitelisted APPn/COM segments
    /// fail-closed.
    static func render(
        _ image: CGImage,
        maxPixelSize: Int = SharedPreview.maxPixelSize,
        stripMetadata: Bool = false
    ) -> Rendered? {
        let longEdge = max(image.width, image.height)
        guard longEdge > 0 else { return nil }
        let scale = min(1, Double(maxPixelSize) / Double(longEdge))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return nil }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, [
            kCGImageDestinationLossyCompressionQuality: jpegQuality
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        let data: Data
        if stripMetadata {
            guard let stripped = stripMetadataSegments(from: output as Data) else { return nil }
            data = stripped
        } else {
            data = output as Data
        }
        return Rendered(
            data: data,
            asset: SyncAssetRef(sha256: sha256(data), byteCount: data.count, pixelWidth: width, pixelHeight: height)
        )
    }

    private static let iccProfilePrefix: [UInt8] = Array("ICC_PROFILE\0".utf8)

    /// Fail-closed JPEG metadata scrubber: parses the full bitstream (including
    /// multi-scan/progressive scans and trailing bytes after EOI), keeps only
    /// whitelisted `APP0` (JFIF) and `APP2` (`ICC_PROFILE\0`) application
    /// segments, strips all other `APPn` (EXIF/XMP/GPS/MPF/IPTC) and `COM`
    /// segments, and truncates anything after `EOI`. Returns `nil` on any
    /// malformed or incomplete JPEG so unstripped bytes can never leak.
    static func stripMetadataSegments(from jpeg: Data) -> Data? {
        let bytes = Array(jpeg)
        guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var result = Data()
        result.reserveCapacity(bytes.count)
        result.append(contentsOf: [0xFF, 0xD8])
        var index = 2
        var sawSOS = false
        while index < bytes.count {
            guard bytes[index] == 0xFF else { return nil }
            while index < bytes.count && bytes[index] == 0xFF { index += 1 }
            guard index < bytes.count else { return nil }
            let marker = bytes[index]
            index += 1
            if marker == 0x00 || marker == 0xD8 || (marker >= 0xD0 && marker <= 0xD7) {
                return nil
            }
            if marker == 0xD9 {
                guard sawSOS else { return nil }
                result.append(contentsOf: [0xFF, 0xD9])
                return result
            }
            if marker == 0x01 {
                result.append(contentsOf: [0xFF, 0x01])
                continue
            }
            guard index + 1 < bytes.count else { return nil }
            let length = (Int(bytes[index]) << 8) | Int(bytes[index + 1])
            let end = index + length
            guard length >= 2, end <= bytes.count else { return nil }
            if marker == 0xDA {
                sawSOS = true
                result.append(contentsOf: [0xFF, 0xDA])
                result.append(contentsOf: bytes[index..<end])
                index = end
                while index < bytes.count {
                    let byte = bytes[index]
                    if byte != 0xFF {
                        result.append(byte)
                        index += 1
                        continue
                    }
                    var ffEnd = index + 1
                    while ffEnd < bytes.count && bytes[ffEnd] == 0xFF { ffEnd += 1 }
                    guard ffEnd < bytes.count else { return nil }
                    let next = bytes[ffEnd]
                    if next == 0x00 {
                        guard ffEnd == index + 1 else { return nil }
                        result.append(contentsOf: [0xFF, 0x00])
                        index = ffEnd + 1
                        continue
                    }
                    if next >= 0xD0 && next <= 0xD7 {
                        result.append(contentsOf: [0xFF, next])
                        index = ffEnd + 1
                        continue
                    }
                    // Hand off to the outer loop at `index` (pointing at 0xFF).
                    break
                }
                continue
            }
            let keep: Bool
            switch marker {
            case 0xE0:
                keep = true
            case 0xE2:
                let payloadStart = index + 2
                keep = end - payloadStart >= iccProfilePrefix.count
                    && bytes[payloadStart..<(payloadStart + iccProfilePrefix.count)].elementsEqual(iccProfilePrefix)
            case 0xE1, 0xE3...0xEF, 0xFE:
                keep = false
            default:
                keep = true
            }
            if keep {
                result.append(contentsOf: [0xFF, marker])
                result.append(contentsOf: bytes[index..<end])
            }
            index = end
        }
        return nil
    }

    /// Decodes encoded image bytes with EXIF orientation applied, downscales
    /// (never upscales) to `maxPixelSize`, and redraws pixels into a JPEG with
    /// 0 EXIF and 0 GPS metadata.
    static func render(imageData data: Data, maxPixelSize: Int = SharedPreview.maxPixelSize) -> Rendered? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil), // design-allow: image-decode 解码原图并重绘为无 EXIF/GPS 的共享预览图
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              max(width, height) > 0 else {
            return nil
        }
        let targetMax = min(maxPixelSize, max(width, height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMax
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return render(image, maxPixelSize: maxPixelSize, stripMetadata: true)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Namespaced key in ``SharedPreviewFiles`` for a `DailyMoment`'s scrubbed
    /// preview JPEG so daily previews never collide with `MediaItem.id`.
    static func dailyMomentPreviewKey(momentID: String) -> String {
        "daily-moment:" + momentID
    }

    /// The preview record for a photo. One preview per photo, so its ID is
    /// derived from the photo's.
    static func record(mediaID: String, asset: SyncAssetRef, updatedAt: Date) -> SyncRecord {
        var record = SyncRecord(type: .previewAsset, id: recordID(mediaID: mediaID))
        record.setReference("mediaID", mediaID)
        record["preview"] = .asset(asset)
        record.set("updatedAt", updatedAt)
        return record
    }

    static func recordID(mediaID: String) -> String {
        "preview:" + mediaID
    }

    /// True when `mediaID` addresses an on-demand binary media asset
    /// (`motion-*`, `video-*`, or `film-*`) rather than a photo JPEG preview.
    static func isOnDemandMediaKey(_ mediaID: String) -> Bool {
        OnDemandCloudMediaKey.isOnDemandKey(mediaID)
    }
}

/// Preview files on disk, one per photo, in the library's folder under
/// Application Support (never in the repository, never next to the
/// original photos). Backups copy only the store, not these files.
struct SharedPreviewFiles {
    let folder: URL

    /// Next to the library, like the sync state: the previews belong to the
    /// trips that library shares or receives.
    static var defaultFolder: URL? {
        MomentsPersistence.defaultStoreFolder()
            .appending(path: "SharedPreviews", directoryHint: .isDirectory)
    }

    /// The app's preview folder, shared by the sync engine and the screens.
    static var standard: SharedPreviewFiles? {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess { return SharedPreviewFiles(folder: TestDataIsolationGuard.testTempURL("MomentsTestSharedPreviews")) }
        #endif
        return defaultFolder.map { SharedPreviewFiles(folder: $0) }
    }

    /// Fast check that a preview file exists on disk and is non-empty.
    static func isNonEmptyFile(at url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let byteSize = (attributes[.size] as? NSNumber)?.intValue else {
            return false
        }
        return byteSize > 0
    }

    /// Verifies that a preview file exists, is non-empty, and has valid
    /// positive pixel dimensions readable by ImageIO.
    static func isReadableImageFile(at url: URL) -> Bool {
        guard isNonEmptyFile(at: url),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil), // design-allow: image-decode 仅读取预览文件头尺寸元数据，拦截 0 字节或损坏文件
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return false
        }
        return width > 0 && height > 0
    }

    /// The preview to show for a photo that came from the other person, if
    /// it has arrived and is a readable image file.
    static func previewURL(for item: MediaItem) -> URL? {
        guard item.sourceRaw == SyncModelCoding.sharedSourceRaw else { return nil }
        guard !SharedPreview.isOnDemandMediaKey(item.id) else { return nil }
        return presence.validatedURL(mediaID: item.id, in: standard)
    }

    /// Sibling cache folder used when an on-demand binary asset (`motion-*`,
    /// `video-*`, `film-*`) arrives via `PreviewAsset` so it never enters
    /// `SharedPreviews/*.jpg` or triggers ImageIO JPEG decoding.
    var onDemandMediaCacheFolder: URL {
        folder.deletingLastPathComponent().appending(path: "OnDemandMediaCache", directoryHint: .isDirectory)
    }

    /// Which previews are on disk, remembered per photo for the screens.
    static let presence = PreviewPresence()

    func url(mediaID: String) -> URL {
        folder.appending(path: SyncDigest.hex(mediaID) + "-" + SyncDigest.hex(String(mediaID.reversed())) + ".jpg")
    }

    var isStandardFolder: Bool {
        guard let standardFolder = Self.defaultFolder else { return false }
        return folder.standardizedFileURL == standardFolder.standardizedFileURL
    }

    // Local receipt only. The name is derived from the deterministic item ID.
    // Only the JPEG, never this receipt, is attached to the CloudKit record.
    private func inboxReceipt(_ id: String) -> URL {
        url(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: id)).appendingPathExtension("recipient")
    }

    func hasInboxReceipt(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: inboxReceipt(id).path)
    }

    func bindInboxDaily(_ id: String, to generation: String) throws {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "SharedPreviewFiles.bindInboxDaily")
        try Data(generation.utf8).write(to: inboxReceipt(id), options: .atomic)
    }

    func permitsInboxDaily(_ id: String, generation: String?) -> Bool {
        guard let generation, !generation.isEmpty, generation != "local" else { return false }
        return (try? Data(contentsOf: inboxReceipt(id))) == Data(generation.utf8)
    }

    /// Whose picture a file is. Kept with the file, because the photo's ID
    /// does not say it: two people may have the same file.
    enum Origin {
        /// Made from this person's own file, on this or another device of theirs.
        case own
        /// Came with another person's photo.
        case another
        /// Came before its photo. Held as another's until the photo is there.
        case undecided
    }

    private static let anotherMark = "com.momentsphotomemory.picture-of-another-person"
    private static let decided = UInt8(ascii: "1"), undecided = UInt8(ascii: "?")

    /// Whether the file is marked as another person's picture. A mark that
    /// cannot be read counts. False when there is no file.
    func isFromAnother(mediaID: String) -> Bool {
        if getxattr(url(mediaID: mediaID).path, Self.anotherMark, nil, 0, 0, 0) >= 0 { return true }
        return errno != ENOATTR && errno != ENOENT
    }

    /// The photo of an undecided file came, and is this person's.
    func settleAsOwn(mediaID: String) {
        let path = url(mediaID: mediaID).path
        var mark: UInt8 = 0
        guard getxattr(path, Self.anotherMark, &mark, 1, 0, 0) == 1, mark == Self.undecided else { return }
        removexattr(path, Self.anotherMark, 0)
    }

    /// The only way a picture gets into the folder, so each one says whose it
    /// is. The mark is on the file before it takes its name: there is never a
    /// moment with another person's picture and no mark.
    func write(_ data: Data, mediaID: String, from origin: Origin) throws -> URL {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "SharedPreviewFiles")
        if SharedPreview.isOnDemandMediaKey(mediaID) {
            return try OnDemandCloudMediaStore.storePayloadInCache(
                data,
                logicalKey: mediaID,
                in: onDemandMediaCacheFolder
            )
        }
        let url = url(mediaID: mediaID)
        defer {
            Self.presence.forget(mediaID: mediaID)
            SharedPreviewProducer.forgetDegradedCache(at: url)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Self.excludeFromBackup(folder)
        let unnamed = folder.appending(path: UUID().uuidString + ".tmp")
        do {
            try data.write(to: unnamed)
            if origin != .own {
                var mark: UInt8 = origin == .undecided ? Self.undecided : Self.decided
                guard setxattr(unnamed.path, Self.anotherMark, &mark, 1, 0, 0) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            Self.excludeFromBackup(unnamed)
            guard rename(unnamed.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? FileManager.default.removeItem(at: unnamed)
            throw error
        }
        return url
    }

    func data(mediaID: String) -> Data? {
        guard !SharedPreview.isOnDemandMediaKey(mediaID) else { return nil }
        return try? Data(contentsOf: url(mediaID: mediaID))
    }

    func remove(mediaID: String) {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "SharedPreviewFiles")
        if SharedPreview.isOnDemandMediaKey(mediaID) {
            OnDemandCloudMediaStore.removeCachedPayload(forKey: mediaID, in: onDemandMediaCacheFolder)
            return
        }
        let fileURL = url(mediaID: mediaID)
        try? FileManager.default.removeItem(at: fileURL)
        if mediaID.hasPrefix("daily-moment:share-") {
            try? FileManager.default.removeItem(at: fileURL.appendingPathExtension("recipient"))
        }
        Self.presence.forget(mediaID: mediaID)
        SharedPreviewProducer.forgetDegradedCache(at: fileURL)
    }

    func removeFiles(for mediaIDs: Set<String>) {
        guard !mediaIDs.isEmpty else { return }
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "SharedPreviewFiles")
        for mediaID in mediaIDs {
            if SharedPreview.isOnDemandMediaKey(mediaID) {
                OnDemandCloudMediaStore.removeCachedPayload(forKey: mediaID, in: onDemandMediaCacheFolder)
                continue
            }
            let fileURL = url(mediaID: mediaID)
            try? FileManager.default.removeItem(at: fileURL)
            if mediaID.hasPrefix("daily-moment:share-") {
                try? FileManager.default.removeItem(at: fileURL.appendingPathExtension("recipient"))
            }
            Self.presence.forget(mediaID: mediaID)
            SharedPreviewProducer.forgetDegradedCache(at: fileURL)
        }
    }

    static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }
}

/// Whether each photo's preview is on disk. Cells ask on every refresh, so
/// the answer is remembered: finding the folder, naming the file and asking
/// the disk happen once per photo. Writing or removing a preview forgets
/// that photo's answer.
final class PreviewPresence: Sendable {
    private struct State {
        /// The file, or nil when there was none yet.
        var found: [String: URL?] = [:]
        /// Validated image files (rejecting 0-byte and unreadable corrupt files).
        var validatedFound: [String: URL?] = [:]
        /// Bumped by every write and removal.
        var generation = 0
        /// Bounded history of forgotten media IDs so incremental callers (such
        /// as `CloudSyncEngine.reconcile`) can evict only changed previews.
        var forgotLog: [(generation: Int, mediaID: String)] = []
        /// Earliest generation still covered without gaps by `forgotLog`.
        var logBaseGeneration = 0
    }

    private static let maxForgotLogEntries = 4_096

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// `files` is only worked out when the answer isn't known yet.
    func url(mediaID: String, in files: @autoclosure () -> SharedPreviewFiles?) -> URL? {
        guard !SharedPreview.isOnDemandMediaKey(mediaID) else { return nil }
        let (known, generation) = state.withLock { ($0.found[mediaID], $0.generation) }
        if let known { return known }
        guard let files = files() else { return nil }
        let url = files.url(mediaID: mediaID)
        let found: URL?
        var evictedCorrupt = false
        if FileManager.default.fileExists(atPath: url.path) {
            if SharedPreviewFiles.isNonEmptyFile(at: url) {
                found = url
            } else {
                try? FileManager.default.removeItem(at: url)
                SharedPreviewProducer.forgetDegradedCache(at: url)
                evictedCorrupt = true
                found = nil
            }
        } else {
            found = nil
        }
        // A preview written or removed while the disk was asked may have
        // made this answer old: keep it only when nothing changed meanwhile.
        state.withLock { state in
            if state.generation == generation {
                state.found[mediaID] = .some(found)
                if evictedCorrupt {
                    state.validatedFound.removeValue(forKey: mediaID)
                }
            }
            if evictedCorrupt {
                Self.appendForgotLog(&state, mediaID: mediaID)
            }
        }
        return found
    }

    /// Like ``url(mediaID:in:)``, but also verifies the file is a readable image
    /// with positive pixel dimensions, removing any 0-byte or corrupt file on disk.
    func validatedURL(mediaID: String, in files: @autoclosure () -> SharedPreviewFiles?) -> URL? {
        guard !SharedPreview.isOnDemandMediaKey(mediaID) else { return nil }
        let (known, generation) = state.withLock { ($0.validatedFound[mediaID], $0.generation) }
        if let known { return known }
        guard let files = files() else { return nil }
        let url = files.url(mediaID: mediaID)
        let found: URL?
        var evictedCorrupt = false
        if FileManager.default.fileExists(atPath: url.path) {
            if SharedPreviewFiles.isReadableImageFile(at: url) {
                found = url
            } else {
                try? FileManager.default.removeItem(at: url)
                SharedPreviewProducer.forgetDegradedCache(at: url)
                evictedCorrupt = true
                found = nil
            }
        } else {
            found = nil
        }
        state.withLock { state in
            if state.generation == generation {
                state.validatedFound[mediaID] = .some(found)
                if evictedCorrupt {
                    state.found.removeValue(forKey: mediaID)
                }
            }
            if evictedCorrupt {
                Self.appendForgotLog(&state, mediaID: mediaID)
            }
        }
        return found
    }

    func forget(mediaID: String) {
        state.withLock { state in
            state.found.removeValue(forKey: mediaID)
            state.validatedFound.removeValue(forKey: mediaID)
            Self.appendForgotLog(&state, mediaID: mediaID)
        }
    }

    private static func appendForgotLog(_ state: inout State, mediaID: String) {
        state.generation &+= 1
        state.forgotLog.append((generation: state.generation, mediaID: mediaID))
        if state.forgotLog.count > Self.maxForgotLogEntries {
            let dropCount = state.forgotLog.count - (Self.maxForgotLogEntries / 2)
            state.logBaseGeneration = state.forgotLog[dropCount - 1].generation
            state.forgotLog.removeFirst(dropCount)
        }
    }

    /// Returns the media IDs written or removed since `token` (updating `token`
    /// to the latest generation), or `nil` when `token` is uninitialized or
    /// predates the retained history window so the caller should re-verify.
    func forgottenMediaIDs(since token: inout Int?) -> Set<String>? {
        let currentToken = token
        let (latest, result): (Int, Set<String>?) = state.withLock { state in
            guard let since = currentToken else {
                return (state.generation, nil)
            }
            if since == state.generation {
                return (state.generation, [])
            }
            guard since >= state.logBaseGeneration && since < state.generation else {
                return (state.generation, nil)
            }
            var changed = Set<String>()
            for entry in state.forgotLog where entry.generation > since {
                changed.insert(entry.mediaID)
            }
            return (state.generation, changed)
        }
        token = latest
        return result
    }

    /// Drops cached URL lookups under memory pressure; entries rebuild lazily.
    func clearCache() {
        state.withLock { state in
            state.found.removeAll(keepingCapacity: false)
            state.validatedFound.removeAll(keepingCapacity: false)
        }
    }
}

/// On-disk <=256 px metadata-free JPEG avatars for own-zone `OwnPerson`
/// records, kept in `Application Support/<App>/PersonAvatars/` and excluded
/// from device backups.
struct PersonAvatarFiles: Sendable {
    let folder: URL

    /// Maximum long edge in pixels for synced person avatars.
    static let maxPixelSize = 256

    static var defaultFolder: URL? {
        MomentsPersistence.defaultStoreFolder()
            .appending(path: "PersonAvatars", directoryHint: .isDirectory)
    }

    static var standard: PersonAvatarFiles? {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess { return PersonAvatarFiles(folder: TestDataIsolationGuard.testTempURL("MomentsTestPersonAvatars")) }
        #endif
        return defaultFolder.map { PersonAvatarFiles(folder: $0) }
    }

    /// Decodes raw face crop bytes, respects EXIF orientation without
    /// upscaling, caps the long edge at ``maxPixelSize`` (256 px), and
    /// re-encodes as metadata-free sRGB JPEG.
    static func renderAvatar(fromCropData data: Data) -> SharedPreview.Rendered? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { // design-allow: image-decode 同步后台解码人脸裁剪图并缩放为 <=256 px 无 EXIF 头像
            return nil
        }
        let image: CGImage?
        if let dimensions = pixelDimensionsIfValid(source: source),
           max(dimensions.width, dimensions.height) > 0 {
            let targetMax = min(maxPixelSize, max(dimensions.width, dimensions.height))
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: targetMax
            ]
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
        } else {
            image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        guard let image else { return nil }
        return SharedPreview.render(image, maxPixelSize: maxPixelSize)
    }

    func url(personID: String) -> URL {
        folder.appending(path: OwnZonePeopleCodec.avatarRecordAssetHint(personID: personID) + ".jpg")
    }

    private func sourceFaceURL(personID: String) -> URL {
        folder.appending(path: OwnZonePeopleCodec.avatarRecordAssetHint(personID: personID) + ".face")
    }

    func sourceFaceID(personID: String) -> String? {
        guard let data = try? Data(contentsOf: sourceFaceURL(personID: personID)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func writeSourceFaceID(_ faceID: String, personID: String) throws -> URL {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "PersonAvatarFiles")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fileURL = sourceFaceURL(personID: personID)
        try Data(faceID.utf8).write(to: fileURL, options: .atomic)
        Self.excludeFromBackup(fileURL)
        return fileURL
    }

    @discardableResult
    func write(_ data: Data, personID: String) throws -> URL {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "PersonAvatarFiles")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Self.excludeFromBackup(folder)
        let fileURL = url(personID: personID)
        try data.write(to: fileURL, options: .atomic)
        Self.excludeFromBackup(fileURL)
        return fileURL
    }

    func data(personID: String) -> Data? {
        try? Data(contentsOf: url(personID: personID))
    }

    func remove(personID: String) {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "PersonAvatarFiles")
        try? FileManager.default.removeItem(at: url(personID: personID))
        try? FileManager.default.removeItem(at: sourceFaceURL(personID: personID))
    }

    /// Checksum, byte count and pixel size of the on-disk avatar, or nil when absent.
    func assetRef(personID: String) -> SyncAssetRef? {
        guard let bytes = data(personID: personID), !bytes.isEmpty else { return nil }
        let size = Self.pixelDimensionsIfValid(of: bytes) ?? (width: 0, height: 0)
        return SyncAssetRef(
            sha256: SharedPreview.sha256(bytes),
            byteCount: bytes.count,
            pixelWidth: size.width,
            pixelHeight: size.height
        )
    }

    /// Resolves the on-disk avatar file for an outgoing `.person` record.
    func assetFileURL(for record: SyncRecord, asset: SyncAssetRef) -> URL? {
        guard record.type == .person else { return nil }
        let fileURL = url(personID: record.id)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        if !asset.sha256.isEmpty, let existing = try? Data(contentsOf: fileURL),
           SharedPreview.sha256(existing) != asset.sha256 {
            return nil
        }
        return fileURL
    }

    /// Stores a fetched `.person` avatar asset on disk, stripping metadata or
    /// resizing if the incoming file exceeds ``maxPixelSize`` or carries EXIF.
    func storeAsset(at sourceURL: URL, type: SyncRecordType, recordID: String) -> SyncAssetRef? {
        guard type == .person, let raw = try? Data(contentsOf: sourceURL), !raw.isEmpty else {
            return nil
        }
        if let dimensions = Self.pixelDimensionsIfValid(of: raw),
           max(dimensions.width, dimensions.height) <= Self.maxPixelSize,
           !Self.hasSensitiveMetadata(raw) {
            guard (try? write(raw, personID: recordID)) != nil else { return nil }
            try? FileManager.default.removeItem(at: sourceFaceURL(personID: recordID))
            return SyncAssetRef(
                sha256: SharedPreview.sha256(raw),
                byteCount: raw.count,
                pixelWidth: dimensions.width,
                pixelHeight: dimensions.height
            )
        }
        guard let rendered = Self.renderAvatar(fromCropData: raw),
              (try? write(rendered.data, personID: recordID)) != nil else {
            return nil
        }
        try? FileManager.default.removeItem(at: sourceFaceURL(personID: recordID))
        return rendered.asset
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    private static func pixelDimensionsIfValid(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil } // design-allow: image-decode 只读元数据
        return pixelDimensionsIfValid(source: source)
    }

    private static func pixelDimensionsIfValid(source: CGImageSource) -> (width: Int, height: Int)? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return nil
        }
        return (width, height)
    }

    static func hasSensitiveMetadata(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), // design-allow: image-decode 只读元数据
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return true
        }
        let alwaysSensitive: [CFString] = [
            kCGImagePropertyGPSDictionary,
            kCGImagePropertyIPTCDictionary,
            kCGImagePropertyMakerAppleDictionary
        ]
        if alwaysSensitive.contains(where: { props[$0] != nil }) {
            return true
        }
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            let benignExif: Set<CFString> = [
                kCGImagePropertyExifColorSpace,
                kCGImagePropertyExifPixelXDimension,
                kCGImagePropertyExifPixelYDimension
            ]
            if exif.keys.contains(where: { !benignExif.contains($0) }) { return true }
        }
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            let benignTiff: Set<CFString> = [
                kCGImagePropertyTIFFOrientation,
                kCGImagePropertyTIFFResolutionUnit,
                kCGImagePropertyTIFFXResolution,
                kCGImagePropertyTIFFYResolution
            ]
            if tiff.keys.contains(where: { !benignTiff.contains($0) }) { return true }
        }
        return false
    }
}
