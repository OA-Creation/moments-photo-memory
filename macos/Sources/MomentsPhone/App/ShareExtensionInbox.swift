// high-risk: sharing: drains App Group Share Extension inbox into SwiftData, shared previews and sync
import Foundation
import MomentsCore
import Observation
import SwiftData

struct ShareExtensionDrainResult: Equatable, Sendable {
    var importedBatches: Int
    var importedImages: Int
    var skippedDuplicates: Int
    var failedBatches: Int
    var quarantinedBatches: Int
    var didImportAnything: Bool { importedImages > 0 }

    init(
        importedBatches: Int = 0,
        importedImages: Int = 0,
        skippedDuplicates: Int = 0,
        failedBatches: Int = 0,
        quarantinedBatches: Int = 0
    ) {
        self.importedBatches = importedBatches
        self.importedImages = importedImages
        self.skippedDuplicates = skippedDuplicates
        self.failedBatches = failedBatches
        self.quarantinedBatches = quarantinedBatches
    }
}

/// Bridges the App Group `ShareExtensionQueue` into SwiftData, scrubbed
/// `SharedPreviewFiles`, and daily sync.
@MainActor
@Observable
final class ShareExtensionInbox {
    let queue: ShareExtensionQueue
    private(set) var heldBatchIDs: Set<String> = []
    private var isDraining = false
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    init(rootURL: URL) { self.queue = ShareExtensionQueue(rootURL: rootURL) }

    /// A batch is held when its saved library/share identity cannot authorize
    /// its destination in the current session. Missing identities stay held.
    func refreshHeldBatches(currentIdentity: ShareExtensionIdentity?) {
        heldBatchIDs = Set(queue.pendingBatches().compactMap { batch in
            guard let identity = batch.identity,
                  identity.permits(batch.destination, current: currentIdentity) else { return batch.id }
            return nil
        })
    }

    /// Removes only pending directories currently classified as held. The
    /// library and its imported photos are never touched.
    func discardHeldBatches(ids: Set<String>? = nil, currentIdentity: ShareExtensionIdentity?) {
        let held = queue.pendingBatches().filter { batch in
            guard ids == nil || ids?.contains(batch.id) == true else { return false }
            guard let identity = batch.identity,
                  identity.permits(batch.destination, current: currentIdentity) else { return true }
            return false
        }
        for batch in held { try? queue.removeBatch(id: batch.id) }
        refreshHeldBatches(currentIdentity: currentIdentity)
    }

    /// Resolves the live App Group inbox folder; returns `nil` in test processes
    /// or whenever `MomentsAppGroupIdentifier` is unset, empty, or unexpanded.
    static func live(bundle: Bundle = .main, fileManager: FileManager = .default) -> ShareExtensionInbox? {
        live(
            infoPlistValue: bundle.object(forInfoDictionaryKey: ShareExtensionAppGroup.infoPlistKey) as? String,
            isTestProcess: TestDataIsolationGuard.isTestProcess,
            containerURLProvider: { fileManager.containerURL(forSecurityApplicationGroupIdentifier: $0) }
        )
    }

    static func live(
        infoPlistValue: String?,
        isTestProcess: Bool,
        containerURLProvider: (String) -> URL?
    ) -> ShareExtensionInbox? {
        guard !isTestProcess,
              let groupID = ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: infoPlistValue),
              let containerURL = containerURLProvider(groupID) else {
            return nil
        }
        return ShareExtensionInbox(rootURL: containerURL.appendingPathComponent(ShareExtensionQueue.inboxFolderName, isDirectory: true))
    }

    func publishContextSnapshot(
        identity: ShareExtensionIdentity, chapters: [ChapterCard], partnerDisplayName: String,
        locale: Locale = .current, calendar: Calendar = .current, now: Date = .now
    ) {
        let summaries = chapters.prefix(ShareExtensionQueue.maxPublishedChapters).map { card in
            let range = (card.startDate ?? card.endDate).flatMap { s in
                (card.endDate ?? card.startDate).map { ChapterDateRange.text(from: s, to: $0, locale: locale, calendar: calendar) }
            }
            return ShareExtensionChapterSummary(id: card.id, name: card.name, isSharedWithPartner: card.isShared, dateRangeText: range)
        }
        do {
            try queue.writeContextSnapshot(ShareExtensionContextSnapshot(identity: identity, updatedAt: now, partnerDisplayName: partnerDisplayName, chapters: summaries))
        } catch {
            MomentsLog.error(.sharing, "share-inbox-publish-context-failed", error: error)
        }
    }

    @discardableResult
    func drain(
        currentIdentity: @MainActor () -> ShareExtensionIdentity?,
        container: ModelContainer, previews: SharedPreviewFiles, sharing: SharingController?,
        authorDisplayName: String, dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        calendar: Calendar = .current, now: Date = .now,
        enqueueDailyMoments: (@MainActor ([String], Bool) async -> Void)? = nil
    ) async -> ShareExtensionDrainResult {
        if isDraining {
            await withCheckedContinuation { continuation in
                drainWaiters.append(continuation)
            }
        } else {
            isDraining = true
        }
        defer {
            if !drainWaiters.isEmpty {
                drainWaiters.removeFirst().resume()
            } else {
                isDraining = false
            }
        }

        _ = queue.sweepOrphanedStaging(now: now)
        let pending = queue.pendingBatches()
        guard !pending.isEmpty else { return ShareExtensionDrainResult() }
        var result = ShareExtensionDrainResult()
        for batch in pending {
            // Check after waiting for other drains, and again after every batch.
            // Leave foreign and pre-upgrade manifests intact for recovery.
            guard let identity = batch.identity,
                  identity.permits(batch.destination, current: currentIdentity()) else { continue }
            if batch.destination == .dailyCouple, dailyCirclesEnabled, enqueueDailyMoments == nil {
                guard let sharing, await sharing.hasDailySyncSlot(for: .couple, dailyCirclesEnabled: true),
                      identity.permits(batch.destination, current: currentIdentity()) else { continue }
            }
            do {
                let outcome = try await importBatch(
                    batch, stillCurrent: { identity.permits(batch.destination, current: currentIdentity()) },
                    container: container, previews: previews, sharing: sharing,
                    authorDisplayName: authorDisplayName, dailyCirclesEnabled: dailyCirclesEnabled,
                    calendar: calendar, now: now, enqueueDailyMoments: enqueueDailyMoments
                )
                guard outcome.complete else { continue }
                try queue.removeBatch(id: batch.id)
                result.importedBatches += 1
                result.importedImages += outcome.imported
                result.skippedDuplicates += outcome.skipped
            } catch {
                MomentsLog.error(.sharing, "share-inbox-batch-failed", error: error)
                result.failedBatches += 1
                if error is ShareExtensionQueueError {
                    if queue.recordCorruptAttempt(batchID: batch.id, now: now) {
                        result.quarantinedBatches += 1
                    }
                }
            }
        }
        return result
    }

    private func importBatch(
        _ batch: ShareExtensionBatch, stillCurrent: @MainActor () -> Bool, container: ModelContainer, previews: SharedPreviewFiles,
        sharing: SharingController?, authorDisplayName: String, dailyCirclesEnabled: Bool,
        calendar: Calendar, now: Date,
        enqueueDailyMoments: (@MainActor ([String], Bool) async -> Void)?
    ) async throws -> (imported: Int, skipped: Int, complete: Bool) {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var writtenPreviewKeys: [String] = [], savedKeys: Set<SyncRecordKey> = [], dailyIDs: [String] = []
        var imported = 0, skipped = 0, committed = false
        defer { if !committed { for key in writtenPreviewKeys { previews.remove(mediaID: key) } } }

        let targetTrip: Trip? = {
            guard case .chapter(let tripID, _) = batch.destination else { return nil }
            return try? SyncModelCoding.find(Trip.self, #Predicate { $0.id == tripID }, in: context)
        }()
        let trimmedMemory = batch.memoryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesDaily = (batch.destination == .dailyCouple) && dailyCirclesEnabled

        for (index, entry) in batch.images.enumerated() {
            let itemID = batch.deterministicItemID(at: index)
            if usesDaily {
                if (try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == itemID }, in: context)) != nil {
                    guard previews.permitsInboxDaily(itemID, generation: batch.identity?.share) else {
                        return (0, 0, false)
                    }
                    dailyIDs.append(itemID)
                    skipped += 1
                    continue
                }
            } else {
                if (try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == itemID }, in: context)) != nil {
                    skipped += 1
                    continue
                }
            }

            guard let fileURL = queue.imageFileURL(batchID: batch.id, fileName: entry.fileName),
                  FileManager.default.fileExists(atPath: fileURL.path) else {
                throw ShareExtensionQueueError.emptyImageData(index: index)
            }
            let rawData = try Data(contentsOf: fileURL)
            guard !rawData.isEmpty,
                  let rendered = SharedPreview.render(imageData: rawData) else {
                throw ShareExtensionQueueError.emptyImageData(index: index)
            }
            let captureDate = entry.captureDate ?? batch.createdAt

            if usesDaily {
                let previewKey = SharedPreview.dailyMomentPreviewKey(momentID: itemID)
                _ = try previews.write(rendered.data, mediaID: previewKey)
                writtenPreviewKeys.append(previewKey)
                guard let recipient = batch.identity?.share else { return (0, 0, false) }
                try previews.bindInboxDaily(itemID, to: recipient)
                context.insert(DailyMoment(
                    id: itemID, circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
                    authorDisplayName: authorDisplayName, captureDate: captureDate, createdAt: batch.createdAt,
                    updatedAt: now, mediaKind: .photo, originalContentHash: entry.contentHash ?? rendered.asset.sha256,
                    photosLocalIdentifier: nil, placeName: entry.placeName, remarkText: trimmedMemory
                ))
                dailyIDs.append(itemID); imported += 1
            } else {
                _ = try previews.write(rendered.data, mediaID: itemID)
                writtenPreviewKeys.append(itemID)
                let item = MediaItem(
                    id: itemID, captureDate: captureDate, kind: .photo,
                    width: rendered.asset.pixelWidth, height: rendered.asset.pixelHeight, source: .file, trip: targetTrip,
                    updatedAt: now, updatedBy: MomentsAccount.localID,
                    originalContentHash: entry.contentHash ?? rendered.asset.sha256,
                    localDayKey: PhotoNoteDay.key(for: captureDate, calendar: calendar), photosLocalIdentifier: nil
                )
                item.sourceRaw = SyncModelCoding.sharedSourceRaw
                item.ownerAccountID = MomentsAccount.localID
                context.insert(item)
                savedKeys.insert(SyncRecordKey(.mediaItem, item.id))
                savedKeys.insert(SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: item.id)))
                if let place = entry.placeName?.trimmingCharacters(in: .whitespacesAndNewlines), !place.isEmpty {
                    let override = PlaceOverride(
                        mediaID: item.id, accountID: MomentsAccount.localID, nameOverride: place,
                        updatedAt: now, updatedBy: MomentsAccount.localID, mediaItem: item
                    )
                    context.insert(override)
                    savedKeys.insert(SyncRecordKey(.placeOverride, override.id))
                }
                if let targetTrip {
                    let day = calendar.startOfDay(for: captureDate)
                    var tripChanged = false
                    if let s = targetTrip.startDate { if day < s { targetTrip.startDate = day; tripChanged = true } }
                    else { targetTrip.startDate = day; tripChanged = true }
                    if let e = targetTrip.endDate { if e < day { targetTrip.endDate = day; tripChanged = true } }
                    else { targetTrip.endDate = day; tripChanged = true }
                    if tripChanged {
                        targetTrip.updatedAt = .edited(after: targetTrip.updatedAt, now: now)
                        targetTrip.updatedBy = MomentsAccount.localID
                        savedKeys.insert(SyncRecordKey(.trip, targetTrip.id))
                    }
                }
                if index == 0, !trimmedMemory.isEmpty {
                    let memory = Memory(
                        text: trimmedMemory, author: .me, authorAccountID: MomentsAccount.localID,
                        createdAt: batch.createdAt, updatedAt: now, updatedBy: MomentsAccount.localID, mediaItem: item
                    )
                    context.insert(memory)
                    savedKeys.insert(SyncRecordKey(.memory, memory.id))
                }
                imported += 1
            }
        }
        if imported > 0 { try context.save() }
        committed = true
        if !savedKeys.isEmpty { sharing?.notePhoneSave(saved: savedKeys, deleted: []) }
        if !dailyIDs.isEmpty {
            if let enqueueDailyMoments {
                await enqueueDailyMoments(dailyIDs, dailyCirclesEnabled)
            } else if let sharing {
                for id in dailyIDs {
                    guard stillCurrent(),
                          try await sharing.enqueueDailyMoment(
                            id: id, target: .couple, scheduleSync: false,
                            dailyCirclesEnabled: dailyCirclesEnabled, stillCurrent: stillCurrent
                          ) else { return (imported, skipped, false) }
                }
                guard stillCurrent() else { return (imported, skipped, false) }
                _ = sharing.scheduleSync(after: 0, readZone: false)
            }
        }
        return (imported, skipped, true)
    }
}
