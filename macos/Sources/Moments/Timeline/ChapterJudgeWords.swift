// high-risk: privacy: reads the memories and replies that go to the person's AI when it judges a chapter
import CryptoKit
import Foundation
import MomentsCore
import SwiftData

/// The words written on chapters, read for the judge. Which of them may go,
/// and how many, is decided in `ChapterWords`, not here. Letters
/// (`TimeCapsule`), daily moments, voice memories, place notes and notes not
/// organized yet are never read.
enum ChapterJudgeWords {
    /// A chapter to read: `dayKeys` are the days of its photos, which a day's
    /// memory is found by.
    struct Chapter: Sendable {
        let id: String
        let isShared: Bool
        let dayKeys: Set<String>
    }

    /// The words of each chapter that has any, read on a context of its own.
    /// Any thread; reads every memory once, so ask for many chapters at once.
    nonisolated static func read(_ chapters: [Chapter], container: ModelContainer) throws -> [String: ChapterWords] {
        let context = ModelContext(container)
        let wanted: Set<String> = Set(chapters.map(\.id))

        var photos: [String: [String: MediaItem]] = [:]
        var memoryIDs: Set<String> = []
        for memory in try context.fetch(FetchDescriptor<Memory>()) where !isBlank(memory.text) {
            guard let item = memory.mediaItem, item.deletedAt == nil, let trip = item.trip?.id, wanted.contains(trip) else { continue }
            photos[trip, default: [:]][item.id] = item
            memoryIDs.insert(memory.id)
        }
        let replies: [String: [MemoryBookComment]] = try MemoryBookCollector.commentsByMemory(memoryIDs, context: context)

        var onChapter: [String: [ChapterWords.Written]] = [:]
        var onDay: [String: [ChapterWords.Written]] = [:]
        let collected: [CollectionMemory] = try context.fetch(FetchDescriptor<CollectionMemory>()).sorted { (lhs: CollectionMemory, rhs: CollectionMemory) -> Bool in
            (lhs.createdAt, lhs.id) < (rhs.createdAt, rhs.id)
        }
        for memory in collected where !isBlank(memory.text) {
            let written = ChapterWords.Written(isOwn: AuthorNames.isLocal(memory.authorAccountID), text: memory.text)
            if memory.scope == .trip {
                onChapter[memory.scopeKey, default: []].append(written)
            } else {
                onDay[memory.scopeKey, default: []].append(written)
            }
        }

        var found: [String: ChapterWords] = [:]
        for chapter in chapters {
            // By day, a day's own memory before its photos', each in time order.
            var pages: [(day: String, date: Date, id: String, page: ChapterWords.Page)] = []
            for (day, written) in onDay where chapter.dayKeys.contains(day) {
                pages.append((day, .distantPast, "", ChapterWords.Page(dayKey: day, written: written)))
            }
            for item in (photos[chapter.id] ?? [:]).values {
                let day: String? = PhotoNoteDay.key(for: item)
                let written: [ChapterWords.Written] = item.writtenMemories.map { (memory: Memory) -> ChapterWords.Written in
                    ChapterWords.Written(
                        isOwn: memory.isOwn, text: memory.text, opensTogether: memory.isSealedUntilBothWritten,
                        replies: (replies[memory.id] ?? []).map { ChapterWords.Reply(isOwn: $0.isOwn, text: $0.text) }
                    )
                }
                pages.append((day ?? "", item.effectiveCaptureDate ?? .distantPast, item.id, ChapterWords.Page(dayKey: day, written: written)))
            }
            pages.sort { ($0.day, $0.date, $0.id) < ($1.day, $1.date, $1.id) }
            let words = ChapterWords.make(isShared: chapter.isShared, chapter: onChapter[chapter.id] ?? [], pages: pages.map(\.page))
            if !words.isEmpty { found[chapter.id] = words }
        }
        return found
    }

    private nonisolated static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The same off the main thread; nil when the store can't be read.
    static func readInBackground(_ chapters: [Chapter], container: ModelContainer) async -> [String: ChapterWords]? {
        await Task.detached(priority: .utility) { () -> [String: ChapterWords]? in
            try? read(chapters, container: container)
        }.value
    }

    /// Kept in the judge's book to tell that the words changed: a digest, so
    /// the book holds no words. Empty without words.
    nonisolated static func key(_ words: ChapterWords?) -> String {
        guard let words, !words.isEmpty else { return "" }
        return SHA256.hash(data: Data(words.plainKey.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether a chapter is shared with the partner: nil while iCloud has not
    /// said yet and this Mac's saved settings say that it may be. Then
    /// nothing the partner wrote goes, and nobody asks again for the words.
    @MainActor
    static func sharing(context: ModelContext) -> (String) -> Bool? {
        guard let controller = SharingController.current else { return { (_: String) -> Bool? in false } }
        let phase: SharingController.Phase = controller.phase
        let chosen: Set<String> = controller.sharedTripIDs
        let received: Set<String> = controller.effectiveSharedTripIDs
        let knowsReceived: Bool = controller.knowsSharedChapters
        // Read from disk only when it is needed.
        let saved: TripRegrouping.Sharing? = switch phase {
        case .checking, .signedOut, .unavailable: SharingController.sharingOnThisMac(context: context)
        case .invited, .notShared, .shared: nil
        }
        return { (id: String) -> Bool? in
            state(id, phase: phase, chosen: chosen, received: received, knowsReceived: knowsReceived, savedIDs: saved?.tripIDs ?? [], receivesShares: saved?.receivesShares ?? false)
        }
    }

    @MainActor
    static func state(
        _ id: String, phase: SharingController.Phase, chosen: Set<String>, received: Set<String>, knowsReceived: Bool,
        savedIDs: Set<String>, receivesShares: Bool
    ) -> Bool? {
        if DrawnFilmWorkshop.isCertainlyShared(id, phase: phase, chosen: chosen, received: received) { return true }
        switch phase {
        case .invited, .notShared, .shared(isOwner: true): return false
        // Until the share was read to its end, a chapter may be missing.
        case .shared(isOwner: false): return knowsReceived ? false : nil
        case .checking, .signedOut, .unavailable: return savedIDs.contains(id) || receivesShares ? nil : false
        }
    }
}
