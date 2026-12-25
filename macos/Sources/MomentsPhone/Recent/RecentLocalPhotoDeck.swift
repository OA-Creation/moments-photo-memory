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
/// persisting drafts synchronously whenever a cached `cloudIdentifier` is
/// available (eliminating stale-draft resurrection on fast paging, clearing,
/// autosave, or app backgrounding).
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
    private let actions: PhoneActions?
    private let customPersistHandler: (@MainActor (String, RecentLocalPhoto) -> Void)?
    /// Records mid-deck graduations when `saveRecentLocalPhotoDraft` returns
    /// `.attachedToMediaItem(mediaID:)` so paging away and back in the same
    /// deck reads the real `Memory` instead of appearing empty.
    private var attachedLibraryIDByPhotoID: [String: String] = [:]
    /// Running lookups of cloud identifiers that were not known yet. They
    /// carry no words, so a late answer cannot overwrite newer ones.
    private var lookupTasks: [String: Task<Void, Never>] = [:]
    private var unfinishedPhotoIDs: Set<String> = []
    private var wordsAtStartByPhotoID: [String: String] = [:]
    private let boxPrefix: String = UUID().uuidString

    init(
        photos: [RecentLocalPhoto],
        videoPhotoIDs: Set<String> = [],
        videoDurationsByPhotoID: [String: Double] = [:],
        livePhotoIDs: Set<String> = [],
        photosController: RecentPhotosController,
        dayMemoryStore: RecentDayMemoryStore,
        actions: PhoneActions? = nil,
        onPersistDraft: (@MainActor (String, RecentLocalPhoto) -> Void)? = nil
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
        self.actions = actions
        self.customPersistHandler = onPersistDraft
    }

    func photo(for id: String) -> RecentLocalPhoto? {
        photosByID[id]
    }

    /// The library photo behind `id`, whether or not a chapter here shows it.
    func storedLibraryPhotoID(for id: String) -> String? {
        attachedLibraryIDByPhotoID[id] ?? photosByID[id]?.libraryPhotoID
    }

    func libraryPhotoID(for id: String, in shelf: ChapterShelf) -> String? {
        guard let libID = storedLibraryPhotoID(for: id) else {
            return nil
        }
        let canonical: String = shelf.primaryPhotoID(for: libID)
        return shelf.photo(id: canonical) != nil ? canonical : nil
    }

    func initialDraft(for photo: RecentLocalPhoto, actions: PhoneActions) -> String {
        if let attachedID = attachedLibraryIDByPhotoID[photo.id] {
            let attachedText: String = actions.memoryText(for: attachedID)
            if !attachedText.isEmpty {
                return attachedText
            }
        }
        let cachedCloudID: String? = cloudIdentifier(for: photo)
        if let kept = actions.keptRecentWords(localID: photo.localAssetID ?? photo.id, cloudID: cachedCloudID) {
            return kept.words
        }
        let syncedDraft: String = actions.recentLocalPhotoDraft(forCloudIdentifier: cachedCloudID)
        if !syncedDraft.isEmpty {
            return syncedDraft
        }
        // In the library, but the list does not know it yet.
        let stored: String = actions.libraryWords(localID: photo.localAssetID ?? photo.id, cloudID: cachedCloudID)
        if !stored.isEmpty {
            return stored
        }
        return dayMemoryStore.localPhotoMemory(for: photo.id)
    }

    /// Persists a local photo draft at once to `dayMemoryStore` and
    /// `PhoneActions`, whether or not the photo's cloud identifier is known.
    ///
    /// `finished` is false for a pause in typing: the words stay on this iPhone
    /// and the photo is not yet tied to its library item, which would swap the
    /// open text field. Leaving the box saves them with `finished: true`.
    func saveDraft(_ text: String, for photo: RecentLocalPhoto, finished: Bool = true, actions: PhoneActions? = nil) {
        if finished {
            unfinishedPhotoIDs.remove(photo.id)
        } else {
            unfinishedPhotoIDs.insert(photo.id)
        }
        if let customPersistHandler {
            customPersistHandler(text, photo)
            return
        }
        dayMemoryStore.saveLocalPhotoMemory(text, for: photo.id)
        guard let resolvedActions = actions ?? self.actions else { return }
        let outcome: RecentDraftSaveOutcome = resolvedActions.saveRecentLocalPhotoDraft(
            text,
            localIdentifier: photo.localAssetID ?? photo.id,
            cloudIdentifier: cloudIdentifier(for: photo),
            finished: finished,
            wordsAtStart: wordsAtStartByPhotoID[photo.id] ?? ""
        )
        handleSaveOutcome(outcome, for: photo)
        lookUpCloudIdentifierIfNeeded(for: photo, actions: resolvedActions)
    }

    private func lookUpCloudIdentifierIfNeeded(for photo: RecentLocalPhoto, actions: PhoneActions) {
        guard cloudIdentifier(for: photo) == nil, lookupTasks[photo.id] == nil else { return }
        let localID: String = photo.localAssetID ?? photo.id
        lookupTasks[photo.id] = Task { @MainActor [weak self, photosController] in
            let found: String? = await photosController.cloudIdentifier(forLocalIdentifier: localID)
            self?.lookupTasks.removeValue(forKey: photo.id)
            if let found, !found.isEmpty { actions.recentCloudIDFound(found, forLocalID: localID) }
        }
    }

    /// The writing box of `photo` opened with `words` in it. Until it closes, no
    /// Recent draft joins the library.
    func boxOpened(for photo: RecentLocalPhoto, words: String, actions: PhoneActions) {
        wordsAtStartByPhotoID[photo.id] = words.trimmingCharacters(in: .whitespacesAndNewlines)
        boxShown(for: photo.id, actions: actions)
        lookUpCloudIdentifierIfNeeded(for: photo, actions: actions)
    }

    /// The page came back into sight with its box still open.
    func boxShown(for photoID: String, actions: PhoneActions) {
        actions.openRecentBoxes.insert(boxPrefix + photoID)
    }

    /// Call it after the last save of the box.
    func boxClosed(for photoID: String, actions: PhoneActions) {
        guard actions.openRecentBoxes.remove(boxPrefix + photoID) != nil else { return }
        actions.finishKeptRecentWords()
    }

    /// A pause saved words of this photo and the box has not been left since.
    func hasUnfinishedDraft(for photo: RecentLocalPhoto) -> Bool {
        unfinishedPhotoIDs.contains(photo.id)
    }

    private func handleSaveOutcome(_ outcome: RecentDraftSaveOutcome, for photo: RecentLocalPhoto) {
        if case .attachedToMediaItem(let mediaID) = outcome {
            attachedLibraryIDByPhotoID[photo.id] = mediaID
            dayMemoryStore.saveLocalPhotoMemory("", for: photo.id)
        }
    }

    func cloudIdentifier(for photo: RecentLocalPhoto) -> String? {
        photosController.cachedCloudIdentifier(forLocalIdentifier: photo.localAssetID ?? photo.id)
            ?? actions?.recentCloudIDByLocalID[photo.localAssetID ?? photo.id]
    }

    func waitForPendingLookups() async {
        while !lookupTasks.isEmpty {
            let tasks = Array(lookupTasks.values)
            for task in tasks {
                await task.value
            }
        }
    }

    func bestCachedImage(for pageID: String, thumbnails: PhoneThumbnails, shelf: ChapterShelf) -> UIImage? {
        if let libID = libraryPhotoID(for: pageID, in: shelf) {
            return thumbnails.bestCachedImage(for: libID)
        }
        guard let localID = photosByID[pageID]?.localAssetID else { return nil }
        return photosController.anyCachedThumbnail(forLocalIdentifier: localID)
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
        let localID: String? = photo.localAssetID
        let cloudID: String? = localID.flatMap { photosController.cachedCloudIdentifier(forLocalIdentifier: $0) }
        return PhoneMediaPlaybackInfo(
            photoID: photo.id,
            kind: kind,
            duration: videoDurationsByPhotoID[photo.id],
            isOwnPhoto: true,
            photosLocalIdentifier: localID,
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
                self?.bestCachedImage(for: pageID, thumbnails: thumbnails, shelf: shelf)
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
