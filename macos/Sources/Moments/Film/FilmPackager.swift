import CoreGraphics
import Foundation
import MomentsCore
import SwiftData

/// Packs one chapter for a film run, from what the Chapters page already
/// shows: its days, places and photos as grouped there, what both people
/// wrote (through `MemoryBookCollector`), who is in each photo, and the
/// pictures. What may go is the owner's rule for chapter films (AGENTS.md,
/// Privacy); `FilmPackage` decides the layout and which photos get a clear copy.
enum FilmPackager {
    /// A known place (home, work) within this distance makes a route point private.
    static let privatePlaceMeters: Double = 2_000
    /// Named friends beside the two people, most photos first.
    static let friendLimit = 6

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

    /// Reads the chapter on a context of its own. `isRelayOwner`: this Mac set
    /// up the relay, so its person is "A" in every film (the partner's "B").
    static func prepare(_ trip: TimelineTrip, title: String, kind: String, isRelayOwner: Bool, character: FilmJSON?,
                        container: ModelContainer, relations: PersonRelations = PeopleRelationStore.relations(),
                        knownPlaces: KnownPlaceBook = KnownPlaceStore.book()) throws -> Prepared {
        let book = try MemoryBookCollector.book(trip, title: title, startDate: nil, endDate: nil, container: container)
        let context = ModelContext(container)
        let ids = book.document.days.flatMap { $0.photos.map(\.id) }
        let favourites = try favouriteIDs(ids, context: context)
        let peopleByPhoto = try personIDsByPhoto(ids, context: context)
        let names = try personNames(context: context)

        // Who the package names: the two people, then the friends seen most.
        let meID = relations.personID(for: .me)
        let partnerID = relations.personID(for: .partner)
        var counts: [String: Int] = [:]
        for personIDs in peopleByPhoto.values { for id in personIDs where id != meID && id != partnerID && names[id] != nil { counts[id, default: 0] += 1 } }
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
                if let name = photo.placeName, !name.isEmpty, places.last != name { places.append(name) }
                let written = photo.memories.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                photos.append(FilmPackage.Photo(
                    sourceID: photo.id, day: number, takenAt: photo.date, place: photo.placeName,
                    favorite: favourites.contains(photo.id),
                    people: (peopleByPhoto[photo.id] ?? []).compactMap { keyOf[$0] }.uniqued(),
                    memoryCount: written.count,
                    commentCount: written.reduce(0) { $0 + $1.comments.count }
                ))
                for memory in written {
                    memories.append(.init(scope: .photo(photo.id), by: author(memory.isOwn), text: memory.text,
                                          comments: memory.comments.map { .init(by: author($0.isOwn), text: $0.text) }))
                }
            }
            if let date = day.date { days.append(.init(day: number, date: date, places: places)) }
            for note in day.memories { memories.append(.init(scope: .day(number), by: author(note.isOwn), text: note.text)) }
            for note in day.placeNotes { placeNotes.append(.init(place: note.placeName, by: author(note.isOwn), text: note.text)) }
        }
        for note in book.document.chapterMemories { memories.append(.init(scope: .chapter, by: author(note.isOwn), text: note.text)) }

        let input = FilmPackage.Input(
            title: title, kind: kind,
            startDate: book.document.startDate, endDate: book.document.endDate,
            people: people, days: days, route: route(trip, knownPlaces: knownPlaces),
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

    private static func favouriteIDs(_ ids: [String], context: ModelContext) throws -> Set<String> {
        var result: Set<String> = []
        for chunk in ids.chunked(400) {
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { chunk.contains($0.id) })
            for item in try context.fetch(descriptor) where item.isFavorite { result.insert(item.id) }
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

    private static func personNames(context: ModelContext) throws -> [String: String] {
        var result: [String: String] = [:]
        for person in try context.fetch(FetchDescriptor<Person>()) where !person.hidden {
            if let name = person.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { result[person.id] = name }
        }
        return result
    }

    // MARK: Pictures

    /// A thumbnail for every photo (long side 512) and a clear copy (2048)
    /// for those `FilmPackage` picks, all re-encoded as JPEG with no
    /// metadata. A clear copy that is only in iCloud is fetched once at
    /// that size, never the original (AGENTS.md, People and iCloud).
    static func pack(_ prepared: Prepared, extra: [String: Data] = [:]) async throws -> Packed {
        var input = prepared.input
        let thumbnails = await pictures(input.photos.map(\.sourceID)) { id in
            guard let source = prepared.sources[id] else { return nil }
            return await thumbnail(source)
        }
        let kept = input.photos.filter { thumbnails[$0.sourceID] != nil }
        let skipped = input.photos.count - kept.count
        input.photos = kept
        let plan = try FilmPackage.plan(input)
        let clear = await pictures(plan.clearCopies) { id in
            guard let source = prepared.sources[id] else { return nil }
            return await clearCopy(source)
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

    static func thumbnail(_ source: MemoryBookImages.Source) async -> Data? {
        let side = FilmPackage.thumbnailSide
        if let image = await ThumbnailCache.shared.image(for: source.thumbnail, width: side, height: side),
           let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return MemoryBookImages.jpeg(cgImage, maxPixelSize: side, quality: 0.8)
        }
        let (image, _) = await MemoryBookImages.load(source)
        return image.flatMap { MemoryBookImages.jpeg($0, maxPixelSize: side, quality: 0.8) }
    }

    static func clearCopy(_ source: MemoryBookImages.Source) async -> Data? {
        let side = FilmPackage.clearSide
        let (image, quality) = await MemoryBookImages.load(source)
        if let image, quality == .original || quality == .sharedPreview {
            return MemoryBookImages.jpeg(image, maxPixelSize: side)
        }
        if source.original.photosLocalIdentifier != nil,
           let fetched = await PeopleImageLoader.load(source.original, allowDownload: true) {
            return MemoryBookImages.jpeg(fetched, maxPixelSize: side)
        }
        return image.flatMap { MemoryBookImages.jpeg($0, maxPixelSize: side) }
    }

    /// Makes pictures four at a time.
    private static func pictures(_ ids: [String], make: @escaping @Sendable (String) async -> Data?) async -> [String: Data] {
        await withTaskGroup(of: (String, Data?).self) { group in
            var result: [String: Data] = [:]
            var next = 0
            while next < min(4, ids.count) {
                let id = ids[next]
                group.addTask { (id, await make(id)) }
                next += 1
            }
            while let (id, data) = await group.next() {
                if let data { result[id] = data }
                if next < ids.count {
                    let id = ids[next]
                    group.addTask { (id, await make(id)) }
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
