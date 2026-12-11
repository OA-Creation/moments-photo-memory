import Foundation
import MomentsCore
import Observation
import SwiftData

/// One reply under a memory, as plain values for iPhone pages (which never
/// read SwiftData models directly).
struct PhoneComment: Identifiable, Equatable, Sendable {
    let id: String
    let memoryID: String
    let parentCommentID: String?
    let text: String
    let isOwn: Bool
    let createdAt: Date
    let updatedAt: Date

    init(
        id: String,
        memoryID: String,
        parentCommentID: String?,
        text: String,
        isOwn: Bool,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.memoryID = memoryID
        self.parentCommentID = parentCommentID
        self.text = text
        self.isOwn = isOwn
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(_ comment: Comment) {
        id = comment.id
        memoryID = comment.memoryID
        parentCommentID = comment.parentCommentID
        text = comment.text
        isOwn = AuthorNames.isLocal(comment.authorAccountID)
        createdAt = comment.createdAt
        updatedAt = comment.updatedAt
    }
}

/// One comment and every reply under it, oldest first. Mirrors the Mac's
/// `CommentThreads` rule so replies stay one step in even when an
/// intermediate comment is missing.
struct PhoneCommentThread: Identifiable, Equatable, Sendable {
    let root: PhoneComment
    let replies: [PhoneComment]
    var id: String { root.id }

    static func threads(_ comments: [PhoneComment]) -> [PhoneCommentThread] {
        let byID: [String: PhoneComment] = Dictionary(
            comments.map { (comment: PhoneComment) -> (String, PhoneComment) in (comment.id, comment) },
            uniquingKeysWith: { (first: PhoneComment, _: PhoneComment) -> PhoneComment in first }
        )
        func rootID(of comment: PhoneComment) -> String {
            var current: PhoneComment = comment
            var seen: Set<String> = [comment.id]
            while let parentID = current.parentCommentID, let parent = byID[parentID], seen.insert(parentID).inserted {
                current = parent
            }
            return current.id
        }
        let ordered: [PhoneComment] = comments.sorted { (lhs: PhoneComment, rhs: PhoneComment) -> Bool in
            (lhs.createdAt, lhs.id) < (rhs.createdAt, rhs.id)
        }
        var repliesByRoot: [String: [PhoneComment]] = [:]
        var roots: [PhoneComment] = []
        for comment in ordered {
            let root: String = rootID(of: comment)
            if root == comment.id {
                roots.append(comment)
            } else {
                repliesByRoot[root, default: []].append(comment)
            }
        }
        return roots.map { (root: PhoneComment) -> PhoneCommentThread in
            PhoneCommentThread(root: root, replies: repliesByRoot[root.id] ?? [])
        }
    }
}

/// The actions iPhone pages take on photos and memories — writing a memory
/// (with debounced draft saving, switching away without loss, and finishing
/// through the shared `PhotoNoteService`), adding comments, and toggling
/// favorites — plus the read-only state pages show alongside `ChapterShelf`.
///
/// Every write persists in SwiftData (`context.saveOrReport()`) and reports
/// its saved or hand-deleted `SyncRecordKey`s through `onLocalSave` so the
/// iPhone's push-only sync (`PhoneSyncWriter.saved(_:deleted:)`) queues only
/// this person's own words and choices.
@MainActor
@Observable
final class PhoneActions {
    /// Debounce pause before a typed memory draft saves to SwiftData,
    /// matching the Mac's `MemoryEditor`.
    static let defaultAutosaveDelay: Duration = .milliseconds(550)
    /// `UserDefaults` key storing unsent comment/reply drafts across app
    /// background termination.
    static let commentDraftsDefaultsKey = "moments.phone.commentDrafts.v1"

    /// In-progress memory text by photo ID, kept above tab and stack switches
    /// so leaving a photo never drops what was typed.
    private(set) var memoryDrafts: [String: String] = [:]
    /// Incremented each time a draft saves locally for a photo, for the
    /// "Draft saved" indicator.
    private(set) var draftSavedCount: [String: Int] = [:]
    /// Incremented each time `finishWriting` commits changed words for a
    /// photo, for the sent paper plane and light tap.
    private(set) var memoryFinishedCount: [String: Int] = [:]
    /// In-progress comment text, keyed by memory and optional parent comment.
    private(set) var commentDrafts: [String: String] = [:]
    /// Bumped on local favorite toggles; paired with `store.favoriteRevision`
    /// so views update on synced favorites too.
    private(set) var favoritesRevision = 0
    /// Bumped on local comment writes; paired with `store.writtenTextRevision`
    /// so views update on synced comments too.
    private(set) var commentsRevision = 0
    /// Bumped when AI writes are undone so place descriptions and overrides
    /// re-read immediately.
    private(set) var aiRevision = 0

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let notes: PhotoNoteService
    @ObservationIgnored private let autosaveDelay: Duration
    @ObservationIgnored private let commentDraftsDefaults: UserDefaults?
    @ObservationIgnored private let onLocalSave: (Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void
    @ObservationIgnored private var writingSessions: [String: WritingSession] = [:]

    private struct WritingSession {
        var baseline: LibraryMemorySnapshot?
        /// The memory's words when this sitting began, so `PhotoNoteService`
        /// receives only the newly added words when the person finishes.
        var textAtStart: String
        var wasEdited: Bool
        /// Whether this sitting has already recorded the pre-edit text in
        /// `MemoryRevision`, so mid-typing pauses never create extra versions.
        var keptPreviousText: Bool
        var saveTask: Task<Void, Never>?
    }

    init(
        store: LibraryStore,
        context: ModelContext,
        notes: PhotoNoteService,
        autosaveDelay: Duration = PhoneActions.defaultAutosaveDelay,
        commentDraftsDefaults: UserDefaults? = nil,
        onLocalSave: @escaping (Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void = { _, _ in }
    ) {
        self.store = store
        self.context = context
        self.notes = notes
        self.autosaveDelay = autosaveDelay
        self.commentDraftsDefaults = commentDraftsDefaults
        self.onLocalSave = onLocalSave
        if let persisted = commentDraftsDefaults?.dictionary(forKey: Self.commentDraftsDefaultsKey) as? [String: String] {
            self.commentDrafts = persisted.filter { !$0.value.isEmpty }
        }
    }

    // MARK: Writing memories

    /// This person's current memory text on `photoID`: the active draft if
    /// one is open, else the saved own memory, else empty.
    func memoryText(for photoID: String) -> String {
        if let draft = memoryDrafts[photoID] { return draft }
        _ = store.chapterSourcesRevision
        _ = store.writtenTextRevision
        return liveItem(id: photoID)?.ownMemory?.text ?? ""
    }

    /// True while a writing sitting is open for `photoID`.
    func isWriting(photoID: String) -> Bool {
        writingSessions[photoID] != nil
    }

    /// Whether AI is currently reading newly written words for `photoID`.
    func isOrganizingMemory(for photoID: String) -> Bool {
        guard let item = liveItem(id: photoID) else { return false }
        return notes.isOrganizing(item)
    }

    /// Why AI could not organize words on `photoID`, when its memory is the
    /// one that shows the notice.
    func organizeReminder(for photoID: String) -> AIFailure? {
        guard let item = liveItem(id: photoID) else { return nil }
        return notes.reminder(for: item)
    }

    /// The AI place fix still showing on `photoID`, if any.
    func placeFix(for photoID: String) -> PhotoNoteService.PlaceFix? {
        guard let item = liveItem(id: photoID) else { return nil }
        return notes.placeFix(for: item)
    }

    /// Takes back what one AI note pass added, leaving the person's own words
    /// untouched.
    func undoAI(noteID: String) {
        notes.undo(noteID: noteID, context: context)
        aiRevision &+= 1
    }

    /// Original place name before a local override (such as an AI place fix)
    /// changed it, matching the Mac's `PhotoNoteViews.correctedFrom`.
    func placeCorrectionOrigin(for photoID: String) -> String? {
        _ = store.photoPlaceRevision
        _ = aiRevision
        guard let item = liveItem(id: photoID),
              let override = item.placeOverrideName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !override.isEmpty,
              let original = item.place.flatMap(PlaceDisplayName.resolvedName(of:)),
              original != override else { return nil }
        return original
    }

    /// Place description written for `placeName` (`PlaceNote`), joined across
    /// matching rows with the newest local AI `sourceNoteID` for Undo.
    func placeDescription(forPlace placeName: String?) -> WritingPlaceDescription? {
        _ = store.writtenTextRevision
        _ = aiRevision
        guard let name = placeName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        let key: String = PlaceNote.key(for: name)
        let descriptor = FetchDescriptor<PlaceNote>(
            predicate: #Predicate<PlaceNote> { $0.placeKey == key },
            sortBy: [SortDescriptor(\PlaceNote.updatedAt), SortDescriptor(\PlaceNote.id)]
        )
        let matching: [PlaceNote] = ((try? context.fetch(descriptor)) ?? []).filter { (note: PlaceNote) -> Bool in
            !note.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !matching.isEmpty else { return nil }
        let joined: String = matching.map(\.text).joined(separator: "\n")
        let undoNoteID: String? = matching
            .filter { (note: PlaceNote) -> Bool in AuthorNames.isLocal(note.authorAccountID) }
            .compactMap(\.sourceNoteID)
            .last
        return WritingPlaceDescription(text: joined, undoNoteID: undoNoteID)
    }

    /// Read-only earlier version history for one memory (`MemoryRevision`),
    /// sorted newest first via `WritingEarlierVersionLayout`.
    func memoryVersionHistory(for memoryID: String) -> WritingMemoryVersionHistory? {
        _ = store.writtenTextRevision
        var descriptor = FetchDescriptor<Memory>(predicate: #Predicate<Memory> { $0.id == memoryID })
        descriptor.fetchLimit = 1
        guard let memory = try? context.fetch(descriptor).first else { return nil }
        let revisions: [WritingEarlierVersion] = memory.revisions.map { (revision: MemoryRevision) -> WritingEarlierVersion in
            WritingEarlierVersion(
                id: revision.id,
                text: revision.text,
                editedAt: revision.editedAt,
                reason: revision.reason ?? ""
            )
        }
        return WritingEarlierVersionLayout.history(
            memoryID: memory.id,
            isOwn: memory.isOwn,
            authorName: AuthorNames.label(isOwn: memory.isOwn),
            currentText: memory.text,
            currentUpdatedAt: memory.updatedAt,
            revisions: revisions
        )
    }

    /// Read-only supplementary data for `WritingPage` (exact pre-override
    /// place origin, `PlaceNote` description, and per-memory earlier versions).
    func writingSupplementary(for photoID: String) -> WritingSupplementaryData {
        _ = store.photoPlaceRevision
        _ = store.writtenTextRevision
        _ = aiRevision
        let item: MediaItem? = liveItem(id: photoID)
        let origin: String? = placeCorrectionOrigin(for: photoID)
        let activePlace: String? = placeFix(for: photoID)?.writtenName ?? item?.namedPlace
        let description: WritingPlaceDescription? = placeDescription(forPlace: activePlace)
        var versions: [String: WritingMemoryVersionHistory] = [:]
        for memory in item?.memories ?? [] {
            if let history = memoryVersionHistory(for: memory.id) {
                versions[memory.id] = history
            }
        }
        return WritingSupplementaryData(
            correctedFrom: origin,
            placeDescription: description,
            versionsByMemoryID: versions
        )
    }

    /// Starts (or resumes) a writing sitting for `photoID`. Calling this
    /// again after switching away and returning keeps the in-progress draft
    /// and original `textAtStart` intact. Does not populate `memoryDrafts`
    /// until the person actually edits so viewing an unwritten photo never
    /// shadows a memory synced later from Mac.
    func beginWriting(for photoID: String) {
        if writingSessions[photoID] != nil { return }
        let stored: Memory? = liveItem(id: photoID)?.ownMemory
        let existingDraft: String? = memoryDrafts[photoID]
        let initial: String = existingDraft ?? stored?.text ?? ""
        writingSessions[photoID] = WritingSession(
            baseline: stored.map(LibraryMemorySnapshot.init(memory:)),
            textAtStart: initial,
            wasEdited: existingDraft != nil,
            keptPreviousText: false,
            saveTask: nil
        )
    }

    /// Updates the in-progress draft for `photoID` and schedules a debounced
    /// local save after a short pause.
    func updateDraft(_ text: String, for photoID: String) {
        if writingSessions[photoID] == nil {
            beginWriting(for: photoID)
        }
        let current: String = memoryDrafts[photoID] ?? writingSessions[photoID]?.textAtStart ?? ""
        guard current != text else { return }
        memoryDrafts[photoID] = text
        writingSessions[photoID]?.wasEdited = true
        scheduleDraftSave(for: photoID)
    }

    /// Flushes the current draft for `photoID` to SwiftData right away
    /// without ending the sitting or running AI organizing yet. Used on
    /// autosave pauses and when the user switches away from the screen so
    /// nothing is lost.
    @discardableResult
    func saveDraft(for photoID: String) -> Bool {
        writingSessions[photoID]?.saveTask?.cancel()
        writingSessions[photoID]?.saveTask = nil
        guard let session = writingSessions[photoID], session.wasEdited else { return true }
        let saved: Bool = persistDraft(for: photoID, clearDraftOnSuccess: false)
        if saved {
            draftSavedCount[photoID, default: 0] += 1
        }
        return saved
    }

    /// Called when the writing view disappears (switching tabs, pushing or
    /// popping back): drops an unedited sitting cleanly so no empty draft
    /// hides memories synced later, or saves any edited draft locally while
    /// keeping the sitting alive so returning resumes cleanly.
    @discardableResult
    func leaveWriting(for photoID: String) -> Bool {
        if let session = writingSessions[photoID], !session.wasEdited {
            session.saveTask?.cancel()
            writingSessions.removeValue(forKey: photoID)
            memoryDrafts.removeValue(forKey: photoID)
            return true
        }
        if liveItem(id: photoID) == nil {
            if let session = writingSessions.removeValue(forKey: photoID) {
                session.saveTask?.cancel()
            }
            if let draft = memoryDrafts[photoID],
               draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                memoryDrafts.removeValue(forKey: photoID)
            }
            return false
        }
        return saveDraft(for: photoID)
    }

    /// Finishes writing on `photoID` ("Done"): cancels any pending pause
    /// timer, saves the memory locally (succeeds offline too), ends the
    /// sitting, and hands newly added words to the shared `PhotoNoteService`.
    @discardableResult
    func finishWriting(for photoID: String) -> Bool {
        writingSessions[photoID]?.saveTask?.cancel()
        writingSessions[photoID]?.saveTask = nil
        guard let session = writingSessions[photoID] else {
            return true
        }
        let text: String = memoryDrafts[photoID] ?? session.textAtStart
        guard persistDraft(for: photoID, clearDraftOnSuccess: true) else {
            return false
        }
        let before: String = session.textAtStart
        writingSessions.removeValue(forKey: photoID)
        let beforeTrimmed: String = before.trimmingCharacters(in: .whitespacesAndNewlines)
        let afterTrimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if beforeTrimmed != afterTrimmed {
            memoryFinishedCount[photoID, default: 0] += 1
            if let item = liveItem(id: photoID) {
                notes.organize(PhotoNoteService.addedWords(from: before, to: text), for: item, context: context)
            }
        }
        return true
    }

    /// Updates the draft to `text` and immediately finishes writing.
    @discardableResult
    func finishWriting(_ text: String, for photoID: String) -> Bool {
        if writingSessions[photoID] == nil {
            beginWriting(for: photoID)
        }
        if memoryDrafts[photoID] != text {
            memoryDrafts[photoID] = text
            writingSessions[photoID]?.wasEdited = true
        }
        return finishWriting(for: photoID)
    }

    private func scheduleDraftSave(for photoID: String) {
        writingSessions[photoID]?.saveTask?.cancel()
        let delay: Duration = autosaveDelay
        writingSessions[photoID]?.saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.saveDraft(for: photoID)
        }
    }

    /// Persists the current draft for `photoID` using the shared
    /// `LibraryMemoryPersistence` rules (conflict history, single edit
    /// revision per sitting, delete on empty) and `context.saveOrReport()`.
    @discardableResult
    private func persistDraft(for photoID: String, clearDraftOnSuccess: Bool) -> Bool {
        guard let item = liveItem(id: photoID), var session = writingSessions[photoID] else {
            return false
        }
        let newText: String = memoryDrafts[photoID] ?? session.textAtStart
        let memory: Memory? = item.ownMemory
        let stored: LibraryMemorySnapshot? = memory.map(LibraryMemorySnapshot.init(memory:))
        if let stored, !stored.isAuthoredByCurrentUser {
            if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
            return true
        }
        let decision: LibraryMemoryPersistenceDecision = LibraryMemoryPersistence.decision(
            draft: newText,
            wasEdited: session.wasEdited,
            baseline: session.baseline,
            stored: stored
        )

        var savedMemory: Memory?
        var savedKeys = Set<SyncRecordKey>()
        var deletedKeys = Set<SyncRecordKey>()
        defer {
            session.keptPreviousText = LibraryMemoryPersistence.previousTextKept(after: decision, alreadyKept: session.keptPreviousText)
            if writingSessions[photoID] != nil {
                writingSessions[photoID] = session
            }
        }
        switch decision {
        case .noChange:
            if context.hasChanges, !context.saveOrReport() { return false }
            if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
            return true
        case .conflict:
            guard session.wasEdited else {
                if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
                return true
            }
            let trimmed: String = newText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let memory {
                guard stored?.isAuthoredByCurrentUser == true else {
                    if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
                    return true
                }
                if trimmed.isEmpty {
                    deletedKeys.insert(SyncRecordKey(.memory, memory.id))
                    for revision in memory.revisions {
                        deletedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
                    }
                    context.delete(memory)
                } else {
                    let revision = MemoryRevision(
                        text: memory.text,
                        editedBy: memory.updatedBy ?? MomentsAccount.localID,
                        baseRevision: memory.revision,
                        reason: "conflict",
                        memory: memory
                    )
                    context.insert(revision)
                    memory.text = newText
                    memory.updatedAt = .now
                    memory.updatedBy = MomentsAccount.localID
                    memory.revision += 1
                    savedMemory = memory
                    savedKeys.insert(SyncRecordKey(.memory, memory.id))
                    savedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
                }
            } else if !trimmed.isEmpty {
                // Remote sync deleted the baseline memory while the user was
                // editing: rescue the user's words as a fresh memory so they
                // persist locally and upload instead of silently evaporating.
                let created = Memory(
                    text: newText,
                    author: .me,
                    authorAccountID: MomentsAccount.localID,
                    updatedBy: MomentsAccount.localID,
                    mediaItem: item
                )
                context.insert(created)
                savedMemory = created
                savedKeys.insert(SyncRecordKey(.memory, created.id))
            }
        case .delete:
            guard let memory else {
                if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
                return true
            }
            deletedKeys.insert(SyncRecordKey(.memory, memory.id))
            for revision in memory.revisions {
                deletedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
            }
            context.delete(memory)
        case .update:
            guard let memory else {
                if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
                return true
            }
            if session.baseline != nil,
               LibraryMemoryPersistence.keepsPreviousText(previous: memory.text, new: newText, alreadyKept: session.keptPreviousText) {
                let revision = MemoryRevision(
                    text: memory.text,
                    editedBy: memory.updatedBy ?? MomentsAccount.localID,
                    editedAt: memory.updatedAt,
                    baseRevision: memory.revision,
                    reason: "edit",
                    memory: memory
                )
                context.insert(revision)
                savedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
                session.keptPreviousText = true
            }
            if session.baseline == nil, memory.text != newText {
                let revision = MemoryRevision(
                    text: memory.text,
                    editedBy: memory.updatedBy ?? MomentsAccount.localID,
                    baseRevision: memory.revision,
                    reason: "late-arriving-memory",
                    memory: memory
                )
                context.insert(revision)
                savedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
            }
            memory.text = newText
            memory.updatedAt = .now
            memory.updatedBy = MomentsAccount.localID
            memory.revision += 1
            savedMemory = memory
            savedKeys.insert(SyncRecordKey(.memory, memory.id))
        case .insert:
            let newMemory = Memory(
                text: newText,
                author: .me,
                authorAccountID: MomentsAccount.localID,
                updatedBy: MomentsAccount.localID,
                mediaItem: item
            )
            context.insert(newMemory)
            savedMemory = newMemory
            savedKeys.insert(SyncRecordKey(.memory, newMemory.id))
        }

        // The change is in the context either way, so it is the new baseline;
        // on save failure the draft stays in `memoryDrafts` so nothing is lost.
        session.baseline = savedMemory.map(LibraryMemorySnapshot.init(memory:))
        guard context.saveOrReport() else { return false }
        if !savedKeys.isEmpty || !deletedKeys.isEmpty {
            onLocalSave(savedKeys, deletedKeys)
        }
        if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
        return true
    }

    // MARK: Comments

    static func commentDraftKey(memoryID: String, parentCommentID: String? = nil) -> String {
        "\(memoryID)|\(parentCommentID ?? "")"
    }

    func commentDraft(for memoryID: String, parentCommentID: String? = nil) -> String {
        commentDrafts[Self.commentDraftKey(memoryID: memoryID, parentCommentID: parentCommentID)] ?? ""
    }

    func setCommentDraft(_ text: String, for memoryID: String, parentCommentID: String? = nil) {
        let key: String = Self.commentDraftKey(memoryID: memoryID, parentCommentID: parentCommentID)
        if text.isEmpty {
            commentDrafts.removeValue(forKey: key)
        } else {
            commentDrafts[key] = text
        }
        persistCommentDrafts()
    }

    /// Every non-empty comment text grouped by memory ID in one SwiftData fetch,
    /// avoiding O(N) per-memory queries during Moments projection and search.
    func commentTextsByMemoryID() -> [String: [String]] {
        _ = commentsRevision
        _ = store.writtenTextRevision
        var descriptor = FetchDescriptor<Comment>()
        descriptor.propertiesToFetch = [\.memoryID, \.text]
        let rows: [Comment] = (try? context.fetch(descriptor)) ?? []
        var grouped: [String: [String]] = [:]
        for row in rows {
            let trimmed: String = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            grouped[row.memoryID, default: []].append(trimmed)
        }
        return grouped
    }

    /// Every comment grouped by memory ID (oldest first) in one SwiftData fetch,
    /// for views like Recent that scan activity across many memories.
    func commentsByMemoryID() -> [String: [PhoneComment]] {
        _ = commentsRevision
        _ = store.writtenTextRevision
        let descriptor = FetchDescriptor<Comment>(
            sortBy: [SortDescriptor(\Comment.createdAt), SortDescriptor(\Comment.id)]
        )
        let rows: [Comment] = (try? context.fetch(descriptor)) ?? []
        var grouped: [String: [PhoneComment]] = [:]
        for row in rows {
            grouped[row.memoryID, default: []].append(PhoneComment(row))
        }
        return grouped
    }

    /// Maps each stored memory ID to its `updatedAt` timestamp in one batch fetch
    /// so Recent sorts partner memories by when they were written.
    func memoryUpdatedDates() -> [String: Date] {
        _ = store.writtenTextRevision
        _ = store.chapterSourcesRevision
        var descriptor = FetchDescriptor<Memory>()
        descriptor.propertiesToFetch = [\.id, \.updatedAt]
        let rows: [Memory] = (try? context.fetch(descriptor)) ?? []
        var dates: [String: Date] = [:]
        dates.reserveCapacity(rows.count)
        for row in rows {
            dates[row.id] = row.updatedAt
        }
        return dates
    }

    /// Whole-chapter and day-level memories (`CollectionMemory`) for `chapterID`
    /// and its day keys, ordered oldest-first for `ChapterReadPage`.
    func collectionMemories(
        forChapter chapterID: String,
        dayKeys: Set<String> = []
    ) -> [ChapterReadCollectionMemory] {
        _ = store.writtenTextRevision
        _ = store.chapterSourcesRevision
        let descriptor = FetchDescriptor<CollectionMemory>(
            sortBy: [SortDescriptor(\CollectionMemory.createdAt), SortDescriptor(\CollectionMemory.id)]
        )
        let rows: [CollectionMemory] = (try? context.fetch(descriptor)) ?? []
        return rows.compactMap { (row: CollectionMemory) -> ChapterReadCollectionMemory? in
            let trimmed: String = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            switch row.scope {
            case .trip:
                guard row.scopeKey == chapterID else { return nil }
                return ChapterReadCollectionMemory(
                    id: row.id,
                    scope: .trip,
                    scopeKey: row.scopeKey,
                    text: trimmed,
                    isOwn: AuthorNames.isLocal(row.authorAccountID)
                )
            case .day:
                guard dayKeys.isEmpty || dayKeys.contains(row.scopeKey) else { return nil }
                return ChapterReadCollectionMemory(
                    id: row.id,
                    scope: .day,
                    scopeKey: row.scopeKey,
                    text: trimmed,
                    isOwn: AuthorNames.isLocal(row.authorAccountID)
                )
            default:
                return nil
            }
        }
    }

    /// Every comment under `memoryID`, oldest first.
    func comments(for memoryID: String) -> [PhoneComment] {
        _ = commentsRevision
        _ = store.writtenTextRevision
        let descriptor = FetchDescriptor<Comment>(
            predicate: #Predicate<Comment> { $0.memoryID == memoryID },
            sortBy: [SortDescriptor(\Comment.createdAt), SortDescriptor(\Comment.id)]
        )
        let rows: [Comment] = (try? context.fetch(descriptor)) ?? []
        return rows.map(PhoneComment.init)
    }

    /// Comments under `memoryID`, grouped into one-level threads.
    func commentThreads(for memoryID: String) -> [PhoneCommentThread] {
        PhoneCommentThread.threads(comments(for: memoryID))
    }

    /// How many comments are written under `memoryID`.
    func commentCount(for memoryID: String) -> Int {
        _ = commentsRevision
        _ = store.writtenTextRevision
        let descriptor = FetchDescriptor<Comment>(predicate: #Predicate<Comment> { $0.memoryID == memoryID })
        return (try? context.fetchCount(descriptor)) ?? 0
    }

    /// Adds a local comment under `memoryID` (optionally replying to
    /// `parentCommentID`). Returns the saved comment, or nil when the text is
    /// blank, the memory does not exist, or saving failed.
    @discardableResult
    func addComment(
        _ text: String,
        to memoryID: String,
        replyingTo parentCommentID: String? = nil,
        now: Date = .now
    ) -> PhoneComment? {
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, memoryExists(id: memoryID) else { return nil }
        let comment = Comment(
            memoryID: memoryID,
            parentCommentID: parentCommentID,
            text: trimmed,
            authorAccountID: MomentsAccount.localID,
            createdAt: now,
            updatedAt: now
        )
        context.insert(comment)
        guard context.saveOrReport() else {
            context.delete(comment)
            return nil
        }
        onLocalSave([SyncRecordKey(.comment, comment.id)], [])
        commentDrafts.removeValue(forKey: Self.commentDraftKey(memoryID: memoryID, parentCommentID: parentCommentID))
        persistCommentDrafts()
        commentsRevision &+= 1
        return PhoneComment(comment)
    }

    /// Deletes one of this person's own comments locally. Never deletes the
    /// partner's comment.
    @discardableResult
    func deleteComment(id commentID: String) -> Bool {
        var descriptor = FetchDescriptor<Comment>(predicate: #Predicate<Comment> { $0.id == commentID })
        descriptor.fetchLimit = 1
        guard let comment = try? context.fetch(descriptor).first,
              AuthorNames.isLocal(comment.authorAccountID) else { return false }
        context.delete(comment)
        guard context.saveOrReport() else { return false }
        onLocalSave([], [SyncRecordKey(.comment, commentID)])
        commentsRevision &+= 1
        return true
    }

    // MARK: Favorites

    /// Whether this person marked `photoID` as a favorite.
    func isFavorite(photoID: String) -> Bool {
        _ = favoritesRevision
        _ = store.favoriteRevision
        return liveItem(id: photoID)?.isFavorite ?? false
    }

    /// All photo IDs currently marked as favorite by this person in one batch fetch.
    func favoritePhotoIDs() -> Set<String> {
        _ = favoritesRevision
        _ = store.favoriteRevision
        let accountID: String = MomentsAccount.localID
        let descriptor = FetchDescriptor<Favorite>(
            predicate: #Predicate<Favorite> { $0.accountID == accountID && $0.isFavorite }
        )
        let rows: [Favorite] = (try? context.fetch(descriptor)) ?? []
        var ids = Set<String>()
        ids.reserveCapacity(rows.count)
        for row in rows {
            if let mediaID = row.mediaID ?? row.mediaItem?.id {
                ids.insert(mediaID)
            }
        }
        return ids
    }

    /// Sets `photoID`'s favorite state locally. Returns false when the photo
    /// is missing or saving failed.
    @discardableResult
    func setFavorite(_ value: Bool, for photoID: String) -> Bool {
        guard let item = liveItem(id: photoID) else { return false }
        if item.isFavorite == value { return true }
        item.setFavorite(value, accountID: MomentsAccount.localID, context: context)
        guard context.saveOrReport() else { return false }
        let favoriteID: String = Favorite.recordID(mediaID: item.id, accountID: MomentsAccount.localID)
        onLocalSave([SyncRecordKey(.favorite, favoriteID)], [])
        favoritesRevision &+= 1
        return true
    }

    /// Toggles `photoID`'s favorite state locally and returns the new state,
    /// or nil when the photo is missing or saving failed.
    @discardableResult
    func toggleFavorite(for photoID: String) -> Bool? {
        guard let item = liveItem(id: photoID) else { return nil }
        let next: Bool = !item.isFavorite
        guard setFavorite(next, for: photoID) else { return nil }
        return next
    }

    // MARK: Lookups

    private func persistCommentDrafts() {
        guard let commentDraftsDefaults else { return }
        if commentDrafts.isEmpty {
            commentDraftsDefaults.removeObject(forKey: Self.commentDraftsDefaultsKey)
        } else {
            commentDraftsDefaults.set(commentDrafts, forKey: Self.commentDraftsDefaultsKey)
        }
    }

    private func liveItem(id: String) -> MediaItem? {
        if let item: MediaItem = store.liveItem(id: id) {
            return item.deletedAt == nil ? item : nil
        }
        var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == id && $0.deletedAt == nil })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    private func memoryExists(id: String) -> Bool {
        var descriptor = FetchDescriptor<Memory>(predicate: #Predicate<Memory> { $0.id == id })
        descriptor.fetchLimit = 1
        return ((try? context.fetchCount(descriptor)) ?? 0) > 0
    }
}
