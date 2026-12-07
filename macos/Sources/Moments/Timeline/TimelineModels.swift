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
            MemoryLine(id: memory.id, createdAt: memory.createdAt, updatedAt: memory.updatedAt, text: memory.text, authorRaw: memory.authorRaw, isOwn: memory.isOwn)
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
    }

    /// The memory lines under one photo, oldest first, as they have always
    /// been built. Their ids carry the photo's id and their place in the list.
    private static func snippets(for itemID: String, memories: [Memory]) -> [TimelineMemorySnippet] {
        let lines: [MemoryLine] = memories.map { (memory: Memory) -> MemoryLine in
            MemoryLine(id: memory.id, createdAt: memory.createdAt, updatedAt: memory.updatedAt, text: memory.text, authorRaw: memory.authorRaw, isOwn: memory.isOwn)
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
                memoryID: line.id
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
    let name: String
    let days: [TimelineDay]
    /// The trip's own start, else its first photo's.
    let startDate: Date?
    /// The trip's own end when it has one; `endDate` falls back to the last photo.
    var plannedEndDate: Date? = nil

    var itemCount: Int {
        days.reduce(into: 0) { result, day in
            result += day.events.reduce(into: 0) { count, event in
                if case let .place(place) = event { count += place.photoCount }
            }
        }
    }

    /// True for the catch-all of photos that are in no trip.
    var isUnsorted: Bool { id == TimelineBuilder.unassignedTripID }

    /// Every photo in day and place order, the order the viewer pages through.
    var orderedItems: [TimelineItemSnapshot] {
        days.flatMap { $0.places.flatMap(\.items) }
    }

    var endDate: Date? { plannedEndDate ?? orderedItems.compactMap(\.date).max() }

    var datedDayCount: Int { days.filter { $0.date != nil }.count }

    /// Distinct named places, so a place visited on two days counts once.
    var placeCount: Int {
        Set(days.flatMap { $0.places.compactMap(\.name) }).count
    }

    /// Cities in the order they were first visited.
    var cityNames: [String] {
        var seen: Set<String> = []
        return days.flatMap { $0.places.compactMap(\.cityName) }.filter { seen.insert($0).inserted }
    }

    /// The first photo (not video) of the trip; a video only when there is nothing else.
    var cover: TimelineItemSnapshot? { covers.first }

    /// Up to three pictures for the card: the first photo, one from the
    /// last place visited (or the trip's last photo), and one from the middle,
    /// so the stack shows three moments of the trip. Videos only when there
    /// are not enough photos.
    var covers: [TimelineItemSnapshot] {
        let items = orderedItems
        let photos = items.filter { $0.kindRaw != MediaKind.video.rawValue }
        let videos = { items.filter { $0.kindRaw == MediaKind.video.rawValue } }
        let pool = photos.count >= 2 ? photos : photos + videos()
        guard let first = pool.first else { return [] }
        let lastPlace = days.last?.places.last?.items ?? []
        guard let second = pool.last(where: { item in item.id != first.id && lastPlace.contains { $0.id == item.id } })
            ?? pool.last(where: { $0.id != first.id }) else { return [first] }
        // The third from the middle of what is left; a video only when the
        // photos run out.
        let third: TimelineItemSnapshot?
        if pool.count > 2 {
            let middle = (pool.count - 2) / 2
            third = pool.lazy.filter { (item: TimelineItemSnapshot) -> Bool in item.id != first.id && item.id != second.id }
                .dropFirst(middle).first
        } else if pool.count == photos.count {
            let clips = videos()
            third = clips.isEmpty ? nil : clips[clips.count / 2]
        } else {
            third = nil
        }
        return [first, second] + (third.map { [$0] } ?? [])
    }

    /// Cities in visiting order with the middle of their photos, for the
    /// little route drawing on the trip's card.
    var routeStops: [TripRouteStop] {
        var order: [String] = []
        var sums: [String: (latitude: Double, longitude: Double, count: Int)] = [:]
        for place in days.flatMap(\.places) {
            guard let name = place.cityName ?? place.name else { continue }
            for coordinate in place.items.compactMap(\.coordinate) {
                if sums[name] == nil { order.append(name) }
                let sum = sums[name] ?? (0, 0, 0)
                sums[name] = (sum.latitude + coordinate.latitude, sum.longitude + coordinate.longitude, sum.count + 1)
            }
        }
        return order.compactMap { name in
            guard let sum = sums[name], sum.count > 0 else { return nil }
            return TripRouteStop(name: name, latitude: sum.latitude / Double(sum.count), longitude: sum.longitude / Double(sum.count))
        }
    }

    var videoCount: Int {
        orderedItems.filter { $0.kindRaw == MediaKind.video.rawValue }.count
    }

    /// Its photos and videos, counted apart, as every page shows them.
    var media: MediaCounts {
        days.reduce(MediaCounts.zero) { (sum: MediaCounts, day: TimelineDay) -> MediaCounts in sum + day.media }
    }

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

struct TripRouteStop: Equatable, Sendable {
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
