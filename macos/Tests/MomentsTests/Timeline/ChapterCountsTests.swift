import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// A chapter's days, photos and videos as its card, its page, its day
/// numbers and the lines that list it count them (see `ChapterDays` and
/// `ChapterSummary`). Synthetic dates only.
final class ChapterCountsTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    /// 2026-03-02 00:00 UTC.
    private let base = Date(timeIntervalSince1970: 1_772_409_600)

    private func date(day: Int, hour: Int) -> Date {
        base.addingTimeInterval(Double(day) * 86_400 + Double(hour) * 3_600)
    }

    private func trip(_ items: [TimelineItemSnapshot], startDate: Date? = nil, endDate: Date? = nil) throws -> TimelineTrip {
        let source = TimelineSourceTrip(id: "trip", name: "Synthetic trip", itemIDs: items.map(\.id), startDate: startDate, endDate: endDate)
        let document: TimelineDocument = TimelineBuilder(calendar: calendar).build(items: items, trips: [source])
        return try XCTUnwrap(document.trips.first { (trip: TimelineTrip) -> Bool in trip.id == "trip" })
    }

    /// A photo, a video and a Live Photo on the 2nd, nothing on the 3rd,
    /// a photo on the 4th: three days, three photos and one video, on the
    /// card, the page, each day and the line a long stay lists it on.
    func testPhotosAndVideosAreCountedApartEverywhere() throws {
        let items: [TimelineItemSnapshot] = [
            TimelineItemSnapshot(id: "photo", date: date(day: 0, hour: 9), kindRaw: MediaKind.photo.rawValue, tripID: "trip"),
            TimelineItemSnapshot(id: "video", date: date(day: 0, hour: 10), kindRaw: MediaKind.video.rawValue, tripID: "trip"),
            TimelineItemSnapshot(id: "live", date: date(day: 0, hour: 11), kindRaw: MediaKind.live.rawValue, tripID: "trip"),
            TimelineItemSnapshot(id: "later", date: date(day: 2, hour: 9), kindRaw: MediaKind.photo.rawValue, tripID: "trip")
        ]
        let chapter: TimelineTrip = try trip(items)

        XCTAssertEqual(chapter.media, MediaCounts(photos: 3, videos: 1))
        XCTAssertEqual(chapter.days.map(\.media), [MediaCounts(photos: 2, videos: 1), MediaCounts(photos: 1, videos: 0)])
        XCTAssertEqual(TripText.counts(chapter), [TripText.words(.photos(3)), TripText.words(.videos(1))].joined(separator: " · "))

        let days: ChapterDays = try XCTUnwrap(TripText.days(chapter, calendar: calendar))
        XCTAssertEqual(days.count, 3, "the day without photos is one of the chapter's days")
        XCTAssertEqual(chapter.days.compactMap(\.date).map { (day: Date) -> Int in days.number(of: day) }, [1, 3])
        let numbers: [String: Int] = TripText.dayNumbers(chapter, calendar: calendar)
        XCTAssertEqual(chapter.days.map { (day: TimelineDay) -> Int? in numbers[day.id] }, [1, 3], "the page numbers its days so")
        // The title bar's line once the cover has scrolled away counts the
        // same days (on the Mac's calendar, as the page does).
        let titleDays: Int = try XCTUnwrap(TripText.days(chapter)).count
        let titleLine: String? = TripWindowTitle.compactLine(chapter, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(titleLine?.hasSuffix(" · " + TripText.words(.days(titleDays))), true, titleLine ?? "no title line")
        // The iPhone's chapter card, worked out in the shared layer, too.
        let card = ChapterCard(chapter: chapter, isShared: false)
        XCTAssertEqual(card.dayCount, titleDays)
        XCTAssertEqual(card.photoCount, 3)
        XCTAssertEqual(card.videoCount, 1)

        let outing = LongStayOuting(trip: chapter)
        XCTAssertEqual(outing.media, MediaCounts(photos: 3, videos: 1))
        XCTAssertEqual(outing.days(calendar: calendar)?.count, 3)
    }

    /// A page without the chapter as the Chapters page laid it out
    /// (Settings › Sharing, the kind question) counts a stored chapter as
    /// its card does: screenshots and photos in Recently Deleted left out,
    /// videos apart, and its days the photos' own days widened by the dates
    /// set by hand.
    @MainActor
    func testAStoredChapterCountsAsItsCardDoes() throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let context: ModelContext = container.mainContext
        // Set by hand to March 2 to 8.
        let trip = Trip(id: "synthetic-trip", name: "Synthetic trip", startDate: base, endDate: date(day: 7, hour: 0).addingTimeInterval(-1))
        context.insert(trip)
        let items: [MediaItem] = [
            MediaItem(id: "photo", captureDate: date(day: 1, hour: 9), kind: .photo, tripID: trip.id, trip: trip, localDayKey: "2026-03-03"),
            MediaItem(id: "video", captureDate: date(day: 2, hour: 9), kind: .video, tripID: trip.id, trip: trip, localDayKey: "2026-03-04"),
            MediaItem(id: "live", captureDate: date(day: 3, hour: 9), kind: .live, tripID: trip.id, trip: trip, localDayKey: "2026-03-05"),
            MediaItem(id: "old-shot", captureDate: date(day: 7, hour: 9), isScreenshot: true, tripID: trip.id, trip: trip, localDayKey: "2026-03-09"),
            MediaItem(id: "deleted", captureDate: date(day: 8, hour: 9), kind: .photo, tripID: trip.id, trip: trip, localDayKey: "2026-03-10")
        ]
        for item in items { context.insert(item) }
        items[4].deletedAt = date(day: 9, hour: 0)
        try context.save()

        XCTAssertEqual(trip.items.count, 5)
        XCTAssertEqual(trip.shownMedia, MediaCounts(photos: 2, videos: 1))
        XCTAssertEqual(trip.shownItemCount, 3)
        let days: ChapterDays = try XCTUnwrap(TripText.days(trip, calendar: calendar))
        XCTAssertEqual(days.first, base)
        XCTAssertEqual(days.last, date(day: 6, hour: 0), "neither the screenshot's day nor the deleted photo's widens it")
        XCTAssertEqual(days.count, 7)
    }

    /// A chapter found on import keeps its first and last photo's moments.
    /// Taken at 08:00 in Tokyo on 2 March, the first photo is 23:00 on
    /// 1 March by this clock: the chapter still starts on the 2nd, the day
    /// the photo is on, and the 2nd is day 1.
    func testAPhotosMomentAbroadDoesNotAddADay() throws {
        let first: Date = date(day: 0, hour: -1)
        let last: Date = date(day: 1, hour: 12)
        let items: [TimelineItemSnapshot] = [
            TimelineItemSnapshot(id: "first", date: first, tripID: "trip", dayKey: "2026-03-02"),
            TimelineItemSnapshot(id: "last", date: last, tripID: "trip", dayKey: "2026-03-03")
        ]
        let chapter: TimelineTrip = try trip(items, startDate: first, endDate: last)
        XCTAssertEqual(calendar.component(.day, from: try XCTUnwrap(chapter.startDate)), 1)

        let days: ChapterDays = try XCTUnwrap(TripText.days(chapter, calendar: calendar))
        XCTAssertEqual(days.count, 2)
        XCTAssertEqual(days.first, base)
        XCTAssertEqual(chapter.days.compactMap(\.date).map { (day: Date) -> Int in days.number(of: day) }, [1, 2])
    }

    /// The question about a chapter's kind writes the days its card writes,
    /// and names the weekdays only for more than one day.
    func testTheKindQuestionWritesTheCardsDays() throws {
        let verdict = ChapterVerdict(kind: .trip, confidence: .low, source: .rules)
        let days: ChapterDays = try XCTUnwrap(ChapterDays(start: nil, end: nil, photoDays: [date(day: 0, hour: 12), date(day: 3, hour: 12)], calendar: .current))
        let facts: String = ChapterJudgeText.facts(days: days, verdict: verdict)
        XCTAssertTrue(facts.hasPrefix(ChapterDateRange.text(days, locale: .autoupdatingCurrent) + " · "), facts)
        let one: ChapterDays = try XCTUnwrap(ChapterDays(start: nil, end: nil, photoDays: [date(day: 0, hour: 12)], calendar: .current))
        XCTAssertEqual(ChapterJudgeText.facts(days: one, verdict: verdict), ChapterDateRange.text(one, locale: .autoupdatingCurrent))
        XCTAssertEqual(ChapterJudgeText.facts(days: nil, verdict: verdict), "")
    }

    /// Dates set by hand widen the photos' days: given the 1st to the 5th,
    /// a chapter with photos on the 2nd and the 3rd has five days.
    func testDatesSetByHandWidenThePhotosDays() throws {
        let items: [TimelineItemSnapshot] = [
            TimelineItemSnapshot(id: "a", date: date(day: 0, hour: 9), tripID: "trip"),
            TimelineItemSnapshot(id: "b", date: date(day: 1, hour: 9), tripID: "trip")
        ]
        let start: Date = TripEdits.range(start: date(day: -1, hour: 12), end: date(day: 3, hour: 12), calendar: calendar).lowerBound
        let end: Date = TripEdits.range(start: date(day: -1, hour: 12), end: date(day: 3, hour: 12), calendar: calendar).upperBound
        let chapter: TimelineTrip = try trip(items, startDate: start, endDate: end)

        let days: ChapterDays = try XCTUnwrap(TripText.days(chapter, calendar: calendar))
        XCTAssertEqual(days.count, 5)
        XCTAssertEqual(chapter.days.compactMap(\.date).map { (day: Date) -> Int in days.number(of: day) }, [2, 3])
    }
}
