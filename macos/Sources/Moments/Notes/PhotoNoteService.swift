import Foundation
import MomentsCore
import Network
import Observation
import SwiftData

extension Notification.Name {
    /// Settings › AI found the setup working: a test of the custom model got
    /// an answer, or the on-device model is ready after a change there.
    /// Words kept from failed tries go now.
    static let aiSetupWorks = Notification.Name("moments.ai.setupWorks")
    /// Settings › AI saved a key: whatever shows which model is in use reads
    /// it again.
    static let aiKeySaved = Notification.Name("moments.ai.keySaved")
}

/// The AI pass over a memory. The words a person types under a photo are
/// their memory the moment they type them (`MemoryEditor` saves them);
/// nothing here is needed for that, and the words are never changed. When
/// they finish writing, the newly added words are kept as a `PhotoNote` and
/// a model corrects this photo's place, describes the place, and puts what
/// they said about the whole day or trip under that day or trip. All of it
/// is written at once and marked AI where it shows, with an Undo. With AI
/// turned off nothing happens; with no model set up the note is dropped
/// again and nothing is shown.
///
/// When a model is set up but gives no answer, the note is kept and tried
/// again (12-05 review, item 5; `OrganizeRetry`): by itself while the
/// trouble passes on its own (no network, the service's own trouble), and
/// once the setup works while only the person can put it right (a key, a
/// balance, a model). Each reason is told once, in a line under one memory
/// (`reminders`), and Settings › AI shows when it last happened. Words
/// Apple's on-device model was given are only ever given to it again.
@MainActor
@Observable
final class PhotoNoteService {
    /// Notes a model is reading now, each with its photo.
    private var running: [String: String] = [:]
    var runningNoteIDs: Set<String> { Set(running.keys) }
    /// The place name a note wrote on each photo, so the place line can mark
    /// it AI and undo it while it still shows that name.
    private(set) var placeFixes: [String: PlaceFix] = [:]
    /// Kept notes whose memory says why the AI couldn't organize them, by
    /// note: one for each reason. Other kept notes wait without a word.
    private(set) var reminders: [String: Reminder] = [:]
    /// Completed AI organize passes per photo, driving the fading checkmark
    /// beside the iPhone memory area.
    private(set) var organizedCount: [String: Int] = [:]
    /// Timestamp of the latest completed AI pass per photo so reopening a
    /// photo later does not replay a stale confirmation checkmark.
    private(set) var lastOrganizedAt: [String: Date] = [:]
    /// Most recent organize failure (including offline queued notes) per photo
    /// for the iPhone inline status mark and manual Retry action.
    private(set) var lastFailures: [String: AIFailure] = [:]

    struct Reminder: Equatable {
        var mediaID: String
        var failure: AIFailure
    }

    /// What one try at a note came to.
    enum Outcome: Equatable {
        case organized
        /// No model is set up or can run here: nothing was sent.
        case noModel
        /// Stopped before any model answered.
        case interrupted
        case failed(AIFailure)
        /// The note or its photo was deleted while a model read it: nothing
        /// is written.
        case gone
    }

    /// Whether kept notes may go now.
    enum Gate: Equatable {
        case open
        /// Until the pause ends (`reopensAfter`) or, `forNetwork`, the
        /// network comes back; and whenever the setup works, a new note gets
        /// through or the app starts again.
        case closed(forNetwork: Bool)
    }

    /// The last failure, for Settings › AI (`LastOrganizeFailure`), kept
    /// with the AI settings.
    nonisolated static let lastFailureKey = "moments.ai.lastOrganizeFailure"
    /// Words written longer ago than this are not sent again by themselves.
    nonisolated static let keepsTryingFor: TimeInterval = 30 * 86_400
    /// When this version first started, kept with the AI settings: words
    /// kept from before carry no mark of which model read them
    /// (`PhotoNote.staysOnDevice`).
    nonisolated static let marksSinceKey = "moments.ai.organizerMarksSince"

    /// Where Settings › AI reads the last failure.
    private let defaults: UserDefaults
    private let now: () -> Date
    @ObservationIgnored private var context: ModelContext?
    @ObservationIgnored private(set) var gate: Gate = .open
    /// Seconds until the gate opens by itself, when a pause closed it.
    @ObservationIgnored private(set) var reopensAfter: Double?
    @ObservationIgnored private var reopening: Task<Void, Never>?
    @ObservationIgnored private var round: Task<Void, Never>?
    @ObservationIgnored private var roundAgain = false
    @ObservationIgnored private var roundIncludesDeclined = false
    /// The gate was opened while a round's answer was under way, which may
    /// close it again: the next round opens it (resetting the counts too).
    @ObservationIgnored private var reopenedDuringRound = false
    @ObservationIgnored private var resetDuringRound = false
    /// Kept notes tried again in a row that met trouble that passes by itself.
    @ObservationIgnored private(set) var streak = 0
    /// Kept notes tried again in a row while only the person could put it right.
    @ObservationIgnored private(set) var probes = 0
    @ObservationIgnored private var lastTried: [String: Date] = [:]
    /// Notes the person asked about that were not sent because their photo
    /// is in Recently Deleted: they go once it is put back, also on a
    /// personal plan, where kept notes don't go by themselves.
    @ObservationIgnored private var heldBack: Set<String> = []
    @ObservationIgnored private var isOnline = true
    @ObservationIgnored private var network: NWPathMonitor?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    struct PlaceFix: Equatable {
        var noteID: String
        var writtenName: String

        static func revealKey(noteID: String, mediaID: String) -> String {
            "place.\(noteID).\(mediaID)"
        }
    }

    private let makeOrganizers: () -> [any NoteOrganizing]
    private let requiresManualTrigger: () -> Bool

    init(
        makeOrganizers: @escaping () -> [any NoteOrganizing] = { NoteOrganizerFactory.organizers() },
        defaults: UserDefaults = AISettings.store,
        now: @escaping () -> Date = { Date() },
        requiresManualTrigger: @escaping () -> Bool = { AISettings.load().requiresManualTriggerForAutomaticAI }
    ) {
        self.makeOrganizers = makeOrganizers
        self.defaults = defaults
        self.now = now
        self.requiresManualTrigger = requiresManualTrigger
    }

    /// The part of a memory that is new since editing began: what was added
    /// at the end, or the whole text when it was rewritten.
    static func addedWords(from before: String, to after: String) -> String {
        let after = after.trimmingCharacters(in: .whitespacesAndNewlines)
        let before = before.trimmingCharacters(in: .whitespacesAndNewlines)
        guard after != before else { return "" }
        if !before.isEmpty, after.hasPrefix(before) {
            return String(after.dropFirst(before.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return after
    }

    /// Hands words just written into a memory to the model, when AI is on.
    /// Returns the note it keeps for them, or nil when there was nothing to do.
    @discardableResult
    func organize(_ words: String, for item: MediaItem, context: ModelContext) -> PhotoNote? {
        forgetRewrittenWords(on: item, context: context)
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let organizers = makeOrganizers()
        guard !organizers.isEmpty else { return nil }
        let note = PhotoNote(mediaID: item.id, text: trimmed)
        context.insert(note)
        guard context.saveOrReport() else {
            context.delete(note)
            return nil
        }
        let noteID = note.id
        let mediaID = item.id
        lastFailures[mediaID] = nil
        running[noteID] = mediaID
        Task {
            let outcome = await run(note, item: item, context: context, organizers: organizers, for: .person)
            if outcome == .gone {
                forget(noteID)
                lastFailures[mediaID] = nil
            } else {
                settle(note, outcome, isRetry: false, context: context)
            }
            running[noteID] = nil
        }
        return note
    }

    /// Why the AI couldn't organize words written under this photo, when
    /// its memory is the one that says so.
    func reminder(for item: MediaItem) -> AIFailure? {
        reminders.values.first { $0.mediaID == item.id }?.failure
    }

    /// Most recent organize failure on `item` (including offline queued notes).
    /// Cleared immediately when a newer organize pass starts or succeeds on
    /// `item` so superseded note reminders never mask a fresh success.
    func lastFailure(for item: MediaItem) -> AIFailure? {
        lastFailures[item.id]
    }

    /// Number of completed AI organize passes on `item` during this session.
    func organizedCount(for item: MediaItem) -> Int {
        organizedCount[item.id] ?? 0
    }

    /// When the most recent AI organize pass completed on `item`, if any.
    func lastOrganizedAt(for item: MediaItem) -> Date? {
        lastOrganizedAt[item.id]
    }

    /// Immediately retries the kept waiting/failed note on `item` at
    /// user-initiated priority without blocking the caller. Falls back to
    /// organizing `item.ownMemory` when no kept note remains.
    @discardableResult
    func retry(for item: MediaItem, context: ModelContext) -> Bool {
        guard !isOrganizing(item), Self.isShown(item.id, context: context) else { return false }
        let mediaID = item.id
        let waiting = PhotoNoteStatus.waiting.rawValue
        let failed = PhotoNoteStatus.failed.rawValue
        let descriptor = FetchDescriptor<PhotoNote>(
            predicate: #Predicate { $0.mediaID == mediaID && ($0.statusRaw == waiting || $0.statusRaw == failed) },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        let candidates = ((try? context.fetch(descriptor)) ?? []).filter {
            AuthorNames.isLocal($0.authorAccountID) && running[$0.id] == nil
        }
        var target: PhotoNote?
        for note in candidates {
            if !Self.isStillWritten(note.text, on: item) {
                drop(note, context: context)
            } else if target == nil {
                target = note
            }
        }
        guard let note = target else {
            guard let fallbackText = item.ownMemory?.text.trimmingCharacters(in: .whitespacesAndNewlines),
                  !fallbackText.isEmpty else {
                lastFailures[mediaID] = nil
                return false
            }
            return organize(fallbackText, for: item, context: context) != nil
        }
        let organizers = makeOrganizers()
        guard !organizers.isEmpty else {
            lastFailures[mediaID] = nil
            return false
        }
        let asked = note.staysOnDevice ? organizers.filter { $0.staysOnDevice } : organizers
        guard !asked.isEmpty else { return false }
        let noteID = note.id
        let previousFailure = lastFailures[mediaID] ?? note.failure
        let previousReminder = reminders[noteID]
        reminders[noteID] = nil
        lastFailures[mediaID] = nil
        running[noteID] = mediaID
        Task {
            let outcome = await run(note, item: item, context: context, organizers: asked, for: .person)
            switch outcome {
            case .gone:
                forget(noteID)
                lastFailures[mediaID] = nil
            case .noModel:
                // Keep the queued note intact (matching `catchUp`) so tapping
                // Retry while Settings is half-edited never drops pending words.
                note.status = reminders[noteID] == nil ? .waiting : .failed
                lastFailures[mediaID] = note.failure ?? previousFailure
                context.saveOrReport()
            case .interrupted:
                // Nothing came of it: the line with Retry stays.
                reminders[noteID] = previousReminder
                lastFailures[mediaID] = previousFailure
                settle(note, outcome, isRetry: false, context: context)
            default:
                settle(note, outcome, isRetry: false, context: context)
            }
            running[noteID] = nil
        }
        return true
    }

    func isRunning(_ note: PhotoNote) -> Bool {
        running[note.id] != nil
    }

    /// A model is reading words written under this photo, for the
    /// "organizing" line under its memory.
    func isOrganizing(_ item: MediaItem) -> Bool {
        running.values.contains(item.id)
    }

    /// The AI place fix still showing on a photo, if any.
    func placeFix(for item: MediaItem) -> PlaceFix? {
        guard let fix = placeFixes[item.id],
              item.placeOverrideName?.trimmingCharacters(in: .whitespacesAndNewlines) == fix.writtenName else { return nil }
        return fix
    }

    /// Reads which places notes fixed, once the store is open, and names the
    /// sources that texts of earlier versions lost, before anything is sent.
    func loadPlaceFixes(context: ModelContext) {
        try? NoteApplier.relinkSources(context: context)
        if context.hasChanges { context.saveOrReport() }
        let descriptor = FetchDescriptor<PhotoNote>(predicate: #Predicate { $0.undoData != nil }, sortBy: [SortDescriptor(\.createdAt)])
        guard let notes = try? context.fetch(descriptor) else { return }
        var fixes: [String: PlaceFix] = [:]
        for note in notes where AuthorNames.isLocal(note.authorAccountID) {
            for change in note.undoRecord.overrides {
                guard let name = change.writtenName else { continue }
                fixes[change.mediaID] = PlaceFix(noteID: note.id, writtenName: name)
            }
        }
        placeFixes = fixes
    }

    /// Takes back everything one note's AI pass wrote: the place, the
    /// place's description and the day or trip lines. The person's own words
    /// are untouched, including a photo memory an older note wrote (the only
    /// copy of words from before they were saved as typed); nothing is
    /// offered again. Only this Mac's person's notes are undone here.
    func undo(noteID: String, context: ModelContext) {
        let id = noteID
        guard let note = try? context.fetch(FetchDescriptor<PhotoNote>(predicate: #Predicate { $0.id == id })).first,
              AuthorNames.isLocal(note.authorAccountID) else { return }
        var record = note.undoRecord
        record.memories = []
        note.undoRecord = record
        do {
            try NoteApplier.undo(note, context: context)
        } catch {
            return
        }
        // Whatever it could not take back (written on another device) keeps
        // no AI mark, but its source: that says who may read it.
        if let placeNotes = try? context.fetch(FetchDescriptor<PlaceNote>(predicate: #Predicate { $0.sourceNoteID == id })) {
            for placeNote in placeNotes { placeNote.sourceNoteID = SourceNotes.kept([id]) }
        }
        if let lines = try? context.fetch(FetchDescriptor<CollectionMemory>(predicate: #Predicate { $0.sourceNoteID == id })) {
            for line in lines { line.sourceNoteID = SourceNotes.kept([id]) }
        }
        var suggestions = note.suggestions
        for index in suggestions.indices where suggestions[index].decision == .pending {
            suggestions[index].decision = .rejected
        }
        note.suggestions = suggestions
        note.status = .done
        note.updatedAt = .now
        context.saveOrReport()
        // An older note's fix may show again now.
        loadPlaceFixes(context: context)
    }

    static let earlierWordsWrittenKey = "moments.notes.earlierWordsWritten"

    /// Before words became memories at once, a note became a memory only if
    /// the model wrote one from it; otherwise (no key, offline, failed,
    /// nothing found, or only a place fix) the words lived only in the note,
    /// whose popover is gone. Writes those words once into the author's
    /// memory; a note that wrote a photo, day or trip memory is left alone.
    @discardableResult
    static func writeEarlierWords(context: ModelContext, defaults: UserDefaults = .standard, now: Date = .now) -> Int {
        guard !defaults.bool(forKey: earlierWordsWrittenKey) else { return 0 }
        guard let notes = try? context.fetch(FetchDescriptor<PhotoNote>(sortBy: [SortDescriptor(\.createdAt)])) else { return 0 }
        let pending = notes.filter { note in
            let record = note.undoRecord
            return AuthorNames.isLocal(note.authorAccountID) && record.memories.isEmpty && record.collectionMemoryIDs.isEmpty
        }
        var written = 0
        if !pending.isEmpty {
            let ids = Array(Set(pending.map(\.mediaID)))
            let items = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { ids.contains($0.id) }))) ?? []
            let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for note in pending {
                guard let item = byID[note.mediaID] else { continue }
                if NoteApplier.writeOwnWords(note.text, on: item, context: context, now: now) != nil { written += 1 }
            }
            guard context.saveOrReport() else {
                // Try again next launch rather than mark it done.
                return 0
            }
        }
        defaults.set(true, forKey: earlierWordsWrittenKey)
        return written
    }

    /// A model that isn't set up (no key, no address), can't run on this
    /// Mac, or can't be reached is no model for this note: the next one is
    /// tried. Any error of the system's network counts as not reached, as
    /// before; the service's own answers are failures to keep. Cancelling is
    /// treated the same way.
    static func triesTheNextModel(after failure: AIFailure) -> Bool {
        if failure.networkCode != nil { return true }
        switch failure.kind {
        case .notSetUp, .unavailable, .offline, .cannotConnect, .timedOut, .insecureAddress:
            return true
        case .badKey, .noBalance, .quotaUsedUp, .periodQuotaExhausted, .regionNotServed, .forbidden, .modelNotFound, .addressNotFound,
             .badRequest, .badAnswer, .refused, .rateLimited, .serverError, .overloaded, .other:
            return false
        }
    }

    /// Asks each model in turn, the next when one isn't set up or can't be
    /// reached, and never another once the on-device model was given the
    /// words. Expects the note to be marked running already. Words just
    /// written go `for` the person; kept words go as background work, in
    /// line behind nobody's waiting (`AIThrottle`).
    private func run(
        _ note: PhotoNote,
        item: MediaItem,
        context: ModelContext,
        organizers: [any NoteOrganizing],
        for priority: AIPriority
    ) async -> Outcome {
        // Read once: the note and its photo may be deleted later.
        let noteID = note.id
        let mediaID = item.id
        guard Self.isAlive(note, noteID, item, mediaID, context: context) else { return .gone }
        // Nothing of a photo in Recently Deleted goes to a model: its words
        // wait and go when it is put back, as `nextKept` has it.
        guard Self.isShown(mediaID, context: context) else {
            heldBack.insert(noteID)
            return .interrupted
        }
        heldBack.remove(noteID)
        note.status = .organizing
        context.saveOrReport()

        let request = NoteApplier.context(for: note, item: item)
        // A model that was set up but gave no answer: the words wait for it.
        var unanswered: AIFailure?
        var interrupted = false
        for organizer in organizers {
            // Deleted while the model before this one read.
            guard Self.isShown(mediaID, context: context) else {
                heldBack.insert(noteID)
                return .interrupted
            }
            // Written while the on-device model could run, when Settings › AI
            // says the words never leave this Mac: no other model gets them.
            if note.staysOnDevice, !organizer.staysOnDevice { continue }
            // Marked before it reads, so the mark outlasts a quit half way.
            let marks = organizer.staysOnDevice && !note.staysOnDevice
            if marks {
                note.staysOnDevice = true
                // Not kept: not read now, by this Mac's model or any other.
                guard context.saveOrReport() else {
                    note.staysOnDevice = false
                    return .interrupted
                }
            }
            do {
                // A cloud model asks again just before each send: the words may
                // have waited in line while the photo was deleted.
                let leave: AILeave.Check = { Self.isShown(mediaID, context: context) }
                let result = try await AILeave.$current.withValue(leave) {
                    try await organizer.organize(request, for: priority)
                }
                // Emptied from Recently Deleted, or removed by a sync, while
                // the model read it: nothing to write to.
                guard Self.isAlive(note, noteID, item, mediaID, context: context) else { return .gone }
                // Only this photo's place: with nothing to confirm and no
                // undo on screen, a wrong guess must not rename its neighbours.
                let built = NoteSuggestionBuilder.suggestions(from: result, currentPlaceName: item.namedPlace, nearbyMediaIDs: [])
                let suggestions = NoteApplier.suggestionsAfterWords(built, item: item)
                note.suggestions = suggestions
                note.organizerLabel = organizer.label
                note.status = suggestions.isEmpty ? .nothingFound : .ready
                note.failure = nil
                note.updatedAt = .now
                // Written at once, nothing to confirm: the place line shows
                // what it was corrected from, and stays editable by hand.
                if !suggestions.isEmpty {
                    try? NoteApplier.accept(Set(suggestions.map(\.id)), of: note, item: item, context: context)
                    for change in note.undoRecord.overrides {
                        guard let name = change.writtenName else { continue }
                        placeFixes[change.mediaID] = PlaceFix(noteID: noteID, writtenName: name)
                        // The corrected place comes in like ink, once.
                        InkReveal.arm(PlaceFix.revealKey(noteID: noteID, mediaID: change.mediaID))
                    }
                }
                context.saveOrReport()
                return .organized
            } catch {
                guard Self.isAlive(note, noteID, item, mediaID, context: context) else { return .gone }
                guard let failure = try? AIFailure.reading(error) else {
                    interrupted = true
                    continue
                }
                // It couldn't run here: it never read them.
                if marks, failure.kind == .unavailable || failure.kind == .notSetUp {
                    note.staysOnDevice = false
                }
                guard Self.triesTheNextModel(after: failure) else { return .failed(failure) }
                if unanswered == nil, failure.kind != .notSetUp, failure.kind != .unavailable {
                    unanswered = failure
                }
            }
        }
        if let unanswered { return .failed(unanswered) }
        if interrupted, !Self.isShown(mediaID, context: context) { heldBack.insert(noteID) }
        return interrupted ? .interrupted : .noModel
    }

    /// Neither the note nor its photo was deleted meanwhile, here or (by a
    /// sync) in another context.
    private static func isAlive(_ note: PhotoNote, _ noteID: String, _ item: MediaItem, _ mediaID: String, context: ModelContext) -> Bool {
        guard !note.isDeleted, note.modelContext != nil, !item.isDeleted, item.modelContext != nil else { return false }
        let notes = FetchDescriptor<PhotoNote>(predicate: #Predicate { $0.id == noteID })
        let items = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == mediaID })
        return ((try? context.fetchCount(notes)) ?? 0) > 0 && ((try? context.fetchCount(items)) ?? 0) > 0
    }

    /// A photo still in the library, where its memory can say why. An id may
    /// have two rows: one in the library is enough.
    private static func isShown(_ mediaID: String, context: ModelContext) -> Bool {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == mediaID && $0.deletedAt == nil })
        return ((try? context.fetchCount(descriptor)) ?? 0) > 0
    }

    /// What a try leaves behind: the note organized, dropped, waiting
    /// without a word, or saying why under its memory; and when kept notes
    /// may go next. `isRetry` for a kept note tried again.
    private func settle(_ note: PhotoNote, _ outcome: Outcome, isRetry: Bool, context: ModelContext) {
        switch outcome {
        case .organized:
            forget(note.id)
            lastFailures[note.mediaID] = nil
            organizedCount[note.mediaID, default: 0] += 1
            lastOrganizedAt[note.mediaID] = now()
            streak = 0
            probes = 0
            defaults.removeObject(forKey: Self.lastFailureKey)
            // A new note got through: the words kept from before go too.
            if !isRetry { reopen(resetting: true) }
            return
        case .noModel:
            // Nothing to wait for, and the words are the memory already:
            // no dead copy is kept.
            lastFailures[note.mediaID] = nil
            drop(note, context: context)
            return
        case .gone:
            // Its callers forget it: the note can't be read now.
            return
        case .interrupted:
            note.status = reminders[note.id] == nil ? .waiting : .failed
        case .failed(let failure):
            MomentsLog.error(.ai, "organize-failed", error: failure)
            lastFailures[note.mediaID] = failure
            defaults.set(LastOrganizeFailure(failure, at: now()).stored, forKey: Self.lastFailureKey)
            lastTried[note.id] = now()
            // Personal coding plans do not schedule unattended background retries;
            // show the failure immediately so the person can retry by clicking.
            if !note.staysOnDevice && requiresManualTrigger() {
                tell(note, failure, deduplicate: false, context: context)
            } else {
                switch OrganizeRetry.plan(for: failure) {
                case .later:
                    if isRetry { streak += 1 }
                    if streak >= OrganizeRetry.triesBeforeTelling {
                        tell(note, failure, context: context)
                        close(forNetwork: failure.kind == .offline, after: nil)
                    } else {
                        keep(note, failure)
                        // Offline as far as this Mac knows: the network coming
                        // back says when. Otherwise a pause that grows.
                        let waits = failure.kind != .offline || isOnline
                        close(forNetwork: failure.kind == .offline, after: waits ? OrganizeRetry.pause(after: failure, tries: streak + 1) : nil)
                    }
                case .hold:
                    if isRetry { probes += 1 }
                    tell(note, failure, context: context)
                    // No service at the address can be the network's doing too.
                    close(forNetwork: failure.kind == .cannotConnect, after: OrganizeRetry.probeDelay(after: probes))
                case .declined:
                    tell(note, failure, context: context)
                }
            }
        }
        context.saveOrReport()
    }

    /// Waits without a word. A note that already says why keeps saying it.
    private func keep(_ note: PhotoNote, _ failure: AIFailure) {
        if reminders[note.id] == nil {
            note.status = .waiting
            note.failure = failure
        } else {
            note.status = .failed
        }
    }

    /// Says why under this note's memory, unless a memory still in the
    /// library says the same (when `deduplicate` is true): then it waits
    /// without a word.
    private func tell(_ note: PhotoNote, _ failure: AIFailure, deduplicate: Bool = true, context: ModelContext) {
        note.failure = failure
        var toldElsewhere = false
        if deduplicate {
            for (id, reminder) in reminders where id != note.id && reminder.failure.kind == failure.kind {
                if Self.isShown(reminder.mediaID, context: context) {
                    toldElsewhere = true
                } else {
                    // Its photo went to Recently Deleted or is gone: no one sees
                    // it there, so this memory says it instead.
                    reminders[id] = nil
                    let otherID = id
                    let other = try? context.fetch(FetchDescriptor<PhotoNote>(predicate: #Predicate { $0.id == otherID })).first
                    other?.status = .waiting
                }
            }
        }
        if toldElsewhere {
            note.status = .waiting
            reminders[note.id] = nil
        } else {
            note.status = .failed
            reminders[note.id] = Reminder(mediaID: note.mediaID, failure: failure)
        }
    }

    private func drop(_ note: PhotoNote, context: ModelContext) {
        forget(note.id)
        context.delete(note)
        context.saveOrReport()
    }

    private func forget(_ noteID: String) {
        reminders[noteID] = nil
        lastTried[noteID] = nil
        heldBack.remove(noteID)
    }

    /// The words of a kept note that are no longer in the memory under its
    /// photo (rewritten or deleted since) are no longer for the AI.
    private func forgetRewrittenWords(on item: MediaItem, context: ModelContext) {
        let mediaID = item.id
        let waiting = PhotoNoteStatus.waiting.rawValue
        let failed = PhotoNoteStatus.failed.rawValue
        let descriptor = FetchDescriptor<PhotoNote>(predicate: #Predicate { $0.mediaID == mediaID && ($0.statusRaw == waiting || $0.statusRaw == failed) })
        guard let notes = try? context.fetch(descriptor) else { return }
        var keptRemaining = false
        for note in notes where AuthorNames.isLocal(note.authorAccountID) && running[note.id] == nil {
            if !Self.isStillWritten(note.text, on: item) {
                drop(note, context: context)
            } else {
                keptRemaining = true
            }
        }
        if !keptRemaining {
            lastFailures[mediaID] = nil
        }
    }

    static func isStillWritten(_ words: String, on item: MediaItem) -> Bool {
        guard let memory = item.ownMemory?.text else { return false }
        return memory.contains(words)
    }

    // MARK: Trying again

    /// Picks up where the last launch left off, once the store is open:
    /// words a model was reading when the app quit wait again, each reason
    /// is told once, and kept words are tried `firstRoundAfter` seconds
    /// later. Then tries them again when the network comes back and when
    /// Settings finds the setup working.
    func start(context: ModelContext, watchingNetwork: Bool = true, firstRoundAfter seconds: Double? = 5) {
        guard self.context == nil else { return }
        self.context = context
        let organizing = PhotoNoteStatus.organizing.rawValue
        let waiting = PhotoNoteStatus.waiting.rawValue
        let failed = PhotoNoteStatus.failed.rawValue
        let descriptor = FetchDescriptor<PhotoNote>(
            predicate: #Predicate { $0.statusRaw == organizing || $0.statusRaw == waiting || $0.statusRaw == failed },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        let kept = ((try? context.fetch(descriptor)) ?? []).filter { AuthorNames.isLocal($0.authorAccountID) }
        let since = now().addingTimeInterval(-Self.keepsTryingFor)
        let marksSince = marksStarted()
        let manualCloudOnly = requiresManualTrigger()
        var changed = false
        var told: Set<AIFailure.Kind> = []
        for note in kept {
            // Kept before marks were made: words the on-device model may
            // have read stay on this Mac too.
            if note.createdAt < marksSince, !note.staysOnDevice, Self.mayHaveBeenReadOnDevice(note) {
                note.staysOnDevice = true
                changed = true
            }
            if since < note.createdAt, !note.staysOnDevice, let storedFailure = note.failure,
               Self.isShown(note.mediaID, context: context), lastFailures[note.mediaID] == nil {
                lastFailures[note.mediaID] = storedFailure
            }
            // Nothing says why it waits, and its photo is in Recently Deleted.
            if note.status != .failed, note.failure == nil, !note.staysOnDevice,
               !Self.isShown(note.mediaID, context: context) {
                heldBack.insert(note.id)
            }
            guard note.status != .waiting else { continue }
            let failure = note.failure ?? AIFailure(.other)
            // The newest note still in the library says why, once for each
            // reason. Words too old to be sent again by themselves say
            // nothing. Words waiting for the on-device model say why again
            // once it is asked again: nothing in Settings could put it
            // right, and which model is chosen isn't read here (with the
            // models comes the key).
            if note.status == .failed, since < note.createdAt, !note.staysOnDevice,
               Self.isShown(note.mediaID, context: context),
               manualCloudOnly || told.insert(failure.kind).inserted {
                reminders[note.id] = Reminder(mediaID: note.mediaID, failure: failure)
            } else {
                note.status = .waiting
                changed = true
            }
        }
        if changed { context.saveOrReport() }
        observers.append(NotificationCenter.default.addObserver(forName: .aiSetupWorks, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.setupWorks() }
        })
        // By hand, by Photos, by an import: every way back is a save.
        // A save in the background never waits for the main thread here.
        let photo = String(describing: MediaItem.self)
        observers.append(SyncSaveFilter.observeSaves { [weak self] (changes: SyncLocalChanges, _: ObjectIdentifier?) in
            guard !changes.isKnown || changes.saved.contains(where: { $0.entityName == photo }) else { return }
            self?.sendWordsPutBack()
        })
        if watchingNetwork { watchNetwork() }
        if let seconds {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                self?.tryKeptNotes()
            }
        }
    }

    /// When marks began: the first start of this version.
    private func marksStarted() -> Date {
        if let date = defaults.object(forKey: Self.marksSinceKey) as? Date { return date }
        let date = now()
        defaults.set(date, forKey: Self.marksSinceKey)
        return date
    }

    /// Kept before marks were made, and maybe read by the on-device model:
    /// a model was reading it when the app quit, nothing says why it waits,
    /// or the failure isn't a service's (no HTTP status, no network code),
    /// as the on-device model's own errors are.
    private static func mayHaveBeenReadOnDevice(_ note: PhotoNote) -> Bool {
        guard note.status != .organizing, let failure = note.failure else { return true }
        return failure.kind == .other && failure.status == nil && failure.networkCode == nil
    }

    /// Settings found the setup working: every kept note goes now, also
    /// those the model declined.
    func setupWorks() {
        defaults.removeObject(forKey: Self.lastFailureKey)
        reopen(resetting: true, includingDeclined: true)
    }

    /// Once a photo whose words were held back is in the library again, they
    /// go now, or when the gate opens.
    private func sendWordsPutBack() {
        guard !heldBack.isEmpty, gate == .open, let context else { return }
        let ids: [String] = Array(heldBack)
        let notes = (try? context.fetch(FetchDescriptor<PhotoNote>(predicate: #Predicate { ids.contains($0.id) }))) ?? []
        heldBack.formIntersection(notes.map(\.id))
        guard notes.contains(where: { running[$0.id] == nil && Self.isShown($0.mediaID, context: context) }) else { return }
        tryKeptNotes()
    }

    /// The network came back: words kept for it go now.
    func networkChanged(online: Bool) {
        let cameBack = online && !isOnline
        isOnline = online
        guard cameBack, gate == .closed(forNetwork: true) else { return }
        reopen(resetting: true)
    }

    /// The pause is over: kept notes go, the first one to see whether the
    /// trouble has passed.
    func pauseEnded() {
        reopen(resetting: false)
    }

    /// Lets a test wait for the round of kept notes now under way.
    func roundFinished() async {
        while let round { await round.value }
    }

    private func watchNetwork() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in self?.networkChanged(online: online) }
        }
        monitor.start(queue: DispatchQueue(label: "com.momentsphotomemory.Moments.notes-network"))
        network = monitor
    }

    private func close(forNetwork: Bool, after seconds: Double?) {
        gate = .closed(forNetwork: forNetwork)
        reopening?.cancel()
        reopening = nil
        reopensAfter = seconds
        guard let seconds else { return }
        reopening = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.pauseEnded()
        }
    }

    private func reopen(resetting: Bool, includingDeclined: Bool = false) {
        openGate(resetting: resetting)
        if round != nil {
            reopenedDuringRound = true
            resetDuringRound = resetDuringRound || resetting
        }
        tryKeptNotes(includingDeclined: includingDeclined)
    }

    private func openGate(resetting: Bool) {
        reopening?.cancel()
        reopening = nil
        reopensAfter = nil
        gate = .open
        if resetting {
            streak = 0
            probes = 0
        }
    }

    /// Tries the kept notes now, one round at a time; asked for again
    /// during one, it runs once more.
    func tryKeptNotes(includingDeclined: Bool = false) {
        if includingDeclined { roundIncludesDeclined = true }
        guard let context else { return }
        guard round == nil else {
            roundAgain = true
            return
        }
        round = Task { [weak self] in
            await self?.runRounds(context: context)
        }
    }

    private func runRounds(context: ModelContext) async {
        repeat {
            roundAgain = false
            // The setup found working (say) while an answer from before was
            // under way, which closed the gate again: open it.
            if reopenedDuringRound {
                reopenedDuringRound = false
                openGate(resetting: resetDuringRound)
                resetDuringRound = false
            }
            let includingDeclined = roundIncludesDeclined
            roundIncludesDeclined = false
            await catchUp(context: context, includingDeclined: includingDeclined)
        } while roundAgain
        round = nil
    }

    /// Tries kept notes one at a time, the least recently tried first, each
    /// once, until one fails (which closes the gate) or none is left. When
    /// no model could run, they are looked at again now and then.
    private func catchUp(context: ModelContext, includingDeclined: Bool) async {
        var tried: Set<String> = []
        var noModel = false
        // Personal coding plans skip unattended background retries for cloud notes
        // while still letting on-device notes (`staysOnDevice`) catch up normally.
        let onDeviceOnlyQueue = requiresManualTrigger()
        while gate == .open {
            guard let (note, item) = nextKept(
                context: context,
                skipping: tried,
                includingDeclined: includingDeclined,
                onDeviceOnly: onDeviceOnlyQueue
            ) else { break }
            // Only now, with words to send: it reads the key.
            let organizers = makeOrganizers()
            // AI is off: the words wait until it is on again.
            guard !organizers.isEmpty else { return }
            let noteID = note.id
            tried.insert(noteID)
            // Words the on-device model was given wait for it alone, and
            // without a word while another model is chosen: nothing in
            // Settings could put it right for them.
            let onDeviceOnly = note.staysOnDevice
            let asked = onDeviceOnly ? organizers.filter { $0.staysOnDevice } : organizers
            guard !asked.isEmpty else {
                quiet(note, context: context)
                continue
            }
            // Sent on the gate as it is now: a reopen during an earlier
            // answer is honoured, and this answer's pause stands.
            reopenedDuringRound = false
            resetDuringRound = false
            let mediaID = item.id
            lastFailures[mediaID] = nil
            running[noteID] = mediaID
            let outcome = await run(note, item: item, context: context, organizers: asked, for: .background)
            switch outcome {
            case .gone:
                forget(noteID)
                lastFailures[mediaID] = nil
            case .noModel:
                // The setup changed while the words waited (a field half
                // typed, a model gone, the on-device model not ready): they
                // go on waiting as they were.
                note.status = reminders[noteID] == nil ? .waiting : .failed
                context.saveOrReport()
                noModel = true
            default:
                settle(note, outcome, isRetry: true, context: context)
            }
            running[noteID] = nil
            // With no model at all, the rest wait too; words only the
            // on-device model may read say nothing about the others.
            if outcome == .noModel, !onDeviceOnly { break }
        }
        // A model still downloading, say: nothing tells when it is ready.
        if noModel, gate == .open {
            close(forNetwork: false, after: OrganizeRetry.probeDelay(after: probes))
            probes += 1
        }
    }

    /// Words waiting for a model not chosen now: no line under their memory.
    private func quiet(_ note: PhotoNote, context: ModelContext) {
        guard note.status == .failed || reminders[note.id] != nil else { return }
        reminders[note.id] = nil
        note.status = .waiting
        context.saveOrReport()
    }

    /// The next kept note to try and its photo. Notes whose photo is gone,
    /// or whose words are no longer in its memory, are dropped on the way;
    /// a photo in Recently Deleted keeps its note but is not sent.
    private func nextKept(
        context: ModelContext,
        skipping tried: Set<String>,
        includingDeclined: Bool,
        onDeviceOnly: Bool = false
    ) -> (PhotoNote, MediaItem)? {
        let waiting = PhotoNoteStatus.waiting.rawValue
        let failed = PhotoNoteStatus.failed.rawValue
        let descriptor = FetchDescriptor<PhotoNote>(predicate: #Predicate { $0.statusRaw == waiting || $0.statusRaw == failed })
        guard let notes = try? context.fetch(descriptor) else { return nil }
        let since = now().addingTimeInterval(-Self.keepsTryingFor)
        let candidates = notes
            .filter { (note: PhotoNote) -> Bool in
                guard AuthorNames.isLocal(note.authorAccountID), running[note.id] == nil, !tried.contains(note.id),
                      since < note.createdAt else { return false }
                if onDeviceOnly && !note.staysOnDevice && !heldBack.contains(note.id) { return false }
                return includingDeclined || note.failure?.kind != .refused
            }
            .sorted { (a: PhotoNote, b: PhotoNote) -> Bool in
                let triedA = lastTried[a.id] ?? .distantPast
                let triedB = lastTried[b.id] ?? .distantPast
                if triedA != triedB { return triedA < triedB }
                return a.createdAt < b.createdAt
            }
        for note in candidates {
            let mediaID = note.mediaID
            // An id may have two rows: the one in the library counts.
            let rows = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == mediaID }))) ?? []
            guard let item = rows.first(where: { $0.deletedAt == nil }) ?? rows.first else {
                // The other person's photo that left the share: the memory is
                // still here, and the note waits with it. Dropped, it would
                // go from the zone and every other device as if by hand.
                let memories = FetchDescriptor<Memory>(predicate: #Predicate { $0.mediaID == mediaID })
                if (try? context.fetchCount(memories)) == 0 { drop(note, context: context) }
                continue
            }
            guard item.deletedAt == nil else { continue }
            guard Self.isStillWritten(note.text, on: item) else {
                drop(note, context: context)
                continue
            }
            return (note, item)
        }
        return nil
    }
}

extension PhotoNote {
    /// What `organizerLabel` holds once the on-device model has the words.
    static let onDeviceMark = "moments.on-device"

    /// Apple's on-device model was given these words. They were written
    /// while it could run, when Settings › AI promises they never leave this
    /// Mac: no other model is ever given them, now or when tried again.
    var staysOnDevice: Bool {
        get { organizerLabel == Self.onDeviceMark }
        set { organizerLabel = newValue ? Self.onDeviceMark : nil }
    }

    /// Why organizing failed, kept as JSON in `failureReason`. A note that
    /// failed before kept words there instead; they come back as `.other`.
    var failure: AIFailure? {
        get {
            guard let reason = failureReason, !reason.isEmpty else { return nil }
            if let failure = try? JSONDecoder().decode(AIFailure.self, from: Data(reason.utf8)) { return failure }
            return AIFailure(.other, detail: reason)
        }
        set {
            failureReason = newValue
                .flatMap { try? JSONEncoder().encode($0) }
                .flatMap { String(data: $0, encoding: .utf8) }
        }
    }
}
