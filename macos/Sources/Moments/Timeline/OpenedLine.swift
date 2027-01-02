// high-risk: a line about a chapter or a day, saved when its field is left
import Foundation
import MomentsCore
import SwiftData

/// One of this person's lines about a chapter or a day, as it was when its
/// field opened. Sync or another window may change it before the field is left.
struct OpenedLine: Equatable {
    enum Saved: Equatable {
        case nothing, words
        /// The line is the caller's to delete, which can be undone.
        case emptied(CollectionMemory)
    }

    let id: String
    let text: String
    private let scope: NoteMemoryScope
    private let scopeKey: String
    private let sourceNoteID: String?
    /// The chapter whose page the field is on.
    private let chapterID: String?

    @MainActor
    init(_ line: CollectionMemory, chapterID: String?) {
        id = line.id
        text = line.text
        scope = line.scope
        scopeKey = line.scopeKey
        sourceNoteID = line.sourceNoteID
        self.chapterID = chapterID
    }

    /// The line as the library holds it now, nil once it is gone.
    @MainActor
    private func current(in context: ModelContext) throws -> CollectionMemory? {
        let id: String = self.id
        return try context.fetch(FetchDescriptor<CollectionMemory>(predicate: #Predicate { $0.id == id })).first
    }

    /// Puts the typed words into the library; the caller saves it.
    /// `loaded`: the line as the page has it, for when the library can't be
    /// read. The words are in the context then, and the save tells the person.
    @MainActor
    func write(_ typed: String, loaded: CollectionMemory?, in context: ModelContext, now: Date = .now) -> Saved {
        let line: CollectionMemory?
        do { line = try current(in: context) } catch { line = loaded }
        if let line, !AuthorNames.isLocal(line.authorAccountID) { return .nothing }
        let words: String = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        switch FieldEdit.outcome(opened: text, typed: typed, stored: line?.text) {
        case .nothing:
            return .nothing
        case .remove:
            return line.map { .emptied($0) } ?? .nothing
        case .add:
            let edited = EditedCollectionMemory(id: id, sourceNoteID: sourceNoteID)
            context.insert(CollectionMemory(
                id: edited.newID, scope: scope, scopeKey: scopeKey, text: words, createdAt: now,
                sourceNoteID: scope == .day ? edited.source(inChapter: chapterID) : SourceNotes.withoutMark(sourceNoteID)
            ))
            return .words
        case .replace(let keepingStored):
            guard let line else { return .nothing }
            if keepingStored {
                keep(line, in: context)
                // The typed words go on from the text the field showed, so they
                // wait for its sources too. A chapter's line needs to name none.
                line.sourceNoteID = SourceNotes.including(scope == .day ? sourceNoteID : sourceNoteID ?? "", in: line.sourceNoteID)
            }
            line.rewrite(words, inChapter: chapterID, now: now)
            return .words
        }
    }

    /// An earlier version, the same one a sync conflict over these words makes.
    @MainActor
    private func keep(_ line: CollectionMemory, in context: ModelContext) {
        let kept: SyncRecord = SyncMerger.keptRevision(of: SyncModelCoding.record(line), text: line.text)
        let keptID: String = kept.id
        let same = FetchDescriptor<MemoryRevision>(predicate: #Predicate { $0.id == keptID })
        guard ((try? context.fetchCount(same)) ?? 0) == 0 else { return }
        context.insert(MemoryRevision(
            id: keptID, memoryID: line.id, text: line.text, editedBy: line.authorAccountID, editedAt: line.updatedAt,
            baseRevision: 0, reason: kept.string("reason")
        ))
    }
}
