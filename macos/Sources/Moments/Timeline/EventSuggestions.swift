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
        var dailyKeys: [(id: String, dayKey: String)] = []
        if let dailyPhotos {
            photos.reserveCapacity(dailyPhotos.count)
            dailyKeys.reserveCapacity(dailyPhotos.count)
            for entry in dailyPhotos {
                photos.append(BigDayFinder.Photo(dayKey: entry.dayKey, date: entry.date))
                dailyKeys.append((id: entry.id, dayKey: entry.dayKey))
            }
        } else {
            // Only daily life is read: photos in a trip are most of a big library.
            let inNoTrip: Predicate<MediaItem> = #Predicate<MediaItem> { (item: MediaItem) -> Bool in
                item.deletedAt == nil && item.tripID == nil && item.trip == nil && item.isScreenshot == false
            }
            let daily: [MediaItem] = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: inNoTrip))) ?? []
            photos.reserveCapacity(daily.count)
            dailyKeys.reserveCapacity(daily.count)
            for item in daily {
                guard let key = item.localDayKey, let date = item.effectiveCaptureDate else { continue }
                photos.append(BigDayFinder.Photo(dayKey: key, date: date))
                dailyKeys.append((id: item.id, dayKey: key))
            }
        }
        let runs = BigDayFinder().bigDays(photos)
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
        itemIDsByDay.reserveCapacity(wantedDays.count)
        for entry in dailyKeys where wantedDays.contains(entry.dayKey) {
            itemIDsByDay[entry.dayKey, default: []].append(entry.id)
        }
        var created = 0
        for run in eligibleRuns {
            guard let first = run.first, let last = run.last,
                  let start = dayStart(first, calendar: calendar),
                  let lastStart = dayStart(last, calendar: calendar),
                  let end = calendar.date(byAdding: DateComponents(day: 1, second: -1), to: lastStart) else { continue }
            let group = UserGroup(name: name(start: start, calendar: calendar), kind: .chapter, createdAt: now, updatedAt: now)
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

    /// "Event 3 October 2026", in the person's language.
    static func name(start: Date, calendar: Calendar) -> String {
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
