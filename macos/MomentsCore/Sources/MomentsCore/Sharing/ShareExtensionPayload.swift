// high-risk: sharing: App Group share extension queue format, destination rules and atomic inbox staging
import Foundation

public enum ShareExtensionAppGroup {
    public static let productionID = "group.com.momentsphotomemory.Moments"
    public static let devID = "group.com.momentsphotomemory.Moments.dev"
    public static let infoPlistKey = "MomentsAppGroupIdentifier"

    public static func resolve(infoPlistValue: String?, bundleIdentifier: String?) -> String {
        if let raw = infoPlistValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty, !raw.hasPrefix("$(") {
            return raw
        }
        if let bundle = bundleIdentifier, bundle.hasPrefix("com.momentsphotomemory.Moments.dev") {
            return devID
        }
        return productionID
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

public struct ShareExtensionContextSnapshot: Codable, Equatable, Sendable {
    public let updatedAt: Date, partnerDisplayName: String, chapters: [ShareExtensionChapterSummary]
    public init(updatedAt: Date = .now, partnerDisplayName: String = "", chapters: [ShareExtensionChapterSummary] = []) {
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
    public init(id: String, createdAt: Date, destination: ShareExtensionDestination, memoryText: String, images: [ShareExtensionImageEntry]) {
        self.id = id; self.createdAt = createdAt; self.destination = destination; self.memoryText = memoryText; self.images = images
    }
    public func deterministicItemID(at index: Int) -> String { "share-\(id)-\(index)" }
}

public enum ShareExtensionQueueError: Error, Equatable, Sendable {
    case emptyImages, tooManyImages(count: Int, max: Int), emptyImageData(index: Int), invalidBatchID
}

/// Crash-safe file queue inside the shared App Group container.
/// Stages images + `manifest.json` inside `pending/.staging-<id>/`, then atomically moves to `pending/<id>/`.
public struct ShareExtensionQueue: Sendable {
    public static let inboxFolderName = "ShareExtensionInbox"
    public static let maxImages = 9
    public static let confirmationDurationSeconds: TimeInterval = 1.0
    public static let staleStagingLifetime: TimeInterval = 3600
    public static let maxPublishedChapters = 40

    public let rootURL: URL
    public init(rootURL: URL) { self.rootURL = rootURL }
    public var pendingURL: URL { rootURL.appendingPathComponent("pending", isDirectory: true) }
    public var contextSnapshotURL: URL { rootURL.appendingPathComponent("context.json", isDirectory: false) }

    public static func isSafePathComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains("\\") && !value.contains("\0")
    }

    public static func clampImages<T>(_ items: [T]) -> (kept: [T], droppedCount: Int) {
        items.count > maxImages ? (Array(items.prefix(maxImages)), items.count - maxImages) : (items, 0)
    }

    @discardableResult
    public func stageBatch(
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
                id: id, createdAt: now, destination: destination,
                memoryText: memoryText.trimmingCharacters(in: .whitespacesAndNewlines), images: entries
            )
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(batch).write(to: stagingDir.appendingPathComponent("manifest.json"), options: .atomic)
            if fm.fileExists(atPath: finalDir.path) { try fm.removeItem(at: finalDir) }
            try fm.moveItem(at: stagingDir, to: finalDir)
            return batch
        } catch {
            try? fm.removeItem(at: stagingDir)
            throw error
        }
    }

    public func pendingBatches() -> [ShareExtensionBatch] {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: pendingURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return children.compactMap { dir in
            let name = dir.lastPathComponent
            guard Self.isSafePathComponent(name), !name.hasPrefix("."),
                  let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
                  let batch = try? decoder.decode(ShareExtensionBatch.self, from: data),
                  batch.id == name, !batch.images.isEmpty, batch.images.count <= Self.maxImages,
                  batch.images.allSatisfy({ Self.isSafePathComponent($0.fileName) }) else { return nil }
            return batch
        }.sorted { $0.createdAt != $1.createdAt ? $0.createdAt < $1.createdAt : $0.id < $1.id }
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

    @discardableResult
    public func sweepOrphanedStaging(olderThan lifetime: TimeInterval = staleStagingLifetime, now: Date = .now) -> Int {
        TestDataIsolationGuard.assertSafeFileURL(rootURL, purpose: "ShareExtensionQueue.sweepOrphanedStaging")
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: pendingURL, includingPropertiesForKeys: [.contentModificationDateKey]) else { return 0 }
        let cutoff = now.addingTimeInterval(-lifetime)
        var removed = 0
        for dir in children where dir.lastPathComponent.hasPrefix(".staging-") {
            let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified < cutoff, (try? fm.removeItem(at: dir)) != nil { removed += 1 }
        }
        return removed
    }

    public func writeContextSnapshot(_ snapshot: ShareExtensionContextSnapshot) throws {
        TestDataIsolationGuard.assertSafeFileURL(rootURL, purpose: "ShareExtensionQueue.writeContextSnapshot")
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let trimmed = ShareExtensionContextSnapshot(
            updatedAt: snapshot.updatedAt, partnerDisplayName: snapshot.partnerDisplayName,
            chapters: Array(snapshot.chapters.prefix(Self.maxPublishedChapters))
        )
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(trimmed).write(to: contextSnapshotURL, options: .atomic)
    }

    public func readContextSnapshot() -> ShareExtensionContextSnapshot? {
        guard let data = try? Data(contentsOf: contextSnapshotURL) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ShareExtensionContextSnapshot.self, from: data)
    }
}
