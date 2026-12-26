// high-risk: privacy: reads the chapter whose facts and small pictures are sent to the person's AI
import CoreGraphics
import Foundation
import MomentsCore
import SwiftData

/// Reads one chapter from the store for a drawn film, and makes its small
/// pictures. What of it may be sent is decided in `DrawnFilmPacket`, not
/// here. Letters (`TimeCapsule`), daily moments, voice memories, place notes
/// and notes not organized yet are never read.
enum DrawnFilmGathering {
    struct Chapter: Sendable {
        var source: DrawnFilmSource
        /// Where each photo's thumbnail is read from; stays on the device.
        var thumbnails: [String: ThumbnailSource]
    }

    struct Packed: Sendable {
        var packet: DrawnFilmPacket
        /// One for each of the packet's photos, by code.
        var pictures: [String: DrawnFilmPicture]
        /// Why there is no photo in it; nil when there is one.
        var obstacle: DrawnFilmObstacle?
    }

    /// Photos tried in vain before the film does with the pictures it has.
    static let unreadableLimit = 48

    /// Reads the chapter on a context of its own. `isShared`: this chapter is
    /// in the share right now; pass false while that is not known.
    /// `knownPlaces` is nil when the person's own places cannot be read, or
    /// were never kept on this device: any town may be theirs, so none is named.
    static func chapter(
        _ trip: TimelineTrip,
        isShared: Bool,
        container: ModelContainer,
        relations: PersonRelations = PeopleRelationStore.relations(),
        knownPlaces: KnownPlaceBook? = ownPlaces()
    ) throws -> Chapter {
        let context = ModelContext(container)
        let ids: [String] = trip.orderedItems.map(\.id)
        var items: [String: MediaItem] = [:]
        var faces: [String: [String]] = [:]
        for start in stride(from: 0, to: ids.count, by: 400) {
            let chunk: [String] = Array(ids[start..<min(ids.count, start + 400)])
            for item in try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { chunk.contains($0.id) })) {
                items[item.id] = item
            }
            var named = FetchDescriptor<FaceObservation>(predicate: #Predicate { chunk.contains($0.mediaID) && $0.personID != nil })
            // Who is in the photo and nothing else: not the face crop or the embedding.
            named.propertiesToFetch = [\.mediaID, \.personID]
            for face in try context.fetch(named) {
                if let person = face.personID { faces[face.mediaID, default: []].append(person) }
            }
        }
        let people: [String: DrawnFilmSource.Who] = try who(context: context, relations: relations)
        let written: [Memory] = items.values.flatMap(\.writtenMemories)
        let replies: [String: [MemoryBookComment]] = try MemoryBookCollector.commentsByMemory(Set(written.map(\.id)), context: context)

        var photos: [DrawnFilmSource.Photo] = []
        var thumbnails: [String: ThumbnailSource] = [:]
        for id in ids {
            guard let item = items[id] else { continue }
            thumbnails[id] = ThumbnailSource(item: item)
            var coordinate: GeoPoint?
            if let latitude = item.latitude, let longitude = item.longitude {
                coordinate = GeoPoint(latitude: latitude, longitude: longitude)
            }
            let words: [DrawnFilmSource.Words] = item.writtenMemories.map { (memory: Memory) -> DrawnFilmSource.Words in
                DrawnFilmSource.Words(
                    isOwn: memory.isOwn, text: memory.text, opensTogether: memory.isSealedUntilBothWritten,
                    replies: (replies[memory.id] ?? []).map { DrawnFilmSource.Reply(isOwn: $0.isOwn, text: $0.text) }
                )
            }
            photos.append(DrawnFilmSource.Photo(
                id: id,
                isOwn: SyncModelCoding.isOwnPhoto(item),
                isDeleted: item.deletedAt != nil,
                // A copy of somebody else's daily moment is not a photo of the two.
                isPicture: item.kind != .video && !item.isScreenshot && item.dailySourceJSON == nil,
                dayKey: PhotoNoteDay.key(for: item),
                takenAt: item.effectiveCaptureDate,
                coordinate: coordinate,
                town: knownPlaces == nil ? nil : item.place.flatMap(town(of:)),
                isFavorite: item.favorites.contains(where: \.isFavorite),
                people: (faces[id] ?? []).compactMap { people[$0] },
                words: words
            ))
        }

        let days: Set<String> = Set(trip.days.compactMap(\.memoryKey))
        var dayWords: [(day: String, words: DrawnFilmSource.Words)] = []
        var chapterWords: [DrawnFilmSource.Words] = []
        let collected: [CollectionMemory] = try context.fetch(FetchDescriptor<CollectionMemory>()).sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        for memory in collected {
            let words = DrawnFilmSource.Words(isOwn: AuthorNames.isLocal(memory.authorAccountID), text: memory.text)
            if memory.scope == .trip {
                if memory.scopeKey == trip.id, !trip.isUnsorted { chapterWords.append(words) }
            } else if days.contains(memory.scopeKey) {
                dayWords.append((memory.scopeKey, words))
            }
        }
        let title: DrawnFilmSource.Words? = try typedTitle(of: trip.id, context: context)
        let source = DrawnFilmSource(
            title: title?.text ?? "", titleIsOwn: title?.isOwn ?? true, isShared: isShared, photos: photos,
            dayWords: dayWords, chapterWords: chapterWords, ownPlaces: knownPlaces?.coordinates ?? []
        )
        return Chapter(source: source, thumbnails: thumbnails)
    }

    /// The small pictures a film is drawn from: what this device has, or what
    /// comes from the person's own iCloud within `patience`, for all together.
    static func thumbnails(patience: Duration = .seconds(20), cache: ThumbnailCache? = nil) -> @Sendable (ThumbnailSource) async -> CGImage? {
        let end: ContinuousClock.Instant = .now + patience
        return { (source: ThumbnailSource) async -> CGImage? in
            let pixels: Int = DrawnFilmPacket.maximumPixels
            var thumbnails: ThumbnailCache? = cache
            if thumbnails == nil { thumbnails = await ThumbnailCache.shared }
            return await thumbnails?.filmImage(for: source, width: pixels, height: pixels, patience: end - .now)
        }
    }

    /// The packet with its pictures. A photo that cannot be read gives its
    /// place to the next best one. `keeping`: the codes of a film already begun.
    static func pack(
        _ chapter: Chapter,
        keeping known: [String: String]? = nil,
        thumbnail: @escaping @Sendable (ThumbnailSource) async -> CGImage? = thumbnails()
    ) async throws -> Packed {
        var made: [String: DrawnFilmPicture] = [:]
        var unreadable: Set<String> = []
        while true {
            let packet = DrawnFilmPacket.make(chapter.source, unreadable: unreadable, keeping: known)
            let missing: [String] = packet.photoIDs.values.filter { made[$0] == nil }.sorted()
            if unreadable.count < unreadableLimit {
                // At most twelve, together: each may have to come from iCloud.
                await withTaskGroup(of: (id: String, picture: DrawnFilmPicture?).self) { group in
                    for id in missing {
                        guard let source = chapter.thumbnails[id] else { continue }
                        group.addTask {
                            guard let image = await thumbnail(source),
                                  let jpeg = ChapterCoverLooks.jpeg(image, maximumPixels: DrawnFilmPacket.maximumPixels) else { return (id, nil) }
                            return (id, DrawnFilmPicture(cleaning: jpeg))
                        }
                    }
                    for await one in group { made[one.id] = one.picture }
                }
            }
            try Task.checkCancellation()
            unreadable.formUnion(missing.filter { made[$0] == nil })
            if missing.allSatisfy({ made[$0] != nil }) {
                return Packed(
                    packet: packet, pictures: packet.photoIDs.compactMapValues { made[$0] },
                    obstacle: packet.facts.photos.isEmpty ? chapter.source.obstacle : nil
                )
            }
            if unreadable.count >= unreadableLimit {
                unreadable = Set(chapter.source.photos.map(\.id)).subtracting(made.keys)
            }
        }
    }

    /// The same pictures for the chapter as it is now: a photo that left it
    /// leaves the packet, and one without a picture does not join.
    static func packed(_ chapter: Chapter, from before: Packed, keeping known: [String: String]?) -> Packed {
        var made: [String: DrawnFilmPicture] = [:]
        for (code, id) in before.packet.photoIDs { made[id] = before.pictures[code] }
        let without: Set<String> = Set(chapter.source.photos.map(\.id)).subtracting(made.keys)
        let packet = DrawnFilmPacket.make(chapter.source, unreadable: without, keeping: known)
        return Packed(
            packet: packet, pictures: packet.photoIDs.compactMapValues { made[$0] },
            obstacle: packet.facts.photos.isEmpty ? chapter.source.obstacle : nil
        )
    }

    // MARK: Pieces

    /// The person's own places; nil when nothing readable is kept, which
    /// `KnownPlaceStore.book` would give as "no places".
    static func ownPlaces(defaults: any DecisionStore = TripAssignmentLocks.store) -> KnownPlaceBook? {
        guard let kept = defaults.string(forKey: KnownPlaceStore.key) else { return nil }
        return try? JSONDecoder().decode(KnownPlaceBook.self, from: Data(kept.utf8))
    }

    /// The chapter's shared name when somebody typed it, never the private one
    /// this person gave a chapter of the partner's. A name the app made is not
    /// sent: it holds the town or even the spot (`TripNaming`,
    /// `EventSuggestions.name`), also around home. A chapter the app made from
    /// an event does not record whether its name was typed, so it has none here.
    private static func typedTitle(of id: String, context: ModelContext) throws -> DrawnFilmSource.Words? {
        guard let trip = try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })).first,
              let typed = trip.overrideName?.trimmingCharacters(in: .whitespacesAndNewlines), !typed.isEmpty else { return nil }
        // One nobody signed may be the partner's, also long after sharing ended.
        let isOwn: Bool = trip.updatedBy != nil && AuthorNames.isLocal(trip.updatedBy)
        return DrawnFilmSource.Words(isOwn: isOwn, text: typed)
    }

    /// The town a place is in, by the name the import looked up: not the
    /// spot or the area, and not a name the person gave it.
    private static func town(of place: Place) -> String? {
        var current: Place? = place
        for _ in 0..<4 {
            guard let candidate = current else { return nil }
            if candidate.kind == .city { return PlaceDisplayName.ownName(name: candidate.name, placeID: candidate.id, correctedName: nil) }
            current = candidate.parent
        }
        return nil
    }

    /// The two people, and the friends with a name, by person id.
    private static func who(context: ModelContext, relations: PersonRelations) throws -> [String: DrawnFilmSource.Who] {
        var result: [String: DrawnFilmSource.Who] = [:]
        for person in try context.fetch(FetchDescriptor<Person>()) where !person.hidden {
            if let name = person.name { result[person.id] = .friend(id: person.id, name: name) }
        }
        if let me = relations.personID(for: .me) { result[me] = .me }
        if let partner = relations.personID(for: .partner) { result[partner] = .partner }
        return result
    }
}
