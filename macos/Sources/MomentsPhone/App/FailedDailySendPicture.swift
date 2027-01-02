import Foundation
import MomentsCore
import SwiftData
import UIKit

extension DailySendImageSource {
    /// The picture of a draft that did not go out, found by the photo's IDs: its
    /// page is closed, and the app may have been quit since. A photo in Recently
    /// Deleted is not sent, even while Apple Photos still has it.
    @MainActor
    static func photo(
        of draft: DailySendDraft, container: ModelContainer, thumbnails: PhoneThumbnails, shelf: ChapterShelf,
        recentPhotos: @escaping @MainActor @Sendable () -> RecentPhotosController = { RecentPhotosController() }
    ) -> DailySendImageSource {
        let sentID: String? = draft.photosLocalIdentifier
        let photoIDs: [String] = [sentID].compactMap { $0 } + (draft.otherPhotoIDs ?? [])
        let load: @MainActor @Sendable () async -> Data? = {
            for photoID in photoIDs {
                let libraryID: String = shelf.primaryPhotoID(for: photoID)
                guard shelf.photo(id: libraryID) != nil else { continue }
                let image: UIImage? = await thumbnails.image(for: libraryID, longEdgePixels: SharedPreview.maxPixelSize)
                if let image { return image.jpegData(compressionQuality: 0.9) }
            }
            guard let sentID, !isInRecentlyDeleted(photoIDs, in: container.mainContext) else { return nil }
            let image: UIImage? = await recentPhotos().image(forLocalIdentifier: sentID, longEdgePixels: SharedPreview.maxPixelSize)
            return image?.jpegData(compressionQuality: 0.9)
        }
        return .deferred { await load() }
    }

    /// True as well when the library cannot be read: then nothing is sent.
    @MainActor
    private static func isInRecentlyDeleted(_ photoIDs: [String], in context: ModelContext) -> Bool {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.deletedAt != nil })
        guard let deleted: [MediaItem] = try? context.fetch(descriptor) else { return true }
        let wanted = Set(photoIDs)
        return deleted.contains { (item: MediaItem) in
            let ids: [String] = [item.id, item.photosLocalIdentifier, item.photosCloudIdentifier].compactMap { $0 }
            return !wanted.isDisjoint(with: ids)
        }
    }
}
