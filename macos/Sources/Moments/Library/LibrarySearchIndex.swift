import Foundation
import MomentsCore
import QuartzCore
import SwiftData

/// The search behind the Library's search field and every page's shared
/// search: one index of every word written in the app, by photo id, kept up
/// to date a few photos at a time.
///
/// Each photo's entry holds its place names and the year and month it was
/// taken, its tags, the names of the people in it, and everything written
/// about it anywhere: its memories (both people's) and their comments, the
/// original words of its notes, its day's memories, its trip's or chapter's
/// name and memories, and its place's notes. Typing reads this index only.
///
/// Nothing is built again in full on the main thread while someone types:
/// - A save of something written reads again only the rows it saved and
///   updates only the photos whose texts changed (a comment: one photo; a
///   day's memory: that day's photos). Every row of a kind is read again
///   only when the store cannot say which rows a save touched.
/// - Reading every photo (the first time, or after places were renamed)
///   happens in slices between other main-thread work, while the index from
///   before keeps answering. A photo not read yet is matched the old way.
@MainActor
enum LibrarySearchIndex {
    // MARK: What a search asks

    /// Matching photo IDs together with multi-signal relevance scores.
    struct SearchMatchResult: Equatable, Sendable {
        let ids: Set<String>
        let scores: [String: Int]
    }

    /// The photos that match `query`, or nil when it has no words (then the
    /// search narrows nothing).
    static func matchingIDs(
        query: String,
        store: LibraryStore,
        people: [Person],
        personIndex: [String: Set<String>],
        context: ModelContext,
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> Set<String>? {
        matchingResult(
            query: query,
            store: store,
            people: people,
            personIndex: personIndex,
            context: context,
            calendar: calendar,
            now: now
        )?.ids
    }

    /// The photos that match `query` along with multi-signal relevance scores
    /// for `Relevance | Time` sorting; nil when the query has no substantive words.
    static func matchingResult(
        query: String,
        store: LibraryStore,
        people: [Person],
        personIndex: [String: Set<String>],
        context: ModelContext,
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> SearchMatchResult? {
        let referenceDay = NaturalSearchQueryParser.CalendarDay.today(calendar: calendar, now: now)
        let parsed = NaturalSearchQueryParser.parse(query, referenceDay: referenceDay)
        guard !parsed.isEmpty else { return nil }
        warmUpTask?.cancel()
        warmUpTask = nil
        // Exact: the Library keeps what a regroup found under keys a later
        // slice does not move, so nothing it can answer now is left for one.
        let state: State = prepare(store: store, people: people, personIndex: personIndex, context: context, calendar: calendar, exact: true)
        // A few photos changed by the last save are read now; a whole
        // library waits for the slices.
        state.readPending(budget: Self.keystrokeBudget)
        scheduleSlices(state)
        guard var scores: [String: Int] = state.index.scoredIDs(matching: query, referenceDay: referenceDay) else { return nil }
        var found = Set(scores.keys)
        // Photos not read yet: the old search, so none is missing meanwhile.
        let unread: [String] = state.pending.filter { !state.index.contains($0) }
        if !unread.isEmpty {
            let wordsByPerson: [String: [String]] = PeopleRelationStore.searchWords(people: people, relations: PeopleRelationStore.relations())
            for id in unread {
                guard let item = store.liveItem(id: id) else { continue }
                var extras: [String] = LibraryFilterEngine.dateWords(of: item, calendar: calendar)
                extras += (personIndex[id] ?? []).flatMap { (personID: String) -> [String] in wordsByPerson[personID] ?? [] }
                if let placeID = item.place?.id, let ancestors = state.placeAncestorsByID[placeID] {
                    extras += ancestors
                }
                if let sceneWords = state.sceneTerms[id] {
                    extras += sceneWords
                }
                if let tripID = item.tripID, let privateAlias = state.privateChapterAliases[tripID] {
                    extras.append(privateAlias)
                }
                let voiceTexts = state.voiceMemoriesEnabled
                    ? state.memoryTracker.unmaskedVoiceTranscripts(for: id, voiceMemoriesEnabled: true)
                    : []
                if !voiceTexts.isEmpty { extras += voiceTexts }
                if !state.translatedTermsBySourceHash.isEmpty {
                    var unreadTexts = item.searchableMemories.map(\.text) + voiceTexts
                    if let tripName = item.trip?.effectiveName, !tripName.isEmpty {
                        unreadTexts.append(tripName)
                    }
                    for text in unreadTexts {
                        if let translated = state.translatedTermsBySourceHash[TranslationCacheKey.hashText(text)] {
                            extras += translated
                        }
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty, trimmed != text,
                           let translated = state.translatedTermsBySourceHash[TranslationCacheKey.hashText(trimmed)] {
                            extras += translated
                        }
                    }
                }
                if LibraryFilterEngine.matchesSearch(item, query, extras: extras) {
                    found.insert(id)
                    let boost = (item.isFavorite ? 15 : 0) + (item.hasWrittenMemory ? 10 : 0)
                    scores[id] = max(scores[id] ?? 0, 50 + boost)
                }
            }
            #if DEBUG
            PageProbe.tally("search matched photos not indexed yet")
            #endif
        }
        return SearchMatchResult(ids: found, scores: scores)
    }

    /// Merges newly classified visual scene search terms into the live index
    /// and schedules incremental chunk refreshes without blocking typing.
    static func applySceneTerms(_ updates: [String: [String]]) {
        guard let state, !updates.isEmpty else { return }
        var touched = Set<String>()
        for (id, terms) in updates {
            let value: [String]? = terms.isEmpty ? nil : terms
            if state.sceneTerms[id] != value {
                state.sceneTerms[id] = value
                if state.fields[id] != nil { touched.insert(id) }
            }
        }
        guard !touched.isEmpty else { return }
        state.refresh(touched, budget: refreshBudget)
        scheduleSlices(state)
    }

    /// Merges newly cached translations (keyed by `SHA256(sourceText)`) from
    /// local `TranslationCache` into the live index without touching SwiftData.
    static func applyTranslationTerms(_ updates: [String: [String]]) {
        guard let state, !updates.isEmpty else { return }
        var touched = Set<String>()
        for (sourceHash, terms) in updates {
            let value: [String]? = terms.isEmpty ? nil : terms
            if state.translatedTermsBySourceHash[sourceHash] != value {
                state.translatedTermsBySourceHash[sourceHash] = value
                for id in state.photosBySourceHash[sourceHash] ?? [] where state.fields[id] != nil {
                    touched.insert(id)
                }
            }
        }
        guard !touched.isEmpty else { return }
        state.refresh(touched, budget: 0)
        scheduleSlices(state)
    }

    /// Removes all cached translation terms from the live search index.
    static func clearTranslationTerms() {
        guard let state, !state.translatedTermsBySourceHash.isEmpty else { return }
        let oldHashes = Array(state.translatedTermsBySourceHash.keys)
        state.translatedTermsBySourceHash.removeAll()
        var touched = Set<String>()
        for sourceHash in oldHashes {
            for id in state.photosBySourceHash[sourceHash] ?? [] where state.fields[id] != nil {
                touched.insert(id)
            }
        }
        guard !touched.isEmpty else { return }
        state.refresh(touched, budget: 0)
        scheduleSlices(state)
    }

    /// Starts reading the library into the index, a slice at a time, so it
    /// is ready before the first word is typed. Cheap when it is ready.
    static func warmUp(
        store: LibraryStore,
        people: [Person],
        personIndex: [String: Set<String>],
        context: ModelContext,
        calendar: Calendar = .current
    ) {
        if let state, state.belongs(to: store, calendar: calendar) {
            _ = prepare(store: store, people: people, personIndex: personIndex, context: context, calendar: calendar, exact: false)
            scheduleSlices(state)
            return
        }
        // The first time: after the page has drawn, prepare all heavy
        // written-text, tag, chapter and person-name indexes off the main
        // thread so `search: prepare` never stalls launch.
        warmUpTask?.cancel()
        let container: ModelContainer = context.container
        warmUpTask = Task { @MainActor [weak store] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let store else { return }
            await prepareInitialOffMainThread(
                store: store,
                people: people,
                context: context,
                container: container,
                calendar: calendar
            )
        }
    }

    #if DEBUG
    /// Runs the off-main initial search warmup immediately without the 1 s
    /// launch delay, so headless performance tests can measure main-thread
    /// blocking directly.
    static func warmUpNowForTests(
        store: LibraryStore,
        people: [Person],
        context: ModelContext,
        calendar: Calendar = .current
    ) async {
        await prepareInitialOffMainThread(
            store: store,
            people: people,
            context: context,
            container: context.container,
            calendar: calendar
        )
    }
    #endif

    /// Heavy initial search state built off the main thread during `warmUp`,
    /// avoiding a ~350 ms main-thread freeze on 50,000-photo libraries.
    /// Plain-value snapshot of one SwiftData `Memory` row so `LibrarySearchIndex`
    /// can mask a partner's sealed blind-box memory until the viewer saves an own
    /// memory (matching `BlindBoxRules`) and re-index automatically on transitions.
    private struct MemoryBlindBoxEntry: Sendable, Equatable {
        let id: String
        let mediaID: String
        let text: String
        let isOwn: Bool
        let isSealed: Bool

        var recordKey: String { "Memory/\(id)" }
    }

    private struct PhotoNoteBlindBoxEntry: Sendable, Equatable {
        let id: String
        let mediaID: String
        let text: String
        let isOwn: Bool

        var recordKey: String { "PhotoNote/\(id)" }
    }

    private struct VoiceMemoryBlindBoxEntry: Sendable, Equatable {
        let id: String, mediaID: String, text: String, isOwn: Bool
        var recordKey: String { "VoiceMemory/\(id)" }
    }

    private struct MemoryBlindBoxTracker: Sendable {
        private var entriesByRow: [PersistentIdentifier: MemoryBlindBoxEntry] = [:]
        private var rowsByMediaID: [String: Set<PersistentIdentifier>] = [:]
        private var photoNotesByRow: [PersistentIdentifier: PhotoNoteBlindBoxEntry] = [:]
        private var photoNoteRowsByMediaID: [String: Set<PersistentIdentifier>] = [:]
        private var voiceMemoriesByRow: [PersistentIdentifier: VoiceMemoryBlindBoxEntry] = [:]
        private var voiceMemoryRowsByMediaID: [String: Set<PersistentIdentifier>] = [:]

        mutating func set(
            row: PersistentIdentifier,
            entry newEntry: MemoryBlindBoxEntry?,
            dirtyMediaIDs: inout Set<String>,
            into changes: inout [String: WrittenTextIndex.Book.Record?]
        ) {
            if let oldEntry = entriesByRow[row] {
                rowsByMediaID[oldEntry.mediaID]?.remove(row)
                if rowsByMediaID[oldEntry.mediaID]?.isEmpty == true {
                    rowsByMediaID[oldEntry.mediaID] = nil
                }
                dirtyMediaIDs.insert(oldEntry.mediaID)
                if newEntry == nil || newEntry?.id != oldEntry.id {
                    changes[oldEntry.recordKey] = .some(nil)
                }
            }
            if let newEntry {
                entriesByRow[row] = newEntry
                rowsByMediaID[newEntry.mediaID, default: []].insert(row)
                dirtyMediaIDs.insert(newEntry.mediaID)
            } else {
                entriesByRow[row] = nil
            }
        }

        mutating func setPhotoNote(
            row: PersistentIdentifier,
            entry newEntry: PhotoNoteBlindBoxEntry?,
            dirtyMediaIDs: inout Set<String>,
            into changes: inout [String: WrittenTextIndex.Book.Record?]
        ) {
            if let oldEntry = photoNotesByRow[row] {
                photoNoteRowsByMediaID[oldEntry.mediaID]?.remove(row)
                if photoNoteRowsByMediaID[oldEntry.mediaID]?.isEmpty == true {
                    photoNoteRowsByMediaID[oldEntry.mediaID] = nil
                }
                dirtyMediaIDs.insert(oldEntry.mediaID)
                if newEntry == nil || newEntry?.id != oldEntry.id {
                    changes[oldEntry.recordKey] = .some(nil)
                }
            }
            if let newEntry {
                photoNotesByRow[row] = newEntry
                photoNoteRowsByMediaID[newEntry.mediaID, default: []].insert(row)
                dirtyMediaIDs.insert(newEntry.mediaID)
            } else {
                photoNotesByRow[row] = nil
            }
        }

        mutating func setVoiceMemory(
            row: PersistentIdentifier,
            entry newEntry: VoiceMemoryBlindBoxEntry?,
            dirtyMediaIDs: inout Set<String>,
            into changes: inout [String: WrittenTextIndex.Book.Record?]
        ) {
            if let old = voiceMemoriesByRow[row] {
                voiceMemoryRowsByMediaID[old.mediaID]?.remove(row)
                if voiceMemoryRowsByMediaID[old.mediaID]?.isEmpty == true { voiceMemoryRowsByMediaID[old.mediaID] = nil }
                dirtyMediaIDs.insert(old.mediaID)
                if newEntry == nil || newEntry?.id != old.id { changes[old.recordKey] = .some(nil) }
            }
            if let newEntry {
                voiceMemoriesByRow[row] = newEntry
                voiceMemoryRowsByMediaID[newEntry.mediaID, default: []].insert(row)
                dirtyMediaIDs.insert(newEntry.mediaID)
            } else {
                voiceMemoriesByRow[row] = nil
            }
        }

        func unmaskedVoiceTranscripts(
            for mediaID: String,
            ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled,
            voiceMemoriesEnabled: Bool = VoiceMemoriesFlag.isEnabled
        ) -> [String] {
            guard voiceMemoriesEnabled, let voiceRows = voiceMemoryRowsByMediaID[mediaID], !voiceRows.isEmpty else { return [] }
            let entries = (rowsByMediaID[mediaID] ?? []).compactMap { entriesByRow[$0] }
            let ownText = entries.first { $0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.text
            let maskPartner = entries.contains { entry in
                guard !entry.isOwn else { return false }
                let sealed = entry.isSealed && ownText == nil
                return sealed || BlindBoxVisibility.shouldMaskPartner(partnerText: entry.text, partnerSealed: entry.isSealed, ownText: ownText, surface: .detail, enabled: ritualsEnabled)
            }
            return voiceRows.compactMap { voiceMemoriesByRow[$0] }.compactMap { voice in
                (!voice.isOwn && maskPartner) ? nil : voice.text
            }
        }

        func flush(
            dirtyMediaIDs: Set<String>,
            into changes: inout [String: WrittenTextIndex.Book.Record?],
            ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled,
            voiceMemoriesEnabled: Bool = VoiceMemoriesFlag.isEnabled
        ) {
            for mediaID in dirtyMediaIDs {
                let rows = rowsByMediaID[mediaID] ?? []
                let entries = rows.compactMap { entriesByRow[$0] }
                let ownText = entries.first {
                    $0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }?.text
                let hasOwnWritten = ownText != nil
                var hasMaskedPartnerMemory = false
                var hasSealedPartnerMemory = false
                for entry in entries {
                    let isMasked = !entry.isOwn && entry.isSealed && !hasOwnWritten
                    if isMasked { hasSealedPartnerMemory = true }
                    changes[entry.recordKey] = isMasked
                        ? .some(nil)
                        : .photo(id: entry.id, mediaID: entry.mediaID, text: entry.text)
                    if !entry.isOwn && BlindBoxVisibility.shouldMaskPartner(
                        partnerText: entry.text,
                        partnerSealed: entry.isSealed,
                        ownText: ownText,
                        surface: .detail,
                        enabled: ritualsEnabled
                    ) {
                        hasMaskedPartnerMemory = true
                    }
                }
                let noteRows = photoNoteRowsByMediaID[mediaID] ?? []
                for noteRow in noteRows {
                    guard let note = photoNotesByRow[noteRow] else { continue }
                    let isNoteMasked = !note.isOwn && hasMaskedPartnerMemory
                    changes[note.recordKey] = isNoteMasked
                        ? .some(nil)
                        : .photo(id: nil, mediaID: note.mediaID, text: note.text)
                }
                let voiceRows = voiceMemoryRowsByMediaID[mediaID] ?? []
                for voiceRow in voiceRows {
                    guard let voice = voiceMemoriesByRow[voiceRow] else { continue }
                    let isVoiceMasked = !voiceMemoriesEnabled || (!voice.isOwn && (hasMaskedPartnerMemory || hasSealedPartnerMemory))
                    changes[voice.recordKey] = isVoiceMasked
                        ? .some(nil)
                        : .photo(id: nil, mediaID: voice.mediaID, text: voice.text)
                }
            }
        }
    }

    private struct PreparedInitialState: Sendable {
        let tags: [String: [String]]
        let memberships: [String: [String]]
        let book: WrittenTextIndex.Book
        let memoryTracker: MemoryBlindBoxTracker
        let recordKeysByRow: [PersistentIdentifier: [String]]
        let rowIDs: [PersistentIdentifier: String]
        let rowsByEntity: [String: Set<PersistentIdentifier>]
        let rowsRead: Int
        let names: [String: [String]]
        let exactNames: [String: [String]]
        let placeAncestorsByID: [String: [String]]
        let pending: [String]
        let pendingSet: Set<String>
        let voiceMemoriesEnabled: Bool
    }

    private static func prepareInitialOffMainThread(
        store: LibraryStore,
        people: [Person],
        context: ModelContext,
        container: ModelContainer,
        calendar: Calendar
    ) async {
        if let current = Self.state, current.belongs(to: store, calendar: calendar) {
            _ = prepare(store: store, people: people, personIndex: store.personIDsByPhoto(), context: context, calendar: calendar, exact: false)
            scheduleSlices(current)
            return
        }
        // Snapshot lightweight revisions and ids on the main actor (< 1 ms).
        let itemIDs: [String] = store.itemIDs
        let photoRevision: Int = store.photoFaceRevision
        let faceRevision: Int = store.faceFactsRevision
        var placeHasher = Hasher()
        placeHasher.combine(store.placeRevision)
        placeHasher.combine(store.searchSourceRevision(of: placeOverrideEntity))
        let placeKey: Int = placeHasher.finalize()
        let replicaGen: Int? = store.photoReplica.isReady ? store.photoReplica.generation : nil
        let tagKey: Int = revision(of: tagEntities, in: store)
        let chapterKey: Int = revision(of: chapterEntities, in: store)
        let writtenMark: LibraryStore.SearchSourceMark = store.searchSourceMark
        var entityRevisions: [String: Int] = [:]
        for entity in writtenEntities { entityRevisions[entity] = store.searchSourceRevision(of: entity) }
        let relations: PersonRelations = PeopleRelationStore.relations()
        let wordsKey: Int = PeopleRelationStore.searchKey(people: people, relations: relations)
        let wordsByPerson: [String: [String]] = PeopleRelationStore.searchWords(people: people, relations: relations)
        let exactWordsByPerson: [String: [String]] = PeopleRelationStore.exactSearchWords(people: people, relations: relations)
        let personIndex: [String: Set<String>] = store.personIDsByPhoto()
        let voiceEnabled: Bool = VoiceMemoriesFlag.isEnabled

        #if DEBUG
        let offMainStarted: CFTimeInterval = CACurrentMediaTime()
        #endif
        let prepared: PreparedInitialState = await readOffMain { () -> PreparedInitialState in
            let bgContext = ModelContext(container)
            let tags: [String: [String]] = tagsByPhoto(context: bgContext)
            let memberships: [String: [String]] = chapterKeysByPhoto(context: bgContext)
            let placeAncestorsByID: [String: [String]] = placeAncestorsMap(context: bgContext)
            var recordKeysByRow: [PersistentIdentifier: [String]] = [:]
            var rowIDs: [PersistentIdentifier: String] = [:]
            var rowsByEntity: [String: Set<PersistentIdentifier>] = [:]
            var records: [String: WrittenTextIndex.Book.Record?] = [:]
            var memoryTracker = MemoryBlindBoxTracker()
            var dirtyBlindBoxMediaIDs = Set<String>()
            var rowsRead = 0
            for entity in writtenEntities {
                if entity == voiceMemoryEntity && !voiceEnabled { continue }
                let models: [any PersistentModel] = fetchAllWritten(entity, context: bgContext)
                for model in models {
                    let row: PersistentIdentifier = model.persistentModelID
                    if let memory = model as? Memory {
                        rowsRead += 1
                        memoryTracker.set(
                            row: row,
                            entry: Self.memoryBlindBoxEntry(of: memory),
                            dirtyMediaIDs: &dirtyBlindBoxMediaIDs,
                            into: &records
                        )
                        rowIDs[row] = memory.id
                        rowsByEntity[row.entityName, default: []].insert(row)
                        continue
                    }
                    if let note = model as? PhotoNote {
                        rowsRead += 1
                        memoryTracker.setPhotoNote(
                            row: row,
                            entry: Self.photoNoteBlindBoxEntry(of: note),
                            dirtyMediaIDs: &dirtyBlindBoxMediaIDs,
                            into: &records
                        )
                        rowIDs[row] = note.id
                        rowsByEntity[row.entityName, default: []].insert(row)
                        continue
                    }
                    if let voice = model as? VoiceMemory {
                        rowsRead += 1
                        memoryTracker.setVoiceMemory(row: row, entry: Self.voiceMemoryBlindBoxEntry(of: voice), dirtyMediaIDs: &dirtyBlindBoxMediaIDs, into: &records)
                        rowIDs[row] = voice.id; rowsByEntity[row.entityName, default: []].insert(row)
                        continue
                    }
                    guard let read = Self.records(of: model) else { continue }
                    rowsRead += 1
                    let keys: [String] = read.records.map(\.0)
                    for (key, record) in read.records { records[key] = record }
                    recordKeysByRow[row] = keys
                    rowIDs[row] = read.id
                    rowsByEntity[row.entityName, default: []].insert(row)
                }
            }
            memoryTracker.flush(dirtyMediaIDs: dirtyBlindBoxMediaIDs, into: &records, voiceMemoriesEnabled: voiceEnabled)
            var book = WrittenTextIndex.Book()
            _ = book.set(records)

            var names: [String: [String]] = [:]
            names.reserveCapacity(personIndex.count)
            var exactNames: [String: [String]] = [:]
            exactNames.reserveCapacity(personIndex.count)
            for (photoID, peopleSet) in personIndex {
                let found: [String] = peopleSet.flatMap { (personID: String) -> [String] in wordsByPerson[personID] ?? [] }.sorted()
                if !found.isEmpty { names[photoID] = found }
                let exactFound: [String] = peopleSet.flatMap { (personID: String) -> [String] in exactWordsByPerson[personID] ?? [] }.sorted()
                if !exactFound.isEmpty { exactNames[photoID] = exactFound }
            }

            var pending: [String] = []
            var pendingSet: Set<String> = []
            pending.reserveCapacity(itemIDs.count)
            pendingSet.reserveCapacity(itemIDs.count)
            for id in itemIDs where pendingSet.insert(id).inserted {
                pending.append(id)
            }
            return PreparedInitialState(
                tags: tags,
                memberships: memberships,
                book: book,
                memoryTracker: memoryTracker,
                recordKeysByRow: recordKeysByRow,
                rowIDs: rowIDs,
                rowsByEntity: rowsByEntity,
                rowsRead: rowsRead,
                names: names,
                exactNames: exactNames,
                placeAncestorsByID: placeAncestorsByID,
                pending: pending,
                pendingSet: pendingSet,
                voiceMemoriesEnabled: voiceEnabled
            )
        }

        guard !Task.isCancelled else { return }
        // If a synchronous search already created state meanwhile, keep it.
        if let current = Self.state, current.belongs(to: store, calendar: calendar) {
            scheduleSlices(current)
            return
        }
        #if DEBUG
        let installStarted: CFTimeInterval = CACurrentMediaTime()
        #endif
        Self.state?.sliceTask?.cancel()
        Self.state?.cancelBackgroundReads()
        let state = State(store: store, calendar: calendar)
        state.tags = prepared.tags
        state.memberships = prepared.memberships
        state.membershipsKey = chapterKey
        state.book = prepared.book
        state.memoryTracker = prepared.memoryTracker
        state.recordKeysByRow = prepared.recordKeysByRow
        state.rowIDs = prepared.rowIDs
        state.rowsByEntity = prepared.rowsByEntity
        state.rowsRead = prepared.rowsRead
        state.writtenMark = writtenMark
        state.sourceRevisions = entityRevisions
        state.sourceRevisions["tags"] = tagKey
        state.personIndex = personIndex
        state.wordsByPerson = wordsByPerson
        state.exactWordsByPerson = exactWordsByPerson
        state.wordsKey = wordsKey
        state.namesFaceRevision = faceRevision
        state.names = prepared.names
        state.exactNames = prepared.exactNames
        state.placeAncestorsByID = prepared.placeAncestorsByID
        #if os(macOS)
        state.sceneTerms = VisualSceneTagger.shared.termsByPhoto
        #endif
        state.translatedTermsBySourceHash = TranslationSearchFeeder.shared.termsBySourceHash
        state.pending = prepared.pending
        state.pendingSet = prepared.pendingSet
        state.voiceMemoriesEnabled = prepared.voiceMemoriesEnabled
        state.photoRevision = photoRevision
        state.placeKey = placeKey
        state.replicaGeneration = replicaGen
        Self.state = state
        #if DEBUG
        PageProbe.tally("search: prepare (off main)", seconds: CACurrentMediaTime() - offMainStarted)
        PageProbe.job("search: prepare", since: installStarted)
        #endif
        #if os(macOS)
        VisualSceneTagger.shared.start(container: container)
        #endif
        TranslationSearchFeeder.shared.start()
        // If anything changed while preparing off-main, pick up only the delta.
        var currentPlaceHasher = Hasher()
        currentPlaceHasher.combine(store.placeRevision)
        currentPlaceHasher.combine(store.searchSourceRevision(of: placeOverrideEntity))
        let revisionsMoved: Bool = store.photoFaceRevision != photoRevision
            || store.faceFactsRevision != faceRevision
            || currentPlaceHasher.finalize() != placeKey
            || store.searchSourceMark != writtenMark
            || revision(of: tagEntities, in: store) != tagKey
            || revision(of: chapterEntities, in: store) != chapterKey
        if revisionsMoved {
            _ = prepare(store: store, people: people, personIndex: store.personIDsByPhoto(), context: context, calendar: calendar, exact: false)
        }
        scheduleSlices(state)
    }

    /// Drops the index; the next search starts again.
    static func reset() {
        state?.sliceTask?.cancel()
        state?.cancelBackgroundReads()
        state = nil
        warmUpTask?.cancel()
        warmUpTask = nil
    }

    /// Off-main reads of the store still running. Cancelling the task that
    /// waits for one (`reset()`, or a search that reads at once instead)
    /// does not stop the read itself; it runs to its end and is dropped.
    private static var readsInFlight: Int = 0

    /// Runs `work`, which reads the store through its own `ModelContext`,
    /// off the main thread, and counts it while it runs.
    private static func readOffMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        readsInFlight += 1
        defer { readsInFlight -= 1 }
        return await Task.detached(priority: .utility, operation: work).value
    }

    #if DEBUG
    /// `reset()`, then waits until no read of the store started off the main
    /// thread is still running. A test that deletes its store folder calls
    /// this first: a read left running would fault a model of the deleted
    /// store, which stops the whole test process.
    static func resetAndWaitForReadsForTests() async {
        reset()
        while readsInFlight > 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    #endif

    /// How long a keystroke may spend reading photos changed since the last
    /// one, and how long one slice of a full read takes at most.
    static let keystrokeBudget: CFTimeInterval = 0.04
    static let sliceBudget: CFTimeInterval = 0.025
    /// How long writing entries again (and folding the index's chunks they
    /// fall in) may take on the main thread before anything is typed, when
    /// a save reaches many photos (a chapters regroup, a renamed person);
    /// the rest are written in slices. A search typed writes them all.
    #if DEBUG
    static var refreshBudget: CFTimeInterval = 0.02
    #else
    static let refreshBudget: CFTimeInterval = 0.02
    #endif
    /// A full read (every photo) starts at most this often after the last
    /// one ended; the index from before answers meanwhile. Tests shorten it.
    #if DEBUG
    static var fullReadInterval: CFTimeInterval = 10
    #else
    static let fullReadInterval: CFTimeInterval = 10
    #endif

    #if DEBUG
    /// Photos whose fields were read, and photos whose entries changed, for tests.
    static var photosRead: Int { state?.photosRead ?? 0 }
    /// Passes over every id to find photos added or removed.
    static var membershipPasses: Int { state?.membershipPasses ?? 0 }
    /// Full reads queued with their order worked out off the main thread.
    static var fullReadsQueuedInBackground: Int { state?.fullReadsInstalled ?? 0 }
    /// The order a full read queued in the background takes.
    static func fullReadOrderForTests(_ ids: [String], index: SearchIndex) -> (order: [String], set: Set<String>) {
        let full = State.fullReadOrder(ids, chunks: index.chunksByID)
        return (order: full.order, set: full.set)
    }
    /// Queues photos as a save would (`rewriteOnly`: only their entries are
    /// written again).
    static func enqueueForTests(_ ids: [String], rewriteOnly: Bool) {
        state?.enqueue(ids, rewriteOnly: rewriteOnly)
    }
    /// Queues a full read of `ids` as the slices do once it is worked out.
    static func installFullReadForTests(_ ids: [String]) {
        guard let state else { return }
        state.installFullRead(State.fullReadOrder(ids, chunks: state.index.chunksByID))
    }
    /// What waits to be read.
    static var queueForTests: (pending: [String], pendingSet: Set<String>, rewriteOnly: Set<String>) {
        (pending: state?.pending ?? [], pendingSet: state?.pendingSet ?? [], rewriteOnly: state?.rewriteOnly ?? [])
    }
    static var entriesChanged: Int { state?.entriesChanged ?? 0 }
    /// Written rows (memories, notes, comments, trips) read so far.
    static var writtenRowsRead: Int { state?.rowsRead ?? 0 }
    /// True when every photo is read and nothing waits, background reads and
    /// off-main queueing included.
    static var isReady: Bool {
        state.map {
            $0.pending.isEmpty && !$0.fullReadRequested
                && $0.membershipsTask == nil && $0.writtenTask == nil && $0.tagsTask == nil
                && $0.placeAncestorsTask == nil
                && $0.backgroundEnqueueTask == nil
                && $0.deferredReadIDs.isEmpty && $0.deferredRewriteIDs.isEmpty
                && $0.inFlightDeferredReadIDs.isEmpty && $0.inFlightDeferredRewriteIDs.isEmpty
        } ?? false
    }
    /// The longest a slice of a full read took, for the 50,000-photo test.
    static var longestSlice: CFTimeInterval { state?.longestSlice ?? 0 }
    /// Reads everything still waiting, at once. Tests only.
    static func finishReading() {
        guard let state else { return }
        if state.membershipsTask != nil, let key = state.membershipsWanted, let container = state.membershipsContainer {
            state.cancelMembershipsRead()
            state.refresh(state.takeMemberships(chapterKeysByPhoto(context: ModelContext(container)), key: key))
        }
        if state.tagsTask != nil, let key = state.tagsWanted, let container = state.tagsContainer {
            state.cancelTagsRead()
            state.sourceRevisions["tags"] = key
            let tags: [String: [String]] = tagsByPhoto(context: ModelContext(container))
            let moved: Set<String> = differing(tags, state.tags)
            state.tags = tags
            state.refresh(moved)
        }
        if state.placeAncestorsTask != nil, let key = state.placeAncestorsWanted, let container = state.placeAncestorsContainer {
            state.cancelPlaceAncestorsRead()
            let nextAncestors: [String: [String]] = placeAncestorsMap(context: ModelContext(container))
            let changedPlaceIDs: Set<String> = differing(nextAncestors, state.placeAncestorsByID)
            state.placeAncestorsByID = nextAncestors
            state.placeKey = key
            if !changedPlaceIDs.isEmpty {
                var renamedPhotoIDs: Set<String> = []
                for placeID in changedPlaceIDs {
                    if let photos = state.photosByPlaceID[placeID] { renamedPhotoIDs.formUnion(photos) }
                }
                state.refresh(renamedPhotoIDs)
            }
        }
        if state.writtenTask != nil, let store = state.store, let container = state.writtenContainer {
            state.cancelWrittenRead()
            let touched: Set<String> = syncWritten(state: state, store: store, context: ModelContext(container))
            state.refresh(touched)
        }
        state.drainDeferredQueuesSynchronously()
        if state.fullReadRequested { state.queueFullRead() }
        state.readPending(budget: .infinity)
    }

    /// Brings the index up to date with the store without reading any
    /// photo, so a timing test can time `finishReading` alone. Tests only.
    static func prepareWithoutReading(store: LibraryStore, context: ModelContext, calendar: Calendar) {
        _ = prepare(store: store, people: [], personIndex: [:], context: context, calendar: calendar, exact: true)
    }
    #endif

    // MARK: State

    private static var state: State?
    private static var warmUpTask: Task<Void, Never>?

    /// What a photo's own fields give the index, and where the photo belongs.
    private struct Fields: Equatable {
        var texts: [String]
        var dayKey: String?
        /// Capture day key used for structured date search (`YYYY-MM-DD`).
        var searchDayKey: String?
        var tripIDs: [String]
        var placeNames: [String]
        var placeID: String?
        /// True when the photo has its own local `PlaceOverride` name, which
        /// supersedes its linked `Place` hierarchy.
        var hasPlaceOverride: Bool
        var latitude: Double?
        var longitude: Double?
        var title: String
        var isVideo: Bool
        var isLivePhoto: Bool
        var isFavorite: Bool
        var hasWrittenMemory: Bool
    }

    /// Where a photo's entry was filed, so a change of day, chapter or
    /// place can unfile it.
    private struct Filed: Equatable {
        var dayKey: String?
        var chapterKeys: Set<String>
        var placeKeys: Set<String>
        var placeID: String?
        var sourceHashes: Set<String>
    }

    private static let voiceMemoryEntity: String = String(describing: VoiceMemory.self)
    private static let writtenEntities: [String] = [
        String(describing: Memory.self),
        String(describing: PhotoNote.self),
        voiceMemoryEntity,
        String(describing: CollectionMemory.self),
        String(describing: PlaceNote.self),
        String(describing: Comment.self),
        String(describing: Trip.self),
    ]
    private static let writtenEntitySet: Set<String> = Set(writtenEntities)
    private static let tagEntities: [String] = [String(describing: MediaTag.self), String(describing: Tag.self)]
    private static let chapterEntities: [String] = [String(describing: UserGroup.self), String(describing: UserGroupItem.self)]
    private static let placeOverrideEntity: String = String(describing: PlaceOverride.self)

    @MainActor
    private final class State {
        let storeID: ObjectIdentifier
        let calendarKey: Int
        let calendar: Calendar
        weak var store: LibraryStore?

        var index = SearchIndex()
        var fields: [String: Fields] = [:]
        var tags: [String: [String]] = [:]
        /// Trilingual visual scene terms classified off-main via `VNClassifyImageRequest`.
        var sceneTerms: [String: [String]] = [:]
        /// Cached local translations keyed by `SHA256(sourceText)` fed incrementally from `TranslationCache`.
        var translatedTermsBySourceHash: [String: [String]] = [:]
        var names: [String: [String]] = [:]
        var exactNames: [String: [String]] = [:]
        var memberships: [String: [String]] = [:]
        /// Everything written, record by record, and which records each
        /// row gave, so a save reads again only the rows it changed.
        var book = WrittenTextIndex.Book()
        var memoryTracker = MemoryBlindBoxTracker()
        var voiceMemoriesEnabled: Bool = VoiceMemoriesFlag.isEnabled
        var recordKeysByRow: [PersistentIdentifier: [String]] = [:]
        var rowIDs: [PersistentIdentifier: String] = [:]
        var rowsByEntity: [String: Set<PersistentIdentifier>] = [:]
        var writtenMark: LibraryStore.SearchSourceMark?
        var privateChapterAliases: [String: String] = [:]
        var rowsRead = 0
        var filed: [String: Filed] = [:]
        var photosByDay: [String: Set<String>] = [:]
        var photosByChapter: [String: Set<String>] = [:]
        var photosByPlace: [String: Set<String>] = [:]
        var photosByPlaceID: [String: Set<String>] = [:]
        var photosBySourceHash: [String: Set<String>] = [:]
        var sourceHashCache: [String: String] = [:]
        /// Cached full ancestor-chain place names (`placeID -> [spot, area, city]`).
        var placeAncestorsByID: [String: [String]] = [:]
        /// Quantized 0.05° cache for offline trilingual country + nearby town names.
        var offlinePlaceCache: [String: [String]] = [:]

        /// The revisions the index is current to; nil before the first read.
        var photoRevision: Int?
        var placeKey: Int?
        var sourceRevisions: [String: Int] = [:]
        /// Who is in each photo and each person's words, as `names` was
        /// last worked out from, so only what changed is worked out again.
        var personIndex: [String: Set<String>] = [:]
        var wordsByPerson: [String: [String]] = [:]
        var exactWordsByPerson: [String: [String]] = [:]
        var wordsKey: Int?
        var namesFaceRevision: Int?
        /// The chapters key `memberships` is current to; nil before the
        /// first read. Later reads run off the main thread before anything
        /// is typed (`membershipsTask`, one at a time, toward the key in
        /// `membershipsWanted`), and what they find different comes in when
        /// done; a search typed reads at once.
        var membershipsKey: Int?
        var membershipsWanted: Int?
        var membershipsTask: Task<Void, Never>?
        var membershipsContainer: ModelContainer?
        /// Off-main reads of written texts and tags during background `warmUp`
        /// so bulk saves (such as `after import`) never block the main thread.
        var writtenWanted: LibraryStore.SearchSourceMark?
        var writtenTask: Task<Void, Never>?
        var writtenContainer: ModelContainer?
        var tagsWanted: Int?
        var tagsTask: Task<Void, Never>?
        var tagsContainer: ModelContainer?
        var placeAncestorsWanted: Int?
        var placeAncestorsTask: Task<Void, Never>?
        var placeAncestorsContainer: ModelContainer?
        /// Large batches waiting to be sorted by index chunk off the main
        /// thread before joining `pending`, avoiding tens of thousands of
        /// main-thread `index.chunk(of:)` lookups and `SearchIndex.update`
        /// calls during background refreshes.
        var deferredReadIDs: Set<String> = []
        var deferredRewriteIDs: Set<String> = []
        /// Batches currently being sorted off-main by `backgroundEnqueueTask`;
        /// preserved here so cancellation (`takeRewriteOnly` / `drainDeferredQueuesSynchronously`)
        /// never drops in-flight updates.
        var inFlightDeferredReadIDs: Set<String> = []
        var inFlightDeferredRewriteIDs: Set<String> = []
        var backgroundEnqueueTask: Task<Void, Never>?

        /// Photos whose fields wait to be read, oldest first.
        var pending: [String] = []
        var pendingSet: Set<String> = []
        /// Of `pending`, photos whose fields are current: only their entries
        /// wait to be written again (people's words, chapter members or
        /// written texts moved, more than a refresh's budget allowed).
        var rewriteOnly: Set<String> = []
        /// Photos whose place was just renamed: read directly from the live
        /// model so an instant keystroke never sees a pre-swap replica table.
        var forceModelRead: Set<String> = []
        /// Every photo should be read again (places renamed, a save that
        /// could not say which photos changed), once the interval allows.
        var fullReadRequested = false
        var lastFullReadEnded: CFTimeInterval = -.infinity
        var fullReadInProgress = false
        /// Moves each time a full read is queued, so one worked out in the
        /// background is dropped if another was queued at once meanwhile
        /// (`finishReading`, in tests).
        var fullReadsQueued = 0
        var sliceTask: Task<Void, Never>?

        var photosRead = 0
        #if DEBUG
        /// Passes over every id to find photos added or removed, for tests.
        var membershipPasses = 0
        var fullReadsInstalled = 0
        #endif
        /// Of `photosRead`, the ones read from the photo replica.
        var photosFromReplica = 0
        /// The replica generation the index's photos are current to.
        var replicaGeneration: Int?
        var entriesChanged = 0
        var longestSlice: CFTimeInterval = 0

        init(store: LibraryStore, calendar: Calendar) {
            self.storeID = ObjectIdentifier(store)
            self.store = store
            self.calendar = calendar
            self.calendarKey = LibrarySearchIndex.calendarKey(calendar)
        }

        func belongs(to store: LibraryStore, calendar: Calendar) -> Bool {
            storeID == ObjectIdentifier(store) && calendarKey == LibrarySearchIndex.calendarKey(calendar)
        }

        var hasWork: Bool { !pending.isEmpty || fullReadRequested }

        /// Threshold above which non-typing refreshes/enqueues sort by index
        /// chunk off the main thread instead of running synchronously on main.
        static let backgroundRefreshThreshold = 256
        static let backgroundEnqueueThreshold = 512

        /// Queues a large set of photo ids off the main thread (sorted by
        /// index chunk) so background refreshes never spend tens of
        /// milliseconds in `index.chunk(of:)` and `Set` hashing on main.
        func enqueueInBackground(_ ids: Set<String>, rewriteOnly: Bool) {
            guard !ids.isEmpty else { return }
            // Sorting only orders IDs. A queued read will use the latest
            // fields at execution, even when the request arrived mid-sort.
            // Upgrade queued rewrites before excluding the pending IDs.
            if !rewriteOnly && !self.rewriteOnly.isEmpty { self.rewriteOnly.subtract(ids) }
            var needed = ids.subtracting(pendingSet)
            needed.subtract(inFlightDeferredReadIDs)
            if rewriteOnly {
                needed.subtract(inFlightDeferredRewriteIDs)
                needed.subtract(deferredReadIDs)
                deferredRewriteIDs.formUnion(needed)
            } else {
                deferredRewriteIDs.subtract(needed)
                deferredReadIDs.formUnion(needed)
            }
            guard !needed.isEmpty, backgroundEnqueueTask == nil else { return }
            backgroundEnqueueTask = Task { @MainActor [weak self] in
                while let self, !Task.isCancelled, self.store != nil {
                    let readBatch: Set<String> = self.deferredReadIDs
                    let rewriteBatch: Set<String> = self.deferredRewriteIDs
                    self.deferredReadIDs = []
                    self.deferredRewriteIDs = []
                    if readBatch.isEmpty && rewriteBatch.isEmpty { break }
                    self.inFlightDeferredReadIDs = readBatch
                    self.inFlightDeferredRewriteIDs = rewriteBatch
                    let chunks: [String: Int] = self.index.chunksByID
                    let ordered: (read: [String], rewrite: [String]) = await Task.detached(priority: .utility) { () -> (read: [String], rewrite: [String]) in
                        func sortByChunk(_ batch: Set<String>) -> [String] {
                            guard !batch.isEmpty else { return [] }
                            var byChunk: [Int: [String]] = [:]
                            var notIndexed: [String] = []
                            for id in batch {
                                if let chunk: Int = chunks[id] {
                                    byChunk[chunk, default: []].append(id)
                                } else {
                                    notIndexed.append(id)
                                }
                            }
                            var order: [String] = []
                            order.reserveCapacity(batch.count)
                            for chunk in byChunk.keys.sorted() { order.append(contentsOf: byChunk[chunk] ?? []) }
                            order.append(contentsOf: notIndexed)
                            return order
                        }
                        let readOrder: [String] = sortByChunk(readBatch)
                        let rewriteOnlyBatch: Set<String> = readBatch.isEmpty ? rewriteBatch : rewriteBatch.subtracting(readBatch)
                        let rewriteOrder: [String] = sortByChunk(rewriteOnlyBatch)
                        return (read: readOrder, rewrite: rewriteOrder)
                    }.value
                    guard !Task.isCancelled, self.store != nil else { return }
                    self.inFlightDeferredReadIDs = []
                    self.inFlightDeferredRewriteIDs = []
                    self.appendPreordered(ordered.read, rewriteOnly: false)
                    self.appendPreordered(ordered.rewrite, rewriteOnly: true)
                    LibrarySearchIndex.scheduleSlices(self)
                }
                guard !Task.isCancelled else { return }
                self?.backgroundEnqueueTask = nil
            }
        }

        /// Appends ids already ordered by index chunk without looking up
        /// `index.chunk(of:)` again on the main thread.
        func appendPreordered(_ ordered: [String], rewriteOnly rewrite: Bool) {
            guard !ordered.isEmpty else { return }
            pending.reserveCapacity(pending.count + ordered.count)
            for id in ordered {
                if rewrite, fields[id] == nil { continue }
                if !rewrite, !rewriteOnly.isEmpty { rewriteOnly.remove(id) }
                guard pendingSet.insert(id).inserted else { continue }
                if rewrite { rewriteOnly.insert(id) }
                pending.append(id)
            }
        }

        /// Cancels any off-main queueing and synchronously drains deferred ids
        /// into `pending` / `rewriteOnly` (used when typing or `finishReading`).
        func drainDeferredQueuesSynchronously() {
            backgroundEnqueueTask?.cancel()
            backgroundEnqueueTask = nil
            let readIDs = deferredReadIDs.union(inFlightDeferredReadIDs)
            deferredReadIDs = []
            inFlightDeferredReadIDs = []
            if !readIDs.isEmpty {
                enqueue(readIDs, rewriteOnly: false)
            }
            let rewriteIDs = deferredRewriteIDs.union(inFlightDeferredRewriteIDs)
            deferredRewriteIDs = []
            inFlightDeferredRewriteIDs = []
            if !rewriteIDs.isEmpty {
                enqueue(rewriteIDs, rewriteOnly: true)
            }
        }

        /// Queues photos chunk by chunk of the index, so each slice folds few
        /// chunks and each chunk is folded about once however many of its
        /// photos changed; photos not in the index yet come after, in the
        /// order given. `rewriteOnly`: their fields are current, only their
        /// entries are written again (unless they wait to be read anyway).
        func enqueue<S: Sequence>(_ ids: S, rewriteOnly rewrite: Bool = false) where S.Element == String {
            var byChunk: [Int: [String]] = [:]
            var notIndexed: [String] = []
            for id in ids {
                // To be read after all.
                if !rewrite, !rewriteOnly.isEmpty { rewriteOnly.remove(id) }
                guard pendingSet.insert(id).inserted else { continue }
                if rewrite { rewriteOnly.insert(id) }
                if let chunk = index.chunk(of: id) {
                    byChunk[chunk, default: []].append(id)
                } else {
                    notIndexed.append(id)
                }
            }
            for chunk in byChunk.keys.sorted() { pending.append(contentsOf: byChunk[chunk] ?? []) }
            pending.append(contentsOf: notIndexed)
        }

        /// Every photo the store lists, to be read again.
        func queueFullRead() {
            guard let store else { return }
            fullReadRequested = false
            fullReadInProgress = true
            fullReadsQueued &+= 1
            enqueue(store.itemIDs)
        }

        /// `queueFullRead` for the slices: the order of every photo by chunk
        /// of the index, and the set of them, worked out off the main thread
        /// (on 50,000 photos, about 135 ms of it after an import added a
        /// place). Photos queued meanwhile stay ahead of them.
        func queueFullReadInBackground() async {
            // No hold on the store over the wait: a store let go meanwhile
            // shows as nil after it.
            guard let ids: [String] = store?.itemIDs else { return }
            let queuedBefore: Int = fullReadsQueued
            // Only the chunk map: a search or save that adds or removes
            // photos meanwhile copies that map, not the whole index.
            let chunks: [String: Int] = index.chunksByID
            let full: FullRead = await Task.detached(priority: .utility) { () -> FullRead in
                State.fullReadOrder(ids, chunks: chunks)
            }.value
            // Queued at once meanwhile (`finishReading`, in tests), no longer
            // wanted, or the loop was stopped.
            guard !Task.isCancelled, fullReadRequested, fullReadsQueued == queuedBefore, self.store != nil else { return }
            installFullRead(full)
        }

        /// Queues a full read worked out by `fullReadOrder`: after the photos
        /// already waiting, each photo once. The set is changed in place
        /// (nothing else holds it, and it was made with room for the photos
        /// waiting), so only those are hashed into it. When some of them are
        /// in the full read too, the order is filtered: one lookup per photo,
        /// a few ms on 50,000, where `enqueue` took about 135.
        func installFullRead(_ full: FullRead) {
            fullReadRequested = false
            fullReadInProgress = true
            fullReadsQueued &+= 1
            #if DEBUG
            fullReadsInstalled += 1
            #endif
            // Every photo is read again, so none is only written again.
            if !rewriteOnly.isEmpty {
                rewriteOnly = rewriteOnly.filter { (id: String) -> Bool in !full.set.contains(id) }
            }
            if pendingSet.isEmpty {
                pending = full.order
                pendingSet = full.set
            } else {
                let both: Set<String> = pendingSet.filter { (id: String) -> Bool in full.set.contains(id) }
                full.set.formUnion(pendingSet)
                pending += both.isEmpty ? full.order : full.order.filter { (id: String) -> Bool in !both.contains(id) }
                pendingSet = full.set
            }
            full.order = []
            full.set = []
        }

        /// A full read's queue, handed from the task that works it out to the
        /// main thread; only one holder at a time, so its set can be changed
        /// in place.
        final class FullRead: @unchecked Sendable {
            var order: [String]
            var set: Set<String>

            init(order: [String], set: Set<String>) {
                self.order = order
                self.set = set
            }
        }

        /// `enqueue`'s order for every photo at once: chunk by chunk of the
        /// index, photos not in it after, each once.
        nonisolated static func fullReadOrder(_ ids: [String], chunks: [String: Int]) -> FullRead {
            var set: Set<String> = []
            // Room for photos queued meanwhile too, so the merge on the main
            // thread doesn't grow it and hash every photo again.
            set.reserveCapacity(ids.count + max(1024, ids.count / 8))
            var byChunk: [Int: [String]] = [:]
            var notIndexed: [String] = []
            for id in ids where set.insert(id).inserted {
                if let chunk: Int = chunks[id] {
                    byChunk[chunk, default: []].append(id)
                } else {
                    notIndexed.append(id)
                }
            }
            var order: [String] = []
            order.reserveCapacity(set.count)
            for chunk in byChunk.keys.sorted() { order.append(contentsOf: byChunk[chunk] ?? []) }
            order.append(contentsOf: notIndexed)
            return FullRead(order: order, set: set)
        }

        /// Takes out photos the store no longer lists and queues the new
        /// ones first. Cheap: no photo's fields are read.
        func syncMembership() {
            guard let store else { return }
            #if DEBUG
            membershipPasses += 1
            let probeStarted: CFTimeInterval = CACurrentMediaTime()
            defer { PageProbe.job("search: membership", since: probeStarted) }
            #endif
            var removed: [String: [String]?] = [:]
            for id in index.ids where store.liveItem(id: id) == nil { removed[id] = .some(nil) }
            for id in fields.keys where store.liveItem(id: id) == nil { removed[id] = .some(nil) }
            if !removed.isEmpty {
                for id in removed.keys {
                    fields[id] = nil
                    unfile(id)
                }
                index.update(removed)
            }
            // The store's id list, not the models: reading `id` from 50,000
            // models took about 0.1 s of the main thread after each import batch.
            var added: [String] = []
            for id in store.itemIDs where fields[id] == nil && !pendingSet.contains(id) { added.append(id) }
            if !added.isEmpty {
                // Ahead of a full read, so new photos are found soonest.
                for id in added { pendingSet.insert(id) }
                pending.insert(contentsOf: added, at: 0)
            }
        }

        /// What folding one chunk of the index again has cost lately, in
        /// seconds; a slice counts it ahead for each chunk its changes fold.
        var foldSecondsPerChunk: CFTimeInterval = 0.002

        /// Reads queued photos until `budget` seconds have passed, counting
        /// the chunks of the index the changes will fold, and updates their
        /// entries.
        func readPending(budget: CFTimeInterval) {
            guard !pending.isEmpty, let store else { return }
            let started: CFTimeInterval = CACurrentMediaTime()
            #if DEBUG
            defer { PageProbe.job("search: read photos", since: started) }
            #endif
            var changes: [String: (texts: [String], meta: SearchPhotoMeta)?] = [:]
            var taken = 0
            var fromModels = 0
            // A changed photo folds its whole chunk again after the loop,
            // which can cost far more than reading it: counted ahead.
            var foldedChunks: Set<Int> = []
            var added = 0
            let replica: PhotoReplica = store.photoReplica
            for id in pending {
                taken += 1
                pendingSet.remove(id)
                let rewrite: Bool = rewriteOnly.isEmpty ? false : rewriteOnly.remove(id) != nil
                let built: (texts: [String], meta: SearchPhotoMeta)?
                // Never a model a batch has removed while the store's map
                // still holds it: reading it would trap.
                if let item = store.liveItem(id: id) {
                    let forcedModel = !forceModelRead.isEmpty && forceModelRead.remove(id) != nil
                    if rewrite, fields[id] != nil {
                        // Its fields are current: only its entry is written.
                    } else if !forcedModel, let record = replica.record(for: id), let names = replica.placeNames(of: record) {
                        // The photo's copy when it and the place table are
                        // current: no model is read.
                        fields[id] = LibrarySearchIndex.fields(of: record, names: names, calendar: calendar)
                        photosFromReplica += 1
                        photosRead += 1
                    } else {
                        fields[id] = LibrarySearchIndex.fields(of: item, calendar: calendar)
                        fromModels += 1
                        photosRead += 1
                    }
                    built = entry(for: id)
                } else {
                    fields[id] = nil
                    unfile(id)
                    built = nil
                }
                changes[id] = .some(built)
                var foldsMore = false
                if let oldTexts = index.texts(of: id) {
                    let oldMeta = index.meta(of: id) ?? .empty
                    if oldTexts != built?.texts || oldMeta != (built?.meta ?? .empty),
                       let chunk = index.chunk(of: id) {
                        foldsMore = foldedChunks.insert(chunk).inserted
                    }
                } else if built != nil {
                    added += 1
                    foldsMore = added % index.chunkSize == 1
                }
                // Checked every few photos (reading one is microseconds), and
                // whenever a change folds one more chunk.
                if taken % 32 == 0 || foldsMore {
                    let folds: Int = foldedChunks.count + (added + index.chunkSize - 1) / index.chunkSize
                    let elapsed: CFTimeInterval = CACurrentMediaTime() - started
                    if elapsed >= budget * 0.6 || elapsed + Double(folds) * foldSecondsPerChunk >= budget { break }
                }
            }
            pending.removeFirst(taken)
            #if DEBUG
            // Which way this slice read its photos, as counts in the report.
            PageProbe.tally(fromModels == 0 ? "search: slice read from the replica only" : "search: slice read models")
            #endif
            let folds: Int = foldedChunks.count + (added + index.chunkSize - 1) / index.chunkSize
            let updateStarted: CFTimeInterval = CACurrentMediaTime()
            entriesChanged += index.updateWithMeta(changes)
            if folds > 0 {
                let perChunk: CFTimeInterval = (CACurrentMediaTime() - updateStarted) / Double(folds)
                foldSecondsPerChunk = max(0.0002, foldSecondsPerChunk * 0.7 + perChunk * 0.3)
            }
            if pending.isEmpty {
                // A full read waits `fullReadInterval` after any read ends.
                fullReadInProgress = false
                lastFullReadEnded = CACurrentMediaTime()
            }
            longestSlice = max(longestSlice, CACurrentMediaTime() - started)
        }

        /// Writes the entries of `ids` again from what is known now. With a
        /// budget, a whole chunk of the index at a time, counting ahead what
        /// folding each chunk again costs (far more than writing an entry),
        /// until `budget` seconds would pass; the rest wait in the queue, to
        /// be written in slices while the entries from before answer. Large
        /// non-typing refreshes defer sorting off the main thread so a single
        /// tick never spends tens of milliseconds in `chunk(of:)` + `update`.
        func refresh(_ ids: Set<String>, budget: CFTimeInterval = .infinity) {
            guard !ids.isEmpty else { return }
            if budget != .infinity {
                if budget <= 0 {
                    if ids.count > Self.backgroundRefreshThreshold {
                        enqueueInBackground(ids, rewriteOnly: true)
                    } else {
                        enqueue(ids.filter { fields[$0] != nil }, rewriteOnly: true)
                    }
                    return
                }
                if ids.count > Self.backgroundRefreshThreshold {
                    enqueueInBackground(ids, rewriteOnly: true)
                    return
                }
            }
            var changes: [String: (texts: [String], meta: SearchPhotoMeta)?] = [:]
            var folds = 0
            if budget == .infinity {
                for id in ids where fields[id] != nil { changes[id] = entry(for: id) }
            } else {
                let started: CFTimeInterval = CACurrentMediaTime()
                var byChunk: [Int: [String]] = [:]
                var notIndexed: [String] = []
                for id in ids where fields[id] != nil {
                    if let chunk = index.chunk(of: id) {
                        byChunk[chunk, default: []].append(id)
                    } else {
                        notIndexed.append(id)
                    }
                }
                var groups: [[String]] = byChunk.keys.sorted().map { (chunk: Int) -> [String] in byChunk[chunk] ?? [] }
                // New entries fill the last chunks, one fold each.
                if !notIndexed.isEmpty {
                    for start in stride(from: 0, to: notIndexed.count, by: index.chunkSize) {
                        groups.append(Array(notIndexed[start..<min(start + index.chunkSize, notIndexed.count)]))
                    }
                }
                var rest: [String] = []
                for group in groups {
                    let elapsed: CFTimeInterval = CACurrentMediaTime() - started
                    if !rest.isEmpty || elapsed + Double(folds + 1) * foldSecondsPerChunk >= budget {
                        rest.append(contentsOf: group)
                        continue
                    }
                    for id in group { changes[id] = entry(for: id) }
                    folds += 1
                }
                // `rest` is already grouped by chunk: append directly without
                // re-querying `index.chunk(of:)` on every id.
                if !rest.isEmpty { appendPreordered(rest, rewriteOnly: true) }
            }
            guard !changes.isEmpty else { return }
            let updateStarted: CFTimeInterval = CACurrentMediaTime()
            entriesChanged += index.updateWithMeta(changes)
            if folds > 0 {
                let perChunk: CFTimeInterval = (CACurrentMediaTime() - updateStarted) / Double(folds)
                foldSecondsPerChunk = max(0.0002, foldSecondsPerChunk * 0.7 + perChunk * 0.3)
            }
        }

        /// Takes the photos waiting only for their entries out of the queue,
        /// to be written at once (including any waiting for off-main sorting).
        func takeRewriteOnly() -> Set<String> {
            backgroundEnqueueTask?.cancel()
            backgroundEnqueueTask = nil
            let readIDs = deferredReadIDs.union(inFlightDeferredReadIDs)
            deferredReadIDs = []
            inFlightDeferredReadIDs = []
            if !readIDs.isEmpty {
                enqueue(readIDs, rewriteOnly: false)
            }
            var taken: Set<String> = rewriteOnly
            if !deferredRewriteIDs.isEmpty || !inFlightDeferredRewriteIDs.isEmpty {
                taken.formUnion(deferredRewriteIDs)
                taken.formUnion(inFlightDeferredRewriteIDs)
                deferredRewriteIDs = []
                inFlightDeferredRewriteIDs = []
            }
            guard !taken.isEmpty else { return [] }
            if !rewriteOnly.isEmpty {
                let queued: Set<String> = rewriteOnly
                rewriteOnly = []
                pending.removeAll { (id: String) -> Bool in queued.contains(id) }
                pendingSet.subtract(queued)
            }
            return taken
        }

        /// Puts in chapter members read at `key`; returns the photos whose
        /// chapters changed.
        func takeMemberships(_ next: [String: [String]], key: Int) -> Set<String> {
            let moved: Set<String> = LibrarySearchIndex.differing(next, memberships)
            memberships = next
            membershipsKey = key
            return moved
        }

        /// Stops waiting for a read of chapter members off the main thread;
        /// what it reads is dropped.
        func cancelMembershipsRead() {
            membershipsTask?.cancel()
            membershipsTask = nil
            membershipsWanted = nil
        }

        func cancelWrittenRead() {
            writtenTask?.cancel()
            writtenTask = nil
            writtenWanted = nil
        }

        func cancelTagsRead() {
            tagsTask?.cancel()
            tagsTask = nil
            tagsWanted = nil
        }

        func cancelPlaceAncestorsRead() {
            placeAncestorsTask?.cancel()
            placeAncestorsTask = nil
            placeAncestorsWanted = nil
        }

        func cancelBackgroundReads() {
            cancelMembershipsRead()
            cancelWrittenRead()
            cancelTagsRead()
            cancelPlaceAncestorsRead()
            backgroundEnqueueTask?.cancel()
            backgroundEnqueueTask = nil
            deferredReadIDs = []
            deferredRewriteIDs = []
            inFlightDeferredReadIDs = []
            inFlightDeferredRewriteIDs = []
        }

        /// Works out the people's words of each photo again where they can
        /// have changed: the photos whose people changed, and the photos of
        /// a person whose words changed. Returns the photos whose words did.
        func updateNames(
            personIndex next: [String: Set<String>],
            wordsKey key: Int,
            words: () -> (substring: [String: [String]], exact: [String: [String]])
        ) -> Set<String> {
            let previous: [String: Set<String>] = personIndex
            let wordsChanged: Bool = wordsKey != key
            let resolved: (substring: [String: [String]], exact: [String: [String]]) = wordsChanged
                ? words()
                : (wordsByPerson, exactWordsByPerson)
            let nextWords = resolved.substring
            let nextExactWords = resolved.exact
            var affected: Set<String> = []
            if wordsKey == nil {
                affected = Set(next.keys)
                affected.formUnion(names.keys)
                affected.formUnion(exactNames.keys)
            } else {
                for (photoID, people) in next where previous[photoID] != people { affected.insert(photoID) }
                for photoID in previous.keys where next[photoID] == nil { affected.insert(photoID) }
                if wordsChanged {
                    var changedPeople: Set<String> = []
                    for (personID, list) in nextWords where wordsByPerson[personID] != list { changedPeople.insert(personID) }
                    for personID in wordsByPerson.keys where nextWords[personID] == nil { changedPeople.insert(personID) }
                    for (personID, list) in nextExactWords where exactWordsByPerson[personID] != list { changedPeople.insert(personID) }
                    for personID in exactWordsByPerson.keys where nextExactWords[personID] == nil { changedPeople.insert(personID) }
                    if !changedPeople.isEmpty {
                        for (photoID, people) in next where !people.isDisjoint(with: changedPeople) { affected.insert(photoID) }
                    }
                }
            }
            personIndex = next
            wordsByPerson = nextWords
            exactWordsByPerson = nextExactWords
            wordsKey = key
            var changed: Set<String> = []
            for photoID in affected {
                let people: Set<String> = next[photoID] ?? []
                let found: [String] = people.flatMap { (personID: String) -> [String] in nextWords[personID] ?? [] }.sorted()
                let value: [String]? = found.isEmpty ? nil : found
                let exactFound: [String] = people.flatMap { (personID: String) -> [String] in nextExactWords[personID] ?? [] }.sorted()
                let exactValue: [String]? = exactFound.isEmpty ? nil : exactFound
                if names[photoID] != value || exactNames[photoID] != exactValue {
                    names[photoID] = value
                    exactNames[photoID] = exactValue
                    changed.insert(photoID)
                }
            }
            return changed
        }

        /// Quantized 0.05° offline lookup for trilingual country + nearby town names.
        private func offlinePlaceNames(latitude: Double?, longitude: Double?) -> [String] {
            guard let latitude, let longitude, let offline = OfflinePlaces.shipped else { return [] }
            let latCell = Int((latitude * 20).rounded())
            let lonCell = Int((longitude * 20).rounded())
            let key = "\(latCell):\(lonCell)"
            if let cached = offlinePlaceCache[key] { return cached }
            let names = offline.searchNames(at: GeoPoint(latitude: latitude, longitude: longitude))
            offlinePlaceCache[key] = names
            return names
        }

        private func cachedSourceHash(for text: String) -> String {
            if let cached = sourceHashCache[text] { return cached }
            if sourceHashCache.count >= 20_000 { sourceHashCache.removeAll(keepingCapacity: true) }
            let hash = TranslationCacheKey.hashText(text)
            sourceHashCache[text] = hash
            return hash
        }

        private func collectTranslations(for sourceTexts: [String], hashes: inout Set<String>, into destination: inout [String]) {
            guard !sourceTexts.isEmpty else { return }
            var seen = Set<String>()
            for text in sourceTexts {
                let rawHash = cachedSourceHash(for: text)
                hashes.insert(rawHash)
                for candidate in translatedTermsBySourceHash[rawHash] ?? [] where seen.insert(candidate).inserted {
                    destination.append(candidate)
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && trimmed != text {
                    let trimmedHash = cachedSourceHash(for: trimmed)
                    hashes.insert(trimmedHash)
                    for candidate in translatedTermsBySourceHash[trimmedHash] ?? [] where seen.insert(candidate).inserted {
                        destination.append(candidate)
                    }
                }
            }
        }

        /// A photo's entry, and where it is filed. Its fields are read.
        private func entry(for id: String) -> (texts: [String], meta: SearchPhotoMeta) {
            guard let own = fields[id] else { return ([], .empty) }
            var chapters: [String] = own.tripIDs
            chapters += memberships[id] ?? []
            let ancestors: [String] = own.hasPlaceOverride ? [] : (own.placeID.flatMap { placeAncestorsByID[$0] } ?? [])
            let allPlaceNames: [String] = own.placeNames + ancestors
            let photo = WrittenTextIndex.Photo(id: id, dayKey: own.dayKey, chapterKeys: chapters, placeNames: allPlaceNames)
            let offlineNames = offlinePlaceNames(latitude: own.latitude, longitude: own.longitude)
            let photoTags = tags[id] ?? []
            let photoNames = names[id] ?? []
            let tiered = book.tieredTexts(for: photo)

            var writtenSourceHashes = Set<String>()
            var translatedTitles: [String] = []
            var translatedMemories: [String] = []
            var translatedComments: [String] = []
            collectTranslations(for: tiered.titles, hashes: &writtenSourceHashes, into: &translatedTitles)
            collectTranslations(for: tiered.memories, hashes: &writtenSourceHashes, into: &translatedMemories)
            collectTranslations(for: tiered.comments, hashes: &writtenSourceHashes, into: &translatedComments)

            file(id, Filed(
                dayKey: own.dayKey,
                chapterKeys: Set(chapters),
                placeKeys: Set(allPlaceNames.map(WrittenTextIndex.placeKey(for:)).filter { !$0.isEmpty }),
                placeID: own.placeID,
                sourceHashes: writtenSourceHashes
            ))

            // Tier 1 (Primary): place names, offline country/town names, photo
            // title, chapter/trip titles (+ cached translations), user tags, and
            // people names/relations.
            var texts: [String] = allPlaceNames
            if !offlineNames.isEmpty { texts += offlineNames }
            if !own.title.isEmpty { texts.append(own.title) }
            if !tiered.titles.isEmpty { texts += tiered.titles }
            if !translatedTitles.isEmpty { texts += translatedTitles }
            if !photoTags.isEmpty { texts += photoTags }
            if !photoNames.isEmpty { texts += photoNames }
            let primaryTextCount = texts.count

            // Tier 2 (Memory body): photo, day, chapter and place memories (+ cached translations).
            if !tiered.memories.isEmpty { texts += tiered.memories }
            if !translatedMemories.isEmpty { texts += translatedMemories }
            let memoryTextCount = tiered.memories.count + translatedMemories.count

            // Tier 3 (Secondary): comments/replies (+ cached translations), visual scene terms,
            // per-photo date strings, and controlled pinyin expansions.
            if !tiered.comments.isEmpty { texts += tiered.comments }
            if !translatedComments.isEmpty { texts += translatedComments }
            if let sceneWords = sceneTerms[id], !sceneWords.isEmpty {
                texts += sceneWords
            }
            if !own.texts.isEmpty { texts += own.texts }

            // Controlled Pinyin expansion on high-SNR structured terms ONLY
            // (place names, offline place names, tags, and each person's primary
            // name — never relation synonyms or long narrative text).
            var exactTokens: [String] = exactNames[id] ?? []
            var structuredTerms: [String] = allPlaceNames + offlineNames + photoTags
            if let peopleSet = personIndex[id] {
                for personID in peopleSet {
                    if let primaryName = wordsByPerson[personID]?.first {
                        structuredTerms.append(primaryName)
                    }
                }
            }
            var seenPinyin = Set<String>()
            for term in structuredTerms {
                guard let expansion = SearchPinyin.expand(term) else { continue }
                if seenPinyin.insert(expansion.full).inserted {
                    texts.append(expansion.full)
                }
                if let initials = expansion.initials {
                    exactTokens.append(initials)
                }
            }

            let hasWritten = own.hasWrittenMemory || !tiered.titles.isEmpty || !tiered.memories.isEmpty || !tiered.comments.isEmpty
            let meta = SearchPhotoMeta(
                dayKey: own.searchDayKey,
                exactTokens: exactTokens,
                isVideo: own.isVideo,
                isLivePhoto: own.isLivePhoto,
                isFavorite: own.isFavorite,
                hasWrittenMemory: hasWritten,
                primaryTextCount: primaryTextCount,
                memoryTextCount: memoryTextCount
            )
            return (texts, meta)
        }

        private func file(_ id: String, _ new: Filed) {
            if let old = filed[id] {
                if old == new { return }
                unfile(id)
            }
            filed[id] = new
            if let day = new.dayKey { photosByDay[day, default: []].insert(id) }
            for key in new.chapterKeys { photosByChapter[key, default: []].insert(id) }
            for key in new.placeKeys { photosByPlace[key, default: []].insert(id) }
            if let placeID = new.placeID { photosByPlaceID[placeID, default: []].insert(id) }
            for hash in new.sourceHashes { photosBySourceHash[hash, default: []].insert(id) }
        }

        private func unfile(_ id: String) {
            guard let old = filed.removeValue(forKey: id) else { return }
            if let day = old.dayKey { photosByDay[day]?.remove(id) }
            for key in old.chapterKeys { photosByChapter[key]?.remove(id) }
            for key in old.placeKeys { photosByPlace[key]?.remove(id) }
            if let placeID = old.placeID { photosByPlaceID[placeID]?.remove(id) }
            for hash in old.sourceHashes {
                photosBySourceHash[hash]?.remove(id)
                if photosBySourceHash[hash]?.isEmpty == true { photosBySourceHash.removeValue(forKey: hash) }
            }
        }

        /// The photos a change of the written texts reaches.
        func photos(reachedBy changes: WrittenTextIndex.Lookup.Changes) -> Set<String> {
            var ids: Set<String> = changes.photoIDs
            for key in changes.dayKeys { ids.formUnion(photosByDay[key] ?? []) }
            for key in changes.chapterKeys { ids.formUnion(photosByChapter[key] ?? []) }
            for key in changes.placeKeys { ids.formUnion(photosByPlace[key] ?? []) }
            return ids
        }
    }

    // MARK: Keeping up with saves

    /// The state for this store, brought up to date with what was saved
    /// since: only the kinds of record that changed are read again.
    private static func prepare(
        store: LibraryStore,
        people: [Person],
        personIndex: [String: Set<String>],
        context: ModelContext,
        calendar: Calendar,
        exact: Bool
    ) -> State {
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("search: prepare", since: probeStarted) }
        #endif
        let state: State
        if let current = Self.state, current.belongs(to: store, calendar: calendar) {
            state = current
        } else {
            Self.state?.sliceTask?.cancel()
            Self.state?.cancelBackgroundReads()
            state = State(store: store, calendar: calendar)
            #if os(macOS)
            state.sceneTerms = VisualSceneTagger.shared.termsByPhoto
            #endif
            state.translatedTermsBySourceHash = TranslationSearchFeeder.shared.termsBySourceHash
            Self.state = state
            TranslationSearchFeeder.shared.start()
        }
        var touched = Set<String>()

        // Photos and places.
        var placeHasher = Hasher()
        placeHasher.combine(store.placeRevision)
        placeHasher.combine(store.searchSourceRevision(of: placeOverrideEntity))
        let placeKey: Int = placeHasher.finalize()
        if state.photoRevision == nil {
            state.cancelPlaceAncestorsRead()
            state.placeAncestorsByID = placeAncestorsMap(in: store)
            state.placeKey = placeKey
            state.syncMembership()
        } else if state.placeKey != placeKey {
            if exact || context.hasChanges {
                // Rebuild place ancestor snapshot synchronously when actively
                // searching or when unsaved edits exist, eliminating the
                // 10-second place-rename blind spot.
                state.cancelPlaceAncestorsRead()
                let nextAncestors = placeAncestorsMap(in: store)
                let changedPlaceIDs: Set<String> = differing(nextAncestors, state.placeAncestorsByID)
                state.placeAncestorsByID = nextAncestors
                state.placeKey = placeKey

                if let from = state.photoRevision, let ids = store.photoFieldChanges(sincePhotoFaceRevision: from) {
                    if !exact && ids.count > State.backgroundEnqueueThreshold {
                        state.enqueueInBackground(ids, rewriteOnly: false)
                    } else {
                        state.enqueue(ids)
                    }
                } else {
                    state.syncMembership()
                }

                if exact && !changedPlaceIDs.isEmpty {
                    var renamedPhotoIDs: Set<String> = []
                    for placeID in changedPlaceIDs {
                        if let photos = state.photosByPlaceID[placeID] {
                            renamedPhotoIDs.formUnion(photos)
                        }
                    }
                    if !renamedPhotoIDs.isEmpty {
                        state.forceModelRead.formUnion(renamedPhotoIDs)
                        state.enqueue(renamedPhotoIDs)
                    }
                }
                state.fullReadRequested = true
            } else {
                // Background warmUp: read place ancestors off the main thread
                // so thousands of places never fault synchronously on main.
                let newPlaceKey: Bool = state.placeAncestorsWanted != placeKey
                readPlaceAncestorsOffMain(for: state, key: placeKey, container: context.container)
                if newPlaceKey || state.photoRevision != store.photoFaceRevision {
                    if let from = state.photoRevision, let ids = store.photoFieldChanges(sincePhotoFaceRevision: from) {
                        if ids.count > State.backgroundEnqueueThreshold {
                            state.enqueueInBackground(ids, rewriteOnly: false)
                        } else {
                            state.enqueue(ids)
                        }
                    } else {
                        state.syncMembership()
                    }
                    state.fullReadRequested = true
                }
            }
        } else if let from = state.photoRevision, from != store.photoFaceRevision {
            if let ids = store.photoFieldChanges(sincePhotoFaceRevision: from) {
                // The photos changed, added, trashed, restored or removed
                // are read again (a removed one leaves the index then); a
                // face that moved changes none: people are worked out below.
                if !exact && ids.count > State.backgroundEnqueueThreshold {
                    state.enqueueInBackground(ids, rewriteOnly: false)
                } else {
                    state.enqueue(ids)
                }
            } else {
                // Not known which: photos added or removed are cheap to
                // tell; anything else waits for a full read.
                state.syncMembership()
                state.fullReadRequested = true
            }
        }
        state.photoRevision = store.photoFaceRevision

        // The photo replica swaps records in after the store's revision has
        // moved: a photo read meanwhile came from its model, and one whose
        // record changed since is read again (from the record, now current).
        let replica: PhotoReplica = store.photoReplica
        if replica.isReady {
            if let from = state.replicaGeneration, from != replica.generation {
                if let ids = replica.changedIDs(since: from) {
                    let known: [String] = ids.filter { (id: String) -> Bool in state.fields[id] != nil }
                    if !exact && known.count > State.backgroundEnqueueThreshold {
                        state.enqueueInBackground(Set(known), rewriteOnly: false)
                    } else {
                        state.enqueue(known)
                    }
                } else {
                    // Not known what changed (a full swap, or more swaps than
                    // the replica keeps): queue a background full read instead
                    // of hashing/chunking all 50,000 keys synchronously on main.
                    if exact && state.fields.count <= State.backgroundEnqueueThreshold {
                        state.enqueue(Set(state.fields.keys))
                    } else {
                        state.fullReadRequested = true
                    }
                }
            }
            state.replicaGeneration = replica.generation
        }

        // Tags: read at once the first time or when a search is typed; during
        // background warmUp with no unsaved edits, read off the main thread.
        let tagKey: Int = revision(of: tagEntities, in: store)
        if state.sourceRevisions["tags"] != tagKey {
            if exact || state.sourceRevisions["tags"] == nil || context.hasChanges {
                state.cancelTagsRead()
                state.sourceRevisions["tags"] = tagKey
                let tags: [String: [String]] = tagsByPhoto(context: context)
                touched.formUnion(differing(tags, state.tags))
                state.tags = tags
            } else {
                readTagsOffMain(for: state, key: tagKey, container: context.container)
            }
        }

        // Chapters and who is in them: read at once the first time and
        // when a search is typed; otherwise off the main thread (every
        // chapter's member rows), and what that read finds different comes
        // in when it is done.
        let chapterKey: Int = revision(of: chapterEntities, in: store)
        if state.membershipsKey != chapterKey {
            if exact || state.membershipsKey == nil {
                state.cancelMembershipsRead()
                touched.formUnion(state.takeMemberships(chapterKeysByPhoto(context: context), key: chapterKey))
            } else {
                readMemberships(for: state, key: chapterKey, container: context.container)
            }
        }

        // What people wrote: only the rows saved since, when the store can
        // say which; otherwise every row of the kinds that changed. During
        // background warmUp (`!exact`) with bulk or full-table reads, run the
        // SwiftData fetch off the main thread so `after import` never stalls.
        let voiceEnabled = VoiceMemoriesFlag.isEnabled
        let mark: LibraryStore.SearchSourceMark = store.searchSourceMark
        if state.voiceMemoriesEnabled != voiceEnabled {
            state.voiceMemoriesEnabled = voiceEnabled
            state.cancelWrittenRead()
            if voiceEnabled && state.writtenMark != mark {
                state.writtenMark = nil
                state.sourceRevisions[voiceMemoryEntity] = nil
            } else {
                var voiceRecords: [String: WrittenTextIndex.Book.Record?] = [:], dirtyVoiceMedia = Set<String>()
                if voiceEnabled {
                    state.sourceRevisions[voiceMemoryEntity] = store.searchSourceRevision(of: voiceMemoryEntity)
                    readAll(voiceMemoryEntity, state: state, context: context, dirtyBlindBoxMediaIDs: &dirtyVoiceMedia, into: &voiceRecords)
                } else {
                    for row in state.rowsByEntity[voiceMemoryEntity] ?? [] { forget(row, in: state, dirtyBlindBoxMediaIDs: &dirtyVoiceMedia, into: &voiceRecords) }
                }
                state.memoryTracker.flush(dirtyMediaIDs: dirtyVoiceMedia, into: &voiceRecords, voiceMemoriesEnabled: voiceEnabled)
                let voiceChanges = state.book.set(voiceRecords)
                if !voiceChanges.isEmpty { touched.formUnion(state.photos(reachedBy: voiceChanges)) }
            }
        }
        if state.writtenMark != mark {
            let incremental = state.writtenMark.flatMap { store.searchSourceChanges(of: writtenEntitySet, since: $0) }
            let smallIncremental: Bool = incremental.map { $0.saved.count + $0.deleted.count <= 32 } ?? false
            if exact || state.writtenMark == nil || context.hasChanges || smallIncremental {
                state.cancelWrittenRead()
                touched.formUnion(syncWritten(state: state, store: store, context: context))
            } else {
                readWrittenOffMain(for: state, mark: mark, store: store, container: context.container)
            }
        }

        // People's names and relations ("闺蜜" finds the best friend);
        // hidden people are not searched. Worked out again only for the
        // photos whose people changed, or that show a person whose words did.
        let relations: PersonRelations = PeopleRelationStore.relations()
        let wordsKey: Int = PeopleRelationStore.searchKey(people: people, relations: relations)
        if state.wordsKey != wordsKey || state.namesFaceRevision != store.faceFactsRevision
            || state.personIndex.count != personIndex.count {
            state.namesFaceRevision = store.faceFactsRevision
            touched.formUnion(state.updateNames(personIndex: personIndex, wordsKey: wordsKey) { () -> (substring: [String: [String]], exact: [String: [String]]) in
                (
                    PeopleRelationStore.searchWords(people: people, relations: relations),
                    PeopleRelationStore.exactSearchWords(people: people, relations: relations)
                )
            })
        }

        // Partner's private chapter names: strictly for her own received
        // shared chapters; always empty for the owner.
        let currentAliases: [String: String]
        if let sharing = SharingController.current, sharing.phase == .shared(isOwner: false) {
            let ledger = sharing.privateChapterNameLedger()
            var active: [String: String] = [:]
            for (tripID, alias) in ledger.activeNames where sharing.canSetPrivateChapterName(for: tripID) {
                active[tripID] = alias
            }
            currentAliases = active
        } else {
            currentAliases = [:]
        }
        if state.privateChapterAliases != currentAliases {
            var aliasRecords: [String: WrittenTextIndex.Book.Record?] = [:]
            for tripID in state.privateChapterAliases.keys where currentAliases[tripID] == nil {
                aliasRecords["TripAlias/\(tripID)"] = .some(nil)
            }
            for (tripID, alias) in currentAliases where state.privateChapterAliases[tripID] != alias {
                aliasRecords["TripAlias/\(tripID)"] = .tripName(tripID: tripID, name: alias)
            }
            state.privateChapterAliases = currentAliases
            if !aliasRecords.isEmpty {
                let changes = state.book.set(aliasRecords)
                if !changes.isEmpty { touched.formUnion(state.photos(reachedBy: changes)) }
            }
        }

        if exact {
            // A search typed: every entry it could find is written now,
            // those an earlier refresh left waiting too.
            touched.formUnion(state.takeRewriteOnly())
            state.refresh(touched)
        } else {
            state.refresh(touched, budget: refreshBudget)
        }
        return state
    }

    /// Synchronously reads updated written-text rows on the main context and
    /// returns the photo ids reached by the changes.
    private static func syncWritten(state: State, store: LibraryStore, context: ModelContext) -> Set<String> {
        let mark: LibraryStore.SearchSourceMark = store.searchSourceMark
        guard state.writtenMark != mark else { return [] }
        var records: [String: WrittenTextIndex.Book.Record?] = [:]
        var dirtyBlindBoxMediaIDs = Set<String>()
        if let from = state.writtenMark, let rows = store.searchSourceChanges(of: writtenEntitySet, since: from) {
            for row in rows.deleted { forget(row, in: state, dirtyBlindBoxMediaIDs: &dirtyBlindBoxMediaIDs, into: &records) }
            var savedByEntity: [String: [PersistentIdentifier]] = [:]
            for row in rows.saved { savedByEntity[row.entityName, default: []].append(row) }
            for (entity, rows) in savedByEntity {
                if entity == voiceMemoryEntity && !state.voiceMemoriesEnabled { continue }
                readRows(entity, rows, state: state, context: context, dirtyBlindBoxMediaIDs: &dirtyBlindBoxMediaIDs, into: &records)
            }
            for entity in writtenEntities { state.sourceRevisions[entity] = store.searchSourceRevision(of: entity) }
        } else {
            for entity in writtenEntities {
                let key: Int = store.searchSourceRevision(of: entity)
                guard state.sourceRevisions[entity] != key else { continue }
                state.sourceRevisions[entity] = key
                if entity == voiceMemoryEntity && !state.voiceMemoriesEnabled { continue }
                readAll(entity, state: state, context: context, dirtyBlindBoxMediaIDs: &dirtyBlindBoxMediaIDs, into: &records)
            }
        }
        state.memoryTracker.flush(dirtyMediaIDs: dirtyBlindBoxMediaIDs, into: &records, voiceMemoriesEnabled: state.voiceMemoriesEnabled)
        state.writtenMark = mark
        let changes: WrittenTextIndex.Lookup.Changes = state.book.set(records)
        return changes.isEmpty ? [] : state.photos(reachedBy: changes)
    }

    private struct OffMainWrittenRow: Sendable {
        let row: PersistentIdentifier
        let id: String
        let records: [(String, WrittenTextIndex.Book.Record)]
        let isMemoryRow: Bool
        let memoryEntry: MemoryBlindBoxEntry?
        var isPhotoNoteRow: Bool = false
        var photoNoteEntry: PhotoNoteBlindBoxEntry? = nil
        var isVoiceMemoryRow: Bool = false
        var voiceMemoryEntry: VoiceMemoryBlindBoxEntry? = nil
    }

    private struct OffMainWrittenResult: Sendable {
        let fullEntities: [String: [OffMainWrittenRow]]
        let incrementalFound: [OffMainWrittenRow]
        let incrementalMissing: [PersistentIdentifier]
        let deleted: [PersistentIdentifier]
        let seconds: CFTimeInterval
    }

    /// Reads changed written-text tables off the main thread during background
    /// `warmUp`, then applies their plain records and schedules sliced updates.
    private static func readWrittenOffMain(
        for state: State,
        mark: LibraryStore.SearchSourceMark,
        store: LibraryStore,
        container: ModelContainer
    ) {
        state.writtenWanted = mark
        state.writtenContainer = container
        guard state.writtenTask == nil else { return }
        state.writtenTask = Task { @MainActor [weak state, weak store] in
            while let state, let store, !Task.isCancelled {
                let targetMark: LibraryStore.SearchSourceMark = store.searchSourceMark
                guard state.writtenMark != targetMark else { break }
                var targetRevisions: [String: Int] = [:]
                for entity in writtenEntities { targetRevisions[entity] = store.searchSourceRevision(of: entity) }

                let voiceEnabled = state.voiceMemoriesEnabled
                let fullEntities: [String]
                let savedByEntity: [String: [PersistentIdentifier]]
                let deletedRows: [PersistentIdentifier]
                var knownRowIDs: [PersistentIdentifier: String] = [:]
                if let from = state.writtenMark, let rows = store.searchSourceChanges(of: writtenEntitySet, since: from) {
                    fullEntities = []
                    deletedRows = Array(rows.deleted)
                    var grouped: [String: [PersistentIdentifier]] = [:]
                    for row in rows.saved {
                        if row.entityName == voiceMemoryEntity && !voiceEnabled { continue }
                        grouped[row.entityName, default: []].append(row)
                        if let id = state.rowIDs[row] { knownRowIDs[row] = id }
                    }
                    savedByEntity = grouped
                } else {
                    deletedRows = []
                    savedByEntity = [:]
                    fullEntities = writtenEntities.filter { (entity: String) -> Bool in
                        (entity != voiceMemoryEntity || voiceEnabled) && state.sourceRevisions[entity] != targetRevisions[entity]
                    }
                }

                let knownSnapshot: [PersistentIdentifier: String] = knownRowIDs
                let read: OffMainWrittenResult = await readOffMain { () -> OffMainWrittenResult in
                    let started: CFTimeInterval = CACurrentMediaTime()
                    let bgContext = ModelContext(container)
                    var fullRead: [String: [OffMainWrittenRow]] = [:]
                    for entity in fullEntities {
                        let models: [any PersistentModel] = fetchAllWritten(entity, context: bgContext)
                        var rows: [OffMainWrittenRow] = []
                        rows.reserveCapacity(models.count)
                        for model in models {
                            if let memory = model as? Memory {
                                rows.append(OffMainWrittenRow(
                                    row: model.persistentModelID,
                                    id: memory.id,
                                    records: [],
                                    isMemoryRow: true,
                                    memoryEntry: Self.memoryBlindBoxEntry(of: memory)
                                ))
                            } else if let note = model as? PhotoNote {
                                rows.append(OffMainWrittenRow(
                                    row: model.persistentModelID,
                                    id: note.id,
                                    records: [],
                                    isMemoryRow: false,
                                    memoryEntry: nil,
                                    isPhotoNoteRow: true,
                                    photoNoteEntry: Self.photoNoteBlindBoxEntry(of: note)
                                ))
                            } else if let voice = model as? VoiceMemory {
                                rows.append(OffMainWrittenRow(row: model.persistentModelID, id: voice.id, records: [], isMemoryRow: false, memoryEntry: nil, isVoiceMemoryRow: true, voiceMemoryEntry: Self.voiceMemoryBlindBoxEntry(of: voice)))
                            } else if let parsed = Self.records(of: model) {
                                rows.append(OffMainWrittenRow(
                                    row: model.persistentModelID,
                                    id: parsed.id,
                                    records: parsed.records,
                                    isMemoryRow: false,
                                    memoryEntry: nil
                                ))
                            }
                        }
                        fullRead[entity] = rows
                    }

                    var incFound: [OffMainWrittenRow] = []
                    var incMissing: [PersistentIdentifier] = []
                    for (entity, rows) in savedByEntity {
                        var knownByID: [String: PersistentIdentifier] = [:]
                        var found: [PersistentIdentifier: any PersistentModel] = [:]
                        for row in rows {
                            if let id = knownSnapshot[row] {
                                knownByID[id] = row
                            } else {
                                let model: any PersistentModel = bgContext.model(for: row)
                                if !model.isDeleted { found[row] = model }
                            }
                        }
                        let ids: [String] = Array(knownByID.keys)
                        let wanted: Set<PersistentIdentifier> = Set(knownByID.values)
                        for chunk in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
                            let models: [any PersistentModel]
                            switch entity {
                            case String(describing: Memory.self): models = (try? bgContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
                            case String(describing: PhotoNote.self): models = (try? bgContext.fetch(FetchDescriptor<PhotoNote>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
                            case voiceMemoryEntity: models = (try? bgContext.fetch(FetchDescriptor<VoiceMemory>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
                            case String(describing: CollectionMemory.self): models = (try? bgContext.fetch(FetchDescriptor<CollectionMemory>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
                            case String(describing: PlaceNote.self): models = (try? bgContext.fetch(FetchDescriptor<PlaceNote>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
                            case String(describing: Comment.self): models = (try? bgContext.fetch(FetchDescriptor<Comment>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
                            case String(describing: Trip.self): models = (try? bgContext.fetch(FetchDescriptor<Trip>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
                            default: models = []
                            }
                            for model in models where wanted.contains(model.persistentModelID) {
                                found[model.persistentModelID] = model
                            }
                        }
                        for row in rows {
                            if let model = found[row] {
                                if let memory = model as? Memory {
                                    incFound.append(OffMainWrittenRow(
                                        row: row,
                                        id: memory.id,
                                        records: [],
                                        isMemoryRow: true,
                                        memoryEntry: Self.memoryBlindBoxEntry(of: memory)
                                    ))
                                } else if let note = model as? PhotoNote {
                                    incFound.append(OffMainWrittenRow(
                                        row: row,
                                        id: note.id,
                                        records: [],
                                        isMemoryRow: false,
                                        memoryEntry: nil,
                                        isPhotoNoteRow: true,
                                        photoNoteEntry: Self.photoNoteBlindBoxEntry(of: note)
                                    ))
                                } else if let voice = model as? VoiceMemory {
                                    incFound.append(OffMainWrittenRow(row: row, id: voice.id, records: [], isMemoryRow: false, memoryEntry: nil, isVoiceMemoryRow: true, voiceMemoryEntry: Self.voiceMemoryBlindBoxEntry(of: voice)))
                                } else if let parsed = Self.records(of: model) {
                                    incFound.append(OffMainWrittenRow(
                                        row: row,
                                        id: parsed.id,
                                        records: parsed.records,
                                        isMemoryRow: false,
                                        memoryEntry: nil
                                    ))
                                } else {
                                    incMissing.append(row)
                                }
                            } else {
                                incMissing.append(row)
                            }
                        }
                    }
                    return OffMainWrittenResult(
                        fullEntities: fullRead,
                        incrementalFound: incFound,
                        incrementalMissing: incMissing,
                        deleted: deletedRows,
                        seconds: CACurrentMediaTime() - started
                    )
                }

                guard !Task.isCancelled else { return }
                #if DEBUG
                PageProbe.tally("search: written read (off main)", seconds: read.seconds)
                #endif

                var records: [String: WrittenTextIndex.Book.Record?] = [:]
                var dirtyBlindBoxMediaIDs = Set<String>()
                @MainActor
                func applyRow(_ item: OffMainWrittenRow) {
                    state.rowsRead += 1
                    if item.isMemoryRow {
                        state.memoryTracker.set(
                            row: item.row,
                            entry: item.memoryEntry,
                            dirtyMediaIDs: &dirtyBlindBoxMediaIDs,
                            into: &records
                        )
                        state.rowIDs[item.row] = item.id
                        state.rowsByEntity[item.row.entityName, default: []].insert(item.row)
                        return
                    }
                    if item.isPhotoNoteRow {
                        state.memoryTracker.setPhotoNote(
                            row: item.row,
                            entry: item.photoNoteEntry,
                            dirtyMediaIDs: &dirtyBlindBoxMediaIDs,
                            into: &records
                        )
                        state.rowIDs[item.row] = item.id
                        state.rowsByEntity[item.row.entityName, default: []].insert(item.row)
                        return
                    }
                    if item.isVoiceMemoryRow {
                        state.memoryTracker.setVoiceMemory(row: item.row, entry: item.voiceMemoryEntry, dirtyMediaIDs: &dirtyBlindBoxMediaIDs, into: &records)
                        state.rowIDs[item.row] = item.id; state.rowsByEntity[item.row.entityName, default: []].insert(item.row)
                        return
                    }
                    let newKeys: [String] = item.records.map(\.0)
                    for key in state.recordKeysByRow[item.row] ?? [] where !newKeys.contains(key) {
                        records[key] = .some(nil)
                    }
                    for (key, record) in item.records { records[key] = record }
                    state.recordKeysByRow[item.row] = newKeys
                    state.rowIDs[item.row] = item.id
                    state.rowsByEntity[item.row.entityName, default: []].insert(item.row)
                }
                for (entity, rows) in read.fullEntities {
                    var gone: Set<PersistentIdentifier> = state.rowsByEntity[entity] ?? []
                    for item in rows {
                        gone.remove(item.row)
                        applyRow(item)
                    }
                    for row in gone { forget(row, in: state, dirtyBlindBoxMediaIDs: &dirtyBlindBoxMediaIDs, into: &records) }
                }
                for row in read.deleted { forget(row, in: state, dirtyBlindBoxMediaIDs: &dirtyBlindBoxMediaIDs, into: &records) }
                for row in read.incrementalMissing { forget(row, in: state, dirtyBlindBoxMediaIDs: &dirtyBlindBoxMediaIDs, into: &records) }
                for item in read.incrementalFound { applyRow(item) }

                state.memoryTracker.flush(dirtyMediaIDs: dirtyBlindBoxMediaIDs, into: &records, voiceMemoriesEnabled: state.voiceMemoriesEnabled)
                for (entity, rev) in targetRevisions { state.sourceRevisions[entity] = rev }
                state.writtenMark = targetMark
                let changes: WrittenTextIndex.Lookup.Changes = state.book.set(records)
                if !changes.isEmpty {
                    state.refresh(state.photos(reachedBy: changes), budget: refreshBudget)
                    scheduleSlices(state)
                }
                if store.searchSourceMark == targetMark { break }
            }
            guard !Task.isCancelled else { return }
            state?.writtenTask = nil
            state?.writtenWanted = nil
        }
    }

    /// Reads place ancestor chains off the main thread during background
    /// `warmUp` so faulting thousands of `Place` models never stalls main.
    private static func readPlaceAncestorsOffMain(for state: State, key: Int, container: ModelContainer) {
        state.placeAncestorsWanted = key
        state.placeAncestorsContainer = container
        guard state.placeAncestorsTask == nil else { return }
        state.placeAncestorsTask = Task { @MainActor [weak state] in
            var reading: Int = key
            while true {
                let read: (map: [String: [String]], seconds: CFTimeInterval) = await readOffMain {
                    () -> (map: [String: [String]], seconds: CFTimeInterval) in
                    let started: CFTimeInterval = CACurrentMediaTime()
                    let map: [String: [String]] = placeAncestorsMap(context: ModelContext(container))
                    return (map, CACurrentMediaTime() - started)
                }
                guard !Task.isCancelled, let state else { return }
                #if DEBUG
                PageProbe.tally("search: place ancestors read (off main)", seconds: read.seconds)
                #endif
                let changedPlaceIDs: Set<String> = differing(read.map, state.placeAncestorsByID)
                state.placeAncestorsByID = read.map
                state.placeKey = reading
                if !changedPlaceIDs.isEmpty {
                    var renamedPhotoIDs: Set<String> = []
                    for placeID in changedPlaceIDs {
                        if let photos = state.photosByPlaceID[placeID] {
                            renamedPhotoIDs.formUnion(photos)
                        }
                    }
                    if !renamedPhotoIDs.isEmpty {
                        state.refresh(renamedPhotoIDs, budget: refreshBudget)
                    }
                }
                scheduleSlices(state)
                if let wanted = state.placeAncestorsWanted, wanted != reading {
                    reading = wanted
                    continue
                }
                state.placeAncestorsTask = nil
                state.placeAncestorsWanted = nil
                return
            }
        }
    }

    /// Reads photo tags off the main thread during background `warmUp`.
    private static func readTagsOffMain(for state: State, key: Int, container: ModelContainer) {
        state.tagsWanted = key
        state.tagsContainer = container
        guard state.tagsTask == nil else { return }
        state.tagsTask = Task { @MainActor [weak state] in
            var reading: Int = key
            while true {
                let tags: [String: [String]] = await readOffMain { () -> [String: [String]] in
                    tagsByPhoto(context: ModelContext(container))
                }
                guard !Task.isCancelled, let state else { return }
                state.sourceRevisions["tags"] = reading
                let moved: Set<String> = differing(tags, state.tags)
                state.tags = tags
                state.refresh(moved, budget: refreshBudget)
                scheduleSlices(state)
                if let wanted = state.tagsWanted, wanted != reading {
                    reading = wanted
                    continue
                }
                state.tagsTask = nil
                state.tagsWanted = nil
                return
            }
        }
    }

    /// Reads which chapters each photo is in off the main thread, and writes
    /// the entries of the photos that moved once it is read. One read at a
    /// time: when a newer save asked for another meanwhile, what was read
    /// is put in and the read runs again.
    private static func readMemberships(for state: State, key: Int, container: ModelContainer) {
        state.membershipsWanted = key
        state.membershipsContainer = container
        guard state.membershipsTask == nil else { return }
        state.membershipsTask = Task { @MainActor [weak state] in
            var reading: Int = key
            while true {
                let read: (memberships: [String: [String]], seconds: CFTimeInterval) = await readOffMain {
                    () -> (memberships: [String: [String]], seconds: CFTimeInterval) in
                    let started: CFTimeInterval = CACurrentMediaTime()
                    let memberships: [String: [String]] = chapterKeysByPhoto(context: ModelContext(container))
                    return (memberships, CACurrentMediaTime() - started)
                }
                guard !Task.isCancelled, let state else { return }
                #if DEBUG
                PageProbe.tally("search: chapter members read (off main)", seconds: read.seconds)
                #endif
                // Put in each read, so saves that keep coming faster than a
                // read never keep its result out.
                state.refresh(state.takeMemberships(read.memberships, key: reading), budget: refreshBudget)
                scheduleSlices(state)
                if let wanted = state.membershipsWanted, wanted != reading {
                    reading = wanted
                    continue
                }
                state.membershipsTask = nil
                state.membershipsWanted = nil
                return
            }
        }
    }

    /// Reads the slices in the background of the main thread: one slice
    /// within the budget the main thread's other jobs left in this pass
    /// (`MainThreadTurns`), then the next one in a later pass.
    private static func scheduleSlices(_ state: State) {
        guard state.sliceTask == nil, state.hasWork else { return }
        state.sliceTask = Task { @MainActor [weak state] in
            while !Task.isCancelled {
                // No store (it went away, as between unit tests): nothing
                // can be read, so the loop ends instead of polling.
                guard let current = state, current.hasWork, current.store != nil else { break }
                if current.pending.isEmpty && current.fullReadRequested {
                    let wait: CFTimeInterval = current.lastFullReadEnded + fullReadInterval - CACurrentMediaTime()
                    if wait > 0 {
                        try? await Task.sleep(for: .seconds(min(wait, 1)))
                        continue
                    }
                    await current.queueFullReadInBackground()
                    continue
                }
                // What is left of the main thread's shared budget, never more
                // than this index's own slice.
                let left: Double = await MainThreadTurns.waitForBudget()
                guard let reader = state, reader.hasWork, !Task.isCancelled else { break }
                reader.readPending(budget: min(sliceBudget, left))
                // The next slice starts in a later pass.
                try? await Task.sleep(for: .milliseconds(1))
            }
            state?.sliceTask = nil
        }
    }

    // MARK: Reading records

    private static func calendarKey(_ calendar: Calendar) -> Int {
        var hasher = Hasher()
        hasher.combine(calendar.identifier)
        hasher.combine(calendar.timeZone.identifier)
        hasher.combine(calendar.locale?.identifier)
        return hasher.finalize()
    }

    private static func revision(of entities: [String], in store: LibraryStore) -> Int {
        var hasher = Hasher()
        for entity in entities { hasher.combine(store.searchSourceRevision(of: entity)) }
        return hasher.finalize()
    }

    /// The keys whose values differ between two maps.
    fileprivate static func differing(_ new: [String: [String]], _ old: [String: [String]]) -> Set<String> {
        var keys = Set<String>()
        for (key, value) in new where old[key] != value { keys.insert(key) }
        for key in old.keys where new[key] == nil { keys.insert(key) }
        return keys
    }

    private static func placeAncestorsMap(in store: LibraryStore) -> [String: [String]] {
        var map: [String: [String]] = [:]
        let places = store.places
        map.reserveCapacity(places.count)
        for place in places {
            let names = PlaceDisplayName.allNames(of: place)
            if !names.isEmpty { map[place.id] = names }
        }
        return map
    }

    nonisolated private static func placeAncestorsMap(context: ModelContext) -> [String: [String]] {
        let places: [Place] = (try? context.fetch(FetchDescriptor<Place>())) ?? []
        var map: [String: [String]] = [:]
        map.reserveCapacity(places.count)
        for place in places {
            let names = PlaceDisplayName.allNames(of: place)
            if !names.isEmpty { map[place.id] = names }
        }
        return map
    }

    /// Computes the `YYYY-MM-DD` capture day key for date search: prefers
    /// `localDayKey` when it reflects the photo's real capture timezone (within
    /// 2 days of `effectiveCaptureDate`, or when no date exists), otherwise uses
    /// `effectiveCaptureDate` formatted in `calendar`.
    private static func resolvedSearchDayKey(
        localDayKey: String?,
        dateWasCorrected: Bool,
        effectiveCaptureDate: Date?,
        calendar: Calendar
    ) -> String? {
        let calDayKey: String? = effectiveCaptureDate.flatMap { date -> String? in
            let p = calendar.dateComponents([.year, .month, .day], from: date)
            guard let y = p.year, let m = p.month, let d = p.day else { return nil }
            return String(format: "%04d-%02d-%02d", y, m, d)
        }
        guard !dateWasCorrected, let localDayKey, SearchDateFilter.pack(dayKey: localDayKey) > 0 else {
            return calDayKey
        }
        guard let effectiveCaptureDate else { return localDayKey }
        let packedLocal = SearchDateFilter.pack(dayKey: localDayKey)
        let ly = Int(packedLocal / 10_000)
        let lm = Int((packedLocal / 100) % 100)
        let ld = Int(packedLocal % 100)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        if let localMidday = utc.date(from: DateComponents(year: ly, month: lm, day: ld, hour: 12)),
           abs(localMidday.timeIntervalSince(effectiveCaptureDate)) <= 48 * 3_600 {
            return localDayKey
        }
        return calDayKey
    }

    /// Date words derived from the photo's resolved capture day key.
    private static func perPhotoDateWords(searchDayKey: String?, effectiveCaptureDate: Date?, calendar: Calendar) -> [String] {
        let packed = SearchDateFilter.pack(dayKey: searchDayKey)
        if packed > 0 {
            let year = Int(packed / 10_000)
            let month = Int((packed / 100) % 100)
            let symbols = calendar.monthSymbols
            let monthName = (month >= 1 && month <= symbols.count) ? symbols[month - 1] : ""
            let padded = month < 10 ? "0\(month)" : "\(month)"
            return ["\(year)", "\(year)-\(padded)", "\(year)年\(month)月", "\(monthName) \(year)"]
        }
        return LibraryFilterEngine.dateWords(of: effectiveCaptureDate, calendar: calendar)
    }

    /// The same fields from the photo's replica record and its place names
    /// from the place table, which hold the same values read off the main
    /// thread (the tests compare the two).
    private static func fields(of record: PhotoRecord, names: PhotoPlaceNames, calendar: Calendar) -> Fields {
        var texts: [String] = [names.effective, names.display].compactMap { $0 }
        let dayKey = record.dayKey
        let searchDayKey = resolvedSearchDayKey(
            localDayKey: record.localDayKey,
            dateWasCorrected: record.dateWasCorrected,
            effectiveCaptureDate: record.effectiveCaptureDate,
            calendar: calendar
        )
        texts += perPhotoDateWords(searchDayKey: searchDayKey, effectiveCaptureDate: record.effectiveCaptureDate, calendar: calendar)
        var tripIDs: [String] = []
        if let tripID = record.tripID { tripIDs.append(tripID) }
        if let tripID = record.tripRelationID, tripID != record.tripID { tripIDs.append(tripID) }
        let trimmedOverride = record.placeOverrideName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Fields(
            texts: texts,
            dayKey: dayKey,
            searchDayKey: searchDayKey,
            tripIDs: tripIDs,
            placeNames: [names.named, names.effective, names.display].compactMap { $0 },
            placeID: record.placeID,
            hasPlaceOverride: trimmedOverride?.isEmpty == false,
            latitude: record.latitude,
            longitude: record.longitude,
            title: record.title.trimmingCharacters(in: .whitespacesAndNewlines),
            isVideo: record.kind == .video,
            isLivePhoto: record.kind == .live,
            isFavorite: record.isFavorite,
            hasWrittenMemory: record.hasWrittenMemory
        )
    }

    #if DEBUG
    /// Both ways of reading one photo, for the tests that hold them equal.
    static func fieldsMatch(_ item: MediaItem, _ record: PhotoRecord, names: PhotoPlaceNames, calendar: Calendar) -> Bool {
        fields(of: item, calendar: calendar) == fields(of: record, names: names, calendar: calendar)
    }

    static var photosFromReplica: Int { state?.photosFromReplica ?? 0 }
    #endif

    /// A photo's own fields: where it was taken and when.
    private static func fields(of item: MediaItem, calendar: Calendar) -> Fields {
        var texts: [String] = [item.effectivePlaceName, item.displayPlaceName].compactMap { $0 }
        let dayKey = PhotoNoteDay.key(for: item)
        let searchDayKey = resolvedSearchDayKey(
            localDayKey: item.localDayKey,
            dateWasCorrected: item.userCorrectedCaptureDateUTC != nil,
            effectiveCaptureDate: item.effectiveCaptureDate,
            calendar: calendar
        )
        texts += perPhotoDateWords(searchDayKey: searchDayKey, effectiveCaptureDate: item.effectiveCaptureDate, calendar: calendar)
        var tripIDs: [String] = []
        if let tripID = item.tripID { tripIDs.append(tripID) }
        if let tripID = item.trip?.id, tripID != item.tripID { tripIDs.append(tripID) }
        let trimmedOverride = item.placeOverrideName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Fields(
            texts: texts,
            dayKey: dayKey,
            searchDayKey: searchDayKey,
            tripIDs: tripIDs,
            placeNames: [item.namedPlace, item.effectivePlaceName, item.displayPlaceName].compactMap { $0 },
            placeID: item.place?.id,
            hasPlaceOverride: trimmedOverride?.isEmpty == false,
            latitude: item.latitude,
            longitude: item.longitude,
            title: item.title.trimmingCharacters(in: .whitespacesAndNewlines),
            isVideo: item.kind == .video,
            isLivePhoto: item.kind == .live,
            isFavorite: item.isFavorite,
            hasWrittenMemory: item.hasWrittenMemory
        )
    }

    nonisolated private static func memoryBlindBoxEntry(of memory: Memory) -> MemoryBlindBoxEntry? {
        guard let mediaID = memory.mediaID ?? memory.mediaItem?.id else { return nil }
        return MemoryBlindBoxEntry(
            id: memory.id,
            mediaID: mediaID,
            text: memory.text,
            isOwn: memory.isOwn,
            isSealed: memory.isSealedUntilBothWritten
        )
    }

    nonisolated private static func photoNoteBlindBoxEntry(of note: PhotoNote) -> PhotoNoteBlindBoxEntry {
        PhotoNoteBlindBoxEntry(
            id: note.id,
            mediaID: note.mediaID,
            text: note.text,
            isOwn: AuthorNames.isLocal(note.authorAccountID)
        )
    }

    nonisolated private static func voiceMemoryBlindBoxEntry(of voice: VoiceMemory) -> VoiceMemoryBlindBoxEntry? {
        guard let raw = voice.transcript, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return VoiceMemoryBlindBoxEntry(id: voice.id, mediaID: voice.mediaID, text: raw, isOwn: AuthorNames.isLocal(voice.authorAccountID))
    }

    /// The records one non-`Memory`/`PhotoNote` row gives, by key: a day or trip
    /// memory, comment or trip name gives one; a place note two when its
    /// stored key no longer matches its name. `Memory` and `PhotoNote` rows are
    /// handled through `MemoryBlindBoxTracker` so masked partner blind-box
    /// memories and their companion partner `PhotoNote`s never enter
    /// `WrittenTextIndex.Book` until the viewer saves an own memory or the author unseals them.
    nonisolated private static func records(of model: any PersistentModel) -> (id: String, records: [(String, WrittenTextIndex.Book.Record)])? {
        switch model {
        case let memory as CollectionMemory:
            let record: WrittenTextIndex.Book.Record
            switch memory.scope {
            case .day: record = .collection(id: memory.id, scope: .day, key: memory.scopeKey, text: memory.text)
            case .trip: record = .collection(id: memory.id, scope: .chapter, key: memory.scopeKey, text: memory.text)
            // Not written by the app; a photo's memory is a `Memory`.
            case .photo: record = .photo(id: memory.id, mediaID: memory.scopeKey, text: memory.text)
            }
            return (memory.id, [("CollectionMemory/\(memory.id)", record)])
        case let note as PlaceNote:
            var found: [(String, WrittenTextIndex.Book.Record)] = [("PlaceNote/\(note.id)", .place(placeName: note.placeName, text: note.text))]
            // Keyed by its stored key too, in case the name was corrected since.
            if note.placeKey != WrittenTextIndex.placeKey(for: note.placeName) {
                found.append(("PlaceNote/\(note.id)#key", .place(placeName: note.placeKey, text: note.text)))
            }
            return (note.id, found)
        case let comment as Comment:
            return (comment.id, [("Comment/\(comment.id)", .comment(memoryID: comment.memoryID, text: comment.text))])
        case let trip as Trip:
            return (trip.id, [("Trip/\(trip.id)", .tripName(tripID: trip.id, name: trip.effectiveName))])
        default:
            return nil
        }
    }

    /// Files what one row gives now in place of what it gave before.
    private static func fileRow(
        _ row: PersistentIdentifier,
        _ model: any PersistentModel,
        in state: State,
        dirtyBlindBoxMediaIDs: inout Set<String>,
        into changes: inout [String: WrittenTextIndex.Book.Record?]
    ) {
        if let memory = model as? Memory {
            state.rowsRead += 1
            state.memoryTracker.set(
                row: row,
                entry: Self.memoryBlindBoxEntry(of: memory),
                dirtyMediaIDs: &dirtyBlindBoxMediaIDs,
                into: &changes
            )
            state.rowIDs[row] = memory.id
            state.rowsByEntity[row.entityName, default: []].insert(row)
            return
        }
        if let note = model as? PhotoNote {
            state.rowsRead += 1
            state.memoryTracker.setPhotoNote(
                row: row,
                entry: Self.photoNoteBlindBoxEntry(of: note),
                dirtyMediaIDs: &dirtyBlindBoxMediaIDs,
                into: &changes
            )
            state.rowIDs[row] = note.id
            state.rowsByEntity[row.entityName, default: []].insert(row)
            return
        }
        if let voice = model as? VoiceMemory {
            state.rowsRead += 1
            state.memoryTracker.setVoiceMemory(row: row, entry: Self.voiceMemoryBlindBoxEntry(of: voice), dirtyMediaIDs: &dirtyBlindBoxMediaIDs, into: &changes)
            state.rowIDs[row] = voice.id; state.rowsByEntity[row.entityName, default: []].insert(row)
            return
        }
        guard let read = records(of: model) else { return }
        state.rowsRead += 1
        let newKeys: [String] = read.records.map(\.0)
        for key in state.recordKeysByRow[row] ?? [] where !newKeys.contains(key) { changes[key] = .some(nil) }
        for (key, record) in read.records { changes[key] = record }
        state.recordKeysByRow[row] = newKeys
        state.rowIDs[row] = read.id
        state.rowsByEntity[row.entityName, default: []].insert(row)
    }

    /// Takes out what a deleted row gave.
    private static func forget(
        _ row: PersistentIdentifier,
        in state: State,
        dirtyBlindBoxMediaIDs: inout Set<String>,
        into changes: inout [String: WrittenTextIndex.Book.Record?]
    ) {
        state.memoryTracker.set(row: row, entry: nil, dirtyMediaIDs: &dirtyBlindBoxMediaIDs, into: &changes)
        state.memoryTracker.setPhotoNote(row: row, entry: nil, dirtyMediaIDs: &dirtyBlindBoxMediaIDs, into: &changes)
        state.memoryTracker.setVoiceMemory(row: row, entry: nil, dirtyMediaIDs: &dirtyBlindBoxMediaIDs, into: &changes)
        for key in state.recordKeysByRow.removeValue(forKey: row) ?? [] { changes[key] = .some(nil) }
        state.rowIDs[row] = nil
        state.rowsByEntity[row.entityName]?.remove(row)
    }

    /// Reads every row of one kind of written record in `context`.
    nonisolated private static func fetchAllWritten(_ entity: String, context: ModelContext) -> [any PersistentModel] {
        switch entity {
        case String(describing: Memory.self): return (try? context.fetch(FetchDescriptor<Memory>())) ?? []
        case String(describing: PhotoNote.self): return (try? context.fetch(FetchDescriptor<PhotoNote>())) ?? []
        case voiceMemoryEntity: return (try? context.fetch(FetchDescriptor<VoiceMemory>())) ?? []
        case String(describing: CollectionMemory.self): return (try? context.fetch(FetchDescriptor<CollectionMemory>())) ?? []
        case String(describing: PlaceNote.self): return (try? context.fetch(FetchDescriptor<PlaceNote>())) ?? []
        case String(describing: Comment.self): return (try? context.fetch(FetchDescriptor<Comment>())) ?? []
        case String(describing: Trip.self): return (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        default: return []
        }
    }

    /// Reads every row of one kind of record again.
    private static func readAll(
        _ entity: String,
        state: State,
        context: ModelContext,
        dirtyBlindBoxMediaIDs: inout Set<String>,
        into changes: inout [String: WrittenTextIndex.Book.Record?]
    ) {
        let models: [any PersistentModel] = fetchAllWritten(entity, context: context)
        var gone: Set<PersistentIdentifier> = state.rowsByEntity[entity] ?? []
        for model in models {
            let row: PersistentIdentifier = model.persistentModelID
            gone.remove(row)
            fileRow(row, model, in: state, dirtyBlindBoxMediaIDs: &dirtyBlindBoxMediaIDs, into: &changes)
        }
        for row in gone { forget(row, in: state, dirtyBlindBoxMediaIDs: &dirtyBlindBoxMediaIDs, into: &changes) }
    }

    /// Reads the given rows of one kind of record again. A row read before
    /// is fetched by its id, which brings back what another context saved;
    /// a new one is looked up by its identifier.
    private static func readRows(
        _ entity: String,
        _ rows: [PersistentIdentifier],
        state: State,
        context: ModelContext,
        dirtyBlindBoxMediaIDs: inout Set<String>,
        into changes: inout [String: WrittenTextIndex.Book.Record?]
    ) {
        var known: [String: PersistentIdentifier] = [:]
        var found: [PersistentIdentifier: any PersistentModel] = [:]
        for row in rows {
            if let id = state.rowIDs[row] {
                known[id] = row
            } else {
                // Saved, so it is there; deleted rows never come here.
                let model: any PersistentModel = context.model(for: row)
                if !model.isDeleted { found[row] = model }
            }
        }
        let ids: [String] = Array(known.keys)
        let wanted: Set<PersistentIdentifier> = Set(known.values)
        for chunk in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
            let models: [any PersistentModel]
            switch entity {
            case String(describing: Memory.self): models = (try? context.fetch(FetchDescriptor<Memory>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
            case String(describing: PhotoNote.self): models = (try? context.fetch(FetchDescriptor<PhotoNote>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
            case voiceMemoryEntity: models = (try? context.fetch(FetchDescriptor<VoiceMemory>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
            case String(describing: CollectionMemory.self): models = (try? context.fetch(FetchDescriptor<CollectionMemory>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
            case String(describing: PlaceNote.self): models = (try? context.fetch(FetchDescriptor<PlaceNote>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
            case String(describing: Comment.self): models = (try? context.fetch(FetchDescriptor<Comment>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
            case String(describing: Trip.self): models = (try? context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { chunk.contains($0.id) }))) ?? []
            default: models = []
            }
            for model in models where wanted.contains(model.persistentModelID) {
                found[model.persistentModelID] = model
            }
        }
        for row in rows {
            if let model = found[row] {
                fileRow(row, model, in: state, dirtyBlindBoxMediaIDs: &dirtyBlindBoxMediaIDs, into: &changes)
            } else {
                // Saved, then gone before this read.
                forget(row, in: state, dirtyBlindBoxMediaIDs: &dirtyBlindBoxMediaIDs, into: &changes)
            }
        }
    }

    /// Each photo's tag names.
    nonisolated private static func tagsByPhoto(context: ModelContext) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for mediaTag in (try? context.fetch(FetchDescriptor<MediaTag>())) ?? [] {
            guard let mediaID = mediaTag.mediaID ?? mediaTag.mediaItem?.id, let name = mediaTag.tag?.displayName else { continue }
            result[mediaID, default: []].append(name)
        }
        for key in result.keys { result[key]?.sort() }
        return result
    }

    /// The chapters (that are not trips) each photo is in, by the id a
    /// chapter's memories are written under.
    nonisolated private static func chapterKeysByPhoto(context: ModelContext) -> [String: [String]] {
        let chapterKind: String = UserGroup.Kind.chapter.rawValue
        let groups: [UserGroup] = (try? context.fetch(FetchDescriptor<UserGroup>(predicate: #Predicate<UserGroup> { $0.kindRaw == chapterKind }))) ?? []
        guard !groups.isEmpty else { return [:] }
        var keyByGroupID: [String: String] = [:]
        for group in groups { keyByGroupID[group.id] = group.chapterPageID }
        // Only the chapters' own rows: the photo stacks are groups too, with
        // a row for every photo in a burst, and a fetch of every row read
        // them all on each save that touched any group.
        let groupIDs: [String] = Array(keyByGroupID.keys)
        let memberDescriptor = FetchDescriptor<UserGroupItem>(
            predicate: #Predicate<UserGroupItem> { groupIDs.contains($0.groupID) }
        )
        let members: [UserGroupItem] = (try? context.fetch(memberDescriptor)) ?? []
        var result: [String: [String]] = [:]
        for member in members where !member.excluded {
            guard let key = keyByGroupID[member.groupID] else { continue }
            result[member.mediaID, default: []].append(key)
        }
        for key in result.keys { result[key]?.sort() }
        return result
    }
}
