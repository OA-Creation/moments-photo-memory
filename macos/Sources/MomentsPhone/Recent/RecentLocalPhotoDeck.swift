import Foundation
import MomentsCore
import UIKit

/// Pluggable image loader for `PhonePhotoPagerView` so `WritingPage` can page
/// seamlessly across both synced library photos (`PhoneThumbnails`) and
/// local-only recent Apple Photos assets (`RecentPhotosController`) without
/// duplicating the 120Hz zoomable UIKit pager.
@MainActor
struct PhoneLocalPhotoImageLoader {
    let edition: @MainActor (String) -> Int
    let bestCachedImage: @MainActor (String) -> UIImage?
    let exactCachedImage: @MainActor (String, Int) -> UIImage?
    let loadImage: @MainActor (String, Int) async -> UIImage?
    let isSyntheticDemo: @MainActor (String) -> Bool
    let displayAspectRatio: @MainActor (String, Double?) -> Double?
    let prefetch: @MainActor ([String], Int) async -> Void
}

/// Session deck handed from `RecentPage` to full-screen `WritingPage` (Product
/// #19), retiring the half-screen `RecentLocalPhotoSheet`. Keeps the ordered
/// recent local photos across visible day groups so swiping left/right moves
/// smoothly across local-only photos and library-backed photos alike while
/// persisting drafts through `RecentDayMemoryStore` and `PhoneActions`.
@MainActor
final class PhoneRecentPhotoDeck {
    let photos: [RecentLocalPhoto]
    let orderedIDs: [String]
    private let photosByID: [String: RecentLocalPhoto]
    private let videoPhotoIDs: Set<String>
    private let videoDurationsByPhotoID: [String: Double]
    private let livePhotoIDs: Set<String>
    private let photosController: RecentPhotosController
    private let dayMemoryStore: RecentDayMemoryStore
    private let persistDraftHandler: @MainActor (String, RecentLocalPhoto) -> Void

    init(
        photos: [RecentLocalPhoto],
        videoPhotoIDs: Set<String> = [],
        videoDurationsByPhotoID: [String: Double] = [:],
        livePhotoIDs: Set<String> = [],
        photosController: RecentPhotosController,
        dayMemoryStore: RecentDayMemoryStore,
        onPersistDraft: @escaping @MainActor (String, RecentLocalPhoto) -> Void
    ) {
        var seen: Set<String> = []
        var uniquePhotos: [RecentLocalPhoto] = []
        var lookup: [String: RecentLocalPhoto] = [:]
        uniquePhotos.reserveCapacity(photos.count)
        lookup.reserveCapacity(photos.count)
        for photo in photos where seen.insert(photo.id).inserted {
            uniquePhotos.append(photo)
            lookup[photo.id] = photo
        }
        self.photos = uniquePhotos
        self.orderedIDs = uniquePhotos.map(\.id)
        self.photosByID = lookup
        self.videoPhotoIDs = videoPhotoIDs
        self.videoDurationsByPhotoID = videoDurationsByPhotoID
        self.livePhotoIDs = livePhotoIDs
        self.photosController = photosController
        self.dayMemoryStore = dayMemoryStore
        self.persistDraftHandler = onPersistDraft
    }

    func photo(for id: String) -> RecentLocalPhoto? {
        photosByID[id]
    }

    func libraryPhotoID(for id: String, in shelf: ChapterShelf) -> String? {
        guard let libID = photosByID[id]?.libraryPhotoID else { return nil }
        let canonical: String = shelf.primaryPhotoID(for: libID)
        return shelf.photo(id: canonical) != nil ? canonical : nil
    }

    func initialDraft(for photo: RecentLocalPhoto, actions: PhoneActions) -> String {
        let cachedCloudID: String? = photo.localAssetID.flatMap { localID in
            photosController.assets.first(where: { $0.localIdentifier == localID })?.cloudIdentifier
        }
        let syncedDraft: String = actions.recentLocalPhotoDraft(forCloudIdentifier: cachedCloudID)
        if !syncedDraft.isEmpty {
            return syncedDraft
        }
        return dayMemoryStore.localPhotoMemory(for: photo.id)
    }

    func saveDraft(_ text: String, for photo: RecentLocalPhoto) {
        persistDraftHandler(text, photo)
    }

    func playbackInfo(for photo: RecentLocalPhoto) -> PhoneMediaPlaybackInfo? {
        let kind: MediaKind
        if videoPhotoIDs.contains(photo.id) {
            kind = .video
        } else if livePhotoIDs.contains(photo.id) {
            kind = .live
        } else {
            return nil
        }
        let cloudID: String? = photo.localAssetID.flatMap { localID in
            photosController.assets.first(where: { $0.localIdentifier == localID })?.cloudIdentifier
        }
        return PhoneMediaPlaybackInfo(
            photoID: photo.id,
            kind: kind,
            duration: videoDurationsByPhotoID[photo.id],
            isOwnPhoto: true,
            photosLocalIdentifier: photo.localAssetID,
            photosCloudIdentifier: cloudID
        )
    }

    func makeImageLoader(thumbnails: PhoneThumbnails, shelf: ChapterShelf) -> PhoneLocalPhotoImageLoader {
        PhoneLocalPhotoImageLoader(
            edition: { [weak self, thumbnails, shelf] pageID in
                if let libID = self?.libraryPhotoID(for: pageID, in: shelf) {
                    return thumbnails.edition(of: libID)
                }
                return 0
            },
            bestCachedImage: { [weak self, thumbnails, shelf] pageID in
                guard let self else { return nil }
                if let libID = self.libraryPhotoID(for: pageID, in: shelf) {
                    return thumbnails.bestCachedImage(for: libID)
                }
                guard let localID = self.photosByID[pageID]?.localAssetID else { return nil }
                return self.photosController.anyCachedThumbnail(forLocalIdentifier: localID)
            },
            exactCachedImage: { [weak self, thumbnails, shelf] pageID, longEdge in
                guard let self else { return nil }
                if let libID = self.libraryPhotoID(for: pageID, in: shelf) {
                    return thumbnails.cachedImage(for: libID, longEdgePixels: longEdge)
                }
                guard let localID = self.photosByID[pageID]?.localAssetID else { return nil }
                return self.photosController.cachedImage(forLocalIdentifier: localID, longEdgePixels: longEdge)
            },
            loadImage: { [weak self, thumbnails, shelf] pageID, longEdge in
                guard let self else { return nil }
                if let libID = self.libraryPhotoID(for: pageID, in: shelf) {
                    return await thumbnails.image(for: libID, longEdgePixels: longEdge)
                }
                guard let localID = self.photosByID[pageID]?.localAssetID else { return nil }
                return await self.photosController.image(forLocalIdentifier: localID, longEdgePixels: longEdge)
            },
            isSyntheticDemo: { [weak self, thumbnails, shelf] pageID in
                if let libID = self?.libraryPhotoID(for: pageID, in: shelf) {
                    return thumbnails.isSyntheticDemo(photoID: libID)
                }
                return false
            },
            displayAspectRatio: { [weak self, thumbnails, shelf] pageID, shelfRatio in
                if let libID = self?.libraryPhotoID(for: pageID, in: shelf) {
                    return thumbnails.displayAspectRatio(for: libID, shelfAspectRatio: shelfRatio)
                }
                return shelfRatio
            },
            prefetch: { [weak self, thumbnails, shelf] pageIDs, longEdge in
                guard let self, longEdge > 0 else { return }
                var libraryIDs: [String] = []
                var localIDs: [String] = []
                for pageID in pageIDs {
                    if let libID = self.libraryPhotoID(for: pageID, in: shelf) {
                        libraryIDs.append(libID)
                    } else if let localID = self.photosByID[pageID]?.localAssetID {
                        localIDs.append(localID)
                    }
                }
                if !libraryIDs.isEmpty {
                    await thumbnails.prefetch(photoIDs: libraryIDs, longEdgePixels: longEdge)
                }
                for localID in localIDs {
                    if Task.isCancelled { return }
                    _ = await self.photosController.image(forLocalIdentifier: localID, longEdgePixels: longEdge)
                }
            }
        )
    }
}
