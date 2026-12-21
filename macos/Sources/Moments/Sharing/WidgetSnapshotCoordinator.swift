// high-risk: builds and schedules shared App Group widget snapshots from library data
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreGraphics
import Foundation
import MomentsCore
import SwiftData

/// Shared Mac & iPhone coordinator that builds widget snapshots from SwiftData
/// off the main thread, debounces refreshes (~30 s coalesced), encodes stripped
/// 4:3 thumbnails off the main thread, and writes via ``WidgetSnapshotWriter``.
/// Unsigned or unavailable writers degrade to a complete no-op.
@MainActor
final class WidgetSnapshotCoordinator {
    static let shared = WidgetSnapshotCoordinator()

    private nonisolated static let watchedEntities: Set<String> = [
        String(describing: Memory.self), String(describing: Favorite.self),
        String(describing: MediaItem.self), String(describing: Trip.self),
        String(describing: Place.self), String(describing: PlaceOverride.self),
    ]

    private let writer: WidgetSnapshotWriter; private var authorNamesDefaults: UserDefaults
    private let minimumInterval: TimeInterval
    private let now: @Sendable () -> Date; private let calendar: @Sendable () -> Calendar
    private let thumbnailLoader: (@Sendable (ThumbnailSource) async -> CGImage?)?
    private let thumbnailCache: ThumbnailCache?
    private var container: ModelContainer?; private var debouncer: WidgetRefreshDebouncer?
    private var configGeneration: UInt64 = 0; private var nextRefreshID: UInt64 = 0
    private var activeRefresh: (id: UInt64, task: Task<Bool, Never>)?
    private var refreshWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
    private var observers: [NSObjectProtocol] = []

    init(
        writer: WidgetSnapshotWriter = .shared, authorNamesDefaults: UserDefaults = .standard,
        minimumInterval: TimeInterval = WidgetRefreshDebouncer.defaultMinimumInterval,
        now: @escaping @Sendable () -> Date = { Date() },
        calendar: @escaping @Sendable () -> Calendar = { .autoupdatingCurrent },
        thumbnailCache: ThumbnailCache? = nil,
        thumbnailLoader: (@Sendable (ThumbnailSource) async -> CGImage?)? = nil
    ) {
        self.writer = writer; self.authorNamesDefaults = authorNamesDefaults
        self.minimumInterval = minimumInterval; self.now = now; self.calendar = calendar
        self.thumbnailLoader = thumbnailLoader
        self.thumbnailCache = thumbnailCache
    }

    func configure(container: ModelContainer, authorNamesDefaults: UserDefaults? = nil, triggerInitialRefresh: Bool = true) {
        if let authorNamesDefaults { self.authorNamesDefaults = authorNamesDefaults }
        stop(); self.container = container
        guard writer.isAvailable else { return }
        // Observe insertions even before the first debounced thumbnail load.
        if thumbnailLoader == nil, thumbnailCache == nil { _ = ThumbnailCache.shared }
        debouncer = WidgetRefreshDebouncer(minimumInterval: minimumInterval, now: now) { [weak self] in
            if let self { _ = await self.refreshNow() }
        }
        installObservers(for: container)
        if triggerInitialRefresh { requestRefresh() }
    }

    func requestRefresh() {
        guard writer.isAvailable, container != nil, let debouncer else { return }
        Task { await debouncer.request() }
    }

    func stop(clearSnapshot: Bool = false) {
        configGeneration &+= 1
        container = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        activeRefresh?.task.cancel(); activeRefresh = nil
        if clearSnapshot { writer.clearSnapshot() } else { writer.invalidatePendingWrites() }
        resumeRefreshWaiters()
        if let debouncer { self.debouncer = nil; Task { await debouncer.cancel() } }
    }

    private func resumeRefreshWaiters() {
        let waiters = refreshWaiters; refreshWaiters.removeAll()
        for waiter in waiters { waiter.continuation.resume() }
    }

    private func cancelRefreshWaiter(_ id: UUID) {
        guard let idx = refreshWaiters.firstIndex(where: { $0.id == id }) else { return }
        refreshWaiters.remove(at: idx).continuation.resume()
    }

    @discardableResult
    func refreshNow() async -> Bool {
        let startGeneration = configGeneration
        guard !Task.isCancelled, writer.isAvailable, container != nil else { return false }
        while activeRefresh != nil {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled || activeRefresh == nil || configGeneration != startGeneration {
                        continuation.resume()
                    } else {
                        refreshWaiters.append((waiterID, continuation))
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.cancelRefreshWaiter(waiterID) }
            }
            guard !Task.isCancelled, configGeneration == startGeneration else { return false }
        }
        guard writer.isAvailable, let container else { return false }
        nextRefreshID &+= 1
        let refreshID = nextRefreshID
        let task = Task { @MainActor [weak self] () async -> Bool in
            defer {
                if let self, self.activeRefresh?.id == refreshID {
                    self.activeRefresh = nil
                    self.resumeRefreshWaiters()
                }
            }
            guard let self else { return false }
            return await self.performRefresh(container: container)
        }
        activeRefresh = (refreshID, task)
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func performRefresh(container: ModelContainer) async -> Bool {
        guard !Task.isCancelled else { return false }
        let writeEpoch = writer.currentWriteEpoch
        let myRaw = authorNamesDefaults.string(forKey: AuthorNames.myNameKey) ?? ""
        let partnerRaw = authorNamesDefaults.string(forKey: AuthorNames.partnerNameKey) ?? ""
        let defaultMy = AuthorNames.label(isOwn: true, myName: "", partnerName: "")
        let defaultPartner = AuthorNames.label(isOwn: false, myName: "", partnerName: "")
        let policy = WidgetPrivacyPolicy(hidePrivateTextOnLockScreen: true, alwaysHideTextOnLockScreen: writer.alwaysHideTextOnLockScreen)
        let currentNow = now(), currentCalendar = calendar(), writer = self.writer, loader = self.thumbnailLoader
        let sharing = SharingController.current
        let partnerPrivateNames: PrivateChapterNameLedger? = (sharing?.phase == .shared(isOwner: false)) ? sharing?.privateChapterNameLedger() : nil
        let partnerSharedTripIDs: Set<String> = (sharing?.phase == .shared(isOwner: false)) ? (sharing?.syncedSharedTripIDs ?? []) : []

        let buildTask = Task.detached(priority: .utility) {
            Self.buildSnapshotInputs(container: container, myName: myRaw, partnerName: partnerRaw,
                                     defaultMy: defaultMy, defaultPartner: defaultPartner,
                                     now: currentNow, calendar: currentCalendar, policy: policy,
                                     partnerPrivateNames: partnerPrivateNames,
                                     partnerSharedTripIDs: partnerSharedTripIDs)
        }
        let built = await withTaskCancellationHandler { await buildTask.value } onCancel: { buildTask.cancel() }
        guard !Task.isCancelled, writer.currentWriteEpoch == writeEpoch else { return false }
        if loader == nil, !built.ambiguousIDs.isEmpty {
            await (thumbnailCache ?? .shared).invalidateAmbiguousMediaIDs(built.ambiguousIDs)
        }
        var loadedImages: [String: CGImage] = [:]
        // The epoch predates selection. Never let a queued bookmark start
        // under a replacement row's cache edition after an earlier await.
        for (pid, request) in built.sourcesByPhotoID {
            guard !Task.isCancelled, writer.currentWriteEpoch == writeEpoch else { return false }
            if let loader {
                loadedImages[pid] = await loader(request.source)
            } else {
                loadedImages[pid] = await loadDefaultThumbnail(request)
            }
        }
        guard !Task.isCancelled, writer.currentWriteEpoch == writeEpoch else { return false }
        // Re-encode stripped 4:3 JPEGs and write App Group files strictly off main thread.
        let writeTask = Task.detached(priority: .utility) { () -> Bool in
            var thumbs: [String: Data] = [:]
            var filenames: [String: String] = [:]
            for (pid, cg) in loadedImages {
                guard !Task.isCancelled else { return false }
                if let request = built.sourcesByPhotoID[pid],
                   let jpeg = WidgetSnapshotWriter.prepareThumbnailJPEGData(from: cg) {
                    thumbs[request.filename] = jpeg
                    filenames[pid] = request.filename
                }
            }
            guard !Task.isCancelled else { return false }
            let snapshot = WidgetSnapshotBuilder.build(
                photos: built.selectedInputs, myDisplayName: myRaw, partnerDisplayName: partnerRaw,
                defaultMyName: defaultMy, defaultPartnerName: defaultPartner,
                now: currentNow, calendar: currentCalendar, privacyPolicy: policy,
                thumbnailFilenameForPhotoID: { filenames[$0] }
            )
            return writer.write(snapshot: snapshot, thumbnailDataByFilename: thumbs, expectedEpoch: writeEpoch)
        }
        return await withTaskCancellationHandler { await writeTask.value } onCancel: { writeTask.cancel() }
    }

    private func installObservers(for container: ModelContainer) {
        let center = NotificationCenter.default, targetID = ObjectIdentifier(container)
        // Invalidate on the saving queue before scheduling another refresh.
        // The writer checks this same epoch under its publication lock.
        observers.append(center.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { [weak self, writer] note in
            if let saved = note.object as? ModelContext, ObjectIdentifier(saved.container) != targetID { return }
            let changes = LibraryStore.changes(in: note.userInfo)
            guard !changes.isKnown || !changes.touchedEntities.isDisjoint(with: Self.watchedEntities) else { return }
            let media = String(describing: MediaItem.self)
            if !changes.isKnown || changes.deleted.contains(where: { $0.entityName == media })
                || changes.inserted.contains(where: { $0.entityName == media }) {
                writer.invalidatePendingWrites()
            }
            Task { @MainActor [weak self] in self?.requestRefresh() }
        })
        observers.append(center.addObserver(forName: .libraryDecisionChanged, object: nil, queue: .main) { [weak self] note in
            let key = note.object as? String
            guard key == nil || key == CrossDeviceSyncKeys.privateChapterNamesKey else { return }
            Task { @MainActor [weak self] in self?.requestRefresh() }
        })
        let wakeNames: [Notification.Name]
        #if os(macOS)
        wakeNames = [.NSCalendarDayChanged, NSApplication.didBecomeActiveNotification]
        #else
        wakeNames = [.NSCalendarDayChanged, UIApplication.significantTimeChangeNotification]
        #endif
        for name in wakeNames {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.requestRefresh() }
            })
        }
    }

    private struct ThumbnailRequest: Sendable {
        let source: ThumbnailSource
        let filename: String
        let originalOnly: Bool
    }

    // An older entry may still read its filename after a new snapshot wins.
    // Keep the persistent identifier private and give each row its own path.
    nonisolated static func thumbnailFilename(for row: PersistentIdentifier) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(row) else { return nil }
        return "thumb-\(SharedPreview.sha256(data)).jpg"
    }

    private struct BuiltInputs: Sendable {
        let selectedInputs: [WidgetSnapshotBuilder.PhotoInput]
        let sourcesByPhotoID: [String: ThumbnailRequest]
        let ambiguousIDs: Set<String>
    }

    private nonisolated static func buildSnapshotInputs(
        container: ModelContainer, myName: String, partnerName: String,
        defaultMy: String, defaultPartner: String, now: Date, calendar: Calendar, policy: WidgetPrivacyPolicy,
        partnerPrivateNames: PrivateChapterNameLedger? = nil,
        partnerSharedTripIDs: Set<String> = []
    ) -> BuiltInputs {
        let context = ModelContext(container)
        var memoryFetch = FetchDescriptor<Memory>()
        memoryFetch.relationshipKeyPathsForPrefetching = [\.mediaItem]
        let memories = (try? context.fetch(memoryFetch)) ?? []
        var favoriteFetch = FetchDescriptor<Favorite>(predicate: #Predicate { $0.isFavorite })
        favoriteFetch.relationshipKeyPathsForPrefetching = [\.mediaItem]
        let favorites = (try? context.fetch(favoriteFetch)) ?? []
        var tripFetch = FetchDescriptor<Trip>()
        let trips = (try? context.fetch(tripFetch)) ?? []

        let displayTitle: (Trip) -> String = { trip in
            let viewer: ChapterTitleViewer = (partnerSharedTripIDs.contains(trip.id) ? partnerPrivateNames.map(ChapterTitleViewer.partner) : nil) ?? .owner
            return ChapterDisplayTitleResolver.displayTitle(for: trip, viewer: viewer)
        }
        let tripNames = Dictionary(trips.compactMap { t -> (String, (updatedAt: Date, name: String))? in
            guard t.id != TimelineBuilder.unassignedTripID else { return nil }
            let n = displayTitle(t).trimmingCharacters(in: .whitespacesAndNewlines)
            return n.isEmpty ? nil : (t.id, (t.updatedAt, n))
        }, uniquingKeysWith: { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt ? rhs : lhs }
            return lhs.name <= rhs.name ? lhs : rhs
        })
        // Another record's link cannot establish which row a detached ID meant.
        // Resolve detached references independently, even when a favorite or
        // memory already links to one of the rows with that ID.
        var detachedIDs = Set<String>()
        for fav in favorites where fav.mediaItem == nil && fav.accountID == MomentsAccount.localID {
            if let id = fav.mediaID, !id.isEmpty { detachedIDs.insert(id) }
        }
        for mem in memories where mem.mediaItem == nil {
            if let id = mem.mediaID, !id.isEmpty { detachedIDs.insert(id) }
        }
        let live = ChunkedFetch.items(withIDs: detachedIDs, context: context).filter { $0.deletedAt == nil }
        let uniqueItems = Dictionary(grouping: live, by: \.id).compactMapValues { $0.count == 1 ? $0.first : nil }

        var favoriteIDs = Set<PersistentIdentifier>()
        var itemsByID: [String: MediaItem] = [:]
        for fav in favorites {
            guard let item = fav.mediaItem ?? fav.mediaID.flatMap({ uniqueItems[$0] }), item.deletedAt == nil else { continue }
            if fav.accountID == MomentsAccount.localID { favoriteIDs.insert(item.persistentModelID) }
            itemsByID[item.id] = item
        }
        var memoriesByPhoto: [String: [WidgetSnapshotBuilder.MemoryInput]] = [:]
        var conflictingIDs = Set<String>()
        for mem in memories {
            let text = mem.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let item = mem.mediaItem ?? mem.mediaID.flatMap({ uniqueItems[$0] }),
                  item.deletedAt == nil else { continue }
            // A memory wins over a favorite. Two different linked photos cannot
            // share one widget thumbnail or safely combine their memory text.
            if memoriesByPhoto[item.id] != nil, itemsByID[item.id]?.persistentModelID != item.persistentModelID {
                conflictingIDs.insert(item.id)
            }
            itemsByID[item.id] = item
            memoriesByPhoto[item.id, default: []].append(.init(id: mem.id, text: text, isOwn: mem.isOwn, createdAt: mem.createdAt,
                                                               updatedAt: mem.updatedAt, isSealedUntilBothWritten: mem.isSealedUntilBothWritten))
        }
        for id in conflictingIDs { itemsByID.removeValue(forKey: id) }
        let linkedPersistentIDs = Set(itemsByID.values.map(\.persistentModelID))
        var prefetchedByPersistentID: [PersistentIdentifier: MediaItem] = [:]
        let persistentIDList = Array(linkedPersistentIDs)
        for start in stride(from: 0, to: persistentIDList.count, by: ChunkedFetch.chunkSize) {
            let chunk = Array(persistentIDList[start..<min(start + ChunkedFetch.chunkSize, persistentIDList.count)])
            var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { chunk.contains($0.persistentModelID) })
            descriptor.relationshipKeyPathsForPrefetching = [\.trip, \.place, \.placeOverrides]
            for item in (try? context.fetch(descriptor)) ?? [] { prefetchedByPersistentID[item.persistentModelID] = item }
        }
        let resolvedItems = itemsByID.values.map { prefetchedByPersistentID[$0.persistentModelID] ?? $0 }
        let inputByID: [String: WidgetSnapshotBuilder.PhotoInput] = Dictionary(resolvedItems.compactMap { item -> (String, WidgetSnapshotBuilder.PhotoInput)? in
            guard item.deletedAt == nil else { return nil }
            let tripName = item.trip.flatMap { $0.id == TimelineBuilder.unassignedTripID ? nil : displayTitle($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let chapter = (tripName?.isEmpty == false ? tripName : nil) ?? item.tripID.flatMap { tripNames[$0]?.name }
            return (item.id, .init(
                photoID: item.id, tripID: item.tripID, chapterName: chapter, placeName: item.namedPlace,
                coarseCity: strictCoarseCity(of: item.place), captureDate: item.effectiveCaptureDate,
                localDayKey: item.localDayKey, isFavorite: favoriteIDs.contains(item.persistentModelID),
                isScreenshot: item.isScreenshot, memories: memoriesByPhoto[item.id] ?? []
            ))
        }, uniquingKeysWith: { first, _ in first })
        let preview = WidgetSnapshotBuilder.build(
            photos: Array(inputByID.values), myDisplayName: myName, partnerDisplayName: partnerName,
            defaultMyName: defaultMy, defaultPartnerName: defaultPartner, now: now, calendar: calendar, privacyPolicy: policy
        )
        var selectedIDs = Set(preview.onThisDay.map(\.photoID))
        if let pid = preview.latestFromPartner?.photoID { selectedIDs.insert(pid) }
        // Check even linked selections. Deleted rows can still have cached
        // pixels, and a failed lookup cannot prove uniqueness.
        let rows = Dictionary(grouping: ChunkedFetch.items(withIDs: selectedIDs, context: context), by: \.id)
        var sources: [String: ThumbnailRequest] = [:]
        var ambiguousIDs = Set<String>()
        for pid in selectedIDs {
            guard let item = itemsByID[pid], let filename = thumbnailFilename(for: item.persistentModelID) else { continue }
            let unique = rows[pid]?.count == 1 && rows[pid]?.first?.persistentModelID == item.persistentModelID
            if !unique { ambiguousIDs.insert(pid) }
            let source = unique ? ThumbnailSource(item: item) : ThumbnailSource(
                id: pid, photosLocalIdentifier: item.photosLocalIdentifier, bookmark: item.originalBookmarkData,
                isOwnPhoto: SyncModelCoding.isOwnPhoto(item)
            )
            sources[pid] = ThumbnailRequest(source: source, filename: filename, originalOnly: !unique)
        }
        return BuiltInputs(selectedInputs: selectedIDs.compactMap { inputByID[$0] },
                           sourcesByPhotoID: sources, ambiguousIDs: ambiguousIDs)
    }

    /// City-level name only (`PlaceKind.city`) so lock-screen summaries never leak spot/street names.
    private nonisolated static func strictCoarseCity(of place: Place?) -> String? {
        var current = place; var depth = 0
        while let candidate = current, depth < 4 {
            if candidate.kind == .city, let name = PlaceDisplayName.ownName(of: candidate) { return name }
            current = candidate.parent; depth += 1
        }
        return nil
    }

    private func loadDefaultThumbnail(_ request: ThumbnailRequest) async -> CGImage? {
        let cache = thumbnailCache ?? .shared
        let width = WidgetSnapshotWriter.maxThumbnailDimension, height = width * 3 / 4
        if request.originalOnly {
            return await cache.uncachedOriginal(localIdentifier: request.source.photosLocalIdentifier,
                                                bookmark: request.source.bookmark, width: width, height: height)
        }
        guard let image = await cache.image(
            for: request.source, width: width, height: height, allowNetworkAccess: false, priority: .utility
        ) else { return nil }
        #if os(macOS)
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        return image.cgImage
        #endif
    }
}
