import Foundation
import MomentsCore

/// A value snapshot used by the timeline builder. Keeping SwiftData out of the
/// grouping layer makes the date and place rules deterministic in tests.
struct TimelineItemSnapshot: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let date: Date?
    let latitude: Double?
    let longitude: Double?
    let kindRaw: String
    let tripID: String?
    let placeHint: String?
    let memories: [TimelineMemorySnippet]
    /// The `yyyy-MM-dd` key day memories are stored under (see `PhotoNoteDay`).
    let dayKey: String?

    init(
        id: String,
        title: String = "",
        date: Date? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        kindRaw: String = MediaKind.photo.rawValue,
        tripID: String? = nil,
        placeHint: String? = nil,
        memories: [TimelineMemorySnippet] = [],
        dayKey: String? = nil
    ) {
        self.id = id
        self.title = title
        self.date = date
        self.latitude = latitude
        self.longitude = longitude
        self.kindRaw = kindRaw
        self.tripID = tripID
        self.placeHint = placeHint
        self.memories = memories
        self.dayKey = dayKey
    }

    init(item: MediaItem, placeHint: String? = nil) {
        self.init(item: item, placeHint: placeHint, memories: item.memories)
    }

    /// The same snapshot, with the photo's memories handed in: the pages group
    /// every `Memory` into one dictionary off the photo's own relationship,
    /// so a rebuild does not read one to-many relationship per photo.
    init(item: MediaItem, placeHint: String?, memories: [Memory]) {
        self.init(
            id: item.id,
            title: item.title,
            date: item.effectiveCaptureDate,
            latitude: item.latitude,
            longitude: item.longitude,
            kindRaw: item.kind.rawValue,
            tripID: item.tripID,
            placeHint: placeHint,
            memories: Self.snippets(for: item.id, memories: memories),
            dayKey: PhotoNoteDay.key(for: item)
        )
    }

    /// The same snapshot from the photo's record and its memories' records
    /// (the photo replica's), which any thread can read: each field as the
    /// model gives it (the tests hold the two equal).
    init(record: PhotoRecord, memories: [MemoryRecord]) {
        let lines: [MemoryLine] = memories.map { (memory: MemoryRecord) -> MemoryLine in
            MemoryLine(
                id: memory.id,
                createdAt: memory.createdAt,
                updatedAt: memory.updatedAt,
                text: memory.text,
                authorRaw: memory.authorRaw,
                isOwn: memory.isOwn,
                isSealedUntilBothWritten: memory.isSealedUntilBothWritten
            )
        }
        self.init(
            id: record.id,
            title: record.title,
            date: record.effectiveCaptureDate,
            latitude: record.latitude,
            longitude: record.longitude,
            kindRaw: record.kind.rawValue,
            tripID: record.tripID,
            placeHint: nil,
            memories: Self.snippets(for: record.id, lines: lines),
            dayKey: record.dayKey
        )
    }

    /// What a memory line is built from, from a model or a record alike.
    private struct MemoryLine {
        let id: String
        let createdAt: Date
        let updatedAt: Date
        let text: String
        let authorRaw: String
        let isOwn: Bool
        let isSealedUntilBothWritten: Bool
    }

    /// The memory lines under one photo, oldest first, as they have always
    /// been built. Their ids carry the photo's id and their place in the list.
    private static func snippets(for itemID: String, memories: [Memory]) -> [TimelineMemorySnippet] {
        let lines: [MemoryLine] = memories.map { (memory: Memory) -> MemoryLine in
            MemoryLine(
                id: memory.id,
                createdAt: memory.createdAt,
                updatedAt: memory.updatedAt,
                text: memory.text,
                authorRaw: memory.authorRaw,
                isOwn: memory.isOwn,
                isSealedUntilBothWritten: memory.isSealedUntilBothWritten
            )
        }
        return snippets(for: itemID, lines: lines)
    }

    private static func snippets(for itemID: String, lines: [MemoryLine]) -> [TimelineMemorySnippet] {
        // Oldest first, then by text; ties (a synced copy with the same
        // time and words) fall to the last edit and then the id, so the
        // order never depends on the order the memories were handed in.
        let sorted: [MemoryLine] = lines.sorted { (lhs: MemoryLine, rhs: MemoryLine) -> Bool in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            if lhs.text != rhs.text { return lhs.text < rhs.text }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
            return lhs.id < rhs.id
        }
        return sorted.enumerated().map { (index: Int, line: MemoryLine) -> TimelineMemorySnippet in
            TimelineMemorySnippet(
                id: "\(itemID)-memory-\(index)",
                text: line.text,
                authorRaw: line.authorRaw,
                isOwn: line.isOwn,
                memoryID: line.id,
                isSealedUntilBothWritten: line.isSealedUntilBothWritten
            )
        }
    }

    /// The same snapshot with a place label filled in, so the label can be
    /// looked up off the main actor while the snapshot stays a plain value.
    func withPlaceHint(_ placeHint: String?) -> TimelineItemSnapshot {
        TimelineItemSnapshot(
            id: id,
            title: title,
            date: date,
            latitude: latitude,
            longitude: longitude,
            kindRaw: kindRaw,
            tripID: tripID,
            placeHint: placeHint,
            memories: memories,
            dayKey: dayKey
        )
    }

    var coordinate: GeoPoint? {
        guard let latitude, let longitude,
              latitude.isFinite, longitude.isFinite else { return nil }
        return GeoPoint(latitude: latitude, longitude: longitude)
    }

    var photoStop: PhotoStop? {
        guard let date else { return nil }
        return PhotoStop(id: id, date: date, coordinate: coordinate)
    }

    /// Written memories whose text may be searched without spoiling a partner's
    /// sealed blind-box memory before this person saves an own memory.
    var searchableMemories: [TimelineMemorySnippet] {
        let written: [TimelineMemorySnippet] = memories.filter { (memory: TimelineMemorySnippet) -> Bool in
            !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let hasOwn: Bool = written.contains(where: \.isOwn)
        return written.filter { (memory: TimelineMemorySnippet) -> Bool in
            memory.isOwn || !memory.isSealedUntilBothWritten || hasOwn
        }
    }

    /// Whether `snippet` is a sealed partner blind-box memory that must stay
    /// masked on `surface` until this person saves a non-empty own memory.
    func isMasked(
        _ snippet: TimelineMemorySnippet,
        surface: MemoryDisplaySurface = .chapterRead,
        enabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> Bool {
        BlindBoxVisibility.shouldMask(snippet, among: memories, surface: surface, enabled: enabled)
    }

    /// Memories whose text may be read on `surface` without spoiling a partner's
    /// sealed blind-box memory. Returns `memories` unchanged when `enabled` is false.
    func unmaskedMemories(
        surface: MemoryDisplaySurface = .chapterRead,
        enabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> [TimelineMemorySnippet] {
        guard enabled else { return memories }
        return memories.filter { !isMasked($0, surface: surface, enabled: true) }
    }
}

struct TimelineMemorySnippet: Identifiable, Equatable, Sendable {
    /// The line's place under its photo (`<photo>-memory-<n>`).
    let id: String
    let text: String
    let authorRaw: String
    /// Written by the person using this Mac (see `Memory.isOwn`).
    var isOwn = true
    /// The memory's own id, for marks and links that name one memory.
    var memoryID = ""
    /// Blind-box flag: partner memory stays masked until this person also writes.
    var isSealedUntilBothWritten = false
}

struct TimelineSourceTrip: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let itemIDs: [String]
    let startDate: Date?
    let endDate: Date?

    init(
        id: String,
        name: String,
        itemIDs: [String] = [],
        startDate: Date? = nil,
        endDate: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.itemIDs = itemIDs
        self.startDate = startDate
        self.endDate = endDate
    }
}

struct TimelineDocument: Sendable {
    let trips: [TimelineTrip]

    var isEmpty: Bool { trips.allSatisfy { $0.days.isEmpty } }
}

struct TimelineTrip: Identifiable, Sendable {
    let id: String
    private(set) var name: String
    let days: [TimelineDay]
    /// The trip's own start, else its first photo's.
    let startDate: Date?
    /// The trip's own end when it has one; `endDate` falls back to the last photo.
    var plannedEndDate: Date? = nil

    /// Precomputed once when the trip is built (off the main thread in
    /// `TimelineBuilder`) so `TripShelfView`, `TripCoverCard` and
    /// `ChapterFootprints` read covers, stops, counts and membership in O(1)
    /// without re-flattening thousands of photos on the main thread.
    let itemCount: Int
    let datedDayCount: Int
    let placeCount: Int
    let cityNames: [String]
    let covers: [TimelineItemSnapshot]
    let routeStops: [TripRouteStop]
    let media: MediaCounts
    let itemIDSet: Set<String>
    private let latestPhotoDate: Date?

    init(
        id: String,
        name: String,
        days: [TimelineDay],
        startDate: Date?,
        plannedEndDate: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.days = days
        self.startDate = startDate
        self.plannedEndDate = plannedEndDate

        var totalItems = 0
        var datedDays = 0
        var distinctPlaceNames: Set<String> = []
        var seenCities: Set<String> = []
        var cities: [String] = []
        var routeOrder: [String] = []
        var routeSums: [String: (latitude: Double, longitude: Double, count: Int)] = [:]
        var videoTotal = 0
        var latestDate: Date?
        var idSet: Set<String> = []
        var photos: [TimelineItemSnapshot] = []
        var videos: [TimelineItemSnapshot] = []

        for day in days {
            if day.date != nil { datedDays += 1 }
            for event in day.events {
                guard case let .place(place) = event else { continue }
                if let placeName = place.name { distinctPlaceNames.insert(placeName) }
                if let cityName = place.cityName, seenCities.insert(cityName).inserted {
                    cities.append(cityName)
                }
                let stopName: String? = place.cityName ?? place.name
                let items: [TimelineItemSnapshot] = place.items
                totalItems += items.count
                for item in items {
                    idSet.insert(item.id)
                    if let date = item.date {
                        if let current = latestDate {
                            if current < date { latestDate = date }
                        } else {
                            latestDate = date
                        }
                    }
                    if item.kindRaw == MediaKind.video.rawValue {
                        videoTotal += 1
                        videos.append(item)
                    } else {
                        photos.append(item)
                    }
                    if let stopName, let coordinate = item.coordinate {
                        if routeSums[stopName] == nil { routeOrder.append(stopName) }
                        let sum = routeSums[stopName] ?? (0, 0, 0)
                        routeSums[stopName] = (sum.latitude + coordinate.latitude, sum.longitude + coordinate.longitude, sum.count + 1)
                    }
                }
            }
        }
        let finalLastPlace: [TimelineItemSnapshot] = days.last?.places.last?.items ?? []

        self.itemCount = totalItems
        self.datedDayCount = datedDays
        self.placeCount = distinctPlaceNames.count
        self.cityNames = cities
        self.media = MediaCounts(all: totalItems, videos: videoTotal)
        self.latestPhotoDate = latestDate
        self.itemIDSet = idSet
        self.routeStops = routeOrder.compactMap { (stopName: String) -> TripRouteStop? in
            guard let sum = routeSums[stopName], sum.count > 0 else { return nil }
            return TripRouteStop(
                name: stopName,
                latitude: sum.latitude / Double(sum.count),
                longitude: sum.longitude / Double(sum.count)
            )
        }

        // Up to three pictures for the card: first photo, one from the last
        // place visited (or the trip's last photo), and one from the middle.
        let pool: [TimelineItemSnapshot] = photos.count >= 2 ? photos : photos + videos
        if let first = pool.first {
            let lastPlaceIDs: Set<String> = Set(finalLastPlace.map(\.id))
            if let second = pool.last(where: { (item: TimelineItemSnapshot) -> Bool in item.id != first.id && lastPlaceIDs.contains(item.id) })
                ?? pool.last(where: { (item: TimelineItemSnapshot) -> Bool in item.id != first.id }) {
                let third: TimelineItemSnapshot?
                if pool.count > 2 {
                    let middle: Int = (pool.count - 2) / 2
                    third = pool.lazy.filter { (item: TimelineItemSnapshot) -> Bool in item.id != first.id && item.id != second.id }
                        .dropFirst(middle).first
                } else if pool.count == photos.count {
                    third = videos.isEmpty ? nil : videos[videos.count / 2]
                } else {
                    third = nil
                }
                self.covers = [first, second] + (third.map { [$0] } ?? [])
            } else {
                self.covers = [first]
            }
        } else {
            self.covers = []
        }
    }

    /// The same chapter under another name, without reading its photos again.
    func named(_ name: String) -> TimelineTrip {
        var copy = self
        copy.name = name
        return copy
    }

    /// True for the catch-all of photos that are in no trip.
    var isUnsorted: Bool { id == TimelineBuilder.unassignedTripID }

    /// Every photo in day and place order, the order the viewer pages through.
    var orderedItems: [TimelineItemSnapshot] {
        days.flatMap { $0.places.flatMap(\.items) }
    }

    /// O(1) membership check without flattening `orderedItems`.
    func containsItem(id: String) -> Bool {
        itemIDSet.contains(id)
    }

    /// True when at least two photos of this trip exist in `itemByID`,
    /// stopping immediately after finding the second match.
    func hasAtLeastTwoItems<Value>(in map: [String: Value]) -> Bool {
        var found = 0
        for day in days {
            for event in day.events {
                guard case let .place(place) = event else { continue }
                for item in place.items where map[item.id] != nil {
                    found += 1
                    if found >= 2 { return true }
                }
            }
        }
        return false
    }

    var endDate: Date? { plannedEndDate ?? latestPhotoDate }

    /// The first photo (not video) of the trip; a video only when there is nothing else.
    var cover: TimelineItemSnapshot? { covers.first }

    var videoCount: Int { media.videos }

    /// Its days on the calendar: its own dates (else its first and last
    /// photo's), taking in every day it has photos on. Every count of its
    /// days and every "Day 3", on the Mac and the iPhone, comes from here
    /// (see `ChapterDays`).
    func chapterDays(calendar: Calendar = .current) -> ChapterDays? {
        let photoDays: [Date] = days.compactMap(\.date)
        return ChapterDays(start: startDate, end: endDate, photoDays: photoDays, calendar: calendar)
    }
}

struct TimelineDay: Identifiable, Sendable {
    let id: String
    let date: Date?
    let events: [TimelineEvent]
    /// The key this day's memories are written under; `nil` for undated photos.
    var memoryKey: String? = nil

    var places: [TimelinePlace] {
        events.compactMap { event -> TimelinePlace? in
            if case let .place(place) = event { return place }
            return nil
        }
    }

    /// The day's photos and videos, counted apart.
    var media: MediaCounts {
        places.reduce(MediaCounts.zero) { (sum: MediaCounts, place: TimelinePlace) -> MediaCounts in sum + place.media }
    }
}

extension TimelineDay {
    /// The day with only the photos in `ids`, or `nil` when none are.
    func passing(_ ids: Set<String>) -> TimelineDay? {
        var kept: [TimelineEvent] = []
        var hasPhotos = false
        for event in events {
            switch event {
            case let .place(place):
                let items: [TimelineItemSnapshot] = place.items.filter { ids.contains($0.id) }
                guard !items.isEmpty else { continue }
                hasPhotos = true
                kept.append(.place(TimelinePlace(id: place.id, date: place.date, name: place.name, cityName: place.cityName, items: items)))
            case .travel:
                kept.append(event)
            }
        }
        guard hasPhotos else { return nil }
        // A journey shows only between places that are left.
        while case .some(.travel) = kept.first { kept.removeFirst() }
        while case .some(.travel) = kept.last { kept.removeLast() }
        return TimelineDay(id: id, date: date, events: kept, memoryKey: memoryKey)
    }
}

enum TimelineEvent: Identifiable, Sendable {
    case place(TimelinePlace)
    case travel(TimelineTravel)

    var id: String {
        switch self {
        case let .place(place): return place.id
        case let .travel(travel): return travel.id
        }
    }
}

struct TimelinePlace: Identifiable, Sendable {
    let id: String
    let date: Date?
    let name: String?
    let cityName: String?
    let items: [TimelineItemSnapshot]

    var itemIDs: [String] { items.map(\.id) }
    /// Photos and videos together; `media` counts them apart.
    var photoCount: Int { items.count }
    var media: MediaCounts {
        let videos: Int = items.reduce(0) { (sum: Int, item: TimelineItemSnapshot) -> Int in
            item.kindRaw == MediaKind.video.rawValue ? sum + 1 : sum
        }
        return MediaCounts(all: items.count, videos: videos)
    }
    var memoryCount: Int { items.reduce(0) { $0 + $1.memories.count } }
}

struct TimelineTravel: Identifiable, Sendable {
    let id: String
    let date: Date?
    let fromName: String?
    let toName: String?
    let distanceMeters: Double
    let fromStopID: String?
    let toStopID: String?
}

struct TripRouteStop: Equatable, Hashable, Sendable {
    let name: String
    let latitude: Double
    let longitude: Double
}

/// What the Chapters build hands back: the shelf's document and one built
/// entry per chapter.
struct ChaptersBuildResult: Sendable {
    let document: TimelineDocument
    let chapterDocs: [String: TimelineTrip]
}
