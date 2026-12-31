// high-risk: privacy: looks at a person's own photos to find them in a chapter shared with friends, on this device only
import Foundation
import MomentsCore
import SwiftData

/// What `FriendPhotoMatcher` compares: how the photos of the person's chapter
/// and the pictures of the shared one look. Nothing of it is kept or sent, and
/// no original is loaded for it.
enum FriendPhotoLooks {
    /// The photos of the library, all of the chapter's. Videos can't go into a
    /// chapter with friends and are left out.
    @MainActor
    static func own(_ photoIDs: [String], in container: ModelContainer) throws -> [FriendPhotoMatcher.Own] {
        let context = ModelContext(container)
        let ids: Set<String> = Set(photoIDs)
        let rows: [MediaItem] = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { ids.contains($0.id) }))
        return rows.filter { $0.kind == .photo && $0.deletedAt == nil }.map { (photo: MediaItem) -> FriendPhotoMatcher.Own in
            FriendPhotoMatcher.Own(
                libraryID: photo.id, time: time(of: photo),
                look: .init(hash: photo.perceptualHash, width: photo.width, height: photo.height)
            )
        }
    }

    /// As it would stand in the chapter. The date of a file is not when the
    /// photo was taken.
    static func time(of photo: MediaItem) -> FriendPhotoTime {
        let isCorrected: Bool = photo.userCorrectedCaptureDateUTC != nil
        let isKnown: Bool = photo.timeConfidence != .low && photo.timeConfidence != .missing
        guard isCorrected || isKnown, let date = photo.effectiveCaptureDate else { return .undated(added: nil) }
        return FriendPhotoTime(captured: date, in: photo.captureTimeZone, addedAt: date)
    }

    /// The pictures of the chapter, made the way the library's own were. One
    /// that can't be opened is missing: then the person is asked.
    /// - Parameter file: loads a picture, or finds the one that was loaded.
    static func shared(
        _ photos: [FriendPhotoID], file: @escaping @Sendable (FriendPhotoID) async -> URL?
    ) async -> [FriendPhotoID: FriendPhotoMatcher.Look] {
        await withTaskGroup(of: (FriendPhotoID, FriendPhotoMatcher.Look?).self) { group in
            var waiting = photos.makeIterator()
            func next() {
                guard !Task.isCancelled, let photo = waiting.next() else { return }
                group.addTask { (photo, await file(photo).flatMap(look)) }
            }
            // A few at a time: a chapter may hold hundreds.
            for _ in 0 ..< 4 { next() }
            var looks: [FriendPhotoID: FriendPhotoMatcher.Look] = [:]
            for await (photo, look) in group {
                looks[photo] = look
                next()
            }
            return looks
        }
    }

    private static func look(at url: URL) -> FriendPhotoMatcher.Look? {
        autoreleasepool {
            guard let decoded = ImageDecoding.propertiesAndThumbnail(at: url, maxPixelSize: 64),
                  let hash = PerceptualHash.dHash(decoded.thumbnail) else { return nil }
            return FriendPhotoMatcher.Look(hash: hash, width: decoded.pixelWidth, height: decoded.pixelHeight)
        }
    }
}
