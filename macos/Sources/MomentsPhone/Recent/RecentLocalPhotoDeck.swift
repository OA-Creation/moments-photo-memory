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
    /// Per-photo serialized async cloud-ID lookup tasks (used only when
    /// `photosController.cachedCloudIdentifier` is not yet populated).
    private var pendingCloudLookupTasks: [String: Task<Void, Never>] = [:]
    /// Cloud identifiers found by those lookups. A box asks once, so leaving it
    /// or taking its words back does not wait for the system again.
    private var foundCloudIDByPhotoID: [String: String] = [:]
    /// Photos whose words a pause saved and whose box has not been left since.
    private var unfinishedPhotoIDs: Set<String> = []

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

    deinit {
        for task in pendingCloudLookupTasks.values {
            task.cancel()
        }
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
        let localID: String = photo.localAssetID ?? photo.id
        let cachedCloudID: String? = cloudIdentifier(for: photo)
        let syncedDraft: String = actions.recentLocalPhotoDraft(forCloudIdentifier: cachedCloudID)
        if !syncedDraft.isEmpty {
            return syncedDraft
        }
        // It may be in the library, though the page does not show it as such.
        return actions.recentWords(
            localIdentifier: localID,
            cloudIdentifier: cachedCloudID,
            kept: dayMemoryStore.localPhotoMemory(for: photo.id)
        )
    }

    /// Looks up a cloud identifier that is not known yet, so `initialDraft` can
    /// find a memory written on another device. False if nothing new was found.
    func findCloudIdentifier(for photo: RecentLocalPhoto) async -> Bool {
        guard cloudIdentifier(for: photo) == nil else { return false }
        let localID: String = photo.localAssetID ?? photo.id
        guard let found = await photosController.cloudIdentifier(forLocalIdentifier: localID), !found.isEmpty else {
            return false
        }
        foundCloudIDByPhotoID[photo.id] = found
        return true
    }

    /// Persists a local photo draft synchronously to both `dayMemoryStore` and
    /// `PhoneActions` whenever `cloudIdentifier` is cached in `photosController`,
    /// eliminating any async window during fast paging, clearing, autosaving,
    /// or backgrounding. When `cloudIdentifier` is not cached yet, cancels any
    /// prior lookup for `photo.id` and re-reads the latest text from
    /// `dayMemoryStore` upon completion so stale drafts can never overwrite newer edits.
    func saveDraft(
        _ text: String,
        for photo: RecentLocalPhoto,
        stage: RecentDraftStage = .finished,
        openedWith: String = "",
        actions: PhoneActions? = nil
    ) {
        if stage == .pause {
            unfinishedPhotoIDs.insert(photo.id)
        } else {
            unfinishedPhotoIDs.remove(photo.id)
        }
        if let customPersistHandler {
            customPersistHandler(text, photo)
            return
        }
        let resolvedActions: PhoneActions? = actions ?? self.actions
        dayMemoryStore.saveLocalPhotoMemory(text, for: photo.id)
        pendingCloudLookupTasks[photo.id]?.cancel()
        pendingCloudLookupTasks.removeValue(forKey: photo.id)

        guard let resolvedActions else { return }
        let localID: String = photo.localAssetID ?? photo.id
        let cachedCloudID: String? = cloudIdentifier(for: photo)
        // A photo the library knows by its local identifier needs no lookup.
        if cachedCloudID != nil || resolvedActions.isInLibrary(localIdentifier: localID) {
            let outcome: RecentDraftSaveOutcome = resolvedActions.saveRecentLocalPhotoDraft(
                text,
                localIdentifier: localID,
                cloudIdentifier: cachedCloudID,
                stage: stage,
                openedWith: openedWith
            )
            handleSaveOutcome(outcome, for: photo)
            return
        }

        let photoID: String = photo.id
        // Someone who leaves before the answer comes has to save again, as
        // finished: nobody would end a box set aside after that.
        if stage == .background { unfinishedPhotoIDs.insert(photoID) }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let cloudID: String? = await self.photosController.cloudIdentifier(forLocalIdentifier: localID)
            guard !Task.isCancelled else { return }
            if let cloudID, !cloudID.isEmpty { self.foundCloudIDByPhotoID[photoID] = cloudID }
            let latestText: String = self.dayMemoryStore.localPhotoMemory(for: photoID)
            let outcome: RecentDraftSaveOutcome = resolvedActions.saveRecentLocalPhotoDraft(
                latestText,
                localIdentifier: localID,
                cloudIdentifier: cloudID,
                stage: stage,
                openedWith: openedWith
            )
            if stage == .background { self.unfinishedPhotoIDs.remove(photoID) }
            self.handleSaveOutcome(outcome, for: photo)
            self.pendingCloudLookupTasks.removeValue(forKey: photoID)
        }
        pendingCloudLookupTasks[photoID] = task
    }

    /// Newer letters are in the box than the running lookup would save. Were it
    /// to finish now, the page would switch to the library photo with the older
    /// words and drop these letters. The next pause, or leaving, saves them all
    /// and looks again; `dayMemoryStore` keeps the older words until then.
    func typingContinued(for photo: RecentLocalPhoto) {
        pendingCloudLookupTasks.removeValue(forKey: photo.id)?.cancel()
    }

    /// Leaving the box must save again, even if the text is back to what it was.
    func hasUnfinishedDraft(for photo: RecentLocalPhoto) -> Bool {
        unfinishedPhotoIDs.contains(photo.id)
    }

    private func handleSaveOutcome(_ outcome: RecentDraftSaveOutcome, for photo: RecentLocalPhoto) {
        switch outcome {
        case .attachedToMediaItem(let mediaID):
            attachedLibraryIDByPhotoID[photo.id] = mediaID
            dayMemoryStore.saveLocalPhotoMemory("", for: photo.id)
        case .heldInLibrary:
            dayMemoryStore.saveLocalPhotoMemory("", for: photo.id)
        case .savedSyncedDraft, .savedLocalOnly, .cleared:
            break
        }
    }

    func cloudIdentifier(for photo: RecentLocalPhoto) -> String? {
        photosController.cachedCloudIdentifier(forLocalIdentifier: photo.localAssetID ?? photo.id)
            ?? foundCloudIDByPhotoID[photo.id]
    }

    func waitForPendingLookups() async {
        while !pendingCloudLookupTasks.isEmpty {
            let tasks = Array(pendingCloudLookupTasks.values)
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
