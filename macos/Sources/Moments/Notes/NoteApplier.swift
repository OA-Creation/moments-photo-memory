import Foundation
import MomentsCore
import SwiftData

/// Every write made from one note, so it can be undone exactly.
public struct PhotoNoteUndoRecord: Codable, Equatable, Sendable {
    public struct OverrideChange: Codable, Equatable, Sendable {
        public var mediaID: String
        public var previousName: String?
        public var created: Bool
        /// The name the note wrote; undo leaves a later, different name alone.
        public var writtenName: String?
    }

    public struct TextChange: Codable, Equatable, Sendable {
        public var recordID: String
        public var previousText: String?
        public var created: Bool
        /// The text after the note's write; undo leaves later edits alone.
        public var writtenText: String?
    }

    public var overrides: [OverrideChange] = []
    public var placeNotes: [TextChange] = []
    public var memories: [TextChange] = []
    public var collectionMemoryIDs: [String] = []

    public init() {}

    public var isEmpty: Bool {
        overrides.isEmpty && placeNotes.isEmpty && memories.isEmpty && collectionMemoryIDs.isEmpty
    }
}

public enum PhotoNoteDay {
    /// `yyyy-MM-dd` in the current calendar, used as a day memory's key.
    public static func key(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// The photo's own local day when import recorded one and the date was not
    /// corrected since, so day memories don't move with the Mac's time zone.
    public static func key(for item: MediaItem) -> String? {
        key(
            localDayKey: item.localDayKey,
            dateWasCorrected: item.userCorrectedCaptureDateUTC != nil,
            effectiveCaptureDate: item.effectiveCaptureDate
        )
    }

    /// The same from fields already read, so a copy of the photo made off
    /// the main thread gives the same day.
    public static func key(localDayKey: String?, dateWasCorrected: Bool, effectiveCaptureDate: Date?) -> String? {
        if !dateWasCorrected, let local = localDayKey, local.count == 10 {
            return local
        }
        return effectiveCaptureDate.map { (date: Date) -> String in key(for: date) }
    }
}

public enum NoteApplier {
    /// Photos taken within `window` of this one at the same place name or
    /// within `radius` metres, oldest first. Used to offer a place correction
    /// for the whole stop, not just the photo the note is under. Photos that
    /// already carry their own place correction are left out.
    public static func nearbyMediaIDs(
        for item: MediaItem,
        among candidates: [MediaItem],
        window: TimeInterval = 2 * 60 * 60,
        radius: Double = 300
    ) -> [String] {
        guard let date = item.effectiveCaptureDate else { return [] }
        let name = item.effectivePlaceName.map(PlaceNote.key(for:))
        let coordinate = item.effectiveCoordinate
        return candidates
            .filter { other in
                guard other.id != item.id, let otherDate = other.effectiveCaptureDate,
                      abs(otherDate.timeIntervalSince(date)) <= window,
                      other.placeOverrideName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else { return false }
                if let name, !name.isEmpty, other.effectivePlaceName.map(PlaceNote.key(for:)) == name { return true }
                if let coordinate, let otherCoordinate = other.effectiveCoordinate {
                    return distance(coordinate, otherCoordinate) <= radius
                }
                return false
            }
            .sorted { ($0.effectiveCaptureDate ?? .distantPast, $0.id) < ($1.effectiveCaptureDate ?? .distantPast, $1.id) }
            .map(\.id)
    }

    static func distance(_ a: (latitude: Double, longitude: Double), _ b: (latitude: Double, longitude: Double)) -> Double {
        let radians = Double.pi / 180
        let dLat = (b.latitude - a.latitude) * radians
        let dLon = (b.longitude - a.longitude) * radians
        let h = sin(dLat / 2) * sin(dLat / 2)
            + cos(a.latitude * radians) * cos(b.latitude * radians) * sin(dLon / 2) * sin(dLon / 2)
        return 6_371_000 * 2 * atan2(sqrt(h), sqrt(1 - h))
    }

    public static func context(for note: PhotoNote, item: MediaItem) -> NoteOrganizerContext {
        NoteOrganizerContext(
            noteText: note.text,
            date: item.effectiveCaptureDate.map { $0.formatted(date: .long, time: .shortened) },
            placeName: item.namedPlace
        )
    }

    /// Writes the suggestions with the given IDs and marks them accepted;
    /// suggestions already decided are left alone. Returns how many were written.
    @discardableResult
    public static func accept(
        _ suggestionIDs: Set<String>,
        of note: PhotoNote,
        item: MediaItem,
        context: ModelContext,
        now: Date = .now
    ) throws -> Int {
        var suggestions = note.suggestions
        var record = note.undoRecord
        var written = 0
        // Fetch before writing anything, so a failed fetch leaves no
        // unrecorded writes behind.
        let nearbyIDs = Set(suggestions.filter { suggestionIDs.contains($0.id) && $0.kind == .placeCorrection && $0.applyToNearby }
            .flatMap(\.nearbyMediaIDs))
        let nearbyItems = nearbyIDs.isEmpty ? [] : try ChunkedFetch.itemsOrThrow(withIDs: nearbyIDs, context: context)
        for index in suggestions.indices where suggestionIDs.contains(suggestions[index].id) && suggestions[index].decision == .pending {
            let suggestion = suggestions[index]
            switch suggestion.kind {
            case .placeCorrection:
                var targets = [item]
                if suggestion.applyToNearby {
                    let ids = Set(suggestion.nearbyMediaIDs)
                    targets += nearbyItems.filter { ids.contains($0.id) }
                }
                for target in targets {
                    record.overrides.append(setPlaceName(suggestion.text, on: target, context: context, now: now))
                }
            case .placeDescription:
                guard let place = suggestion.placeName else { continue }
                do {
                    if let change = try writePlaceDescription(suggestion.text, place: place, noteID: note.id, context: context, now: now) {
                        record.placeNotes.append(change)
                    }
                } catch { continue }
            case .memory:
                let scope = suggestion.scope ?? .photo
                let key = scope == .day ? PhotoNoteDay.key(for: item) : scope == .trip ? item.tripID : nil
                if let key {
                    let memory = CollectionMemory(scope: scope, scopeKey: key, text: suggestion.text, createdAt: now, sourceNoteID: note.id)
                    context.insert(memory)
                    record.collectionMemoryIDs.append(memory.id)
                } else {
                    record.memories.append(writePhotoMemory(suggestion.text, on: item, context: context, now: now))
                }
            }
            suggestions[index].decision = .accepted
            written += 1
        }
        note.suggestions = suggestions
        note.undoRecord = record
        settleStatus(note, now: now)
        return written
    }

    /// Changes the text of one written suggestion: the note's writes are
    /// undone and written again with the new text.
    public static func revise(
        _ suggestionID: String,
        of note: PhotoNote,
        to text: String,
        item: MediaItem,
        context: ModelContext,
        now: Date = .now
    ) throws {
        let accepted = Set(note.suggestions.filter { $0.decision == .accepted }.map(\.id))
        guard accepted.contains(suggestionID) else { return }
        try undo(note, context: context, now: now)
        // Commit the undo's deletions before writing again, so the new
        // writes never land on a record that is about to be deleted.
        try context.save()
        var suggestions = note.suggestions
        guard let index = suggestions.firstIndex(where: { $0.id == suggestionID }) else { return }
        suggestions[index].text = text
        note.suggestions = suggestions
        try accept(accepted, of: note, item: item, context: context, now: now)
    }

    public static func reject(_ suggestionID: String, of note: PhotoNote, now: Date = .now) {
        var suggestions = note.suggestions
        guard let index = suggestions.firstIndex(where: { $0.id == suggestionID && $0.decision == .pending }) else { return }
        suggestions[index].decision = .rejected
        note.suggestions = suggestions
        settleStatus(note, now: now)
    }

    /// Reverses every write made from the note, newest first, and puts its
    /// suggestions back to pending so the person can choose again.
    public static func undo(_ note: PhotoNote, context: ModelContext, now: Date = .now) throws {
        // What stays keeps its source, which this note forgets below.
        try relinkSources(context: context)
        let record = note.undoRecord
        if !record.collectionMemoryIDs.isEmpty {
            let ids = Set(record.collectionMemoryIDs)
            // A line the person rewrote is theirs now, so it stays.
            for memory in try context.fetch(FetchDescriptor<CollectionMemory>())
            where ids.contains(memory.id) && memory.aiNoteID == note.id {
                context.delete(memory)
            }
        }
        if !record.memories.isEmpty {
            let memories = try context.fetch(FetchDescriptor<Memory>())
            for change in record.memories.reversed() {
                guard let memory = memories.first(where: { $0.id == change.recordID }),
                      change.writtenText == nil || memory.text == change.writtenText else { continue }
                if change.created {
                    context.delete(memory)
                } else {
                    context.insert(MemoryRevision(
                        text: memory.text,
                        editedBy: MomentsAccount.localID,
                        editedAt: now,
                        baseRevision: memory.revision,
                        reason: "photo-note-undo",
                        memory: memory
                    ))
                    memory.text = change.previousText ?? ""
                    memory.updatedAt = .edited(after: memory.updatedAt, now: now)
                    memory.updatedBy = MomentsAccount.localID
                    memory.revision += 1
                }
            }
        }
        if !record.placeNotes.isEmpty {
            let placeNotes = try context.fetch(FetchDescriptor<PlaceNote>())
            for change in record.placeNotes.reversed() {
                guard let placeNote = placeNotes.first(where: { $0.id == change.recordID }) else { continue }
                guard change.writtenText == nil || placeNote.text == change.writtenText else {
                    // Another note's words came after these: both stay.
                    placeNote.sourceNoteID = SourceNotes.adding([note.id], to: placeNote.sourceNoteID)
                    continue
                }
                if change.created {
                    context.delete(placeNote)
                } else {
                    placeNote.text = change.previousText ?? ""
                    placeNote.updatedAt = .edited(after: placeNote.updatedAt, now: now)
                    // With words of other notes in it, it goes on naming all:
                    // another device may have added to this note's words.
                    let isOnlyThisNotes = SourceNotes.ids(placeNote.sourceNoteID) == [note.id]
                    placeNote.sourceNoteID = isOnlyThisNotes ? nil : SourceNotes.withoutMark(placeNote.sourceNoteID)
                }
            }
        }
        if !record.overrides.isEmpty {
            let ids = Array(Set(record.overrides.map(\.mediaID)))
            let items = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { ids.contains($0.id) }))
            for change in record.overrides.reversed() {
                guard let target = items.first(where: { $0.id == change.mediaID }),
                      let override = target.localPlaceOverride,
                      change.writtenName == nil || override.nameOverride == change.writtenName else { continue }
                if change.created, override.mapLinkOverride == nil, override.latitude == nil, override.longitude == nil {
                    context.delete(override)
                } else {
                    override.nameOverride = change.previousName
                    override.updatedAt = .edited(after: override.updatedAt, now: now)
                    override.updatedBy = MomentsAccount.localID
                }
                target.updatedAt = .edited(after: target.updatedAt, now: now)
            }
        }
        var suggestions = note.suggestions
        for index in suggestions.indices where suggestions[index].decision == .accepted {
            suggestions[index].decision = .pending
        }
        note.suggestions = suggestions
        note.undoRecord = PhotoNoteUndoRecord()
        note.status = suggestions.contains { $0.decision == .pending } ? .ready : .done
        note.updatedAt = .edited(after: note.updatedAt, now: now)
    }

    /// Names the source of this person's texts that lost it, as the notes
    /// here remember: up to 1.2.1 rewriting a line cleared its source, and one
    /// place description took in the words of several notes. The time of
    /// change stays, as the words do.
    static func relinkSources(context: ModelContext) throws {
        let notes = try context.fetch(FetchDescriptor<PhotoNote>(predicate: #Predicate { $0.undoData != nil }))
        var lines: [String: String] = [:], places: [String: Set<String>] = [:]
        for note in notes where AuthorNames.isLocal(note.authorAccountID) {
            let record = note.undoRecord
            for id in record.collectionMemoryIDs { lines[id] = note.id }
            for change in record.placeNotes { places[change.recordID, default: []].insert(note.id) }
        }
        if !lines.isEmpty {
            for line in try context.fetch(FetchDescriptor<CollectionMemory>(predicate: #Predicate { $0.sourceNoteID == nil })) {
                if let source = lines[line.id] { line.sourceNoteID = SourceNotes.kept([source]) }
            }
        }
        guard !places.isEmpty else { return }
        for text in try context.fetch(FetchDescriptor<PlaceNote>()) {
            guard let sources = places[text.id] else { continue }
            let known = Set(SourceNotes.ids(text.sourceNoteID))
            guard !sources.isSubset(of: known) else { continue }
            text.sourceNoteID = known.isEmpty && sources.count == 1 ? sources.first : SourceNotes.adding(sources.sorted(), to: text.sourceNoteID)
        }
    }

    /// Names the chapters of this person's words about a day that name no
    /// source: up to 1.2.2 typed ones did not say in which chapter they were
    /// written. Every chapter with a photo of that day may be it, so later
    /// changes reach the partner only while all of them are shared; with a
    /// photo in no chapter only the writer has them. So it is for a place
    /// description whose source is lost. Words about a day without a photo
    /// wait. The Mac does it, once it read this person's own zone to the end:
    /// before that a private chapter of the day could be missing here.
    static func nameChapters(context: ModelContext) throws {
        for place in try context.fetch(FetchDescriptor<PlaceNote>(predicate: #Predicate { $0.sourceNoteID == nil })) {
            if AuthorNames.isLocal(place.authorAccountID) { place.sourceNoteID = SourceNotes.unknown }
        }
        let day: String = NoteMemoryScope.day.rawValue
        let lines: [CollectionMemory] = try context.fetch(
            FetchDescriptor<CollectionMemory>(predicate: #Predicate { $0.sourceNoteID == nil && $0.scopeRaw == day })
        ).filter { AuthorNames.isLocal($0.authorAccountID) }
        guard !lines.isEmpty else { return }
        // A day is what the chapter page shows it as, and what the sharing
        // rules go by; they differ for a photo whose date was corrected.
        let corrected: [MediaItem] = try context.fetch(
            FetchDescriptor<MediaItem>(predicate: #Predicate { $0.userCorrectedCaptureDateUTC != nil })
        )
        for (key, texts) in Dictionary(grouping: lines, by: \.scopeKey) {
            var photos: [MediaItem] = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.localDayKey == key }))
            photos += corrected.filter { PhotoNoteDay.key(for: $0) == key }
            guard !photos.isEmpty else { continue }
            let chapters: [String?] = photos.map(\.tripID)
            let source: String = chapters.contains(nil) ? SourceNotes.unknown : SourceNotes.chapters(Set(chapters.compactMap { $0 }))
            for text in texts { text.sourceNoteID = source }
        }
    }

    private static func settleStatus(_ note: PhotoNote, now: Date) {
        note.status = note.suggestions.contains { $0.decision == .pending } ? .ready : .done
        note.updatedAt = .edited(after: note.updatedAt, now: now)
    }

    private static func setPlaceName(_ name: String, on item: MediaItem, context: ModelContext, now: Date) -> PhotoNoteUndoRecord.OverrideChange {
        item.updatedAt = .edited(after: item.updatedAt, now: now)
        item.updatedBy = MomentsAccount.localID
        if let existing = item.localPlaceOverride {
            let change = PhotoNoteUndoRecord.OverrideChange(mediaID: item.id, previousName: existing.nameOverride, created: false, writtenName: name)
            existing.nameOverride = name
            existing.updatedAt = .edited(after: existing.updatedAt, now: now)
            existing.updatedBy = MomentsAccount.localID
            return change
        }
        context.insert(PlaceOverride(mediaID: item.id, nameOverride: name, updatedAt: now, updatedBy: MomentsAccount.localID, mediaItem: item))
        return PhotoNoteUndoRecord.OverrideChange(mediaID: item.id, previousName: nil, created: true, writtenName: name)
    }

    /// Each note has a description of its own, so a text never holds words
    /// of a private photo and of a shared one. Nil when the person's
    /// descriptions of the place say it already.
    private static func writePlaceDescription(_ text: String, place: String, noteID: String, context: ModelContext, now: Date) throws -> PhotoNoteUndoRecord.TextChange? {
        let key = PlaceNote.key(for: place)
        let mine = try context.fetch(FetchDescriptor<PlaceNote>())
            .filter { $0.placeKey == key && $0.authorAccountID == MomentsAccount.localID }
        guard !mine.contains(where: { $0.sourceNoteID.map { $0 == noteID } ?? true && $0.text.contains(text) }) else { return nil }
        if let mine = mine.first(where: { $0.sourceNoteID == noteID }) {
            let previous = mine.text
            mine.text = appending(text, to: mine.text)
            mine.updatedAt = .edited(after: mine.updatedAt, now: now)
            return PhotoNoteUndoRecord.TextChange(recordID: mine.id, previousText: previous, created: false, writtenText: mine.text)
        }
        let placeNote = PlaceNote(placeName: place, text: text, updatedAt: now, sourceNoteID: noteID)
        context.insert(placeNote)
        return PhotoNoteUndoRecord.TextChange(recordID: placeNote.id, previousText: nil, created: true, writtenText: text)
    }

    /// The words typed under a photo, written straight into this person's
    /// own memory on it (added on a new line, or a new memory). This is not
    /// part of a note's undo record: Undo takes back what the AI did, never
    /// the person's own words, which they edit or clear in the memory itself.
    @discardableResult
    public static func writeOwnWords(_ text: String, on item: MediaItem, context: ModelContext, now: Date = .now) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return writePhotoMemory(trimmed, on: item, context: context, now: now).recordID
    }

    /// What the AI's result adds once the words are already the photo's
    /// memory: the place fixes, and what was said about the whole day or
    /// trip, put under that day or trip. A memory about this photo would only
    /// repeat the person's words, so it is dropped, as is a day or trip line
    /// for a photo with no date or no trip.
    public static func suggestionsAfterWords(_ suggestions: [NoteSuggestion], item: MediaItem) -> [NoteSuggestion] {
        suggestions.filter { suggestion in
            guard suggestion.kind == .memory else { return true }
            switch suggestion.scope ?? .photo {
            case .photo: return false
            case .day: return PhotoNoteDay.key(for: item) != nil
            case .trip: return item.tripID?.isEmpty == false
            }
        }
    }

    /// Adds to this person's own memory on the photo, or starts one. A
    /// partner's memory is never edited.
    private static func writePhotoMemory(_ text: String, on item: MediaItem, context: ModelContext, now: Date) -> PhotoNoteUndoRecord.TextChange {
        if let mine = item.ownMemory, !mine.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let previous = mine.text
            context.insert(MemoryRevision(
                text: mine.text,
                editedBy: MomentsAccount.localID,
                editedAt: now,
                baseRevision: mine.revision,
                reason: "photo-note",
                memory: mine
            ))
            mine.text = appending(text, to: mine.text)
            mine.updatedAt = .edited(after: mine.updatedAt, now: now)
            mine.updatedBy = MomentsAccount.localID
            mine.revision += 1
            return PhotoNoteUndoRecord.TextChange(recordID: mine.id, previousText: previous, created: false, writtenText: mine.text)
        }
        let memory = Memory(
            text: text,
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: now,
            updatedAt: now,
            updatedBy: MomentsAccount.localID,
            mediaItem: item
        )
        context.insert(memory)
        return PhotoNoteUndoRecord.TextChange(recordID: memory.id, previousText: nil, created: true, writtenText: text)
    }

    private static func appending(_ text: String, to existing: String) -> String {
        let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return text }
        guard !trimmed.contains(text) else { return existing }
        return trimmed + "\n" + text
    }
}
