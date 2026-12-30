// high-risk: sharing: collects a person's own words that may be shown for a chapter with friends
import Foundation
import MomentsCore
import SwiftData

/// Which of this person's own words may come along into a chapter with
/// friends. The rule is ``FriendChapterWords``; this reads what it asks for.
/// Nothing is sent or kept here. Not used by either app yet.
@MainActor
struct FriendWordsOffer {
    let container: ModelContainer
    let chapterID: String
    let photoIDs: [String]
    /// For a chapter that is shared already, by whoever brings the words.
    var isBringing = false
    /// Asked anew each time (``LibraryAccounts``).
    let history: () -> FriendChapterWords.AccountHistory
    /// Reads iCloud (`SharingController.readForFriendWords`); nil if that
    /// wasn't possible or the account changed.
    let read: (Set<SyncRecordKey>) async -> FriendWordsRead?

    /// The words to show, right before the person chooses. Nil: iCloud could
    /// not be read just now, so nothing is offered.
    func make() async -> FriendChapterWords? {
        // What arrives with the read may bring a record that wasn't asked for.
        for _ in 0..<2 {
            guard let keys = try? Rows(self).keys, let read = await read(keys), read.isComplete, !Task.isCancelled,
                  let rows = try? Rows(self) else { return nil }
            if rows.keys.isSubset(of: keys) { return words(rows, read) }
        }
        return nil
    }

    /// Right before sending, with everything read again. Anything else than
    /// yes: send nothing, and show the words anew. No wait may come between
    /// the yes and the request.
    func isStill(_ offer: FriendChapterWords) async -> Bool {
        let now = await make()
        return now == offer
    }

    /// The rows the answer rests on, other people's among them: the rule
    /// leaves those out itself.
    private struct Rows {
        /// A context of its own: one that lives on may show a row as it was
        /// before the sync changed it. It has to outlive the rows.
        let context: ModelContext
        var photos: [String: [MediaItem]] = [:]
        var memories: [Memory] = []
        var comments: [Comment] = []
        var texts: [CollectionMemory] = []
        var notes: [PhotoNote] = []
        var keys: Set<SyncRecordKey> = []

        @MainActor
        init(_ offer: FriendWordsOffer) throws {
            // Words typed just now aren't in the file yet: ask again later.
            guard !offer.container.mainContext.hasChanges else { throw CocoaError(.fileReadUnknown) }
            context = ModelContext(offer.container)
            for id in Set(offer.photoIDs) {
                photos[id] = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id }))
            }
            let days = Set(photos.values.joined().compactMap { (photo: MediaItem) -> String? in PhotoNoteDay.key(for: photo) })
            memories = try context.fetch(FetchDescriptor<Memory>()).filter { (memory: Memory) -> Bool in
                FriendWordsOffer.photoID(of: memory).map { photos[$0] != nil } ?? false
            }
            let memoryIDs = Set(memories.map(\.id))
            comments = try context.fetch(FetchDescriptor<Comment>()).filter { memoryIDs.contains($0.memoryID) }
            texts = try context.fetch(FetchDescriptor<CollectionMemory>()).filter { (text: CollectionMemory) -> Bool in
                switch text.scopeRaw {
                case "trip": text.scopeKey == offer.chapterID
                case "day": days.contains(text.scopeKey)
                default: false
                }
            }
            // All of them: an AI text names a note of any photo.
            notes = try context.fetch(FetchDescriptor<PhotoNote>()).filter { AuthorNames.isLocal($0.authorAccountID) }
            keys = [SyncRecordKey(.trip, offer.chapterID)]
            keys.formUnion(photos.keys.map { SyncRecordKey(.mediaItem, $0) })
            keys.formUnion(memories.map { SyncRecordKey(.memory, $0.id) })
            keys.formUnion(comments.map { SyncRecordKey(.comment, $0.id) })
            keys.formUnion(texts.map { SyncRecordKey(.collectionMemory, $0.id) })
            keys.formUnion(texts.flatMap { FriendWordsOffer.noteKeys(SourceNotes.ids($0.sourceNoteID), among: notes) })
            keys.formUnion(notes.filter { photos[$0.mediaID] != nil }.map { SyncRecordKey(.photoNote, $0.id) })
        }
    }

    private static func photoID(of memory: Memory) -> String? { memory.mediaItem?.id ?? memory.mediaID }

    private static func noteKeys(_ names: [String], among notes: [PhotoNote]) -> [SyncRecordKey] {
        notes.filter { names.contains($0.id) }.map { SyncRecordKey(.photoNote, $0.id) }
    }

    private func words(_ rows: Rows, _ read: FriendWordsRead) -> FriendChapterWords? {
        let photos: [FriendChapterWords.Photo] = photoIDs.flatMap { (id: String) -> [FriendChapterWords.Photo] in
            let isRead: Bool = read.basis(SyncRecordKey(.mediaItem, id)) == .clear
            return (rows.photos[id] ?? []).map { (photo: MediaItem) -> FriendChapterWords.Photo in
                FriendChapterWords.Photo(
                    id: id, dayKey: PhotoNoteDay.key(for: photo),
                    isOwn: isRead ? SyncModelCoding.isOwnPhoto(photo) : nil, recentlyDeleted: isRead ? photo.deletedAt != nil : nil
                )
            }
        }
        var candidates: [FriendChapterWords.Candidate] = rows.memories.map { (memory: Memory) -> FriendChapterWords.Candidate in
            let photoID: String? = Self.photoID(of: memory)
            let notes: [PhotoNote] = rows.notes.filter { $0.mediaID == photoID }
            var row = FriendChapterWords.Candidate(id: memory.id, kind: .memory(photoID))
            row.text = memory.text
            row.createdAt = memory.createdAt
            row.authorAccountID = memory.authorAccountID
            row.authorRaw = memory.authorRaw
            row.isCurrent = true
            row.isSealed = memory.isSealedUntilBothWritten
            row.state = read.state(of: SyncRecordKey(.memory, memory.id), text: memory.text, on: notes.map { SyncRecordKey(.photoNote, $0.id) })
            row.writing = Self.writing(of: memory, notes: notes, all: rows.notes)
            return row
        }
        candidates += rows.comments.map { (comment: Comment) -> FriendChapterWords.Candidate in
            var row = FriendChapterWords.Candidate(
                id: comment.id, kind: .comment(memoryID: comment.memoryID, parentID: comment.parentCommentID)
            )
            row.text = comment.text
            row.createdAt = comment.createdAt
            row.authorAccountID = comment.authorAccountID
            row.isCurrent = true
            row.isSealed = false
            row.state = read.state(of: SyncRecordKey(.comment, comment.id), text: comment.text)
            return row
        }
        candidates += rows.texts.map { (text: CollectionMemory) -> FriendChapterWords.Candidate in
            let isDay: Bool = text.scopeRaw == "day"
            let names: [String] = SourceNotes.ids(text.sourceNoteID)
            var row = FriendChapterWords.Candidate(id: text.id, kind: isDay
                ? .day(text.scopeKey, sourceNoteID: text.sourceNoteID) : .chapter(text.scopeKey, sourceNoteID: text.sourceNoteID))
            row.text = text.text
            row.createdAt = text.createdAt
            row.authorAccountID = text.authorAccountID
            row.isCurrent = true
            row.isSealed = false
            row.state = read.state(
                of: SyncRecordKey(.collectionMemory, text.id), text: text.text,
                on: [SyncRecordKey(.trip, chapterID)] + Self.noteKeys(names, among: rows.notes)
            )
            row.writing = Self.writing(of: text, notes: rows.notes.filter { names.contains($0.id) }, all: rows.notes)
            return row
        }
        return FriendChapterWords(
            chapterID: chapterID, starterID: MomentsAccount.localID, onlyCurrentAccount: history(),
            photos: photos, notePhotos: Dictionary(rows.notes.map { ($0.id, $0.mediaID) }, uniquingKeysWith: { first, _ in first }),
            candidates: candidates, isBringing: isBringing
        )
    }

    /// `notes`: this person's notes on that photo.
    static func writing(of memory: Memory, notes: [PhotoNote], all: [PhotoNote]) -> FriendChapterWords.Writing? {
        let changes: [PhotoNoteUndoRecord.TextChange] = all.flatMap(\.undoRecord.memories).filter { $0.recordID == memory.id }
        if changes.contains(where: { $0.writtenText == nil || $0.writtenText == memory.text }) { return .generated }
        return notes.isEmpty || notes.contains { $0.text == memory.text } ? .personal : nil
    }

    /// `notes`: those the text names. One that is missing proves nothing.
    static func writing(of text: CollectionMemory, notes: [PhotoNote], all: [PhotoNote]) -> FriendChapterWords.Writing? {
        if all.contains(where: { $0.undoRecord.collectionMemoryIDs.contains(text.id) }) { return .generated }
        return notes.contains { $0.text == text.text } ? .personal : nil
    }
}
