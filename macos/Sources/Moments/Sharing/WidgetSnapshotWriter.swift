// high-risk: writes shared App Group widget snapshots and lock-screen redacted copies
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
#if os(macOS)
import Security
#endif
import UniformTypeIdentifiers
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Writes sanitized widget snapshots, stripped 4:3 thumbnails, and a strictly
/// redacted lock-screen snapshot (`lockscreen-snapshot.json`) into the shared
/// App Group container. Unsigned builds degrade to a no-op; tests use isolated
/// temporary storage enforced by `TestDataIsolationGuard`.
final class WidgetSnapshotWriter: @unchecked Sendable {
    static let shared = WidgetSnapshotWriter()
    static let maxThumbnailDimension = 600, maxThumbnailBytes = 512 * 1024
    #if DEBUG
    static let testDefaultsSuiteName = "com.momentsphotomemory.Moments.ui-testing.widgets"
    #endif
    let containerURL: URL?; let defaults: UserDefaults?; let defaultsSuiteName: String?
    private let ioLock = NSLock(); private let reloadTimelinesHandler: @Sendable () -> Void
    private var writeEpoch: UInt64 = 0
    var isAvailable: Bool { containerURL != nil }
    var currentWriteEpoch: UInt64 { ioLock.lock(); defer { ioLock.unlock() }; return writeEpoch }

    /// Advances the write epoch under `ioLock` so any in-flight `write(..., expectedEpoch:)`
    /// started earlier aborts without writing stale data.
    func invalidatePendingWrites() { ioLock.lock(); defer { ioLock.unlock() }; writeEpoch &+= 1 }

    static func liveChannel(bundle: Bundle = .main, fileManager: FileManager = .default) -> (containerURL: URL?, defaults: UserDefaults?, suiteName: String?) {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-MomentsUITestStoreDirectory"), args.indices.contains(idx + 1) {
            let root = URL(fileURLWithPath: args[idx + 1], isDirectory: true).appendingPathComponent("WidgetAppGroup", isDirectory: true)
            return (root, isolatedTestDefaults(), testDefaultsSuiteName)
        }
        if TestDataIsolationGuard.isTestProcess {
            return (TestDataIsolationGuard.testTempURL("Moments-TestWidgetAppGroup"), isolatedTestDefaults(), testDefaultsSuiteName)
        }
        #endif
        let infoValue = bundle.object(forInfoDictionaryKey: WidgetAppGroupChannel.infoPlistKey) as? String
        #if os(macOS)
        let isMacOS = true
        #else
        let isMacOS = false
        #endif
        guard let groupID = resolveAppGroupID(
            infoPlistValue: infoValue,
            bundleIdentifier: bundle.bundleIdentifier,
            isMacOS: isMacOS,
            entitlementCheck: isEntitled(toAppGroup:)
        ), let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            return (nil, nil, nil)
        }
        return (container, UserDefaults(suiteName: groupID), groupID)
    }

    /// Resolves the entitled App Group identifier for the current platform:
    /// - On iOS: strictly requires a valid non-empty `MomentsAppGroupIdentifier`
    ///   in `Info.plist` (never falls back to `bundleIdentifier`, so unsigned/CI/.dev
    ///   builds with an empty key degrade cleanly to a no-op).
    /// - On macOS: verifies the running binary holds `com.apple.security.application-groups`
    ///   for the resolved group via `SecTaskCopyValueForEntitlement`.
    static func resolveAppGroupID(
        infoPlistValue: String?,
        bundleIdentifier: String?,
        isMacOS: Bool,
        entitlementCheck: (String) -> Bool
    ) -> String? {
        if isMacOS {
            guard let groupID = WidgetAppGroupChannel.identifier(
                forBundleIdentifier: bundleIdentifier, infoPlistOverride: infoPlistValue
            ), entitlementCheck(groupID) else { return nil }
            return groupID
        }
        return WidgetAppGroupChannel.configuredIdentifier(fromInfoPlist: infoPlistValue)
    }

    static func isEntitled(toAppGroup groupID: String) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil),
              let groups = value as? [String] else { return false }
        return groups.contains(groupID)
        #else
        return !groupID.isEmpty
        #endif
    }

    convenience init() {
        let ch = Self.liveChannel()
        self.init(containerURL: ch.containerURL, defaults: ch.defaults, defaultsSuiteName: ch.suiteName)
    }
    init(containerURL: URL?, defaults: UserDefaults?, defaultsSuiteName: String? = nil, reloadTimelines: (@Sendable () -> Void)? = nil) {
        self.containerURL = containerURL; self.defaults = defaults; self.defaultsSuiteName = defaultsSuiteName
        self.reloadTimelinesHandler = reloadTimelines ?? Self.defaultReloadTimelines
    }
    var alwaysHideTextOnLockScreen: Bool {
        if let defaults { TestDataIsolationGuard.assertSafeUserDefaults(defaults, suiteName: defaultsSuiteName, purpose: "WidgetSnapshotWriter") }
        return WidgetSnapshotStoreReader.alwaysHideTextOnLockScreen(in: defaults)
    }

    func setAlwaysHideTextOnLockScreen(_ alwaysHide: Bool) {
        guard containerURL != nil || defaults != nil else { return }
        ioLock.lock(); defer { ioLock.unlock() }
        if let defaults {
            TestDataIsolationGuard.assertSafeUserDefaults(defaults, suiteName: defaultsSuiteName, purpose: "WidgetSnapshotWriter")
            defaults.set(alwaysHide, forKey: WidgetAppGroupChannel.lockScreenAlwaysHideKey)
        }
        if let containerURL, let existing = readSnapshotLocked(in: containerURL) {
            let policy = WidgetPrivacyPolicy(hidePrivateTextOnLockScreen: true, alwaysHideTextOnLockScreen: alwaysHide)
            do { try persistSnapshotsLocked(existing.withPrivacyPolicy(policy).sanitized(), thumbnailDataByFilename: nil, in: containerURL) }
            catch { MomentsLog.error(.app, "widget-snapshot-policy-rewrite-failed", error: error) }
        }
        reloadTimelinesHandler()
    }

    @discardableResult
    func write(snapshot: WidgetSnapshot, thumbnailDataByFilename: [String: Data] = [:], expectedEpoch: UInt64? = nil) -> Bool {
        guard let containerURL else { return false }
        ioLock.lock(); defer { ioLock.unlock() }
        if let expectedEpoch, writeEpoch != expectedEpoch { return false }
        let alwaysHide = defaults != nil ? alwaysHideTextOnLockScreen : snapshot.privacyPolicy.alwaysHideTextOnLockScreen
        let policy = WidgetPrivacyPolicy(hidePrivateTextOnLockScreen: true, alwaysHideTextOnLockScreen: alwaysHide)
        do {
            try persistSnapshotsLocked(snapshot.withPrivacyPolicy(policy).sanitized(), thumbnailDataByFilename: thumbnailDataByFilename, in: containerURL)
            reloadTimelinesHandler()
            return true
        } catch {
            MomentsLog.error(.app, "widget-snapshot-write-failed", error: error)
            return false
        }
    }

    func readSnapshot() -> WidgetSnapshot? {
        guard let containerURL else { return nil }
        ioLock.lock(); defer { ioLock.unlock() }
        return readSnapshotLocked(in: containerURL)
    }
    func readLockScreenSnapshot() -> LockScreenRedactedWidgetSnapshot? {
        guard let containerURL else { return nil }
        ioLock.lock(); defer { ioLock.unlock() }
        TestDataIsolationGuard.assertSafeFileURL(containerURL, purpose: "WidgetSnapshotWriter")
        return WidgetSnapshotStoreReader.readLockScreenSnapshot(in: containerURL)
    }

    func clearSnapshot() {
        ioLock.lock(); defer { ioLock.unlock() }
        writeEpoch &+= 1
        guard containerURL != nil || defaults != nil else { return }
        if let containerURL {
            let dir = WidgetAppGroupChannel.widgetsDirectoryURL(in: containerURL)
            TestDataIsolationGuard.assertSafeFileURL(dir, purpose: "WidgetSnapshotWriter")
            try? FileManager.default.removeItem(at: dir)
        }
        if let defaults {
            TestDataIsolationGuard.assertSafeUserDefaults(defaults, suiteName: defaultsSuiteName, purpose: "WidgetSnapshotWriter")
            defaults.removeObject(forKey: WidgetAppGroupChannel.snapshotUpdatedAtKey)
            defaults.removeObject(forKey: WidgetAppGroupChannel.snapshotRevisionKey)
        }
        reloadTimelinesHandler()
    }

    static func prepareThumbnailJPEGData(from image: CGImage, maxPixelSize: Int = maxThumbnailDimension, compressionQuality: Double = 0.78) -> Data? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, maxPixelSize > 0 else { return nil }
        let longest = max(w, h)
        let scale = longest > maxPixelSize ? Double(maxPixelSize) / Double(longest) : 1.0
        let tw = max(1, Int((Double(w) * scale).rounded())), th = max(1, Int((Double(h) * scale).rounded()))
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        // Always redraw into sRGB without alpha (noneSkipLast + white matte) so
        // every size drops original profiles and never emits alpha-in-JPEG warnings.
        guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(Paper.cgColor(Paper.printPaper))
        ctx.fill(CGRect(x: 0, y: 0, width: tw, height: th))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: tw, height: th))
        guard let target = ctx.makeImage() else { return nil }
        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: max(0.3, min(0.95, compressionQuality)),
        ]
        CGImageDestinationAddImage(dest, target, options as CFDictionary)
        guard CGImageDestinationFinalize(dest),
              let stripped = SharedPreview.stripMetadataSegments(from: output as Data),
              !stripped.isEmpty, stripped.count <= maxThumbnailBytes else { return nil }
        return stripped
    }

    #if DEBUG
    private static func isolatedTestDefaults() -> UserDefaults? {
        guard let suite = UserDefaults(suiteName: testDefaultsSuiteName) else { return nil }
        TestDataIsolationGuard.assertSafeUserDefaults(suite, suiteName: testDefaultsSuiteName, purpose: "WidgetSnapshotWriter")
        return suite
    }
    #endif

    private func readSnapshotLocked(in containerURL: URL) -> WidgetSnapshot? {
        TestDataIsolationGuard.assertSafeFileURL(containerURL, purpose: "WidgetSnapshotWriter")
        return WidgetSnapshotStoreReader.readSnapshot(in: containerURL)
    }

    private func persistSnapshotsLocked(_ snapshot: WidgetSnapshot, thumbnailDataByFilename: [String: Data]?, in containerURL: URL) throws {
        let widgetsDir = WidgetAppGroupChannel.widgetsDirectoryURL(in: containerURL)
        let thumbsDir = WidgetAppGroupChannel.thumbnailsDirectoryURL(in: containerURL)
        TestDataIsolationGuard.assertSafeFileURL(widgetsDir, purpose: "WidgetSnapshotWriter")
        TestDataIsolationGuard.assertSafeFileURL(thumbsDir, purpose: "WidgetSnapshotWriter")

        let fm = FileManager.default
        try fm.createDirectory(at: widgetsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
        excludeFromBackup(widgetsDir); excludeFromBackup(thumbsDir)

        let referenced = snapshot.referencedThumbnailFilenames
        if let thumbnailDataByFilename {
            for (rawName, data) in thumbnailDataByFilename {
                guard let safe = WidgetAppGroupChannel.sanitizedThumbnailFilename(rawName),
                      referenced.contains(safe), !data.isEmpty, data.count <= Self.maxThumbnailBytes,
                      // Fail-closed: strip all EXIF/GPS/XMP/IPTC/COM segments before writing.
                      let stripped = SharedPreview.stripMetadataSegments(from: data),
                      !stripped.isEmpty, stripped.count <= Self.maxThumbnailBytes else { continue }
                try writeProtectedAtomically(stripped, to: thumbsDir.appendingPathComponent(safe, isDirectory: false))
            }
            for name in (try? fm.contentsOfDirectory(atPath: thumbsDir.path)) ?? [] where !referenced.contains(name) {
                let stale = thumbsDir.appendingPathComponent(name, isDirectory: false)
                TestDataIsolationGuard.assertSafeFileURL(stale, purpose: "WidgetSnapshotWriter")
                try? fm.removeItem(at: stale)
            }
        }

        let encoder = WidgetSnapshotStoreReader.makeEncoder()
        try writeProtectedAtomically(try encoder.encode(snapshot), to: WidgetAppGroupChannel.snapshotURL(in: containerURL))
        try writeProtectedAtomically(try encoder.encode(snapshot.lockScreenRedacted()),
                                     to: WidgetAppGroupChannel.lockScreenSnapshotURL(in: containerURL))

        if let defaults {
            TestDataIsolationGuard.assertSafeUserDefaults(defaults, suiteName: defaultsSuiteName, purpose: "WidgetSnapshotWriter")
            defaults.set(snapshot.generatedAt.timeIntervalSince1970, forKey: WidgetAppGroupChannel.snapshotUpdatedAtKey)
            defaults.set(defaults.integer(forKey: WidgetAppGroupChannel.snapshotRevisionKey) + 1,
                         forKey: WidgetAppGroupChannel.snapshotRevisionKey)
        }
    }

    private func writeProtectedAtomically(_ data: Data, to url: URL) throws {
        TestDataIsolationGuard.assertSafeFileURL(url, purpose: "WidgetSnapshotWriter")
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
        excludeFromBackup(url)
    }
    private func excludeFromBackup(_ url: URL) {
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var mutable = url; try? mutable.setResourceValues(values)
    }
    private static let defaultReloadTimelines: @Sendable () -> Void = {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess { return }
        #endif
        #if canImport(WidgetKit)
        for kind in WidgetKind.allKinds { WidgetCenter.shared.reloadTimelines(ofKind: kind) }
        #endif
    }
}
