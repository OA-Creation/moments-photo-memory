import Foundation
import MomentsCore
import Observation
import SwiftData

/// Bursts of near-identical photos, shown as one stack everywhere. Screens
/// call `update(items:decisions:)` with what they already queried; the
/// stacks are rebuilt only when photos, decisions or analysis changed.
///
/// What someone changes about a stack (cover, unstack, a photo taken out) is
/// stored as a `UserGroup` of kind `.stack` holding a `StackDecision`, so it
/// is kept, synced like other groups, and either partner can change it.
@MainActor
@Observable
final class PhotoStackModel {
    private(set) var index: PhotoStackIndex = .empty
    /// Cross-partner duplicate resolution across the current media items
    /// (both photos and videos, including synced items without `perceptualHash`).
    private(set) var duplicates: CrossPartnerDuplicateResolution = .empty
    /// Moves whenever `index` or `duplicates` changes; screens regroup on it.
    private(set) var generation = 0
    /// The last change, offered as Undo in the viewer.
    private(set) var lastChange: Change?

    @ObservationIgnored private let analysis: PhotoStackAnalysisStore
    @ObservationIgnored private let detector: PhotoStackDetector
    /// What the last detection ran on; the analysis is added when it runs.
    @ObservationIgnored private var photos: [StackPhoto] = []
    /// The store's list of `photos` not put together yet: the next detection
    /// puts it together off the main thread first (see `update`).
    @ObservationIgnored private var pendingPhotos: (@Sendable () -> [StackPhoto])?
    /// Cross-partner duplicate candidates for the current media list.
    @ObservationIgnored private var duplicateCandidates: [CrossPartnerDuplicateCandidate] = []
    /// Off-main loader for cross-partner duplicate candidates on large libraries.
    @ObservationIgnored private var pendingDuplicateCandidates: (@Sendable () -> [CrossPartnerDuplicateCandidate])?
    @ObservationIgnored private var decisions: [StackDecision] = []
    @ObservationIgnored private var photosKey: Int?
    @ObservationIgnored private var decisionsKey: Int?
    @ObservationIgnored private var detectedRevision: Int?
    @ObservationIgnored private var detection: Task<Void, Never>?
    @ObservationIgnored private var refreshToken = 0
    /// Move whenever newer photos or decisions arrive, so a slower
    /// background refresh never puts older ones back.
    @ObservationIgnored private var photosVersion = 0
    @ObservationIgnored private var decisionsVersion = 0
    /// True only when `photos` represents the full live library (never a filtered subset),
    /// so historical `featurePrint` vectors can be safely compacted after detection.
    @ObservationIgnored private var hasFullLibraryPhotos = false
    /// The photos key a screen's source key last stood for, so a visit that
    /// passes the same source key skips hashing every photo. Cleared when it
    /// would grow past `memoLimit`.
    @ObservationIgnored private var photosKeyBySource: [Int: Int] = [:]
    /// How many source keys are remembered; a handful of screens is all there is.
    private static let memoLimit = 8
    /// Cached viewer paging index for the last grid order + stack generation so
    /// opening `PhotoViewer` on a 2,000+ photo library reuses it in O(1).
    @ObservationIgnored private var cachedPagingEntry: (generation: Int, itemIDs: [String], paging: StackPaging)?

    struct Change: Equatable {
        enum Kind: Equatable { case cover, unstack, remove }
        let id = UUID()
        let kind: Kind
        let stackID: String
        /// The decision before the change; `nil` when there was none.
        let previous: Data?
        /// What the window's Undo is registered against, so the viewer's own
        /// Undo can take back exactly this change from it.
        let undoTarget = UndoTarget()

        static func == (lhs: Change, rhs: Change) -> Bool { lhs.id == rhs.id }
    }

    final class UndoTarget {}

    init(analysis: PhotoStackAnalysisStore = .shared, detector: PhotoStackDetector = PhotoStackDetector()) {
        self.analysis = analysis
        self.detector = detector
    }

    /// The analysis revision, for the app to fold new results in.
    var analysisRevision: Int { analysis.revision }

    func stack(containing itemID: String) -> PhotoStack? {
        index.stack(containing: itemID)
    }

    /// Folded partner duplicate counterpart IDs for `itemID`.
    func counterpartIDs(for itemID: String) -> [String] {
        duplicates.counterpartIDs(for: itemID)
    }

    /// Canonical display ID for `itemID` when part of a cross-partner duplicate pair.
    func primaryID(for itemID: String) -> String {
        duplicates.primaryID(for: itemID)
    }

    /// All IDs in the cross-partner duplicate group containing `itemID` (primary first).
    func foldedGroupIDs(for itemID: String) -> [String] {
        duplicates.allIDs(for: itemID)
    }

    /// Cached `StackPaging` for `itemIDs` at the current stack/duplicate `generation`.
    func cachedPaging(for itemIDs: [String]) -> StackPaging {
        if let cached = cachedPagingEntry,
           cached.generation == generation,
           cached.itemIDs == itemIDs {
            return cached.paging
        }
        let ordered = duplicates.isEmpty ? itemIDs : duplicates.foldOrderedIDs(itemIDs)
        let built = StackPaging(order: ordered, stacks: index)
        cachedPagingEntry = (generation: generation, itemIDs: itemIDs, paging: built)
        return built
    }

    /// Screens pass what they already queried. Nothing runs when photos,
    /// decisions and analysis are unchanged. The first detection runs at once,
    /// so the first grid is already folded; later ones run in the background
    /// and screens regroup when `generation` moves.
    ///
    /// With a `sourceKey` the screen has already hashed what the photos are
    /// made of (the store's per-photo sum, the count and the screen's name), so
    /// a visit that passes a key seen before reuses the photos key from then
    /// instead of hashing every photo again.
    @discardableResult
    func update(
        items: [MediaItem],
        decisions records: [UserGroup],
        waits: Bool = false,
        sourceKey: Int? = nil
    ) -> PhotoStackIndex {
        let photosKey: Int
        if let sourceKey, let known = photosKeyBySource[sourceKey] {
            photosKey = known
        } else {
            photosKey = Self.key(of: items)
            if let sourceKey {
                if photosKeyBySource.count >= Self.memoLimit { photosKeyBySource.removeAll(keepingCapacity: true) }
                photosKeyBySource[sourceKey] = photosKey
            }
        }
        return apply(items: items, records: records, waits: waits, photosKey: photosKey)
    }

    /// A page that passes exactly the store's current (live) photos hands over
    /// the key the store keeps as a running per-photo sum, so the first visit
    /// does not hash every photo on the main thread. `photoCount` is that same
    /// store list's count: when the list handed in has another size, it is a
    /// subset (or another list) and is hashed as before, so a subset can never
    /// be folded with the full set's key.
    ///
    /// `storePhotos` hands over the store's own list of those photos' stack
    /// fields (`LibraryStore.liveStackPhotoList()`), read when the store
    /// applied each save; with it a moved key costs no read of any model,
    /// and the list (50,000 entries on a large library) is put together off
    /// the main thread by the detection that follows. It is only used for
    /// the store's own list, like the key.
    @discardableResult
    func update(
        items: [MediaItem],
        decisions records: [UserGroup],
        waits: Bool = false,
        photosKey storePhotosKey: Int,
        photoCount: Int,
        storePhotos: (@Sendable () -> [StackPhoto])? = nil
    ) -> PhotoStackIndex {
        let isStoreList: Bool = items.count == photoCount
        let photosKey: Int = isStoreList ? storePhotosKey : Self.key(of: items)
        return apply(
            items: items,
            records: records,
            waits: waits,
            photosKey: photosKey,
            storePhotos: isStoreList ? storePhotos : nil,
            isFullLibrary: isStoreList
        )
    }

    private func apply(
        items: [MediaItem],
        records: [UserGroup],
        waits: Bool,
        photosKey: Int,
        storePhotos: (@Sendable () -> [StackPhoto])? = nil,
        isFullLibrary: Bool = false
    ) -> PhotoStackIndex {
        let decisionsKey = Self.key(of: records)
        guard photosKey != self.photosKey || decisionsKey != self.decisionsKey || analysis.revision != detectedRevision else {
            return index
        }
        let isFirst = detectedRevision == nil
        if photosKey != self.photosKey {
            hasFullLibraryPhotos = isFullLibrary
            if let storePhotos {
                pendingPhotos = storePhotos
                if waits || isFirst {
                    duplicateCandidates = Self.duplicateCandidates(of: items)
                    pendingDuplicateCandidates = nil
                } else if let container = items.first?.modelContext?.container {
                    pendingDuplicateCandidates = { Self.fetchDuplicateCandidates(in: container) }
                } else {
                    duplicateCandidates = Self.duplicateCandidates(of: items)
                    pendingDuplicateCandidates = nil
                }
            } else {
                photos = Self.photos(of: items)
                pendingPhotos = nil
                duplicateCandidates = Self.duplicateCandidates(of: items)
                pendingDuplicateCandidates = nil
            }
            self.photosKey = photosKey
            photosVersion += 1
        }
        if decisionsKey != self.decisionsKey {
            decisions = records.compactMap(Self.decision(of:))
            self.decisionsKey = decisionsKey
            decisionsVersion += 1
        }
        detect(waits: waits || isFirst)
        return index
    }

    /// New analysis results: detects again with the photos already known.
    func analysisChanged() {
        guard detectedRevision != nil, analysis.revision != detectedRevision else { return }
        detect(waits: false)
    }

    /// Reads everything again in the background, for changes made while no
    /// screen that passes its photos is showing (an import over the Map, say).
    func refresh(container: ModelContainer) {
        refreshToken += 1
        let token = refreshToken
        let photosVersion = self.photosVersion
        let decisionsVersion = self.decisionsVersion
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .utility) { () -> Snapshot in
                let context = ModelContext(container)
                let items = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.deletedAt == nil }))) ?? []
                let stackKind = UserGroup.Kind.stack.rawValue
                let records = (try? context.fetch(FetchDescriptor<UserGroup>(predicate: #Predicate { $0.kindRaw == stackKind }))) ?? []
                return Snapshot(
                    photos: Self.photos(of: items),
                    duplicateCandidates: Self.duplicateCandidates(of: items),
                    photosKey: Self.key(of: items),
                    decisions: records.compactMap(Self.decision(of:)),
                    decisionsKey: Self.key(of: records)
                )
            }.value
            guard let self, token == self.refreshToken else { return }
            var changed = self.analysis.revision != self.detectedRevision
            // Only parts nobody replaced while the store was read.
            if photosVersion == self.photosVersion, snapshot.photosKey != self.photosKey {
                self.photos = snapshot.photos
                self.pendingPhotos = nil
                self.duplicateCandidates = snapshot.duplicateCandidates
                self.pendingDuplicateCandidates = nil
                self.photosKey = snapshot.photosKey
                self.hasFullLibraryPhotos = true
                self.photosVersion += 1
                changed = true
            }
            if decisionsVersion == self.decisionsVersion, snapshot.decisionsKey != self.decisionsKey {
                self.decisions = snapshot.decisions
                self.decisionsKey = snapshot.decisionsKey
                self.decisionsVersion += 1
                changed = true
            }
            if changed { self.detect(waits: false) }
        }
    }

    private struct Snapshot: Sendable {
        let photos: [StackPhoto]
        let duplicateCandidates: [CrossPartnerDuplicateCandidate]
        let photosKey: Int
        let decisions: [StackDecision]
        let decisionsKey: Int
    }

    private func detect(waits: Bool) {
        let decisions = self.decisions
        let detector = self.detector
        let analysis = self.analysis
        detectedRevision = analysis.revision
        detection?.cancel()
        detection = nil
        // While the saved analysis is still being read, wait for it, so
        // stacks don't fold once by hash and again by feature print.
        if waits, analysis.isLoaded {
            // A detection that waits (the first grid, a stack edit) folds
            // at once: the store's list is put together here.
            if let pending = pendingPhotos {
                photos = pending()
                pendingPhotos = nil
            }
            if let pendingDupes = pendingDuplicateCandidates {
                duplicateCandidates = pendingDupes()
                pendingDuplicateCandidates = nil
            }
            let result = Self.detect(
                photos,
                duplicateCandidates: duplicateCandidates,
                analysis: analysis.entries,
                decisions: decisions,
                detector: detector
            )
            apply(result.index, duplicates: result.duplicates)
            if hasFullLibraryPhotos {
                analysis.compactHistoricalFeaturePrintsInBackground(photos: result.burstPhotos, detector: detector)
            }
            return
        }
        let known: [StackPhoto] = photos
        let pending: (@Sendable () -> [StackPhoto])? = pendingPhotos
        let knownDupes: [CrossPartnerDuplicateCandidate] = duplicateCandidates
        let pendingDupes: (@Sendable () -> [CrossPartnerDuplicateCandidate])? = pendingDuplicateCandidates
        let version: Int = photosVersion
        let isFullLibrary: Bool = hasFullLibraryPhotos
        detection = Task { [weak self] in
            var current: [StackPhoto] = known
            var currentDupes: [CrossPartnerDuplicateCandidate] = knownDupes
            if let pending {
                // The store's list, put together off the main thread, and
                // kept for later detections unless newer photos came
                // meanwhile (a cancelled detection keeps it too).
                current = await Task.detached(priority: .userInitiated) { () -> [StackPhoto] in pending() }.value
                if let model = self, model.photosVersion == version {
                    model.photos = current
                    model.pendingPhotos = nil
                }
            }
            if let pendingDupes {
                currentDupes = await Task.detached(priority: .userInitiated) { () -> [CrossPartnerDuplicateCandidate] in pendingDupes() }.value
                if let model = self, model.photosVersion == version {
                    model.duplicateCandidates = currentDupes
                    model.pendingDuplicateCandidates = nil
                }
            }
            await analysis.loaded()
            guard !Task.isCancelled else { return }
            self?.detectedRevision = analysis.revision
            let entries = analysis.entries
            let photos: [StackPhoto] = current
            let dupes: [CrossPartnerDuplicateCandidate] = currentDupes
            let next = await Task.detached(priority: .userInitiated) {
                Self.detect(photos, duplicateCandidates: dupes, analysis: entries, decisions: decisions, detector: detector)
            }.value
            guard !Task.isCancelled else { return }
            self?.apply(next.index, duplicates: next.duplicates)
            if isFullLibrary {
                analysis.compactHistoricalFeaturePrintsInBackground(photos: next.burstPhotos, detector: detector)
            }
        }
    }

    private func apply(_ next: PhotoStackIndex, duplicates nextDuplicates: CrossPartnerDuplicateResolution) {
        guard next != index || nextDuplicates != duplicates else { return }
        index = next
        duplicates = nextDuplicates
        generation += 1
        #if DEBUG
        PageProbe.event("stacks: generation \(generation)")
        #endif
    }

    nonisolated private static func detect(
        _ photos: [StackPhoto],
        duplicateCandidates: [CrossPartnerDuplicateCandidate],
        analysis: [String: PhotoStackAnalysis],
        decisions: [StackDecision],
        detector: PhotoStackDetector
    ) -> (index: PhotoStackIndex, duplicates: CrossPartnerDuplicateResolution, burstPhotos: [StackPhoto]) {
        let resolvedDuplicates = CrossPartnerDuplicateResolver.resolve(duplicateCandidates)
        let burstPhotos: [StackPhoto] = resolvedDuplicates.isEmpty
            ? photos
            : photos.filter { !resolvedDuplicates.isCounterpart($0.id) }
        let measured = burstPhotos.map { photo -> StackPhoto in
            guard let entry = analysis[photo.id] else { return photo }
            return StackPhoto(
                id: photo.id,
                captureDate: photo.captureDate,
                perceptualHash: photo.perceptualHash,
                featurePrint: entry.featurePrint,
                visualClusterID: entry.visualClusterID,
                quality: entry.quality
            )
        }
        return (detector.detect(measured, decisions: decisions), resolvedDuplicates, burstPhotos)
    }

    /// Candidates for cross-partner duplicate folding (photos, Live Photos, and
    /// videos alike, including synced partner items lacking `perceptualHash`).
    nonisolated static func duplicateCandidates(of items: [MediaItem]) -> [CrossPartnerDuplicateCandidate] {
        var hasOwn = false
        var hasPartner = false
        var candidates: [CrossPartnerDuplicateCandidate] = []
        candidates.reserveCapacity(items.count)
        for item in items where item.deletedAt == nil {
            let isOwn = SyncModelCoding.isOwnPhoto(item)
            if isOwn { hasOwn = true } else { hasPartner = true }
            let location: GeoPoint? = {
                guard let lat = item.latitude, let lon = item.longitude,
                      lat.isFinite, lon.isFinite else { return nil }
                return GeoPoint(latitude: lat, longitude: lon)
            }()
            candidates.append(CrossPartnerDuplicateCandidate(
                id: item.id,
                isOwn: isOwn,
                hasLocalOriginal: !SyncModelCoding.isFromZone(item),
                ownerAccountID: item.ownerAccountID,
                mediaKind: CrossPartnerMediaKind(kindRaw: item.kindRaw),
                captureDate: item.effectiveCaptureDate,
                width: item.width,
                height: item.height,
                duration: item.duration,
                perceptualHash: item.perceptualHash,
                location: location,
                isFavorite: item.isFavorite,
                isScreenshot: item.isScreenshot
            ))
        }
        guard hasOwn && hasPartner else { return [] }
        return candidates
    }

    nonisolated private static func fetchDuplicateCandidates(in container: ModelContainer) -> [CrossPartnerDuplicateCandidate] {
        let context = ModelContext(container)
        let items = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.deletedAt == nil }))) ?? []
        return duplicateCandidates(of: items)
    }

    /// Photos that can stack: no videos, no screenshots.
    nonisolated private static func photos(of items: [MediaItem]) -> [StackPhoto] {
        items.compactMap { item -> StackPhoto? in
            guard item.kind != .video, !item.isScreenshot else { return nil }
            return StackPhoto(
                id: item.id,
                captureDate: item.effectiveCaptureDate,
                perceptualHash: StackPhoto.hash(fromHex: item.perceptualHash)
            )
        }
    }

    /// Screens pass the same photos in different orders, so per-photo
    /// hashes are added up and the order does not matter. The per-photo hash
    /// is the store's own `stackFieldsHash`, so the key over exactly the
    /// store's photos equals the store's running sum plus their count.
    nonisolated static func key(of items: [MediaItem]) -> Int {
        var key = items.count
        for item in items {
            key &+= LibraryStore.stackFieldsHash(of: item)
        }
        return key
    }

    nonisolated private static func key(of records: [UserGroup]) -> Int {
        var key = 0
        for record in records where record.kind == .stack {
            var hasher = Hasher()
            hasher.combine(record.id)
            hasher.combine(record.rulesData)
            key &+= hasher.finalize()
        }
        return key
    }

    /// Folds cross-partner duplicate counterparts (with zero burst count badge)
    /// and then folds single-owner burst stacks in an ordered list of photo IDs.
    func collapse(_ orderedIDs: [String]) -> [StackedEntry] {
        let deduped = duplicates.isEmpty ? orderedIDs : duplicates.foldOrderedIDs(orderedIDs)
        return index.collapse(deduped)
    }

    /// How many photos `ids` are with each cross-partner duplicate pair and
    /// each burst counted once.
    func foldedCount(_ ids: [String]) -> Int {
        (index.isEmpty && duplicates.isEmpty) ? ids.count : collapse(ids).count
    }

    // MARK: - Changes

    func setCover(_ itemID: String, of stack: PhotoStack, context: ModelContext, undoManager: UndoManager? = nil) {
        guard stack.memberIDs.contains(itemID) else { return }
        change(.cover, stack: stack, context: context, undoManager: undoManager) { decision in
            decision.coverID = itemID
        }
    }

    /// Shows the stack's photos one by one; Undo stacks them again.
    func unstack(_ stack: PhotoStack, context: ModelContext, undoManager: UndoManager? = nil) {
        change(.unstack, stack: stack, context: context, undoManager: undoManager) { decision in
            decision.isUnstacked = true
        }
    }

    /// Takes one photo out; it shows on its own and is not stacked again.
    func remove(_ itemID: String, from stack: PhotoStack, context: ModelContext, undoManager: UndoManager? = nil) {
        guard stack.memberIDs.contains(itemID) else { return }
        change(.remove, stack: stack, context: context, undoManager: undoManager) { decision in
            decision.memberIDs.removeAll { $0 == itemID }
            if !decision.removedIDs.contains(itemID) { decision.removedIDs.append(itemID) }
            if decision.coverID == itemID { decision.coverID = nil }
        }
    }

    /// Puts the stack back as it was before `change`.
    func undo(_ change: Change, context: ModelContext) {
        restore(stackID: change.stackID, to: change.previous, context: context)
        if lastChange == change { lastChange = nil }
    }

    func dismissLastChange() {
        lastChange = nil
    }

    private func change(
        _ kind: Change.Kind,
        stack: PhotoStack,
        context: ModelContext,
        undoManager: UndoManager?,
        _ edit: (inout StackDecision) -> Void
    ) {
        let record = Self.record(for: stack.id, context: context)
        let previous = record?.rulesData
        var decision = record.flatMap(Self.decision(of:))
            ?? StackDecision(id: stack.id, memberIDs: stack.memberIDs, coverID: stack.isCoverChosen ? stack.coverID : nil)
        edit(&decision)
        write(decision, to: record, context: context)
        let change = Change(kind: kind, stackID: stack.id, previous: previous)
        lastChange = change
        // The handler keeps `change`, and so its target, alive.
        undoManager?.registerUndo(withTarget: change.undoTarget) { [weak self] _ in
            MainActor.assumeIsolated { self?.undo(change, context: context) }
        }
        undoManager?.setActionName(Self.actionName(kind))
    }

    private func restore(stackID: String, to previous: Data?, context: ModelContext) {
        let record = Self.record(for: stackID, context: context)
        if let previous {
            if let record {
                record.rulesData = previous
                record.updatedAt = .edited(after: record.updatedAt)
            } else if let decision = try? JSONDecoder().decode(StackDecision.self, from: previous) {
                write(decision, to: nil, context: context)
                return
            }
        } else if let record {
            context.delete(record)
        }
        context.saveOrReport()
        decisionsChanged(context: context)
    }

    private func write(_ decision: StackDecision, to record: UserGroup?, context: ModelContext) {
        let data = (try? JSONEncoder().encode(decision)) ?? Data()
        if let record {
            record.rulesData = data
            record.updatedAt = .edited(after: record.updatedAt)
        } else {
            let group = UserGroup(id: decision.id, name: "", kind: .stack)
            group.rulesData = data
            context.insert(group)
        }
        context.saveOrReport()
        decisionsChanged(context: context)
    }

    /// After a change: only the decisions are read again, and the stacks
    /// update at once, on the photos already known.
    private func decisionsChanged(context: ModelContext) {
        let stackKind = UserGroup.Kind.stack.rawValue
        let records = (try? context.fetch(FetchDescriptor<UserGroup>(predicate: #Predicate { $0.kindRaw == stackKind }))) ?? []
        decisions = records.compactMap(Self.decision(of:))
        decisionsKey = Self.key(of: records)
        decisionsVersion += 1
        detect(waits: true)
    }

    private static func actionName(_ kind: Change.Kind) -> String {
        switch kind {
        case .cover: return String(localized: "Set Cover")
        case .unstack: return String(localized: "Unstack")
        case .remove: return String(localized: "Remove from Stack")
        }
    }

    static func record(for stackID: String, context: ModelContext) -> UserGroup? {
        let stackKind = UserGroup.Kind.stack.rawValue
        var descriptor = FetchDescriptor<UserGroup>(predicate: #Predicate { $0.id == stackID && $0.kindRaw == stackKind })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    nonisolated static func decision(of group: UserGroup) -> StackDecision? {
        guard group.kind == .stack else { return nil }
        return try? JSONDecoder().decode(StackDecision.self, from: group.rulesData)
    }
}
