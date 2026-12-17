// high-risk: sharing: drains App Group Share Extension inbox into SwiftData, shared previews and sync
import Foundation
import MomentsCore
import SwiftData

struct ShareExtensionDrainResult: Equatable, Sendable {
    var importedBatches = 0, importedImages = 0, skippedDuplicates = 0, failedBatches = 0
    var didImportAnything: Bool { importedImages > 0 }
}

/// Bridges the App Group `ShareExtensionQueue` into SwiftData, scrubbed
/// `SharedPreviewFiles`, and daily sync.
@MainActor
final class ShareExtensionInbox {
    let queue: ShareExtensionQueue
    init(rootURL: URL) { self.queue = ShareExtensionQueue(rootURL: rootURL) }

    /// Resolves the live App Group inbox folder; returns `nil` in test processes.
    static func live(bundle: Bundle = .main, fileManager: FileManager = .default) -> ShareExtensionInbox? {
        guard !TestDataIsolationGuard.isTestProcess else { return nil }
        let groupID = ShareExtensionAppGroup.resolve(
            infoPlistValue: bundle.object(forInfoDictionaryKey: ShareExtensionAppGroup.infoPlistKey) as? String,
            bundleIdentifier: bundle.bundleIdentifier
        )
        guard let containerURL = fileManager.containerURL(forSecurityApplicationGroupIdentifier: groupID) else { return nil }
        return ShareExtensionInbox(rootURL: containerURL.appendingPathComponent(ShareExtensionQueue.inboxFolderName, isDirectory: true))
    }

    func publishContextSnapshot(
        chapters: [ChapterCard], partnerDisplayName: String,
        locale: Locale = .current, calendar: Calendar = .current, now: Date = .now
    ) {
        let summaries = chapters.prefix(ShareExtensionQueue.maxPublishedChapters).map { card in
            let range = (card.startDate ?? card.endDate).flatMap { s in
                (card.endDate ?? card.startDate).map { ChapterDateRange.text(from: s, to: $0, locale: locale, calendar: calendar) }
            }
            return ShareExtensionChapterSummary(id: card.id, name: card.name, isSharedWithPartner: card.isShared, dateRangeText: range)
        }
        do {
            try queue.writeContextSnapshot(ShareExtensionContextSnapshot(updatedAt: now, partnerDisplayName: partnerDisplayName, chapters: summaries))
        } catch {
            MomentsLog.error(.sharing, "share-inbox-publish-context-failed", error: error)
        }
    }

    @discardableResult
    func drain(
        container: ModelContainer, previews: SharedPreviewFiles, sharing: SharingController?,
        authorDisplayName: String, dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        calendar: Calendar = .current, now: Date = .now
    ) async -> ShareExtensionDrainResult {
        _ = queue.sweepOrphanedStaging(now: now)
        let pending = queue.pendingBatches()
        guard !pending.isEmpty else { return ShareExtensionDrainResult() }
        var result = ShareExtensionDrainResult()
        for batch in pending {
            do {
                let outcome = try await importBatch(
                    batch, container: container, previews: previews, sharing: sharing,
                    authorDisplayName: authorDisplayName, dailyCirclesEnabled: dailyCirclesEnabled, calendar: calendar, now: now
                )
                try queue.removeBatch(id: batch.id)
                result.importedBatches += 1; result.importedImages += outcome.imported; result.skippedDuplicates += outcome.skipped
            } catch {
                MomentsLog.error(.sharing, "share-inbox-batch-failed", error: error)
                result.failedBatches += 1
            }
        }
        return result
    }

    private func importBatch(
        _ batch: ShareExtensionBatch, container: ModelContainer, previews: SharedPreviewFiles,
        sharing: SharingController?, authorDisplayName: String, dailyCirclesEnabled: Bool,
        calendar: Calendar, now: Date
    ) async throws -> (imported: Int, skipped: Int) {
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
            guard let fileURL = queue.imageFileURL(batchID: batch.id, fileName: entry.fileName),
                  let rawData = try? Data(contentsOf: fileURL),
                  let rendered = SharedPreview.render(imageData: rawData) else {
                throw ShareExtensionQueueError.emptyImageData(index: index)
            }
            let captureDate = entry.captureDate ?? batch.createdAt

            if usesDaily {
                if (try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == itemID }, in: context)) != nil { skipped += 1; continue }
                let previewKey = SharedPreview.dailyMomentPreviewKey(momentID: itemID)
                _ = try previews.write(rendered.data, mediaID: previewKey)
                writtenPreviewKeys.append(previewKey)
                context.insert(DailyMoment(
                    id: itemID, circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
                    authorDisplayName: authorDisplayName, captureDate: captureDate, createdAt: batch.createdAt,
                    updatedAt: now, mediaKind: .photo, originalContentHash: entry.contentHash ?? rendered.asset.sha256,
                    photosLocalIdentifier: nil, placeName: entry.placeName, remarkText: trimmedMemory
                ))
                dailyIDs.append(itemID); imported += 1
            } else {
                if (try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == itemID }, in: context)) != nil { skipped += 1; continue }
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
                if let targetTrip {
                    let day = calendar.startOfDay(for: captureDate)
                    if let s = targetTrip.startDate { if day < s { targetTrip.startDate = day } } else { targetTrip.startDate = day }
                    if let e = targetTrip.endDate { if e < day { targetTrip.endDate = day } } else { targetTrip.endDate = day }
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
        if !dailyIDs.isEmpty, let sharing, await sharing.hasDailySyncSlot(for: .couple, dailyCirclesEnabled: dailyCirclesEnabled) {
            var any = false
            for id in dailyIDs {
                if (try? await sharing.enqueueDailyMoment(id: id, target: .couple, scheduleSync: false, dailyCirclesEnabled: dailyCirclesEnabled)) == true { any = true }
            }
            if any { _ = sharing.scheduleSync(after: 0, readZone: false) }
        }
        return (imported, skipped)
    }
}
