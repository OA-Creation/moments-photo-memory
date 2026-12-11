import Foundation
import MomentsCore
import SwiftData

/// Turns the big days of daily life (`BigDayFinder`) into Event chapters,
/// after an import. Only photos in no trip count: days away are trips
/// already. A day suggested once is never suggested again, so an event
/// someone deletes stays gone, and days a chapter already covers are left
/// alone.
enum EventSuggestions {
    static let suggestedDaysKey = "moments.chapter.suggestedEventDays"

    /// Lightweight daily-life photo tuple so callers that already fetched live
    /// items (such as `TripRegrouping`) can pass them straight in without a
    /// second 30,000-row SQLite fetch.
    struct DailyPhoto: Sendable {
        let id: String
        let dayKey: String
        let date: Date
        let coordinate: GeoPoint?
        let placeName: String?

        init(id: String, dayKey: String, date: Date, coordinate: GeoPoint? = nil, placeName: String? = nil) {
            self.id = id
            self.dayKey = dayKey
            self.date = date
            self.coordinate = coordinate
            self.placeName = placeName
        }
    }

    @discardableResult
    static func suggest(
        in context: ModelContext,
        dailyPhotos: [DailyPhoto]? = nil,
        defaults: any DecisionStore = TripAssignmentLocks.store,
        calendar: Calendar = .current,
        now: Date = .now
    ) -> Int {
        var photos: [BigDayFinder.Photo] = []
        var dailyEntries: [(id: String, dayKey: String, placeName: String?)] = []
        if let dailyPhotos {
            photos.reserveCapacity(dailyPhotos.count)
            dailyEntries.reserveCapacity(dailyPhotos.count)
            for entry in dailyPhotos {
                photos.append(BigDayFinder.Photo(dayKey: entry.dayKey, date: entry.date, coordinate: entry.coordinate))
                dailyEntries.append((id: entry.id, dayKey: entry.dayKey, placeName: entry.placeName))
            }
        } else {
            // Only daily life is read: photos in a trip are most of a big library.
            let inNoTrip: Predicate<MediaItem> = #Predicate<MediaItem> { (item: MediaItem) -> Bool in
                item.deletedAt == nil && item.tripID == nil && item.trip == nil && item.isScreenshot == false
            }
            let daily: [MediaItem] = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: inNoTrip))) ?? []
            photos.reserveCapacity(daily.count)
            dailyEntries.reserveCapacity(daily.count)
            for item in daily {
                guard let key = item.localDayKey, let date = item.effectiveCaptureDate else { continue }
                let coord: GeoPoint? = (item.latitude != nil && item.longitude != nil)
                    ? GeoPoint(latitude: item.latitude!, longitude: item.longitude!)
                    : nil
                photos.append(BigDayFinder.Photo(dayKey: key, date: date, coordinate: coord))
                dailyEntries.append((id: item.id, dayKey: key, placeName: item.namedPlace))
            }
        }
        var finder = BigDayFinder()
        let book = KnownPlaceStore.book(defaults: defaults)
        let homePlace = book.places.first(where: { $0.role == .home })
        finder.home = homePlace?.centre
        let homePlaceNames: Set<String> = {
            var set: Set<String> = []
            for place in book.places where place.role == .home {
                let trimmed = place.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { set.insert(trimmed.lowercased()) }
            }
            return set
        }()
        let runs = finder.bigDays(photos)
        guard !runs.isEmpty else { return 0 }

        var suggested = Set(defaults.stringArray(forKey: suggestedDaysKey) ?? [])
        let chapters = (try? context.fetch(FetchDescriptor<UserGroup>(predicate: #Predicate { $0.kindRaw == "chapter" }))) ?? []
        let covered = chapters.compactMap { group -> ClosedRange<String>? in
            let info = group.chapterInfo
            guard let start = info.startDate, let end = info.endDate, start.isOnOrBefore(end) else { return nil }
            return dayKey(start, calendar: calendar)...dayKey(end, calendar: calendar)
        }
        let eligibleRuns: [[String]] = runs.filter { run in
            guard let first = run.first, let last = run.last else { return false }
            return !run.contains(where: suggested.contains) && !covered.contains(where: { $0.overlaps(first...last) })
        }
        guard !eligibleRuns.isEmpty else { return 0 }

        let wantedDays = Set(eligibleRuns.flatMap { $0 })
        var itemIDsByDay: [String: [String]] = [:]
        var placesByDay: [String: [String]] = [:]
        itemIDsByDay.reserveCapacity(wantedDays.count)
        for entry in dailyEntries where wantedDays.contains(entry.dayKey) {
            itemIDsByDay[entry.dayKey, default: []].append(entry.id)
            if let place = entry.placeName?.trimmingCharacters(in: .whitespacesAndNewlines), !place.isEmpty {
                placesByDay[entry.dayKey, default: []].append(place)
            }
        }
        var created = 0
        for run in eligibleRuns {
            guard let first = run.first, let last = run.last,
                  let start = dayStart(first, calendar: calendar),
                  let lastStart = dayStart(last, calendar: calendar),
                  let end = calendar.date(byAdding: DateComponents(day: 1, second: -1), to: lastStart) else { continue }
            let runPlaces = run.flatMap { placesByDay[$0] ?? [] }
            let runPhotoCount = run.reduce(0) { $0 + (itemIDsByDay[$1]?.count ?? 0) }
            let dominantPlace = Self.dominantPlaceName(from: runPlaces, totalPhotos: runPhotoCount, excluding: homePlaceNames)
            let group = UserGroup(name: name(start: start, calendar: calendar, placeName: dominantPlace), kind: .chapter, createdAt: now, updatedAt: now)
            group.chapterInfo = ChapterInfo(type: ChapterType.event.raw, symbol: nil, startDate: start, endDate: end)
            context.insert(group)
            for day in run {
                for mediaID in itemIDsByDay[day] ?? [] {
                    context.insert(UserGroupItem(groupID: group.id, mediaID: mediaID, addedAt: now))
                }
            }
            suggested.formUnion(run)
            created += 1
        }
        guard created > 0 else { return 0 }
        context.saveOrReport()
        defaults.set(Array(suggested).sorted(), forKey: suggestedDaysKey)
        return created
    }

    /// Returns a dominant non-empty place name when at least 60% of the event's
    /// named/located photos share that place (and enough photos are located so a
    /// stray GPS tag cannot rename an entire unlocated day). Non-home landmarks
    /// and outing spots are preferred over the user's home city name.
    static func dominantPlaceName(
        from places: [String],
        totalPhotos: Int,
        excluding homePlaceNames: Set<String> = []
    ) -> String? {
        guard totalPhotos > 0, !places.isEmpty else { return nil }
        let cleaned = places
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        let minimumNamedCoverage = max(2, Int((Double(totalPhotos) * 0.25).rounded(.up)))
        guard cleaned.count >= min(minimumNamedCoverage, totalPhotos) else { return nil }

        func pickDominant(from candidates: [String]) -> String? {
            guard !candidates.isEmpty else { return nil }
            var counts: [String: Int] = [:]
            for place in candidates { counts[place, default: 0] += 1 }
            guard let top = counts.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }),
                  Double(top.value) >= 0.60 * Double(candidates.count) else { return nil }
            return top.key
        }

        if !homePlaceNames.isEmpty {
            let awayPlaces = cleaned.filter { !homePlaceNames.contains($0.lowercased()) }
            if awayPlaces.count >= min(minimumNamedCoverage, totalPhotos),
               let spot = pickDominant(from: awayPlaces) {
                return spot
            }
        }
        return pickDominant(from: cleaned)
    }

    /// "Place · Oct 3" when a dominant place is known, else "Event 3 October 2026".
    static func name(start: Date, calendar: Calendar, placeName: String? = nil) -> String {
        if let place = placeName?.trimmingCharacters(in: .whitespacesAndNewlines), !place.isEmpty {
            var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
            style.calendar = calendar
            style.timeZone = calendar.timeZone
            return "\(place) · \(start.formatted(style))"
        }
        var style = Date.FormatStyle.dateTime.year().month(.wide).day()
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return ChapterType.event.label + " " + start.formatted(style)
    }

    private static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private static func dayStart(_ key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}
