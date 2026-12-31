// high-risk: privacy: loads photos a person chose from their library for a chapter with friends, and keeps only their clean copies
import CoreGraphics
import Foundation
import MomentsCore
import SwiftData

/// The clean copies of one round, in memory only, until the page closes.
@MainActor
final class FriendStartCopies {
    /// What is needed to load a photo, taken from the library at once.
    struct Pick: Sendable {
        let id: String
        let photosID: String?
        let photosCloudID: String?
        let bookmark: Data?
        let takenAt: ChapterPictureTime?
    }

    private let container: ModelContainer
    private var copies: [String: ChapterPictureCopies.Copy] = [:]
    private var prepared: [Pick] = []

    init(container: ModelContainer) { self.container = container }

    /// Whether the photos and when they were taken are as they were when the
    /// copies were made: the offer itself knows only the day.
    var isStill: Bool {
        guard let now = try? picks(prepared.map(\.id)) else { return false }
        return now.map(\.id) == prepared.map(\.id) && now.map(\.takenAt) == prepared.map(\.takenAt)
    }

    /// Right before sending: also the words are as they were shown. The second
    /// answer without a wait, because nothing may come between the yes and the
    /// request.
    func isStill(_ offer: FriendChapterWords, of words: FriendWordsOffer) async -> Bool {
        let isSame: Bool = await words.isStill(offer)
        return isSame && isStill
    }

    /// The bytes of each copy. One that is missing couldn't be loaded.
    func prepare(_ ids: [String], progress: @escaping @MainActor (Int) -> Void) async throws -> [String: Int] {
        copies = [:]
        prepared = []
        let picks: [Pick] = try self.picks(ids)
        let result: ChapterPictureCopies.Prepared = try await ChapterPictureCopies.prepare(
            picks,
            progress: { (step: ChapterPictureCopies.Progress) in Task { @MainActor in progress(step.done) } },
            load: { (pick: Pick) async throws -> ChapterPictureCopies.Loaded in try await Self.load(pick) }
        )
        let failed: Set<Int> = Set(result.failed)
        let made: [Pick] = picks.enumerated().filter { !failed.contains($0.offset) }.map(\.element)
        copies = Dictionary(uniqueKeysWithValues: zip(made.map(\.id), result.copies))
        prepared = made
        return copies.mapValues(\.jpeg.count)
    }

    func made(of ids: [String]) -> [(libraryID: String?, copy: ChapterPictureCopies.Copy)] {
        ids.compactMap { (id: String) -> (libraryID: String?, copy: ChapterPictureCopies.Copy)? in
            copies[id].map { (libraryID: id, copy: $0) }
        }
    }

    /// In the order asked, without what is gone or no photo.
    private func picks(_ ids: [String]) throws -> [Pick] {
        let context = ModelContext(container)
        let wanted: Set<String> = Set(ids)
        let rows: [MediaItem] = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { wanted.contains($0.id) }))
        let byID: [String: MediaItem] = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { (id: String) -> Pick? in
            guard let photo = byID[id], photo.kind == .photo, photo.deletedAt == nil else { return nil }
            return Pick(
                id: id, photosID: photo.photosLocalIdentifier, photosCloudID: photo.photosCloudIdentifier,
                bookmark: photo.originalBookmarkData, takenAt: Self.time(of: photo)
            )
        }
    }

    /// As `FriendPhotoLooks.time` tells it. The date of a file is not when the
    /// photo was taken, and then the photo goes without one.
    static func time(of photo: MediaItem) -> ChapterPictureTime? {
        guard case .taken = FriendPhotoLooks.time(of: photo), let date = photo.effectiveCaptureDate else { return nil }
        return ChapterPictureTime(date: date, offsetMinutes: photo.captureTimeZone.secondsFromGMT(for: date) / 60)
    }

    /// As Apple Photos shows it, with its edits: never the file behind an
    /// edited photo. It may be downloaded, because the person chose it and the
    /// page says so.
    private nonisolated static func load(_ pick: Pick) async throws -> ChapterPictureCopies.Loaded {
        let size: Int = SharedPreview.maxPixelSize
        var image: CGImage?
        if pick.photosID != nil || pick.photosCloudID != nil {
            if let id = pick.photosID { image = await photosImage(id, size) }
            try Task.checkCancellation()
            if image == nil, let cloudID = pick.photosCloudID,
               let id = await PhotoKitAssetSource.shared.localIdentifiers(forCloudIdentifiers: [cloudID])[cloudID], id != pick.photosID {
                image = await photosImage(id, size)
            }
        } else if let bookmark = pick.bookmark {
            let url: URL = try OriginalMediaBookmark.resolve(bookmark).url
            let scoped: Bool = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            image = ImageDecoding.thumbnail(at: url, maxPixelSize: size)
        }
        guard let image, let data = MemoryBookImages.jpeg(image, maxPixelSize: size, quality: 1) else { throw CocoaError(.fileReadUnknown) }
        return ChapterPictureCopies.Loaded(content: .data(data), takenAt: pick.takenAt)
    }

    private nonisolated static func photosImage(_ id: String, _ size: Int) async -> CGImage? {
        await PhotoKitAssetSource.shared.thumbnailImage(
            forLocalIdentifier: id, targetSize: CGSize(width: size, height: size), networkAccessAllowed: true
        )
    }
}
