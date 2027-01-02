import Foundation
import MomentsCore
import SwiftData

/// Gathers what goes into a memory book, or into "Save Memories as Text",
/// from the library on a context of its own, so a big chapter or library
/// never holds up the window. Only words, dates and place names are read
/// into the export; where a photo can be read from stays with the images.
enum MemoryBookCollector {
    struct Book: Sendable {
        /// Everything, before the sheet's choices (see `MemoryBookPlan`).
        var document: MemoryBookDocument
        var sources: [String: MemoryBookImages.Source]
        /// The other person's photos that are only a shared preview here.
        var previewOnlyIDs: Set<String>
        /// Distinct geographical stops visited in this chapter, for a PDF
        /// vector route-map frontispiece.
        var routeStops: [TripRouteStop] = []
        /// Photos that currently carry a sealed partner blind-box memory excluded
        /// from export (used by `FilmPackager` to also withhold partner notes).
        var maskedPartnerPhotoIDs: Set<String> = []
        /// Only filled for a book to be printed (see `facts(on:container:)`).
        var facts = ChapterBookFacts()
    }

    /// Favourites and known faces, for the size of the photos in the PDF.
    /// Kept out of `book(…)`, which other exports use too.
    nonisolated static func facts(on sources: [String: MemoryBookImages.Source], container: ModelContainer) -> ChapterBookFacts {
        let context = ModelContext(container)
        var facts = ChapterBookFacts(faces: knownFaces(on: sources, context: context))
        for item in ((try? mediaItems(Array(sources.keys), context: context)) ?? [:]).values {
            for favorite in item.favorites where favorite.isFavorite {
                if AuthorNames.isLocal(favorite.accountID) { facts.ownFavorites.insert(item.id) } else { facts.partnerFavorites.insert(item.id) }
            }
        }
        return facts
    }

    /// True when `stops` contains at least two coordinates separated by more
    /// than ~50 m, so a vector route-map frontispiece is meaningful.
    static func hasDistinctRoute(_ stops: [TripRouteStop]) -> Bool {
        guard stops.count >= 2 else { return false }
        var distinct: [TripRouteStop] = []
        for stop in stops {
            let isDuplicate = distinct.contains { existing in
                abs(existing.latitude - stop.latitude) <= 0.0005
                    && abs(existing.longitude - stop.longitude) <= 0.0005
            }
            if !isDuplicate {
                distinct.append(stop)
                if distinct.count >= 2 { return true }
            }
        }
        return false
    }

    /// Resolves blank author or partner names from People tagged `.me` / `.partner`,
    /// preserving any explicitly filled name in `AuthorNames`.
    static func resolvedAuthorNames(
        myName: String,
        partnerName: String,
        container: ModelContainer,
        relations: PersonRelations = PeopleRelationStore.relations()
    ) -> (myName: String, partnerName: String) {
        var resolvedMy = myName.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedPartner = partnerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard resolvedMy.isEmpty || resolvedPartner.isEmpty else {
            return (resolvedMy, resolvedPartner)
        }
        let context = ModelContext(container)
        let people = (try? context.fetch(FetchDescriptor<Person>())) ?? []
        func taggedName(for role: PersonRelation.Role) -> String? {
            guard let personID = relations.personID(for: role),
                  let person = people.first(where: { $0.id == personID && !$0.hidden }) else {
                return nil
            }
            guard let rawName = person.name else { return nil }
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if resolvedMy.isEmpty, let meName = taggedName(for: .me) {
            resolvedMy = meName
        }
        if resolvedPartner.isEmpty, let sweetheartName = taggedName(for: .partner) {
            resolvedPartner = sweetheartName
        }
        return (resolvedMy, resolvedPartner)
    }

    /// Collapses burst stacks in `orderedIDs` to each stack's best
    /// representative (`stack.coverID`), while ALWAYS preserving every frame
    /// in `preservedIDs` (photos with written memories or favorites) so zero
    /// written memories or favorites are ever omitted from an export.
    static func collapseBurstIDs(
        _ orderedIDs: [String],
        stacks: PhotoStackIndex,
        preservedIDs: Set<String>
    ) -> [String] {
        guard !stacks.isEmpty else { return orderedIDs }
        let present = Set(orderedIDs)
        var membersByStack: [String: [String]] = [:]
        for id in orderedIDs {
            if let stackID = stacks.stackIDByMember[id] {
                membersByStack[stackID, default: []].append(id)
            }
        }
        var keep: Set<String> = []
        var handledStacks: Set<String> = []
        for id in orderedIDs {
            guard let stackID = stacks.stackIDByMember[id],
                  let stack = stacks.stacks[stackID],
                  let members = membersByStack[stackID],
                  members.count > 1 else {
                keep.insert(id)
                continue
            }
            guard handledStacks.insert(stackID).inserted else { continue }
            let preservedMembers = members.filter { preservedIDs.contains($0) }
            if !preservedMembers.isEmpty {
                keep.formUnion(preservedMembers)
            } else {
                let representative = present.contains(stack.coverID) ? stack.coverID : members[0]
                keep.insert(representative)
            }
        }
        return orderedIDs.filter { keep.contains($0) }
    }

    /// The chapter as the Chapters page shows it: its days and places as
    /// laid out there, with the memories, comments and notes of each. A place
    /// visited again and again passes its visits' days, so the book numbers
    /// its days as the page does.
    static func book(
        _ trip: TimelineTrip,
        title: String,
        startDate: Date?,
        endDate: Date?,
        visits: [ChapterDays] = [],
        container: ModelContainer,
        collapseBursts: Bool = true,
        stackAnalysis: [String: PhotoStackAnalysis] = [:],
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled,
        voiceMemoriesEnabled: Bool = VoiceMemoriesFlag.isEnabled
    ) throws -> Book {
        let context = ModelContext(container)
        let ids = trip.orderedItems.map(\.id)
        let items = try mediaItems(ids, context: context)
        let memories = items.values.flatMap {
            BlindBoxVisibility.unmaskedWrittenMemories(of: $0, surface: .detail, enabled: ritualsEnabled)
        }
        let maskedPartnerPhotoIDs: Set<String> = Set(items.values.compactMap { item in
            BlindBoxVisibility.hasMaskedPartnerMemory(on: item, surface: .detail, enabled: ritualsEnabled) ? item.id : nil
        })
        let voiceByMediaID: [String: [VoiceMemory]] = voiceMemoriesEnabled
            ? try voiceMemoriesByMediaID(Array(items.keys), context: context)
            : [:]
        let comments = try commentsByMemory(Set(memories.map(\.id)), context: context)
        let collection = try context.fetch(FetchDescriptor<CollectionMemory>())
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let placeNotes = Dictionary(grouping: try context.fetch(FetchDescriptor<PlaceNote>())
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }, by: \.placeKey)

        let stackIndex: PhotoStackIndex
        if collapseBursts {
            let stackKind = UserGroup.Kind.stack.rawValue
            let stackRecords = (try? context.fetch(FetchDescriptor<UserGroup>(predicate: #Predicate { $0.kindRaw == stackKind }))) ?? []
            let decisions = stackRecords.compactMap(PhotoStackModel.decision(of:))
            let stackPhotos: [StackPhoto] = items.values.compactMap { item in
                guard item.kind != .video, !item.isScreenshot else { return nil }
                let entry = stackAnalysis[item.id]
                return StackPhoto(
                    id: item.id,
                    captureDate: item.effectiveCaptureDate,
                    perceptualHash: StackPhoto.hash(fromHex: item.perceptualHash),
                    featurePrint: entry?.featurePrint,
                    visualClusterID: entry?.visualClusterID,
                    quality: entry?.quality
                )
            }
            stackIndex = PhotoStackDetector().detect(stackPhotos, decisions: decisions)
        } else {
            stackIndex = .empty
        }
        let preservedIDs: Set<String> = Set(items.values.compactMap { item in
            let hasMemory = !BlindBoxVisibility.unmaskedWrittenMemories(of: item, surface: .detail, enabled: ritualsEnabled).isEmpty
            let hasVoice = voiceMemoriesEnabled
                && !unmaskedVoiceTranscripts(for: item, voices: voiceByMediaID[item.id] ?? [], ritualsEnabled: ritualsEnabled).isEmpty
            let isFavorited = item.favorites.contains { $0.isFavorite }
            return (hasMemory || hasVoice || isFavorited) ? item.id : nil
        })
        let keptIDs: Set<String> = Set(collapseBurstIDs(ids, stacks: stackIndex, preservedIDs: preservedIDs))

        var sources: [String: MemoryBookImages.Source] = [:]
        var previewOnly: Set<String> = []
        // Always populate sources for every item so a manual/AI chapter cover
        // remains resolvable even if its burst collapsed to another frame.
        for item in items.values {
            let source = source(for: item)
            sources[item.id] = source
            if source.sharedPreview != nil, source.original.photosLocalIdentifier == nil, source.original.bookmarkData == nil {
                previewOnly.insert(item.id)
            }
        }

        var notedPlaces: Set<String> = []
        var placeNames: [String] = []
        var days: [MemoryBookDay] = []
        for day in trip.days {
            var bookDay = MemoryBookDay(id: day.id, dayKey: day.memoryKey, date: day.date)
            if let key = day.memoryKey {
                bookDay.memories = collection
                    .filter { $0.scope != .trip && $0.scopeKey == key }
                    .map { MemoryBookNote(text: $0.text, isOwn: AuthorNames.isLocal($0.authorAccountID)) }
            }
            for place in day.places {
                if let name = place.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    if !placeNames.contains(name) { placeNames.append(name) }
                    // A place visited on two days gets its note on the first.
                    let key = PlaceNote.key(for: name)
                    if notedPlaces.insert(key).inserted {
                        for note in placeNotes[key] ?? [] {
                            bookDay.placeNotes.append(MemoryBookPlaceNote(placeName: name, text: note.text, isOwn: AuthorNames.isLocal(note.authorAccountID)))
                        }
                    }
                }
                for snapshot in place.items {
                    guard keptIDs.contains(snapshot.id), let item = items[snapshot.id] else { continue }
                    var photoMemories = BlindBoxVisibility.unmaskedWrittenMemories(
                        of: item, surface: .detail, enabled: ritualsEnabled
                    ).map { memory in
                        MemoryBookMemory(text: memory.text, isOwn: memory.isOwn, comments: comments[memory.id] ?? [])
                    }
                    if voiceMemoriesEnabled, let voices = voiceByMediaID[item.id] {
                        photoMemories.append(contentsOf: unmaskedVoiceTranscripts(for: item, voices: voices, ritualsEnabled: ritualsEnabled))
                    }
                    bookDay.photos.append(MemoryBookPhoto(id: item.id, date: snapshot.date, placeName: place.name, memories: photoMemories))
                }
            }
            days.append(bookDay)
        }

        let chapterMemories = trip.isUnsorted ? [] : collection
            .filter { $0.scope == .trip && $0.scopeKey == trip.id }
            .map { MemoryBookNote(text: $0.text, isOwn: AuthorNames.isLocal($0.authorAccountID)) }
        let document = MemoryBookDocument(
            title: title,
            startDate: startDate ?? trip.startDate,
            endDate: endDate ?? trip.endDate,
            placeNames: Array(placeNames.prefix(5)),
            chapterMemories: chapterMemories,
            days: days,
            visits: visits
        )
        return Book(
            document: document,
            sources: sources,
            previewOnlyIDs: previewOnly,
            routeStops: trip.routeStops,
            maskedPartnerPhotoIDs: maskedPartnerPhotoIDs
        )
    }

    /// Everything both people wrote, for "Save Memories as Text". Each photo
    /// goes with its trip, else the earliest chapter it was added to.
    static func archive(
        container: ModelContainer,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled,
        voiceMemoriesEnabled: Bool = VoiceMemoriesFlag.isEnabled,
        partnerPrivateNames: PrivateChapterNameLedger? = nil,
        partnerSharedTripIDs: Set<String> = []
    ) throws -> MemoryArchive.Input {
        let context = ModelContext(container)
        let memories = try context.fetch(FetchDescriptor<Memory>())
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let comments = try commentsByMemory(Set(memories.map(\.id)), context: context)

        let trips = try context.fetch(FetchDescriptor<Trip>())
        let chapterRaw = UserGroup.Kind.chapter.rawValue
        let groups = try context.fetch(FetchDescriptor<UserGroup>(predicate: #Predicate { $0.kindRaw == chapterRaw }))
        var chapters: [String: MemoryArchive.Chapter] = [:]
        for trip in trips {
            let viewer: ChapterTitleViewer = (partnerSharedTripIDs.contains(trip.id) ? partnerPrivateNames.map(ChapterTitleViewer.partner) : nil) ?? .owner
            let title = ChapterDisplayTitleResolver.displayTitle(for: trip, viewer: viewer)
            chapters[trip.id] = MemoryArchive.Chapter(id: trip.id, title: title, startDate: trip.startDate, endDate: trip.endDate, dayKeys: dayKeys(from: trip.startDate, to: trip.endDate))
        }
        for group in groups {
            let info = group.chapterInfo
            chapters[group.id] = MemoryArchive.Chapter(id: group.id, title: group.name, startDate: info.startDate, endDate: info.endDate, dayKeys: dayKeys(from: info.startDate, to: info.endDate))
        }
        // The earliest chapter each photo is in, for photos in no trip.
        let groupIDs = Set(groups.map(\.id))
        var groupOfMedia: [String: String] = [:]
        if !groupIDs.isEmpty {
            let links = try context.fetch(FetchDescriptor<UserGroupItem>(predicate: #Predicate { !$0.excluded }))
            for link in links where groupIDs.contains(link.groupID) {
                if let current = groupOfMedia[link.mediaID], let a = chapters[current], let b = chapters[link.groupID],
                   !startsBefore(b.startDate, a.startDate) {
                    continue
                }
                groupOfMedia[link.mediaID] = link.groupID
            }
        }

        var photos: [String: MemoryArchive.Photo] = [:]
        for memory in memories {
            guard let item = memory.mediaItem, item.deletedAt == nil else { continue }
            guard !BlindBoxVisibility.shouldMask(
                memory,
                among: item.memories,
                surface: .detail,
                enabled: ritualsEnabled
            ) else { continue }
            let entry = MemoryBookMemory(text: memory.text, isOwn: memory.isOwn, comments: comments[memory.id] ?? [])
            if photos[item.id] != nil {
                photos[item.id]?.photo.memories.append(entry)
                continue
            }
            let chapterID = item.tripID.flatMap { chapters[$0] == nil ? nil : $0 } ?? groupOfMedia[item.id]
            let dayKey = PhotoNoteDay.key(for: item)
            if let chapterID, let dayKey { chapters[chapterID]?.dayKeys.insert(dayKey) }
            photos[item.id] = MemoryArchive.Photo(
                chapterID: chapterID,
                dayKey: dayKey,
                photo: MemoryBookPhoto(id: item.id, date: item.effectiveCaptureDate, placeName: item.namedPlace, memories: [entry])
            )
        }
        // Include raw / unorganized PhotoNote records that aren't already represented
        // verbatim in the photo's Memory text for the same author side.
        let photoNotes = try context.fetch(FetchDescriptor<PhotoNote>())
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        if !photoNotes.isEmpty {
            let noteItems = try mediaItems(Array(Set(photoNotes.map(\.mediaID))), context: context)
            for note in photoNotes {
                guard let item = noteItems[note.mediaID], item.deletedAt == nil else { continue }
                let trimmed = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let isOwn = AuthorNames.isLocal(note.authorAccountID)
                if !isOwn, BlindBoxVisibility.hasMaskedPartnerMemory(on: item, surface: .detail, enabled: ritualsEnabled) {
                    continue
                }
                if let existing = photos[item.id] {
                    let alreadyPresent = existing.photo.memories.contains { memory in
                        memory.isOwn == isOwn
                            && memory.text.trimmingCharacters(in: .whitespacesAndNewlines).contains(trimmed)
                    }
                    if !alreadyPresent {
                        photos[item.id]?.photo.memories.append(MemoryBookMemory(text: note.text, isOwn: isOwn))
                    }
                } else {
                    let chapterID = item.tripID.flatMap { chapters[$0] == nil ? nil : $0 } ?? groupOfMedia[item.id]
                    let dayKey = PhotoNoteDay.key(for: item)
                    if let chapterID, let dayKey { chapters[chapterID]?.dayKeys.insert(dayKey) }
                    photos[item.id] = MemoryArchive.Photo(
                        chapterID: chapterID,
                        dayKey: dayKey,
                        photo: MemoryBookPhoto(
                            id: item.id,
                            date: item.effectiveCaptureDate,
                            placeName: item.namedPlace,
                            memories: [MemoryBookMemory(text: note.text, isOwn: isOwn)]
                        )
                    )
                }
            }
        }
        if voiceMemoriesEnabled {
            let voices = try context.fetch(FetchDescriptor<VoiceMemory>())
                .filter { $0.transcript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
                .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            if !voices.isEmpty {
                let voiceItems = try mediaItems(Array(Set(voices.map(\.mediaID))), context: context)
                for (mediaID, group) in Dictionary(grouping: voices, by: \.mediaID) {
                    guard let item = voiceItems[mediaID], item.deletedAt == nil else { continue }
                    let entries = unmaskedVoiceTranscripts(for: item, voices: group, ritualsEnabled: ritualsEnabled)
                    guard !entries.isEmpty else { continue }
                    if photos[item.id] != nil {
                        photos[item.id]?.photo.memories.append(contentsOf: entries)
                    } else {
                        let chapterID = item.tripID.flatMap { chapters[$0] == nil ? nil : $0 } ?? groupOfMedia[item.id]
                        let dayKey = PhotoNoteDay.key(for: item)
                        if let chapterID, let dayKey { chapters[chapterID]?.dayKeys.insert(dayKey) }
                        photos[item.id] = MemoryArchive.Photo(
                            chapterID: chapterID, dayKey: dayKey,
                            photo: MemoryBookPhoto(id: item.id, date: item.effectiveCaptureDate, placeName: item.namedPlace, memories: entries)
                        )
                    }
                }
            }
        }
        let collection = try context.fetch(FetchDescriptor<CollectionMemory>())
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        var dayMemories: [String: [MemoryBookNote]] = [:]
        for record in collection {
            let note = MemoryBookNote(text: record.text, isOwn: AuthorNames.isLocal(record.authorAccountID))
            if record.scope == .trip {
                chapters[record.scopeKey]?.memories.append(note)
            } else {
                dayMemories[record.scopeKey, default: []].append(note)
            }
        }
        let placeNotes = try context.fetch(FetchDescriptor<PlaceNote>())
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { MemoryBookPlaceNote(placeName: $0.placeName, text: $0.text, isOwn: AuthorNames.isLocal($0.authorAccountID)) }

        var input = MemoryArchive.Input(
            chapters: Array(chapters.values),
            photos: photos.values.sorted { MemoryArchive.photoComesFirst($0.photo, $1.photo) },
            dayMemories: dayMemories.map { MemoryArchive.DayMemories(dayKey: $0.key, date: date(fromKey: $0.key), memories: $0.value) },
            placeNotes: placeNotes
        )
        try addOwnWordsWithoutPhoto(to: &input, context: context, voiceMemoriesEnabled: voiceMemoriesEnabled)
        return input
    }

    /// This person's own words whose photo or chapter is no longer in the
    /// library, so that no page shows them, for "Save Memories as Text" on
    /// both devices. They are in no chapter and have no date. Words already in
    /// the file are not repeated, and the other person's are left out. A photo
    /// in Recently Deleted is not gone: its words stay out like the photo.
    static func addOwnWordsWithoutPhoto(
        to input: inout MemoryArchive.Input,
        context: ModelContext,
        voiceMemoriesEnabled: Bool = VoiceMemoriesFlag.isEnabled
    ) throws {
        let memories: [Memory] = try context.fetch(FetchDescriptor<Memory>())
        let unlinked: [Memory] = memories.filter { $0.mediaItem == nil }
        let notes: [PhotoNote] = try context.fetch(FetchDescriptor<PhotoNote>())
        let voices: [VoiceMemory] = voiceMemoriesEnabled ? try context.fetch(FetchDescriptor<VoiceMemory>()) : []
        var mediaIDs = Set<String>(unlinked.compactMap(\.mediaID))
        mediaIDs.formUnion(notes.map(\.mediaID))
        mediaIDs.formUnion(voices.map(\.mediaID))
        let here: Set<String> = try mediaIDsInLibrary(Array(mediaIDs), context: context)

        // It takes only own words, and puts replies under their memory.
        var words = WordsKeptOnLeaving(photos: [], trips: [], names: PrivateChapterNameLedger())
        var shownMemoryIDs = Set<String>(memories.map(\.id))
        for memory in unlinked {
            guard let mediaID = memory.mediaID, !here.contains(mediaID) else { continue }
            words.add(memory)
            shownMemoryIDs.remove(memory.id)
        }
        for comment in try context.fetch(FetchDescriptor<Comment>()) where !shownMemoryIDs.contains(comment.memoryID) {
            words.add(comment)
        }
        for note in notes where !here.contains(note.mediaID) { words.add(note) }
        for voice in voices where !here.contains(voice.mediaID) { words.add(voice, sound: nil) }

        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let found: [MemoryArchive.Photo] = words.archive.photos.sorted { MemoryArchive.photoComesFirst($0.photo, $1.photo) }
        let inFile: [MemoryBookMemory] = input.photos.flatMap(\.photo.memories).filter(\.isOwn)
        // One with replies always stays, so that they keep what they answer.
        let answered: [MemoryBookMemory] = found.flatMap(\.photo.memories).filter { !$0.comments.isEmpty }
        let linesInFile: [MemoryBookNote] = (input.chapters.flatMap(\.memories) + input.dayMemories.flatMap(\.memories)).filter(\.isOwn)
        var written = Set<String>((inFile + answered).map { trimmed($0.text) })
        written.formUnion(linesInFile.map { trimmed($0.text) })
        for var entry in found {
            entry.photo.memories = entry.photo.memories.filter { (memory: MemoryBookMemory) -> Bool in
                !memory.comments.isEmpty || written.insert(trimmed(memory.text)).inserted
            }
            if !entry.photo.memories.isEmpty { input.photos.append(entry) }
        }

        // A line about a chapter that is gone, or that the file doesn't have as
        // it has no photos left (iPhone). Lines about a photo are drafts that
        // the iPhone's Recent page still shows.
        let chapterIDs = Set<String>(input.chapters.map(\.id))
        let lines: [MemoryBookNote] = try context.fetch(FetchDescriptor<CollectionMemory>())
            .filter { $0.scope == .trip && !chapterIDs.contains($0.scopeKey) && AuthorNames.isLocal($0.authorAccountID) }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            .filter { !trimmed($0.text).isEmpty && written.insert(trimmed($0.text)).inserted }
            .map { MemoryBookNote(text: $0.text, isOwn: true) }
        if !lines.isEmpty {
            input.dayMemories.append(MemoryArchive.DayMemories(dayKey: MemoryArchive.DayMemories.noDay, memories: lines))
        }
    }

    // MARK: Pieces

    /// Which of `ids` have a photo here, one in Recently Deleted included.
    private static func mediaIDsInLibrary(_ ids: [String], context: ModelContext) throws -> Set<String> {
        var result = Set<String>()
        for start in stride(from: 0, to: ids.count, by: 400) {
            let chunk = Array(ids[start..<min(ids.count, start + 400)])
            var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { chunk.contains($0.id) })
            descriptor.propertiesToFetch = [\.id]
            result.formUnion(try context.fetch(descriptor).map(\.id))
        }
        return result
    }

    static func source(for item: MediaItem) -> MemoryBookImages.Source {
        let ratio = item.width > 0 && item.height > 0 ? Double(item.width) / Double(item.height) : nil
        return MemoryBookImages.Source(
            id: item.id,
            original: PeopleMediaDescriptor(item),
            sharedPreview: SharedPreviewFiles.previewURL(for: item),
            thumbnail: ThumbnailSource(item: item),
            aspectRatio: ratio
        )
    }

    private static func mediaItems(_ ids: [String], context: ModelContext) throws -> [String: MediaItem] {
        var result: [String: MediaItem] = [:]
        var start = 0
        while start < ids.count {
            let chunk = Array(ids[start..<min(ids.count, start + 400)])
            start += 400
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { chunk.contains($0.id) })
            for item in try context.fetch(descriptor) where item.deletedAt == nil {
                result[item.id] = item
            }
        }
        return result
    }

    private static func voiceMemoriesByMediaID(_ ids: [String], context: ModelContext) throws -> [String: [VoiceMemory]] {
        guard !ids.isEmpty else { return [:] }
        var grouped: [String: [VoiceMemory]] = [:]
        for start in stride(from: 0, to: ids.count, by: 400) {
            let chunk = Array(ids[start..<min(ids.count, start + 400)])
            for voice in try context.fetch(FetchDescriptor<VoiceMemory>(predicate: #Predicate { chunk.contains($0.mediaID) })) {
                if voice.transcript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                    grouped[voice.mediaID, default: []].append(voice)
                }
            }
        }
        for key in grouped.keys { grouped[key]?.sort { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) } }
        return grouped
    }

    private static func unmaskedVoiceTranscripts(for item: MediaItem, voices: [VoiceMemory], ritualsEnabled: Bool) -> [MemoryBookMemory] {
        guard !voices.isEmpty else { return [] }
        let maskPartner = BlindBoxVisibility.hasMaskedPartnerMemory(on: item, surface: .detail, enabled: ritualsEnabled)
            || (!item.hasOwnWrittenMemory && item.writtenMemories.contains { !$0.isOwn && $0.isSealedUntilBothWritten })
        return voices.compactMap { voice in
            guard let trimmed = voice.transcript?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            let isOwn = AuthorNames.isLocal(voice.authorAccountID)
            return (!isOwn && maskPartner) ? nil : MemoryBookMemory(text: trimmed, isOwn: isOwn, isVoiceTranscript: true)
        }
    }

    /// Each memory's comments in reading order: a comment, then the answers
    /// to it, oldest first.
    static func commentsByMemory(_ memoryIDs: Set<String>, context: ModelContext) throws -> [String: [MemoryBookComment]] {
        guard !memoryIDs.isEmpty else { return [:] }
        return try commentsByMemory(memoryIDs) { ids in
            let descriptor = FetchDescriptor<Comment>(predicate: #Predicate { ids.contains($0.memoryID) })
            return try context.fetch(descriptor)
        }
    }

    /// Fetches comments for selected memories in bounded ID chunks. Keeping the
    /// fetch injectable makes the chunking contract directly testable without a
    /// persistent store or access to a user's library.
    static func commentsByMemory(
        _ memoryIDs: Set<String>,
        fetch: ([String]) throws -> [Comment]
    ) throws -> [String: [MemoryBookComment]] {
        guard !memoryIDs.isEmpty else { return [:] }
        var all: [Comment] = []
        let ids = Array(memoryIDs)
        for start in stride(from: 0, to: ids.count, by: 400) {
            let chunk = Array(ids[start..<min(ids.count, start + 400)])
            all.append(contentsOf: try fetch(chunk))
        }
        return orderedCommentsByMemory(all, memoryIDs: memoryIDs)
    }

    private static func orderedCommentsByMemory(
        _ all: [Comment], memoryIDs: Set<String>
    ) -> [String: [MemoryBookComment]] {
        let all = all.filter { memoryIDs.contains($0.memoryID) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var result: [String: [MemoryBookComment]] = [:]
        for (memoryID, comments) in Dictionary(grouping: all, by: \.memoryID) {
            let sorted = comments.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            let ids = Set(sorted.map(\.id))
            let children = Dictionary(grouping: sorted.filter { $0.parentCommentID.map(ids.contains) ?? false }, by: { $0.parentCommentID ?? "" })
            var ordered: [MemoryBookComment] = []
            var visited: Set<String> = []
            func visit(_ comment: Comment, depth: Int) {
                guard visited.insert(comment.id).inserted else { return }
                ordered.append(MemoryBookComment(text: comment.text, isOwn: AuthorNames.isLocal(comment.authorAccountID), depth: min(depth, 1)))
                for child in children[comment.id] ?? [] { visit(child, depth: depth + 1) }
            }
            for comment in sorted where !(comment.parentCommentID.map(ids.contains) ?? false) {
                visit(comment, depth: 0)
            }
            result[memoryID] = ordered
        }
        return result
    }

    /// Every day from `start` to `end`, as day memories are keyed.
    static func dayKeys(from start: Date?, to end: Date?) -> Set<String> {
        guard let start else { return [] }
        let calendar = Calendar.current
        let first = calendar.startOfDay(for: start)
        let last = calendar.startOfDay(for: end ?? start)
        let count = calendar.dateComponents([.day], from: first, to: last).day ?? 0
        // Guard only against corrupt extreme dates (>100 years) while removing
        // any artificial 400-day cap for multi-year chapters and long stays.
        let bounded = min(max(count, 0), 40_000)
        var keys: Set<String> = []
        keys.reserveCapacity(bounded + 1)
        for offset in 0...bounded {
            if let day = calendar.date(byAdding: .day, value: offset, to: first) {
                keys.insert(PhotoNoteDay.key(for: day, calendar: calendar))
            }
        }
        return keys
    }

    /// Noon on the day a `yyyy-MM-dd` key names, for showing it.
    static func date(fromKey key: String) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }

    /// The faces found earlier on photos that could fill a page.
    private nonisolated static func knownFaces(on sources: [String: MemoryBookImages.Source], context: ModelContext) -> [String: [CoverCrop.Rect]] {
        let ids = sources.values.filter { (0.55...0.90).contains($0.aspectRatio ?? 0) }.map(\.id).sorted()
        var faces: [String: [CoverCrop.Rect]] = [:]
        for start in stride(from: 0, to: ids.count, by: 400) {
            let chunk = Array(ids[start..<min(ids.count, start + 400)])
            var descriptor = FetchDescriptor<FaceObservation>(predicate: #Predicate { chunk.contains($0.mediaID) })
            descriptor.propertiesToFetch = [\.mediaID, \.rectX, \.rectY, \.rectWidth, \.rectHeight]
            for face in (try? context.fetch(descriptor)) ?? [] where face.rectWidth > 0 && face.rectHeight > 0 {
                // Stored as Vision gives them, from the bottom left.
                let box = CoverCrop.Rect(x: face.rectX, y: 1 - face.rectY - face.rectHeight, width: face.rectWidth, height: face.rectHeight)
                faces[face.mediaID, default: []].append(box)
            }
        }
        return faces
    }

    /// Shared off-main year recap collector reusing `YearRecapLoader` (`personIDs`, `isPartnerFavorite`, `countryCache`).
    nonisolated static func collectYearRecapData(
        year: Int, container: ModelContainer, couple: RecapCouplePeople = RecapCouplePeople(),
        myPhotoIDs: Set<String> = [], partnerPhotoIDs: Set<String> = [], coverIDs: Set<String> = [],
        myName: String = "", partnerName: String = "", calendar: Calendar = .autoupdatingCurrent,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled,
        voiceMemoriesEnabled: Bool = VoiceMemoriesFlag.isEnabled,
        snapshot preloaded: YearRecapLibrarySnapshot? = nil
    ) async -> YearRecapPDFData? {
        let snapshot: YearRecapLibrarySnapshot
        if let preloaded { snapshot = preloaded }
        else { snapshot = await YearRecapLoader.loadFromContainer(container: container, couple: couple, myPhotoIDs: myPhotoIDs, partnerPhotoIDs: partnerPhotoIDs, coverIDs: coverIDs, calendar: calendar, ritualsEnabled: ritualsEnabled) }
        let resolvedCouple = preloaded?.couple ?? couple
        await PhotoStackAnalysisStore.shared.loaded()
        let analysis = await PhotoStackAnalysisStore.shared.entries
        let work = Task.detached(priority: .userInitiated) { () -> YearRecapPDFData? in
            guard let recap = YearRecapBuilder.build(year: year, from: snapshot.moments, couple: resolvedCouple, calendar: calendar) else { return nil }
            let collections = SmartCollectionsBuilder.buildAll(from: snapshot.moments, couple: resolvedCouple, year: year, calendar: calendar)
            let yearMoments = snapshot.moments.filter { $0.isEligible && MemoryBookPDF.resolvedYear(of: $0, calendar: calendar) == year }
            let context = ModelContext(container), names = resolvedAuthorNames(myName: myName, partnerName: partnerName, container: container)
            let countries = Dictionary(uniqueKeysWithValues: yearMoments.compactMap { moment in
                moment.countryKey.map { (moment.id, $0) }
            })
            let ids = yearMoments.map(\.id)
            var itemsByID: [String: MediaItem] = [:]
            for start in stride(from: 0, to: ids.count, by: 400) {
                let chunk = Array(ids[start..<min(ids.count, start + 400)])
                for item in (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { chunk.contains($0.id) }))) ?? [] where item.deletedAt == nil { itemsByID[item.id] = item }
            }
            let memoryIDs = Set(itemsByID.values.flatMap { BlindBoxVisibility.unmaskedWrittenMemories(of: $0, surface: .detail, enabled: ritualsEnabled) }.map(\.id))
            let commentsByMemory = (try? commentsByMemory(memoryIDs, context: context)) ?? [:]
            let voiceByMediaID = voiceMemoriesEnabled ? ((try? voiceMemoriesByMediaID(Array(itemsByID.keys), context: context)) ?? [:]) : [:]
            var photosByID: [String: MemoryBookPhoto] = [:], sources: [String: MemoryBookImages.Source] = [:], tzOffsets: [String: Int] = [:], rawStops: [(Date, String, Double, Double)] = []
            var stacks: [StackPhoto] = [], burstAssets: [String: String] = [:], screenshots = Set<String>()
            for item in itemsByID.values {
                let subtypes = PhotosMediaSubtypes(rawValue: item.photosMediaSubtypesRaw ?? 0)
                if item.isScreenshot || subtypes.contains(.screenshot) {
                    screenshots.insert(item.id)
                } else if item.kind != .video {
                    let entry = analysis[item.id]
                    stacks.append(StackPhoto(
                        id: item.id, captureDate: item.effectiveCaptureDate,
                        perceptualHash: StackPhoto.hash(fromHex: item.perceptualHash),
                        featurePrint: entry?.featurePrint, visualClusterID: entry?.visualClusterID, quality: entry?.quality
                    ))
                    if subtypes.contains(.burst) { burstAssets[item.id] = item.photosLocalIdentifier }
                }
                var memories = BlindBoxVisibility.unmaskedWrittenMemories(of: item, surface: .detail, enabled: ritualsEnabled).map { MemoryBookMemory(text: $0.text, isOwn: $0.isOwn, comments: commentsByMemory[$0.id] ?? []) }
                if voiceMemoriesEnabled, let voices = voiceByMediaID[item.id] {
                    memories.append(contentsOf: unmaskedVoiceTranscripts(for: item, voices: voices, ritualsEnabled: ritualsEnabled))
                }
                let placeName = item.place.flatMap(PlaceDisplayName.preferredCityName(of:)) ?? item.namedPlace
                let captionPlace = MemoryBookPDF.annualPlace(
                    placeName, country: countries[item.id], latitude: item.latitude, longitude: item.longitude
                )
                photosByID[item.id] = MemoryBookPhoto(id: item.id, date: item.effectiveCaptureDate, placeName: captionPlace, memories: memories)
                sources[item.id] = source(for: item)
                if let offset = item.localTimeZoneOffsetMinutes { tzOffsets[item.id] = offset }
                if let lat = item.latitude, let lon = item.longitude, let placeName, let date = item.effectiveCaptureDate { rawStops.append((date, placeName, lat, lon)) }
            }
            var routeStops: [TripRouteStop] = [], seenCities: Set<String> = []
            for stop in rawStops.sorted(by: { $0.0 < $1.0 }) where seenCities.insert(stop.1.lowercased()).inserted {
                routeStops.append(TripRouteStop(name: stop.1, latitude: stop.2, longitude: stop.3))
                if routeStops.count >= 12 { break }
            }
            let burstIDs = burstAssets.isEmpty ? [:] : PhotoKitAssetSource.shared.burstIdentifiers(for: Array(burstAssets.values))
            let candidates = yearMoments.filter { sources[$0.id] != nil && !screenshots.contains($0.id) }
            let policy = YearRecapPDFPolicy.default
            guard let selection = await AnnualAlbumSelection.inspected(
                candidates, stacks: stacks, bursts: burstAssets.compactMapValues { burstIDs[$0] },
                couple: resolvedCouple, calendar: calendar, cover: recap.coverPhotoID,
                collections: collections.map(\.photoIDs), monthLimit: policy.maxPhotosPerMonth,
                collectionLimit: policy.maxPhotosPerCollection, inspect: { id in
                    guard let source = sources[id]?.thumbnail, source.hasOriginal,
                          let image = await ThumbnailCache.shared.lookImage(
                            for: source, width: ChapterCoverRunner.lookWidth, height: ChapterCoverRunner.lookHeight
                          ), !Task.isCancelled else { return nil }
                    return await VisionLane.run { ChapterCoverLooks.look(at: image) }
                }
            ) else { return nil }
            return YearRecapPDFData(year: year, recap: recap, moments: yearMoments, collections: collections, photosByID: photosByID, sources: sources, photoTimeZoneOffsets: tzOffsets, routeStops: routeStops, myName: names.myName, partnerName: names.partnerName, selection: selection, faces: knownFaces(on: sources, context: context))
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    private static func startsBefore(_ lhs: Date?, _ rhs: Date?) -> Bool {
        switch (lhs, rhs) {
        case let (left?, right?): return left < right
        case (.some, nil): return true
        default: return false
        }
    }
}
