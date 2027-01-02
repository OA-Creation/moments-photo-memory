// high-risk: sharing: the local store as the sync layer reads and writes it
import Foundation
import MomentsCore
import SwiftData

/// Links from a record to a place that has not arrived yet. SwiftData keeps
/// `Place.parent` and `MediaItem.place` only as relationships, so until the
/// place arrives its ID lives here (and in a small file next to the sync
/// state, so a relaunch does not forget it).
final class SyncOrphanLinks {
    enum Kind: String, Codable {
        case placeParent
        case mediaPlace
    }

    private struct Key: Hashable, Codable {
        var kind: Kind
        var id: String
    }

    private(set) var revision: UInt64 = 0
    private var links: [Key: String] = [:]
    private let file: URL?

    init(file: URL?) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([Key: String].self, from: data) {
            links = saved
        }
    }

    /// The target `id` waits for, or nil.
    func target(_ kind: Kind, of id: String) -> String? {
        links[Key(kind: kind, id: id)]
    }

    /// Records waiting for `targetID`.
    func waiting(_ kind: Kind, on targetID: String) -> [String] {
        links.compactMap { key, value in key.kind == kind && value == targetID ? key.id : nil }.sorted()
    }

    /// Remember (or, with nil, forget) that `id` waits for `targetID`.
    func resolve(_ kind: Kind, of id: String, to targetID: String?) {
        revision &+= 1
        links[Key(kind: kind, id: id)] = targetID
    }

    func save() throws {
        guard let file else { return }
        try JSONEncoder().encode(links).write(to: file, options: .atomic)
    }
}

/// The Mac app's ``SyncLocalStore``: SwiftData through one model context.
///
/// Writes from the server go through ``SyncModelApplier`` and are saved
/// together; while they are applied ``isApplyingRemoteChanges`` is true so
/// the change tracker does not report them back as local edits.
final class SwiftDataSyncStore: SyncLocalStore {
    let context: ModelContext
    let orphans: SyncOrphanLinks
    /// Where previews live; nil in tests that do not sync previews.
    let previews: SharedPreviewFiles?
    /// Where <=256 px person avatars live; nil in tests or callers that do not
    /// sync own-zone person avatars.
    let avatars: PersonAvatarFiles?
    /// Gates `DailyCirclesFlag`-guarded synced decisions so flag-off devices
    /// perform zero reads, writes, or deletions for them.
    let dailyCirclesEnabled: @Sendable () -> Bool
    /// Gates `CoupleRitualsFlag`-guarded synced decisions (`moments.capsule.openedIDs`).
    let coupleRitualsEnabled: @Sendable () -> Bool
    /// Gates `SyncScaleFlag`-guarded scale hotpath optimizations.
    let scaleEnabled: @Sendable () -> Bool
    private(set) var accounts: SyncAccountMap
    private(set) var isApplyingRemoteChanges = false
    /// Errors while applying are kept for the status line, not thrown into
    /// the engine (which would retry the whole fetch forever).
    private(set) var lastApplyError: Error?
    #if DEBUG
    /// Fault injection for tests verifying recovery when `context.save()` throws.
    var injectSaveError: (() -> Error?)?
    /// Fault injection for tests verifying recovery when `apply`/`applyDeletion` throws.
    var injectApplyError: (() -> Error?)?
    /// Fault injection after a real apply has mutated the model.
    var injectApplyErrorAfterWork: (() -> Error?)?
    /// Counts `record(for:)` lookups in tests to verify zero-fetch hotpaths.
    private(set) var recordLookupCount = 0
    #endif

    init(
        context: ModelContext,
        accounts: SyncAccountMap,
        orphans: SyncOrphanLinks,
        previews: SharedPreviewFiles? = nil,
        avatars: PersonAvatarFiles? = nil,
        dailyCirclesEnabled: @escaping @Sendable () -> Bool = { DailyCirclesFlag.isEnabled },
        coupleRitualsEnabled: @escaping @Sendable () -> Bool = { CoupleRitualsFlag.isEnabled },
        scaleEnabled: @escaping @Sendable () -> Bool = { SyncScaleFlag.isEnabled }
    ) {
        self.context = context
        self.accounts = accounts
        self.orphans = orphans
        self.previews = previews
        self.avatars = avatars
        self.dailyCirclesEnabled = dailyCirclesEnabled
        self.coupleRitualsEnabled = coupleRitualsEnabled
        self.scaleEnabled = scaleEnabled
        self.snapshot = SyncLibrarySnapshot(
            dailyCirclesEnabled: dailyCirclesEnabled,
            coupleRitualsEnabled: coupleRitualsEnabled,
            scaleEnabled: scaleEnabled
        )
    }

    /// A Mac's library can be put back from a copy made by hand; see ``LibraryNote``.
    func willSaveServerVersions() throws {
        #if os(macOS)
        guard let store = context.container.configurations.first?.url else { return }
        try LibrarySaves.note(storeURL: store)
        #endif
    }

    /// With one partner, on both people's devices: this person's memories stay in
    /// the library when the other person's photo they are on leaves it (`SyncCoordinator.isOwnText`).
    var keepsOwnMemoriesWithoutPhoto = false

    private var lastSharedRead: (id: UUID, orphans: UInt64, scope: SharingScope?)?

    /// Call immediately after resolving the current scope. Never reuse a
    /// comparison across another reader, scope, account or orphan-link edit.
    func reconcileSharedSnapshot(
        _ keys: Set<SyncRecordKey>, records: [SyncRecord], scope: SharingScope?,
        coordinator: SyncCoordinator, didResolveScope: () -> Void = {}
    ) {
        let delta = snapshot.memoryDelta
        let continuous = lastSharedRead?.id == delta?.previous && lastSharedRead?.scope == scope
            && lastSharedRead?.orphans == orphans.revision && accounts == coordinator.accounts
        lastSharedRead = (snapshot.readID, orphans.revision, scope)
        coordinator.reconcileSharedSnapshot(records, keys: keys, memoryChanges: continuous ? delta?.keys : nil,
                                            wholeLibrary: scope == .wholeLibrary, didResolveScope: didResolveScope)
    }

    func updateAccounts(_ accounts: SyncAccountMap) {
        if self.accounts != accounts { lastSharedRead = nil }
        self.accounts = accounts
    }

    func livePhotos(ids: [String]) -> [SyncRecord] {
        var photos: [SyncRecord] = []
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = Array(ids[start..<min(start + 500, ids.count)])
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { chunk.contains($0.id) })
            guard let items = try? context.fetch(descriptor) else { continue }
            photos.append(contentsOf: items.map { attachLocalExtras(SyncModelCoding.record($0)) })
        }
        return photos
    }

    func record(for key: SyncRecordKey) -> SyncRecord? {
        #if DEBUG
        recordLookupCount += 1
        #endif
        if key.type == .previewAsset { return previewRecord(id: key.id) }
        guard let record = try? SyncModelCoding.record(
            for: key,
            in: context,
            dailyCirclesEnabled: dailyCirclesEnabled(),
            coupleRitualsEnabled: coupleRitualsEnabled()
        ) else { return nil }
        return attachLocalExtras(record)
    }

    /// True after ``apply(_:)`` or ``applyDeletion(_:)`` mutated ``context``
    /// and before ``save()`` has fed the saved row identifiers into ``snapshot``.
    private var hasUnflushedSyncWrites = false
    /// Active batch accumulator for deferring per-photo `linkChildren` fetches
    /// across a fetched batch.
    private var activeMediaLinkBatch: SyncModelApplier.MediaChildLinkBatch?
    private var activeBatchLookupIndex: SyncModelApplier.BatchLookupIndex?
    /// Scoped target `DailyMoment.circleID` while applying records fetched from
    /// a known sync zone (`.shared` or `.circle`).
    private var activeDailyCircleID: String?

    /// Runs `work` with `circleID` stamped onto newly inserted `DailyMoment`
    /// rows applied during the scope.
    func withApplyCircleID(_ circleID: String?, _ work: () -> Void) {
        let previous = activeDailyCircleID
        activeDailyCircleID = circleID
        defer { activeDailyCircleID = previous }
        work()
    }

    /// Runs a batch of remote ``apply(_:)`` calls while deferring per-photo
    /// orphan child linking until the end of the batch (4 chunked fetches per
    /// batch instead of 4 fetches per photo).
    func performRemoteBatch(_ work: () -> Void) {
        if activeMediaLinkBatch != nil {
            work()
            return
        }
        activeMediaLinkBatch = SyncModelApplier.MediaChildLinkBatch()
        defer {
            flushDeferredMediaLinks()
            activeMediaLinkBatch = nil
        }
        work()
    }

    /// Runs a fetched-record batch after resolving its media and trip
    /// references with one 400-ID-chunked fetch per model type.
    func performRemoteBatch(records: [SyncRecord], _ work: () -> Void) {
        if activeMediaLinkBatch != nil { work(); return }
        activeMediaLinkBatch = SyncModelApplier.MediaChildLinkBatch()
        do {
            activeBatchLookupIndex = try SyncModelApplier.BatchLookupIndex(records: records, accounts: accounts, context: context)
        } catch {
            activeBatchLookupIndex = nil
        }
        defer {
            flushDeferredMediaLinks()
            activeBatchLookupIndex = nil
            activeMediaLinkBatch = nil
        }
        work()
    }

    private func flushDeferredMediaLinks() {
        guard let batch = activeMediaLinkBatch, !batch.isEmpty else { return }
        let itemsByID = batch.takeAll()
        perform { try SyncModelApplier.linkChildren(ofMediaBatch: itemsByID, in: context) }
    }

    private func prepareSnapshotForRead() {
        flushDeferredMediaLinks()
        if hasUnflushedSyncWrites || context.hasChanges {
            snapshot.invalidate()
            hasUnflushedSyncWrites = false
        }
    }

    func apply(_ record: SyncRecord) {
        hasUnflushedSyncWrites = true
        perform { try applier.apply(record) }
    }

    /// Whether the library took `incoming`. A row that was here before says
    /// nothing about it, so a write that fails is always false.
    func applyCheckingPresence(_ incoming: SyncRecord) -> Bool {
        hasUnflushedSyncWrites = true
        var succeeded = false
        perform {
            try applier.apply(incoming)
            succeeded = true
        }
        guard succeeded else { return false }
        guard scaleEnabled() else { return record(for: incoming.key) != nil }
        switch incoming.type {
        case .previewAsset, .peopleGroup, .knownPlaceBook, .circleMeta, .dailyMoment, .dailyReply, .dailyReaction, .timeCapsule, .milestoneDate, .wishlistPlace, .voiceMemory:
            return record(for: incoming.key) != nil
        default:
            return true
        }
    }

    @discardableResult
    func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        if key.type == .previewAsset {
            guard let mediaID = Self.mediaID(previewID: key.id) else { return [] }
            let wasHere = previewRecord(id: key.id) != nil
            previews?.remove(mediaID: mediaID)
            refreshPreviews(mediaIDs: [mediaID])
            return wasHere ? [key] : []
        }
        flushDeferredMediaLinks()
        hasUnflushedSyncWrites = true
        var left: Set<SyncRecordKey> = []
        perform { left = try applier.delete(key) }
        if key.type == .dailyMoment, dailyCirclesEnabled() {
            previews?.remove(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: key.id))
        }
        return left
    }

    /// The library as sync records, read whole once and then only where a
    /// save changed it (``noteLocalChanges(_:)``).
    let snapshot: SyncLibrarySnapshot
    /// The preview record of each photo with a preview file, by photo id,
    /// kept with the snapshot; nil until the first whole read.
    private var previewByMedia: [String: SyncRecord]?

    /// Rows another context saved or deleted since the last read.
    func noteLocalChanges(_ changes: SyncLocalChanges) {
        snapshot.note(changes)
    }

    /// Resolves `didSave` row identifiers into sync record keys for the
    /// iPhone's push-only path.
    func resolveLocalChanges(
        _ changes: SyncLocalChanges
    ) throws -> (saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>, unknownRows: Bool) {
        prepareSnapshotForRead()
        if changes.isKnown, !context.hasChanges {
            let touched = snapshot.flushPending(in: context)
            if !touched.isEmpty {
                refreshPreviews(mediaIDs: touched)
            }
        }
        return try snapshot.resolveKeys(for: changes, in: context)
    }

    /// Every syncable record in SwiftData without preview assets, for the
    /// iPhone's ``PhoneSyncWriter/catchUp(localRecords:)``.
    func allRecordsWithoutPreviews() throws -> [SyncRecord] {
        prepareSnapshotForRead()
        let read = try snapshot.read(in: context)
        return read.records.map { self.attachLocalExtras($0) }
    }

    /// Every syncable record, with links still waiting for their place, person
    /// avatar assets, and a preview record for each photo that has a preview file.
    func allRecords() throws -> [SyncRecord] {
        prepareSnapshotForRead()
        let read = try snapshot.read(in: context)
        let records = read.records.map { self.attachLocalExtras($0) }
        guard previews != nil else { return records }
        if read.wasWhole || previewByMedia == nil {
            var found: [String: SyncRecord] = [:]
            for record in records where record.type == .mediaItem {
                if let preview = previewRecord(id: SharedPreview.recordID(mediaID: record.id)) { found[record.id] = preview }
            }
            previewByMedia = found
        } else {
            refreshPreviews(mediaIDs: read.touchedMediaIDs)
        }
        let byMedia = previewByMedia ?? [:]
        var previewRecords: [SyncRecord] = []
        for record in records where record.type == .mediaItem {
            if let preview = byMedia[record.id] { previewRecords.append(preview) }
        }
        return records + previewRecords
    }

    /// Looks at these photos' preview files again (made, replaced or
    /// removed since the last read).
    func refreshPreviews(mediaIDs: Set<String>) {
        guard previewByMedia != nil else { return }
        for mediaID in mediaIDs {
            previewByMedia?[mediaID] = previewRecord(id: SharedPreview.recordID(mediaID: mediaID))
        }
    }

    /// Drops the in-memory preview record map so the next `allRecords()`
    /// re-stats preview files on disk (used when `forgotLog` overflows or resets).
    func invalidatePreviewCache() {
        previewByMedia = nil
    }

    /// A preview is described by its file: checksum and size. Pixel sizes and
    /// time are fixed so the description does not change between reads.
    func previewRecord(id: String) -> SyncRecord? {
        guard let mediaID = Self.mediaID(previewID: id), let asset = previewAsset(mediaID: mediaID) else { return nil }
        return SharedPreview.record(mediaID: mediaID, asset: asset, updatedAt: Date(timeIntervalSince1970: 0))
    }

    /// Checksums by file, reused while the file's size and date are the
    /// same, so a sync does not read every preview again.
    private var assetCache: [String: (size: Int, modified: Date, asset: SyncAssetRef)] = [:]

    private func previewAsset(mediaID: String) -> SyncAssetRef? {
        guard let previews else { return nil }
        let url = previews.url(mediaID: mediaID)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modified = attributes[.modificationDate] as? Date else {
            assetCache[mediaID] = nil
            return nil
        }
        if let cached = assetCache[mediaID], cached.size == size, cached.modified == modified {
            return cached.asset
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let asset = SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
        assetCache[mediaID] = (size, modified, asset)
        return asset
    }

    static func mediaID(previewID: String) -> String? {
        guard previewID.hasPrefix("preview:") else { return nil }
        return String(previewID.dropFirst("preview:".count))
    }

    /// Saves the context and the waiting links. Call after a batch.
    ///
    /// Captures the synchronous `ModelContext.didSave` notice for this store's
    /// own context and forwards the saved/deleted row identifiers to
    /// ``snapshot`` so remote writes refresh only the affected rows instead of
    /// forcing a whole-library re-read on the next reconcile.
    func save() throws {
        flushDeferredMediaLinks()
        if context.hasChanges {
            final class SavedNotice: @unchecked Sendable {
                var didFire = false
                var changes = SyncLocalChanges()
            }
            let notice = SavedNotice()
            let observer = NotificationCenter.default.addObserver(
                forName: ModelContext.didSave,
                object: context,
                queue: nil
            ) { note in
                notice.didFire = true
                notice.changes.merge(SyncSaveFilter.changes(in: note.userInfo, spaces: [.shared, .own, .circle]))
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            do {
                #if DEBUG
                if let error = injectSaveError?() { throw error }
                #endif
                try context.save()
            } catch {
                snapshot.invalidate()
                hasUnflushedSyncWrites = false
                throw error
            }
            if notice.didFire {
                snapshot.note(notice.changes)
                let touched = snapshot.flushPending(in: context)
                if !touched.isEmpty {
                    refreshPreviews(mediaIDs: touched)
                }
            } else {
                snapshot.invalidate()
            }
        }
        hasUnflushedSyncWrites = false
        // Another device wrote down that a share began or ended.
        if ShareHistoryMarks.noteSaved() {
            Task { @MainActor in SharingController.current?.lookForWhatMayGoAgain() }
        }
        try orphans.save()
    }

    /// The last error while applying since the previous call, once: the
    /// engine tells it after each batch (``SyncTrouble/notSavedHere``).
    func takeApplyError() -> Error? {
        defer { lastApplyError = nil }
        return lastApplyError
    }

    private var applier: SyncModelApplier {
        SyncModelApplier(
            context: context,
            accounts: accounts,
            orphans: orphans,
            avatars: avatars,
            mediaChildLinkBatch: activeMediaLinkBatch,
            batchLookupIndex: activeBatchLookupIndex,
            defaultDailyCircleID: activeDailyCircleID,
            dailyCirclesEnabled: dailyCirclesEnabled(),
            coupleRitualsEnabled: coupleRitualsEnabled(),
            keepsOwnMemoriesWithoutPhoto: keepsOwnMemoriesWithoutPhoto
        )
    }

    private func perform(_ work: () throws -> Void) {
        isApplyingRemoteChanges = true
        defer { isApplyingRemoteChanges = false }
        do {
            #if DEBUG
            if let error = injectApplyError?() { throw error }
            #endif
            try work()
            #if DEBUG
            if let error = injectApplyErrorAfterWork?() { throw error }
            #endif
        } catch {
            lastApplyError = error
            snapshot.invalidate()
            hasUnflushedSyncWrites = false
        }
    }

    /// Checksums by person avatar file, reused while size and date match.
    private var avatarAssetCache: [String: (size: Int, modified: Date, asset: SyncAssetRef)] = [:]
    /// Last `keyFaceID` rendered from local `FaceObservation.cropData` per person.
    private var renderedAvatarFaceByPerson: [String: String] = [:]

    private func attachLocalExtras(_ record: SyncRecord) -> SyncRecord {
        var result = withOrphanLinks(record)
        if result.type == .person, let avatar = personAvatarAsset(for: result) {
            result["avatar"] = .asset(avatar)
        } else if result.type == .dailyMoment,
                  dailyCirclesEnabled(),
                  let preview = previewAsset(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: result.id)) {
            result["preview"] = .asset(preview)
        }
        return result
    }

    private func personAvatarAsset(for personRecord: SyncRecord) -> SyncAssetRef? {
        guard let avatars else { return nil }
        let personID = personRecord.id
        let keyFaceID = personRecord.string("keyFaceID")
        let url = avatars.url(personID: personID)
        let fileExists = FileManager.default.fileExists(atPath: url.path)

        // Render from local cropData when no avatar file exists yet, or when
        // the user explicitly changed `keyFaceID` to a face whose crop is local.
        let needsKeyFaceRefresh: Bool = {
            guard let keyFaceID, !keyFaceID.isEmpty else { return false }
            if let last = renderedAvatarFaceByPerson[personID], last == keyFaceID, fileExists {
                return false
            }
            if !fileExists { return true }
            if let sourceFaceID = avatars.sourceFaceID(personID: personID) {
                return sourceFaceID != keyFaceID
            }
            return renderedAvatarFaceByPerson[personID] != nil
        }()

        if !fileExists || needsKeyFaceRefresh {
            let crop = fileExists
                ? bestLocalCrop(for: personID, preferredFaceID: keyFaceID, allowFallback: false)
                : bestLocalCrop(for: personID, preferredFaceID: keyFaceID)
            if let crop,
               let rendered = PersonAvatarFiles.renderAvatar(fromCropData: crop.data),
               (try? avatars.write(rendered.data, personID: personID)) != nil,
               (try? avatars.writeSourceFaceID(crop.faceID, personID: personID)) != nil {
                renderedAvatarFaceByPerson[personID] = crop.faceID
                avatarAssetCache[personID] = nil
                return rendered.asset
            }
        }

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modified = attributes[.modificationDate] as? Date else {
            avatarAssetCache[personID] = nil
            return nil
        }
        if let cached = avatarAssetCache[personID], cached.size == size, cached.modified == modified {
            return cached.asset
        }
        guard let ref = avatars.assetRef(personID: personID) else { return nil }
        avatarAssetCache[personID] = (size, modified, ref)
        return ref
    }

    private func bestLocalCrop(
        for personID: String,
        preferredFaceID: String?,
        allowFallback: Bool = true
    ) -> (faceID: String, data: Data)? {
        if let preferredFaceID, !preferredFaceID.isEmpty,
           let face = try? SyncModelCoding.find(FaceObservation.self, #Predicate { $0.id == preferredFaceID }, in: context),
           !face.cropData.isEmpty {
            return (face.id, face.cropData)
        }
        guard allowFallback else { return nil }
        let target: String? = personID
        let faces: [FaceObservation] = (try? context.fetch(
            FetchDescriptor<FaceObservation>(predicate: #Predicate { $0.personID == target })
        )) ?? []
        let candidates = faces.filter { !$0.cropData.isEmpty }
        guard let best = candidates.max(by: { left, right in
            if left.confirmed != right.confirmed { return !left.confirmed && right.confirmed }
            if left.quality != right.quality { return left.quality < right.quality }
            return left.id > right.id
        }) else {
            return nil
        }
        return (best.id, best.cropData)
    }

    /// A place or photo whose parent place has not arrived still reports the
    /// parent's ID, so it is not mistaken for a local edit that removed it.
    private func withOrphanLinks(_ record: SyncRecord) -> SyncRecord {
        var record = record
        switch record.type {
        case .place where record["parentID"] == nil:
            record.setReference("parentID", orphans.target(.placeParent, of: record.id))
        case .mediaItem where record["placeID"] == nil:
            record.setReference("placeID", orphans.target(.mediaPlace, of: record.id))
        default:
            break
        }
        return record
    }
}
