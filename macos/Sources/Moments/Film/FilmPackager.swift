import CoreGraphics
import Foundation
import MomentsCore
import SwiftData

/// Packs one chapter for a film run, from what the Chapters page already
/// shows: its days, places and photos as grouped there, what both people
/// wrote (through `MemoryBookCollector`), who is in each photo, and the
/// pictures. What may go is the owner's rule for chapter films (AGENTS.md,
/// Privacy); `FilmPackage` decides the layout and which photos get a clear copy.
enum FilmPackagerError: Error, Equatable, Sendable {
    case noReadablePhotos
}

enum FilmPackager {
    /// A known place (home, work) within this distance makes a route point private.
    static let privatePlaceMeters: Double = 2_000
    /// Named friends beside the two people, most photos first.
    static let friendLimit = 6
    /// Upper bound on photos packed into one chapter film request so large
    /// chapters (400–1,500+ photos) stay fast and memory-bounded.
    static let maxPackagePhotos = 400

    struct PackProgress: Equatable, Sendable {
        enum Phase: Equatable, Sendable {
            case thumbnails
            case clearCopies
        }

        var completed: Int
        var total: Int
        var phase: Phase
    }

    struct PhotoNoteSnapshot: Equatable, Sendable {
        var text: String
        var isOwn: Bool
        var status: PhotoNoteStatus
    }

    struct Prepared: Sendable {
        var input: FilmPackage.Input
        /// Where each photo's pictures are read from; never leaves the Mac.
        var sources: [String: MemoryBookImages.Source]
    }

    struct Packed: Sendable {
        var zip: Data
        var plan: FilmPackage.Plan
        /// Photos left out because not even a thumbnail could be made.
        var skipped: Int
    }

    // MARK: Words, days, places and people

    static let charactersReferenceID = "characters-reference"
    static let chapterGroupIDPrefix = "chapter."

    /// Resolves the chapter's real title from SwiftData so a partner's private
    /// chapter name can never leak into a film package, persisted film record, or
    /// the shared Film Relay. Fails closed (`nil`) whenever the chapter record is
    /// missing or unreadable, never falling back to a caller-supplied display title.
    static func realTitleForSharing(chapterID: String, container: ModelContainer) -> String? {
        let context = ModelContext(container)
        var tripDescriptor = FetchDescriptor<Trip>(predicate: #Predicate { $0.id == chapterID })
        tripDescriptor.fetchLimit = 1
        if let trip = try? context.fetch(tripDescriptor).first {
            return ChapterDisplayTitleResolver.realTitleForSharing(trip)
        }
        if chapterID.hasPrefix(chapterGroupIDPrefix) {
            let groupID = String(chapterID.dropFirst(chapterGroupIDPrefix.count))
            let chapterKind = UserGroup.Kind.chapter.rawValue
            var groupDescriptor = FetchDescriptor<UserGroup>(
                predicate: #Predicate { $0.id == groupID && $0.kindRaw == chapterKind }
            )
            groupDescriptor.fetchLimit = 1
            if let group = try? context.fetch(groupDescriptor).first {
                return group.name
            }
        }
        if chapterID == charactersReferenceID || chapterID == FilmDirector.charactersID {
            return String(localized: "Characters")
        }
        return nil
    }

    /// Reads the chapter on a context of its own. `isRelayOwner`: this Mac set
    /// up the relay, so its person is "A" in every film (the partner's "B").
    static func prepare(_ trip: TimelineTrip, title: String, kind: String, isRelayOwner: Bool, character: FilmJSON?,
                        container: ModelContainer, relations: PersonRelations = PeopleRelationStore.relations(),
                        knownPlaces: KnownPlaceBook = KnownPlaceStore.book(),
                        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled) throws -> Prepared {
        let sharingTitle = realTitleForSharing(chapterID: trip.id, container: container)
            ?? (kind == FilmJob.Kind.character.rawValue ? String(localized: "Characters") : "")
        let book = try MemoryBookCollector.book(
            trip, title: sharingTitle, startDate: nil, endDate: nil,
            container: container, ritualsEnabled: ritualsEnabled,
            voiceMemoriesEnabled: false
        )
        let context = ModelContext(container)
        let ids = book.document.days.flatMap { $0.photos.map(\.id) }
        let favourites = try favouriteIDs(ids, context: context)
        let peopleByPhoto = try personIDsByPhoto(ids, context: context)
        let notesByPhoto = try photoNotesByPhoto(ids, context: context)
        let names = try personNames(context: context)

        // Who the package names: the two people, then the friends seen most.
        let meID = relations.personID(for: .me)
        let partnerID = relations.personID(for: .partner)
        var counts: [String: Int] = [:]
        for personIDs in peopleByPhoto.values {
            for id in Set(personIDs) where id != meID && id != partnerID && names[id] != nil {
                counts[id, default: 0] += 1
            }
        }
        let friends = counts.filter { $0.value >= 2 }.sorted { ($0.value, names[$1.key] ?? "") > ($1.value, names[$0.key] ?? "") }.prefix(friendLimit)
        var keyOf: [String: String] = [:]
        if let meID { keyOf[meID] = FilmPackage.Role.me.rawValue }
        if let partnerID { keyOf[partnerID] = FilmPackage.Role.partner.rawValue }
        var people: [FilmPackage.Person] = [
            .init(key: FilmPackage.Role.me.rawValue, role: .me, label: isRelayOwner ? "A" : "B"),
            .init(key: FilmPackage.Role.partner.rawValue, role: .partner, label: isRelayOwner ? "B" : "A"),
        ]
        let reserved: Set<String> = [FilmPackage.Role.me.rawValue, FilmPackage.Role.partner.rawValue]
        for (offset, friend) in friends.enumerated() {
            guard let name = names[friend.key], !reserved.contains(name), !people.contains(where: { $0.key == name }) else { continue }
            keyOf[friend.key] = name
            let letter = String(UnicodeScalar(UInt8(67 + offset)))
            people.append(.init(key: name, role: .friend, label: letter))
        }
        let me = FilmPackage.Role.me.rawValue, partner = FilmPackage.Role.partner.rawValue
        let author: (Bool) -> String = { $0 ? me : partner }

        let routePoints = route(trip, knownPlaces: knownPlaces)
        let privatePlaces = Set(routePoints.filter(\.isPrivate).map(\.place))

        var days: [FilmPackage.Day] = []
        var photos: [FilmPackage.Photo] = []
        var memories: [FilmPackage.Memory] = []
        var placeNotes: [FilmPackage.PlaceNote] = []
        // Each day keeps the number the chapter's page gives it (on the
        // calendar, so the day after one without photos is still "Day 3");
        // days without a date come after the last.
        let numbers: [String: Int] = MemoryBookPlan.dayNumbers(book.document)
        var nextUndated: Int = (numbers.values.max() ?? 0) + 1
        for day in book.document.days {
            let number: Int
            if let numbered = numbers[day.id] {
                number = numbered
            } else {
                number = nextUndated
                nextUndated += 1
            }
            var places: [String] = []
            for photo in day.photos {
                let publicPlace: String? = photo.placeName.flatMap { name in
                    guard !name.isEmpty, !privatePlaces.contains(name) else { return nil }
                    return name
                }
                if let name = publicPlace, places.last != name { places.append(name) }
                let written = photo.memories.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                let photoNotes = (notesByPhoto[photo.id] ?? []).filter { note in
                    note.isOwn || !book.maskedPartnerPhotoIDs.contains(photo.id)
                }
                let extraNotes = supplementalPhotoNotes(
                    existingMemoryTexts: written.map(\.text),
                    notes: photoNotes
                )
                photos.append(FilmPackage.Photo(
                    sourceID: photo.id, day: number, takenAt: photo.date, place: publicPlace,
                    favorite: favourites.contains(photo.id),
                    people: (peopleByPhoto[photo.id] ?? []).compactMap { keyOf[$0] }.uniqued(),
                    memoryCount: written.count + extraNotes.count,
                    commentCount: written.reduce(0) { $0 + $1.comments.count }
                ))
                for memory in written {
                    memories.append(.init(scope: .photo(photo.id), by: author(memory.isOwn), text: memory.text,
                                          comments: memory.comments.map { .init(by: author($0.isOwn), text: $0.text) }))
                }
                for note in extraNotes {
                    memories.append(.init(scope: .photo(photo.id), by: author(note.isOwn), text: note.text))
                }
            }
            if let date = day.date { days.append(.init(day: number, date: date, places: places)) }
            for note in day.memories { memories.append(.init(scope: .day(number), by: author(note.isOwn), text: note.text)) }
            for note in day.placeNotes where !privatePlaces.contains(note.placeName) {
                placeNotes.append(.init(place: note.placeName, by: author(note.isOwn), text: note.text))
            }
        }
        for note in book.document.chapterMemories { memories.append(.init(scope: .chapter, by: author(note.isOwn), text: note.text)) }

        let input = FilmPackage.Input(
            title: sharingTitle, kind: kind,
            startDate: book.document.startDate, endDate: book.document.endDate,
            people: people, days: days, route: routePoints,
            photos: photos, memories: memories, placeNotes: placeNotes,
            character: character
        )
        return Prepared(input: input, sources: book.sources)
    }

    /// People besides the two who are in at least two of the chapter's
    /// photos, most first: who could be drawn as a character too.
    static func castCandidates(_ trip: TimelineTrip, container: ModelContainer, relations: PersonRelations) throws -> [String] {
        let context = ModelContext(container)
        let peopleByPhoto = try personIDsByPhoto(trip.orderedItems.map(\.id), context: context)
        let names = try personNames(context: context)
        let skipped: Set<String> = Set([relations.personID(for: .me), relations.personID(for: .partner)].compactMap { $0 })
        var counts: [String: Int] = [:]
        for personIDs in peopleByPhoto.values {
            for id in Set(personIDs) where !skipped.contains(id) && names[id] != nil { counts[id, default: 0] += 1 }
        }
        let reserved: Set<String> = [FilmPackage.Role.me.rawValue, FilmPackage.Role.partner.rawValue]
        return counts.filter { $0.value >= 2 }
            .sorted { ($0.value, names[$1.key] ?? "") > ($1.value, names[$0.key] ?? "") }
            .compactMap { names[$0.key] }
            .filter { !reserved.contains($0) }
            .uniqued()
            .prefix(friendLimit)
            .map { $0 }
    }

    /// Each named place in visiting order, at the middle of its photos;
    /// one near a known place (home, work) is private and stays home.
    static func route(_ trip: TimelineTrip, knownPlaces: KnownPlaceBook) -> [FilmPackage.RoutePoint] {
        trip.days.flatMap(\.places).compactMap { place in
            guard let name = place.name, !name.isEmpty else { return nil }
            let points = place.items.compactMap(\.coordinate)
            guard !points.isEmpty else { return nil }
            let centre = GeoPoint(latitude: points.map(\.latitude).reduce(0, +) / Double(points.count),
                                  longitude: points.map(\.longitude).reduce(0, +) / Double(points.count))
            let isPrivate = knownPlaces.places.contains { $0.centre.distance(to: centre) <= privatePlaceMeters }
            return FilmPackage.RoutePoint(place: name, latitude: centre.latitude, longitude: centre.longitude, isPrivate: isPrivate)
        }
    }

    /// Includes both this person's favorites and the partner's favorites so
    /// photos loved by either person rank higher for the chapter film.
    private static func favouriteIDs(_ ids: [String], context: ModelContext) throws -> Set<String> {
        var result: Set<String> = []
        for chunk in ids.chunked(400) {
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { chunk.contains($0.id) })
            for item in try context.fetch(descriptor) where item.favorites.contains(where: \.isFavorite) {
                result.insert(item.id)
            }
        }
        return result
    }

    private static func personIDsByPhoto(_ ids: [String], context: ModelContext) throws -> [String: [String]] {
        var result: [String: [String]] = [:]
        for chunk in ids.chunked(400) {
            var descriptor = FetchDescriptor<FaceObservation>(predicate: #Predicate { chunk.contains($0.mediaID) && $0.personID != nil })
            descriptor.propertiesToFetch = [\.mediaID, \.personID]
            for face in try context.fetch(descriptor) {
                if let person = face.personID { result[face.mediaID, default: []].append(person) }
            }
        }
        return result
    }

    /// Normalizes text for strict note-vs-memory deduplication (trimmed,
    /// collapsed internal whitespace, case-folded).
    static func normalizedNoteText(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    /// Selects unorganized `PhotoNote` entries that add information beyond the
    /// photo's authored `Memory` texts without ever duplicating lines.
    /// - When a photo has no authored `Memory`, any non-empty `PhotoNote` is
    ///   included (deduplicated against earlier notes) so AI-disabled users
    ///   never lose their photo notes in films.
    /// - When a photo already has `Memory` texts, only unorganized notes
    ///   (`status != .done`) whose normalized text is not already contained in
    ///   an existing `Memory` (or an earlier selected note) are included.
    static func supplementalPhotoNotes(
        existingMemoryTexts: [String],
        notes: [PhotoNoteSnapshot]
    ) -> [PhotoNoteSnapshot] {
        let existingNormalized = existingMemoryTexts
            .map(normalizedNoteText)
            .filter { !$0.isEmpty }
        let hasExistingMemories = !existingNormalized.isEmpty
        var accepted: [PhotoNoteSnapshot] = []
        var acceptedNormalized: [String] = []
        for note in notes {
            if hasExistingMemories && note.status == .done { continue }
            let trimmed = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normalized = normalizedNoteText(trimmed)
            guard !normalized.isEmpty else { continue }
            if existingNormalized.contains(where: { $0.contains(normalized) }) { continue }
            if acceptedNormalized.contains(where: { $0.contains(normalized) }) { continue }
            accepted.append(PhotoNoteSnapshot(text: trimmed, isOwn: note.isOwn, status: note.status))
            acceptedNormalized.append(normalized)
        }
        return accepted
    }

    /// Builds a reference `TimelineTrip` for redrawing characters from Settings
    /// (where no chapter page is open), prioritizing the chapter with the most
    /// photos featuring the two main people, else the largest chapter or recent photos.
    static func referenceTrip(
        container: ModelContainer,
        relations: PersonRelations = PeopleRelationStore.relations()
    ) throws -> (trip: TimelineTrip, title: String)? {
        let context = ModelContext(container)
        let mainIDs = Set([relations.personID(for: .me), relations.personID(for: .partner)].compactMap { $0 })
        let allItems = try context.fetch(FetchDescriptor<MediaItem>())
            .filter { $0.deletedAt == nil }
        guard !allItems.isEmpty else { return nil }
        let itemByID = Dictionary(uniqueKeysWithValues: allItems.map { ($0.id, $0) })

        var mainMediaIDs: Set<String> = []
        if !mainIDs.isEmpty {
            var faceDesc = FetchDescriptor<FaceObservation>(predicate: #Predicate { $0.personID != nil })
            faceDesc.propertiesToFetch = [\.mediaID, \.personID]
            for face in try context.fetch(faceDesc) {
                if let pid = face.personID, mainIDs.contains(pid) {
                    mainMediaIDs.insert(face.mediaID)
                }
            }
        }

        let trips = try context.fetch(FetchDescriptor<Trip>())
        var bestTrip: (trip: Trip, items: [MediaItem], score: Int)?
        for trip in trips {
            let live = trip.items.filter { $0.deletedAt == nil }
            guard !live.isEmpty else { continue }
            let mainCount = live.reduce(0) { $0 + (mainMediaIDs.contains($1.id) ? 1 : 0) }
            let score = mainCount * 10 + live.count
            if bestTrip == nil || score > bestTrip!.score {
                bestTrip = (trip, live, score)
            }
        }

        let calendar = Calendar.current
        if let best = bestTrip {
            let snapshots = best.items.map { TimelineItemSnapshot(item: $0) }
            let realTitle = ChapterDisplayTitleResolver.realTitleForSharing(best.trip)
            let source = TimelineSourceTrip(id: best.trip.id, name: realTitle, itemIDs: best.items.map(\.id))
            let doc = TimelineBuilder(calendar: calendar).build(items: snapshots, trips: [source])
            if let built = doc.trips.first(where: { $0.id == best.trip.id }) {
                return (built, realTitle)
            }
        }

        let prioritized = allItems
            .sorted { lhs, rhs in
                let lMain = mainMediaIDs.contains(lhs.id)
                let rMain = mainMediaIDs.contains(rhs.id)
                if lMain != rMain { return lMain }
                return (lhs.captureDate ?? .distantPast) > (rhs.captureDate ?? .distantPast)
            }
            .prefix(80)
        let picked = prioritized.compactMap { itemByID[$0.id] }
        guard !picked.isEmpty else { return nil }
        let syntheticID = Self.charactersReferenceID
        let title = String(localized: "Characters")
        let snapshots = picked.map { TimelineItemSnapshot(item: $0) }
        let source = TimelineSourceTrip(id: syntheticID, name: title, itemIDs: picked.map(\.id))
        let doc = TimelineBuilder(calendar: calendar).build(items: snapshots, trips: [source])
        guard let built = doc.trips.first(where: { $0.id == syntheticID }) else { return nil }
        return (built, title)
    }

    private static func photoNotesByPhoto(_ ids: [String], context: ModelContext) throws -> [String: [PhotoNoteSnapshot]] {
        var rawByMedia: [String: [PhotoNote]] = [:]
        for chunk in ids.chunked(400) {
            let descriptor = FetchDescriptor<PhotoNote>(predicate: #Predicate { chunk.contains($0.mediaID) })
            for note in try context.fetch(descriptor) {
                rawByMedia[note.mediaID, default: []].append(note)
            }
        }
        var result: [String: [PhotoNoteSnapshot]] = [:]
        for (mediaID, notes) in rawByMedia {
            let ordered = notes.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            result[mediaID] = ordered.map { note in
                PhotoNoteSnapshot(
                    text: note.text,
                    isOwn: AuthorNames.isLocal(note.authorAccountID),
                    status: note.status
                )
            }
        }
        return result
    }

    private static func personNames(context: ModelContext) throws -> [String: String] {
        var result: [String: String] = [:]
        for person in try context.fetch(FetchDescriptor<Person>()) where !person.hidden {
            if let name = person.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { result[person.id] = name }
        }
        return result
    }

    // MARK: Pictures

    /// Caps oversized chapters (e.g. 400+ photos) cleanly before thumbnail
    /// generation: keeps photos with memories, comments, or favorites first,
    /// then distributes remaining slots evenly across every day in order.
    static func capPhotos(_ photos: [FilmPackage.Photo], limit: Int = maxPackagePhotos) -> [FilmPackage.Photo] {
        guard limit > 0, photos.count > limit else { return photos }
        func priority(_ photo: FilmPackage.Photo) -> Int {
            let hasPeople = photo.people.contains(FilmPackage.Role.me.rawValue) || photo.people.contains(FilmPackage.Role.partner.rawValue)
            return min(photo.memoryCount, 2) * 8 + min(photo.commentCount, 3) * 2 + (photo.favorite ? 4 : 0) + (hasPeople ? 1 : 0)
        }
        var chosen: Set<String> = []
        let highSignal = photos.enumerated()
            .filter { priority($0.element) > 1 }
            .sorted { (priority($0.element), -$0.offset) > (priority($1.element), -$1.offset) }
        for (_, photo) in highSignal.prefix(limit * 3 / 4) {
            chosen.insert(photo.sourceID)
        }
        let remainingRoom = limit - chosen.count
        if remainingRoom > 0 {
            let rest = photos.filter { !chosen.contains($0.sourceID) }
            // Group leftovers by day so every day gets balanced representation.
            var byDay: [(day: Int, items: [FilmPackage.Photo])] = []
            for photo in rest {
                if let index = byDay.firstIndex(where: { $0.day == photo.day }) {
                    byDay[index].items.append(photo)
                } else {
                    byDay.append((photo.day, [photo]))
                }
            }
            var added = 0
            // First guarantee at least one photo per day if room permits.
            var perDayCursor: [Int: Int] = [:]
            for group in byDay where added < remainingRoom {
                let middle = group.items.count / 2
                chosen.insert(group.items[middle].sourceID)
                perDayCursor[group.day] = middle
                added += 1
            }
            // Spread any leftover slots evenly across remaining unchosen photos.
            if added < remainingRoom {
                let stillLeft = rest.filter { !chosen.contains($0.sourceID) }
                let needed = min(remainingRoom - added, stillLeft.count)
                if needed > 0 {
                    let step = Double(stillLeft.count) / Double(needed)
                    for index in 0..<needed {
                        let pick = min(stillLeft.count - 1, Int((Double(index) + 0.5) * step))
                        chosen.insert(stillLeft[pick].sourceID)
                    }
                }
            }
        }
        return photos.filter { chosen.contains($0.sourceID) }
    }

    /// A thumbnail for every photo (long side 512, or 384 for large chapters)
    /// and a clear copy (2048) for those `FilmPackage` picks, all re-encoded
    /// as JPEG with no metadata. A clear copy that is only in iCloud is
    /// fetched once at that size, never the original (AGENTS.md, People and
    /// iCloud).
    static func pack(
        _ prepared: Prepared,
        extra: [String: Data] = [:],
        onProgress: (@Sendable (PackProgress) -> Void)? = nil
    ) async throws -> Packed {
        try Task.checkCancellation()
        var input = prepared.input
        let hadPhotos = !input.photos.isEmpty
        let hasPrebuiltInputs = extra["script.json"] != nil || extra["source.zip"] != nil
        if !hadPhotos && !hasPrebuiltInputs {
            throw FilmPackagerError.noReadablePhotos
        }
        let capped = capPhotos(input.photos)
        let thumbSide = capped.count > 150 ? 384 : FilmPackage.thumbnailSide
        let thumbQuality: CGFloat = capped.count > 150 ? 0.72 : 0.8
        if !capped.isEmpty {
            onProgress?(PackProgress(completed: 0, total: capped.count, phase: .thumbnails))
        }
        let thumbnails = try await pictures(capped.map(\.sourceID), onStep: { done, total in
            onProgress?(PackProgress(completed: done, total: total, phase: .thumbnails))
        }) { id in
            guard let source = prepared.sources[id] else { return nil }
            return await thumbnail(source, maxPixelSize: thumbSide, quality: thumbQuality)
        }
        try Task.checkCancellation()
        let kept = capped.filter { thumbnails[$0.sourceID] != nil }
        if kept.isEmpty && (hadPhotos || !hasPrebuiltInputs) {
            throw FilmPackagerError.noReadablePhotos
        }
        let skipped = input.photos.count - kept.count
        input.photos = kept
        let plan = try FilmPackage.plan(input)
        if !plan.clearCopies.isEmpty {
            onProgress?(PackProgress(completed: 0, total: plan.clearCopies.count, phase: .clearCopies))
        }
        var clear = try await pictures(plan.clearCopies, onStep: { done, total in
            onProgress?(PackProgress(completed: done, total: total, phase: .clearCopies))
        }) { id in
            guard let source = prepared.sources[id] else { return nil }
            return await clearCopy(source)
        }
        try Task.checkCancellation()
        // Never leave a dangling `photos/large/pXXX.jpg` reference in chapter.json
        // when a clear copy could not be downloaded offline: fall back to its thumbnail.
        for id in plan.clearCopies where clear[id] == nil {
            if let thumb = thumbnails[id] {
                clear[id] = thumb
            }
        }
        let zip = try FilmPackage.zip(plan: plan, thumbnails: thumbnails, clear: clear, extra: extra)
        return Packed(zip: zip, plan: plan, skipped: skipped)
    }

    /// The clear copy a run asked for by its package name (`p012.jpg`).
    static func requestedCopy(_ name: String, plan: FilmPackage.Plan, sources: [String: MemoryBookImages.Source]) async -> Data? {
        let number = name.split(separator: ".").first.map(String.init) ?? name
        guard let id = plan.packageIDs.first(where: { $0.value == number })?.key, let source = sources[id] else { return nil }
        return await clearCopy(source)
    }

    static func thumbnail(_ source: MemoryBookImages.Source, maxPixelSize: Int = FilmPackage.thumbnailSide, quality: CGFloat = 0.8) async -> Data? {
        if let image = await ThumbnailCache.shared.image(for: source.thumbnail, width: maxPixelSize, height: maxPixelSize),
           let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return autoreleasepool {
                MemoryBookImages.jpeg(cgImage, maxPixelSize: maxPixelSize, quality: quality)
            }
        }
        let (image, _) = await MemoryBookImages.load(source)
        return image.flatMap { loaded in
            autoreleasepool {
                MemoryBookImages.jpeg(loaded, maxPixelSize: maxPixelSize, quality: quality)
            }
        }
    }

    static func clearCopy(_ source: MemoryBookImages.Source) async -> Data? {
        let side = FilmPackage.clearSide
        let (image, quality) = await MemoryBookImages.load(source)
        if let image, quality == .original || quality == .sharedPreview {
            return autoreleasepool {
                MemoryBookImages.jpeg(image, maxPixelSize: side, quality: 0.78)
            }
        }
        if source.original.photosLocalIdentifier != nil,
           let fetched = await PeopleImageLoader.load(source.original, allowDownload: true) {
            return autoreleasepool {
                MemoryBookImages.jpeg(fetched, maxPixelSize: side, quality: 0.78)
            }
        }
        return image.flatMap { loaded in
            autoreleasepool {
                MemoryBookImages.jpeg(loaded, maxPixelSize: side, quality: 0.78)
            }
        }
    }

    /// Makes pictures four at a time, supporting cooperative cancellation and
    /// reporting incremental completion progress.
    private static func pictures(
        _ ids: [String],
        onStep: (@Sendable (Int, Int) -> Void)? = nil,
        make: @escaping @Sendable (String) async -> Data?
    ) async throws -> [String: Data] {
        guard !ids.isEmpty else { return [:] }
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: (String, Data?).self) { group in
            var result: [String: Data] = [:]
            var next = 0
            var completed = 0
            let total = ids.count
            while next < min(4, total) {
                let id = ids[next]
                group.addTask {
                    try Task.checkCancellation()
                    return (id, await make(id))
                }
                next += 1
            }
            while let (id, data) = try await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    throw CancellationError()
                }
                if let data { result[id] = data }
                completed += 1
                onStep?(completed, total)
                if next < total {
                    let id = ids[next]
                    group.addTask {
                        try Task.checkCancellation()
                        return (id, await make(id))
                    }
                    next += 1
                }
            }
            return result
        }
    }
}

private extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min(count, $0 + size)]) }
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen: Set<Element> = []
        return filter { seen.insert($0).inserted }
    }
}
