import CoreGraphics
import Foundation
import MomentsCore

public enum PhotosAuthorizationStatus: String, Codable, Equatable, Sendable {
    case notDetermined
    case restricted
    case denied
    case limited
    case authorized

    public var canRead: Bool {
        self == .authorized || self == .limited
    }
}

public enum PhotosMediaType: String, Codable, Equatable, Sendable {
    case image
    case video
    case unknown
}

public struct PhotosMediaSubtypes: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let live = Self(rawValue: 1 << 0)
    public static let screenshot = Self(rawValue: 1 << 1)
    public static let burst = Self(rawValue: 1 << 2)
}

public extension PhotosAssetDescriptor {
    /// Screenshots never come into Moments: they are rarely memories, and no
    /// page shows them. Every Apple Photos path (import, the count before it,
    /// the new-photos note) asks this one rule.
    /// Screenshots are left out unless the person ticked "Also import
    /// screenshots" (`ScreenshotImportChoice`).
    var isSkippedOnImport: Bool { mediaSubtypes.contains(.screenshot) && !ScreenshotImportChoice.includesScreenshots() }
}

public enum PhotosImportSelection: Equatable, Sendable {
    case all
    case albums([String])
    case dateRange(start: Date, end: Date)
    case identifiers([String])
}

public struct PhotosAlbumDescriptor: Identifiable, Equatable, Sendable {
    public let localIdentifier: String
    public let title: String

    public var id: String { localIdentifier }

    public init(localIdentifier: String, title: String) {
        self.localIdentifier = localIdentifier
        self.title = title
    }
}

public struct PhotosAssetDescriptor: Identifiable, Equatable, Sendable {
    public let localIdentifier: String
    public let cloudIdentifier: String?
    public let creationDate: Date?
    public let modificationDate: Date?
    public let location: GeoPoint?
    public let mediaType: PhotosMediaType
    public let mediaSubtypes: PhotosMediaSubtypes
    public let duration: Double?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let isFavorite: Bool
    public let albumIdentifiers: [String]
    public let originalFilename: String?

    public var id: String { localIdentifier }

    public init(
        localIdentifier: String,
        cloudIdentifier: String? = nil,
        creationDate: Date?,
        modificationDate: Date? = nil,
        location: GeoPoint? = nil,
        mediaType: PhotosMediaType,
        mediaSubtypes: PhotosMediaSubtypes = [],
        duration: Double? = nil,
        pixelWidth: Int,
        pixelHeight: Int,
        isFavorite: Bool = false,
        albumIdentifiers: [String] = [],
        originalFilename: String? = nil
    ) {
        self.localIdentifier = localIdentifier
        self.cloudIdentifier = cloudIdentifier
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.location = location
        self.mediaType = mediaType
        self.mediaSubtypes = mediaSubtypes
        self.duration = duration
        self.pixelWidth = max(0, pixelWidth)
        self.pixelHeight = max(0, pixelHeight)
        self.isFavorite = isFavorite
        self.albumIdentifiers = albumIdentifiers
        self.originalFilename = originalFilename
    }
}

public struct PhotosChangeEvent: Equatable, Sendable {
    public let insertedLocalIdentifiers: [String]
    public let changedLocalIdentifiers: [String]
    /// Of the changed assets, the ones whose picture changed: cropped,
    /// colors adjusted or the edit reverted.
    public let contentChangedLocalIdentifiers: [String]
    public let deletedLocalIdentifiers: [String]

    public init(
        insertedLocalIdentifiers: [String] = [],
        changedLocalIdentifiers: [String] = [],
        contentChangedLocalIdentifiers: [String] = [],
        deletedLocalIdentifiers: [String] = []
    ) {
        self.insertedLocalIdentifiers = insertedLocalIdentifiers
        self.changedLocalIdentifiers = changedLocalIdentifiers
        self.contentChangedLocalIdentifiers = contentChangedLocalIdentifiers
        self.deletedLocalIdentifiers = deletedLocalIdentifiers
    }

    public var newAssetCount: Int { insertedLocalIdentifiers.count }
}

/// What following an edit made in Apple Photos needs to know of an asset.
public struct PhotosAssetFacts: Equatable, Sendable {
    public let localIdentifier: String
    public let creationDate: Date?
    public let location: GeoPoint?
    /// Photos changes this for its own work too, not only for edits.
    public let modificationDate: Date?
    /// The asset was edited in Photos (and not reverted since).
    public let hasAdjustments: Bool
    /// The size as edited: a crop changes it.
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(
        localIdentifier: String,
        creationDate: Date?,
        location: GeoPoint?,
        modificationDate: Date?,
        hasAdjustments: Bool = false,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0
    ) {
        self.localIdentifier = localIdentifier
        self.creationDate = creationDate
        self.location = location
        self.modificationDate = modificationDate
        self.hasAdjustments = hasAdjustments
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public protocol PhotosChangeObservation: AnyObject {
    func invalidate()
}

/// What Apple Photos' change history holds since a saved change token.
public struct PhotosHistory: Equatable, Sendable {
    public let batches: [PhotosChangeBatch]
    /// The token to save for the next look; `nil` keeps the old one.
    public let token: Data?

    public init(batches: [PhotosChangeBatch], token: Data?) {
        self.batches = batches
        self.token = token
    }
}

public enum PhotosHistoryError: Error, Equatable {
    /// The token is too old, unreadable, or the history is not kept: the
    /// library has to be compared with Photos as it is now.
    case unavailable
}

public protocol PhotosAssetSource: AnyObject {
    var authorizationStatus: PhotosAuthorizationStatus { get }

    func requestAuthorization() async -> PhotosAuthorizationStatus
    func fetchAlbums() async throws -> [PhotosAlbumDescriptor]
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor]
    /// Fast asset listing using PhotoKit fetch properties only, without per-asset
    /// `PHAssetResource` filename or cloud-identifier lookups. Callers deduplicate
    /// first and then call `enrichAssets(_:)` only on fresh batches.
    func fetchLightweightAssets(selection: PhotosImportSelection, includesScreenshots: Bool) async throws -> [PhotosAssetDescriptor]
    /// Populates `cloudIdentifier` and `originalFilename` for a batch of fresh
    /// descriptors previously returned by `fetchLightweightAssets`.
    func enrichAssets(_ assets: [PhotosAssetDescriptor]) async throws -> [PhotosAssetDescriptor]
    /// Fast count of assets in `selection` without reading per-asset resources or cloud identifiers.
    func previewCount(selection: PhotosImportSelection, includesScreenshots: Bool) async throws -> (count: Int, screenshotCount: Int)
    func filterLocalIdentifiers(_ identifiers: [String], in selection: PhotosImportSelection) async throws -> [String]
    /// Every asset an import of `selection` would bring in (never a
    /// screenshot), with its date: what the library is compared against when
    /// Photos' change history cannot be read.
    func importableAssets(in selection: PhotosImportSelection) async throws -> [PhotosLibraryCandidate]
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation
    /// The date, place and edits of the assets among `identifiers` that are
    /// in the library, without albums or cloud identifiers.
    func assetFacts(for identifiers: [String]) async throws -> [PhotosAssetFacts]
    func thumbnailData(
        forLocalIdentifier localIdentifier: String,
        targetSize: CGSize,
        networkAccessAllowed: Bool
    ) async throws -> Data?
    func thumbnailImage(
        forLocalIdentifier localIdentifier: String,
        targetSize: CGSize,
        networkAccessAllowed: Bool
    ) async -> CGImage?
    /// Photos' current change token, archived; `nil` where there is none.
    func currentChangeToken() -> Data?
    /// The changes since `token`, a value `currentChangeToken()` returned.
    func history(since token: Data) async throws -> PhotosHistory
    /// The local identifiers among `identifiers` that are in the library.
    func presentLocalIdentifiers(_ identifiers: [String]) async throws -> Set<String>
    /// Local identifiers on this Mac for Photos' cloud identifiers; the ones
    /// Photos cannot find are left out.
    func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String]
    /// Releases any cached PhotoKit asset handles held from an import pass.
    func clearAssetCache()
    /// Keeps only cached asset handles whose local identifiers are still needed for fresh batches.
    func retainCachedAssets(for localIdentifiers: Set<String>)
    /// Releases cached asset handles for a batch that has finished importing.
    func evictCachedAssets(for localIdentifiers: [String])
}

public extension PhotosAssetSource {
    func fetchAlbums() async throws -> [PhotosAlbumDescriptor] { [] }
    func fetchLightweightAssets(selection: PhotosImportSelection, includesScreenshots: Bool) async throws -> [PhotosAssetDescriptor] {
        try await fetchAssets(selection: selection)
    }
    func enrichAssets(_ assets: [PhotosAssetDescriptor]) async throws -> [PhotosAssetDescriptor] {
        assets
    }
    func previewCount(selection: PhotosImportSelection, includesScreenshots: Bool) async throws -> (count: Int, screenshotCount: Int) {
        let found = try await fetchAssets(selection: selection)
        var count = 0
        var screenshotCount = 0
        for asset in found {
            guard !PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(
                localIdentifier: asset.localIdentifier,
                cloudIdentifier: asset.cloudIdentifier
            ) else { continue }
            if !includesScreenshots && asset.mediaSubtypes.contains(.screenshot) {
                screenshotCount += 1
            } else {
                count += 1
            }
        }
        return (count: count, screenshotCount: screenshotCount)
    }
    /// The identifiers among `identifiers` that an import of `selection`
    /// would bring in: inside the selection, and not screenshots.
    func filterLocalIdentifiers(_ identifiers: [String], in selection: PhotosImportSelection) async throws -> [String] {
        guard !identifiers.isEmpty else { return [] }
        let candidates = try await fetchAssets(selection: .identifiers(identifiers)).filter { !$0.isSkippedOnImport }
        let matches: Set<String>
        switch selection {
        case .all:
            matches = Set(candidates.map(\.localIdentifier))
        case .identifiers(let selected):
            matches = Set(candidates.map(\.localIdentifier)).intersection(Set(selected))
        case .dateRange(let start, let end):
            matches = Set(candidates.compactMap { asset in
                guard let date = asset.creationDate, date.isOnOrAfter(start), date.isOnOrBefore(end) else { return nil }
                return asset.localIdentifier
            })
        case .albums(let selected):
            let selectedAlbums = Set(selected)
            matches = Set(candidates.filter { !$0.albumIdentifiers.filter(selectedAlbums.contains).isEmpty }.map(\.localIdentifier))
        }
        return identifiers.filter(matches.contains)
    }
    func importableAssets(in selection: PhotosImportSelection) async throws -> [PhotosLibraryCandidate] {
        try await fetchAssets(selection: selection)
            .filter { !$0.isSkippedOnImport }
            .map { PhotosLibraryCandidate(localIdentifier: $0.localIdentifier, creationDate: $0.creationDate) }
    }
    func thumbnailImage(
        forLocalIdentifier localIdentifier: String,
        targetSize: CGSize,
        networkAccessAllowed: Bool
    ) async -> CGImage? { nil }
    func assetFacts(for identifiers: [String]) async throws -> [PhotosAssetFacts] {
        guard !identifiers.isEmpty else { return [] }
        return try await fetchAssets(selection: .identifiers(identifiers)).map { asset in
            PhotosAssetFacts(
                localIdentifier: asset.localIdentifier,
                creationDate: asset.creationDate,
                location: asset.location,
                modificationDate: asset.modificationDate,
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight
            )
        }
    }
    func currentChangeToken() -> Data? { nil }
    func history(since token: Data) async throws -> PhotosHistory { throw PhotosHistoryError.unavailable }
    func presentLocalIdentifiers(_ identifiers: [String]) async throws -> Set<String> {
        guard !identifiers.isEmpty else { return [] }
        return Set(try await fetchAssets(selection: .identifiers(identifiers)).map(\.localIdentifier))
    }
    func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String] { [:] }
    func clearAssetCache() {}
    func retainCachedAssets(for localIdentifiers: Set<String>) {}
    func evictCachedAssets(for localIdentifiers: [String]) {}
}

public struct PhotosMappedAsset: Equatable, Sendable {
    public let asset: PhotosAssetDescriptor
    public let metadata: ImportedMediaMetadata
    public let isScreenshot: Bool
    public let isFavorite: Bool
    public let perceptualHash: String?

    public init(
        asset: PhotosAssetDescriptor,
        metadata: ImportedMediaMetadata,
        isScreenshot: Bool,
        isFavorite: Bool,
        perceptualHash: String? = nil
    ) {
        self.asset = asset
        self.metadata = metadata
        self.isScreenshot = isScreenshot
        self.isFavorite = isFavorite
        self.perceptualHash = perceptualHash
    }
}
