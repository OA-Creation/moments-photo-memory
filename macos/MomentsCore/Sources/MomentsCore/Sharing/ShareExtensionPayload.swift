// high-risk: sharing: App Group share extension queue format, destination rules and atomic inbox staging
import Foundation

public enum ShareExtensionAppGroup {
    public static let productionID = "group.com.momentsphotomemory.Moments"
    public static let devID = "group.com.momentsphotomemory.Moments.dev"
    public static let infoPlistKey = "MomentsAppGroupIdentifier"

    /// Strictly parses an explicit `MomentsAppGroupIdentifier` Info.plist value
    /// without falling back to `bundleIdentifier`, so unsigned/CI/`.dev` iOS
    /// builds with a missing, empty, or unexpanded value degrade cleanly to a
    /// no-op (`nil`).
    public static func configuredIdentifier(infoPlistValue: String?) -> String? {
        guard let raw = infoPlistValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("group."),
              raw.count > "group.".count,
              !raw.contains("$("),
              !raw.contains(where: \.isWhitespace) else {
            return nil
        }
        return raw
    }
}

/// Destination for a Share Extension batch. Default is `.dailyCouple` ("日常 · 发给我们俩").
public enum ShareExtensionDestination: Codable, Equatable, Hashable, Sendable {
    case dailyCouple
    case chapter(id: String, name: String)
    case onlyMe

    public static let `default`: ShareExtensionDestination = .dailyCouple
    public var isSendAction: Bool { if case .dailyCouple = self { return true }; return false }
}

public struct ShareExtensionChapterSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String, name: String, isSharedWithPartner: Bool, dateRangeText: String?
    public init(id: String, name: String, isSharedWithPartner: Bool, dateRangeText: String? = nil) {
        self.id = id; self.name = name; self.isSharedWithPartner = isSharedWithPartner; self.dateRangeText = dateRangeText
    }
}

/// Opaque local identifiers. A missing share means its destination is still
/// unresolved. Only private saves are safe in that state.
public struct ShareExtensionIdentity: Codable, Equatable, Sendable {
    public let library: String
    public let share: String?

    public init(library: String, share: String?) {
        self.library = library
        self.share = share
    }

    public func permits(_ destination: ShareExtensionDestination, current: Self?) -> Bool {
        guard !library.isEmpty, let current, library == current.library else { return false }
        if destination == .dailyCouple && share == "local" { return false }
        // Even a currently private chapter may have become shared while queued.
        return destination == .onlyMe || (share?.isEmpty == false && share == current.share)
    }
}

public struct ShareExtensionContextSnapshot: Codable, Equatable, Sendable {
    public let updatedAt: Date, partnerDisplayName: String, chapters: [ShareExtensionChapterSummary]
    public let identity: ShareExtensionIdentity
    public init(identity: ShareExtensionIdentity, updatedAt: Date = .now, partnerDisplayName: String = "", chapters: [ShareExtensionChapterSummary] = []) {
        self.identity = identity
        self.updatedAt = updatedAt; self.partnerDisplayName = partnerDisplayName; self.chapters = chapters
    }
}

public struct ShareExtensionImageEntry: Codable, Equatable, Sendable {
    public let fileName: String, captureDate: Date?, placeName: String?, contentHash: String?, pixelWidth: Int, pixelHeight: Int
    public init(fileName: String, captureDate: Date? = nil, placeName: String? = nil, contentHash: String? = nil, pixelWidth: Int = 0, pixelHeight: Int = 0) {
        self.fileName = fileName; self.captureDate = captureDate; self.placeName = placeName
        self.contentHash = contentHash; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
    }
}

public struct ShareExtensionStagedImage: Equatable, Sendable {
    public let jpegData: Data, captureDate: Date?, placeName: String?, contentHash: String?, pixelWidth: Int, pixelHeight: Int
    public init(jpegData: Data, captureDate: Date? = nil, placeName: String? = nil, contentHash: String? = nil, pixelWidth: Int = 0, pixelHeight: Int = 0) {
        self.jpegData = jpegData; self.captureDate = captureDate; self.placeName = placeName
        self.contentHash = contentHash; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
    }
}

public struct ShareExtensionBatch: Codable, Equatable, Identifiable, Sendable {
    public let id: String, createdAt: Date, destination: ShareExtensionDestination, memoryText: String, images: [ShareExtensionImageEntry]
    // Missing on old manifests. Keep them readable for recovery, never adopt them.
    public let identity: ShareExtensionIdentity?
    public init(identity: ShareExtensionIdentity, id: String, createdAt: Date, destination: ShareExtensionDestination, memoryText: String, images: [ShareExtensionImageEntry]) {
        self.identity = identity
        self.id = id; self.createdAt = createdAt; self.destination = destination; self.memoryText = memoryText; self.images = images
    }
    public func deterministicItemID(at index: Int) -> String { "share-\(id)-\(index)" }
}

public enum ShareExtensionQueueError: Error, Equatable, Sendable {
    case emptyImages, tooManyImages(count: Int, max: Int), emptyImageData(index: Int), invalidBatchID, duplicateBatchID
}

/// Crash-safe file queue inside the shared App Group container.
/// Stages images + `manifest.json` inside `pending/.staging-<id>/`, then atomically moves to `pending/<id>/`.
public struct ShareExtensionQueue: Sendable {
    public static let inboxFolderName = "ShareExtensionInbox"
    public static let maxImages = 9
    public static let confirmationDurationSeconds: TimeInterval = 1.0
    public static let staleStagingLifetime: TimeInterval = 3600
    public static let maxPublishedChapters = 40
    public static let maxCorruptBatchAttempts = 3
    public static let maxQuarantinedBatches = 10
    public static let quarantineRetention: TimeInterval = 7 * 24 * 3600
    private static let corruptAttemptsFileName = ".corrupt-attempts"

    public let rootURL: URL
    public init(rootURL: URL) { self.rootURL = rootURL }
    public var pendingURL: URL { rootURL.appendingPathComponent("pending", isDirectory: true) }
    public var quarantineURL: URL { rootURL.appendingPathComponent("quarantine", isDirectory: true) }
    public var contextSnapshotURL: URL { rootURL.appendingPathComponent("context.json", isDirectory: false) }

    public static func isSafePathComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains("\\") && !value.contains("\0")
    }

    public static func clampImages<T>(_ items: [T]) -> (kept: [T], droppedCount: Int) {
        items.count > maxImages ? (Array(items.prefix(maxImages)), items.count - maxImages) : (items, 0)
    }

    @discardableResult
    public func stageBatch(
        identity: ShareExtensionIdentity,
        id: String = UUID().uuidString, destination: ShareExtensionDestination = .default,
        memoryText: String, images: [ShareExtensionStagedImage], now: Date = .now
    ) throws -> ShareExtensionBatch {
        TestDataIsolationGuard.assertSafeFileURL(rootURL, purpose: "ShareExtensionQueue.stageBatch")
        guard Self.isSafePathComponent(id), !id.hasPrefix(".") else { throw ShareExtensionQueueError.invalidBatchID }
        guard !images.isEmpty else { throw ShareExtensionQueueError.emptyImages }
        guard images.count <= Self.maxImages else { throw ShareExtensionQueueError.tooManyImages(count: images.count, max: Self.maxImages) }
        for (idx, img) in images.enumerated() where img.jpegData.isEmpty { throw ShareExtensionQueueError.emptyImageData(index: idx) }

        let fm = FileManager.default
        try fm.createDirectory(at: pendingURL, withIntermediateDirectories: true)
        let stagingDir = pendingURL.appendingPathComponent(".staging-\(id)", isDirectory: true)
        let finalDir = pendingURL.appendingPathComponent(id, isDirectory: true)
        guard !fm.fileExists(atPath: finalDir.path) else {
            throw ShareExtensionQueueError.duplicateBatchID
        }
        if fm.fileExists(atPath: stagingDir.path) { try fm.removeItem(at: stagingDir) }
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        do {
            var entries: [ShareExtensionImageEntry] = []
            for (idx, img) in images.enumerated() {
                let fileName = "img-\(idx).jpg"
                try img.jpegData.write(to: stagingDir.appendingPathComponent(fileName), options: .atomic)
                let place = img.placeName?.trimmingCharacters(in: .whitespacesAndNewlines)
                entries.append(ShareExtensionImageEntry(
                    fileName: fileName, captureDate: img.captureDate,
                    placeName: (place?.isEmpty == false) ? place : nil,
                    contentHash: img.contentHash, pixelWidth: img.pixelWidth, pixelHeight: img.pixelHeight
                ))
            }
            let batch = ShareExtensionBatch(
                identity: identity, id: id, createdAt: now, destination: destination,
                memoryText: memoryText.trimmingCharacters(in: .whitespacesAndNewlines), images: entries
            )
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(batch).write(to: stagingDir.appendingPathComponent("manifest.json"), options: .atomic)
            do {
                try fm.moveItem(at: stagingDir, to: finalDir)
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                throw ShareExtensionQueueError.duplicateBatchID
            }
            return batch
        } catch {
            try? fm.removeItem(at: stagingDir)
            throw error
        }
    }

    private func decodeValidBatch(in dir: URL, decoder: JSONDecoder) -> ShareExtensionBatch? {
        let name = dir.lastPathComponent
        guard Self.isSafePathComponent(name), !name.hasPrefix("."),
              let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let batch = try? decoder.decode(ShareExtensionBatch.self, from: data),
              batch.id == name, !batch.images.isEmpty, batch.images.count <= Self.maxImages,
              batch.images.allSatisfy({ Self.isSafePathComponent($0.fileName) }) else { return nil }
        return batch
    }

    public func pendingBatches() -> [ShareExtensionBatch] {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: pendingURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return children.compactMap { decodeValidBatch(in: $0, decoder: decoder) }
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt < $1.createdAt : $0.id < $1.id }
    }

    public func imageFileURL(batchID: String, fileName: String) -> URL? {
        guard Self.isSafePathComponent(batchID), !batchID.hasPrefix("."), Self.isSafePathComponent(fileName) else { return nil }
        return pendingURL.appendingPathComponent(batchID, isDirectory: true).appendingPathComponent(fileName)
    }

    public func removeBatch(id: String) throws {
        TestDataIsolationGuard.assertSafeFileURL(rootURL, purpose: "ShareExtensionQueue.removeBatch")
        guard Self.isSafePathComponent(id), !id.hasPrefix(".") else { return }
        let dir = pendingURL.appendingPathComponent(id, isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }

    /// Records a structurally corrupt payload failure for `batchID`. Once
    /// attempts reach `maxAttempts`, moves the batch out of `pending/` into
    /// bounded `quarantine/` so poison batches cannot retry forever.
    @discardableResult
    public func recordCorruptAttempt(
        batchID: String,
        maxAttempts: Int = maxCorruptBatchAttempts,
        now: Date = .now
    ) -> Bool {
        TestDataIsolationGuard.assertSafeFileURL(rootURL, purpose: "ShareExtensionQueue.recordCorruptAttempt")
        guard Self.isSafePathComponent(batchID), !batchID.hasPrefix(".") else { return false }
        let dir = pendingURL.appendingPathComponent(batchID, isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path) else { return false }
        let attemptsURL = dir.appendingPathComponent(Self.corruptAttemptsFileName, isDirectory: false)
        let previous = (try? String(contentsOf: attemptsURL, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        let next = previous + 1
        if next >= max(1, maxAttempts) {
            return quarantineBatch(id: batchID, now: now)
        }
        try? Data("\(next)".utf8).write(to: attemptsURL, options: .atomic)
        return false
    }

    /// Moves a poison batch from `pending/<id>` into bounded `quarantine/`,
    /// pruning oldest entries beyond `maxQuarantinedBatches`.
    @discardableResult
    public func quarantineBatch(id: String, now: Date = .now) -> Bool {
        TestDataIsolationGuard.assertSafeFileURL(rootURL, purpose: "ShareExtensionQueue.quarantineBatch")
        guard Self.isSafePathComponent(id), !id.hasPrefix(".") else { return false }
        let fm = FileManager.default
        let source = pendingURL.appendingPathComponent(id, isDirectory: true)
        guard fm.fileExists(atPath: source.path) else { return false }
        do {
            try fm.createDirectory(at: quarantineURL, withIntermediateDirectories: true)
            var destination = quarantineURL.appendingPathComponent(id, isDirectory: true)
            if fm.fileExists(atPath: destination.path) {
                let uniqueName = "\(id)-\(UUID().uuidString.prefix(8))"
                destination = quarantineURL.appendingPathComponent(uniqueName, isDirectory: true)
            }
            try fm.moveItem(at: source, to: destination)
            try? fm.setAttributes([.modificationDate: now], ofItemAtPath: destination.path)
            pruneQuarantine(maxCount: Self.maxQuarantinedBatches)
            return true
        } catch {
            return false
        }
    }

    public func quarantinedBatchIDs() -> [String] {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: quarantineURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }
        return children.map(\.lastPathComponent).sorted()
    }

    private func pruneQuarantine(maxCount: Int) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: quarantineURL, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ), children.count > maxCount else { return }
        let sorted = children.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return lDate != rDate ? lDate < rDate : lhs.lastPathComponent < rhs.lastPathComponent
        }
        for excess in sorted.prefix(sorted.count - maxCount) {
            try? fm.removeItem(at: excess)
        }
    }

    /// Sweeps abandoned staging, stale invalid manifest-only debris and
    /// expired quarantine. Held photos and notes do not expire.
    @discardableResult
    public func sweepOrphanedStaging(olderThan lifetime: TimeInterval = staleStagingLifetime, now: Date = .now) -> Int {
        TestDataIsolationGuard.assertSafeFileURL(rootURL, purpose: "ShareExtensionQueue.sweepOrphanedStaging")
        let fm = FileManager.default
        let cutoff = now.addingTimeInterval(-lifetime)
        var removed = 0
        if let children = try? fm.contentsOfDirectory(at: pendingURL, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for dir in children {
                let name = dir.lastPathComponent
                let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                guard modified < cutoff else { continue }
                if !name.hasPrefix(".staging-") {
                    // An unreadable or newer manifest does not imply abandonment.
                    // Keep any payload files and any potentially recoverable note.
                    guard (try? fm.contentsOfDirectory(atPath: dir.path)) == ["manifest.json"],
                          let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
                          (try? JSONSerialization.jsonObject(with: data)) == nil,
                          !data.contains(UInt8(ascii: "{")) else { continue }
                }
                if (try? fm.removeItem(at: dir)) != nil { removed += 1 }
            }
        }
        let quarantineCutoff = now.addingTimeInterval(-Self.quarantineRetention)
        if let quarantined = try? fm.contentsOfDirectory(
            at: quarantineURL, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) {
            for dir in quarantined {
                let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                if modified < quarantineCutoff, (try? fm.removeItem(at: dir)) != nil { removed += 1 }
            }
        }
        return removed
    }

    public func writeContextSnapshot(_ snapshot: ShareExtensionContextSnapshot) throws {
        TestDataIsolationGuard.assertSafeFileURL(rootURL, purpose: "ShareExtensionQueue.writeContextSnapshot")
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let trimmed = ShareExtensionContextSnapshot(
            identity: snapshot.identity, updatedAt: snapshot.updatedAt, partnerDisplayName: snapshot.partnerDisplayName,
            chapters: Array(snapshot.chapters.prefix(Self.maxPublishedChapters))
        )
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(trimmed).write(to: contextSnapshotURL, options: .atomic)
    }

    public func invalidateContext() {
        TestDataIsolationGuard.assertSafeFileURL(rootURL, purpose: "ShareExtensionQueue.invalidateContext")
        try? FileManager.default.removeItem(at: contextSnapshotURL)
    }

    public func readContextSnapshot() -> ShareExtensionContextSnapshot? {
        guard let data = try? Data(contentsOf: contextSnapshotURL) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ShareExtensionContextSnapshot.self, from: data)
    }
}

/// Pure, thread-safe EXIF timestamp (with timezone offset) and GPS-to-coarse-town
/// parsers shared between the iOS Share Extension and Linux-runnable tests.
public enum ShareExtensionMetadataParser {
    /// Parses an EXIF date string (`"yyyy:MM:dd HH:mm:ss"`) honoring an optional
    /// EXIF offset (`"+09:00"`, `"-05:00"`, `"+0530"`, `"Z"`). Falls back to
    /// `fallbackTimeZone` when no valid offset is present.
    public static func parseEXIFDate(
        dateString: String?,
        offsetString: String? = nil,
        fallbackTimeZone: TimeZone = .current
    ) -> Date? {
        guard let raw = dateString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let parts = raw.split(separator: " ")
        guard parts.count == 2 else { return nil }
        let dateParts = parts[0].split(separator: ":")
        let timeParts = parts[1].split(separator: ":")
        guard dateParts.count == 3, timeParts.count == 3,
              let year = Int(dateParts[0]), (1900...2200).contains(year),
              let month = Int(dateParts[1]), (1...12).contains(month),
              let day = Int(dateParts[2]), (1...31).contains(day),
              let hour = Int(timeParts[0]), (0...23).contains(hour),
              let minute = Int(timeParts[1]), (0...59).contains(minute),
              let second = Int(timeParts[2]), (0...60).contains(second) else {
            return nil
        }
        let timeZone = parseOffsetTimeZone(offsetString) ?? fallbackTimeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = min(second, 59)
        return calendar.date(from: comps)
    }

    public static func parseOffsetTimeZone(_ raw: String?) -> TimeZone? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed == "Z" || trimmed == "z" {
            return TimeZone(secondsFromGMT: 0)
        }
        let sign: Int
        if trimmed.hasPrefix("+") {
            sign = 1
        } else if trimmed.hasPrefix("-") {
            sign = -1
        } else {
            return nil
        }
        let digits = trimmed.dropFirst().replacingOccurrences(of: ":", with: "")
        guard digits.count == 4,
              let hours = Int(digits.prefix(2)), (0...14).contains(hours),
              let minutes = Int(digits.suffix(2)), (0...59).contains(minutes) else {
            return nil
        }
        let totalSeconds = sign * (hours * 3600 + minutes * 60)
        guard abs(totalSeconds) <= 14 * 3600 else { return nil }
        return TimeZone(secondsFromGMT: totalSeconds)
    }

    /// Parses EXIF GPS latitude/longitude with N/S and E/W refs strictly in
    /// memory; rejects invalid, NaN, out-of-range, or Null-Island `(0, 0)` values.
    public static func parseGPSCoordinate(
        latitude: Double?,
        latitudeRef: String?,
        longitude: Double?,
        longitudeRef: String?
    ) -> GeoPoint? {
        guard var lat = latitude, var lon = longitude,
              lat.isFinite, lon.isFinite,
              abs(lat) <= 90, abs(lon) <= 180 else {
            return nil
        }
        if let ref = latitudeRef?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), ref == "S", lat > 0 {
            lat = -lat
        }
        if let ref = longitudeRef?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), ref == "W", lon > 0 {
            lon = -lon
        }
        if abs(lat) < 0.0001 && abs(lon) < 0.0001 { return nil }
        return GeoPoint(latitude: lat, longitude: lon)
    }

    /// Resolves a coarse localized city/town name offline from `OfflineTowns`
    /// without any network request or persisting exact coordinates.
    public static func resolveCoarsePlaceName(
        point: GeoPoint,
        towns: OfflineTowns,
        preferredLanguage: String = "en"
    ) -> String? {
        guard let match = towns.nearest(to: point, within: OfflinePlaces.nearbyMeters) else {
            return nil
        }
        let name = match.town.name(forLanguage: preferredLanguage).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

/// Fail-closed JPEG metadata segment scrubber shared by the Share Extension
/// (keeps only whitelisted `APP0` JFIF and `APP2` `ICC_PROFILE\0`, strips all
/// EXIF/GPS/XMP/IPTC/MPF/COM segments and trailing bytes after EOI).
public enum ShareExtensionJPEGScrubber {
    private static let iccProfilePrefix: [UInt8] = Array("ICC_PROFILE\0".utf8)

    public static func stripMetadataSegments(from jpeg: Data) -> Data? {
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
}
