import Foundation
import MomentsCore
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for Batch 5 Wave 2 PR FC4 (product #41):
/// iPhone Moments `Grid | Calendar` persistence, calendar aggregation,
/// filtered-day isolation, leap-year & fixed time zone handling, 4,200-photo
/// scale, day memory assembly, light/dark season tones, and VoiceOver labels.
@MainActor
final class MomentsCalendarTests: XCTestCase {
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
    }

    private func fixedCalendar(timeZoneID: String, firstWeekday: Int = 2) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: timeZoneID) ?? TimeZone(secondsFromGMT: 0)!
        cal.firstWeekday = firstWeekday
        return cal
    }

    private func makePhoto(
        id: String,
        dayKey: String? = nil,
        date: Date? = nil,
        isFavorite: Bool = false,
        writers: PhoneWriters? = nil,
        places: [String] = [],
        memories: [String] = []
    ) -> MomentsPhotoEntry {
        MomentsPhotoEntry(
            id: id,
            chapterID: "trip-1",
            chapterName: "Autumn",
            title: id,
            date: date,
            dayKey: dayKey,
            isVideo: false,
            isFavorite: isFavorite,
            writers: writers,
            placeNames: places,
            memoryTexts: memories,
            commentTexts: []
        )
    }

    // MARK: - Persistence & Policy

    func testBrowseModePersistenceAndUITestingReset() throws {
        let suiteName = "moments.test.fc4.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(PhoneMomentsBrowseModePersistence.loadInitialMode(defaults: defaults, arguments: []), .grid)
        PhoneMomentsBrowseModePersistence.save(.calendar, defaults: defaults, arguments: [])
        XCTAssertEqual(PhoneMomentsBrowseModePersistence.loadInitialMode(defaults: defaults, arguments: []), .calendar)

        // Standard defaults under `-MomentsUITesting` always reset to `.grid` without mutating.
        XCTAssertEqual(
            PhoneMomentsBrowseModePersistence.loadInitialMode(
                defaults: .standard,
                arguments: [MomentsGridZoomTier.uiTestingLaunchArgument]
            ),
            .grid
        )
    }

    func testRecommendedPolicyFollowsApprovedInvariants() {
        let policy = PhoneCalendarPolicy.recommended
        XCTAssertTrue(policy.showsYearOverview)
        XCTAssertEqual(policy.calendarPolicy.coloringMode, .photosAndMemories)
        XCTAssertFalse(policy.calendarPolicy.showsNumbersOnSeasonTiles)
        XCTAssertFalse(policy.calendarPolicy.tracksStreaks)
    }

    // MARK: - Aggregation, Writers, Leap Years & First Weekday

    func testMonthGridSlotsRespectFirstWeekdayWritersAndLeapYearEdges() throws {
        let monCal = fixedCalendar(timeZoneID: "UTC", firstWeekday: 2)
        let sunCal = fixedCalendar(timeZoneID: "UTC", firstWeekday: 1)

        let section = MomentsGridSection(
            id: "trip-1", chapterID: "trip-1", title: "Kyoto",
            startDate: nil, endDate: nil, isShared: true,
            photos: [
                makePhoto(id: "p1", dayKey: "2026-10-14", writers: .me, places: ["Kamogawa"], memories: ["Autumn wind"]),
                makePhoto(id: "p2", dayKey: "2026-10-14", writers: .partner, places: ["Kamogawa"], memories: ["Roasted chestnuts"]),
                makePhoto(id: "p3", dayKey: "2026-10-31", writers: .partner),
                // Duplicate ID across sections must not double-count.
                makePhoto(id: "p1", dayKey: "2026-10-14", writers: .me, places: ["Kamogawa"], memories: ["Autumn wind"]),
            ]
        )

        let index = PhoneCalendarBuilder.build(sections: [section], dayMemories: [], calendar: monCal)
        let oct = try XCTUnwrap(index.monthSummary(year: 2026, month: 10))
        let monSlots = PhoneCalendarDayCell.slots(for: oct, calendar: monCal)
        XCTAssertEqual(monSlots.count, 3 + 31)
        XCTAssertTrue(monSlots.prefix(3).allSatisfy { $0.dayKey == nil && !$0.hasPhotos })

        let sunSlots = PhoneCalendarDayCell.slots(for: oct, calendar: sunCal)
        XCTAssertEqual(sunSlots.count, 4 + 31)

        let day14 = try XCTUnwrap(monSlots.first(where: { $0.dayNumber == 14 }))
        XCTAssertEqual(day14.photoCount, 2)
        XCTAssertEqual(day14.writers, .both)
        XCTAssertEqual(day14.primaryPlaceName, "Kamogawa")
        XCTAssertNotNil(day14.coverPhotoID)

        let day31 = try XCTUnwrap(monSlots.first(where: { $0.dayNumber == 31 }))
        XCTAssertEqual(day31.writers, .partner)

        let day1 = try XCTUnwrap(monSlots.first(where: { $0.dayNumber == 1 }))
        XCTAssertFalse(day1.hasPhotos)
        XCTAssertNil(day1.writers)

        // Leap year Feb 2024 (29 days) vs non-leap Feb 2025 (28 days).
        let feb2024 = try XCTUnwrap(index.monthSummary(year: 2024, month: 2))
        let feb2025 = try XCTUnwrap(index.monthSummary(year: 2025, month: 2))
        XCTAssertEqual(PhoneCalendarDayCell.slots(for: feb2024, calendar: monCal).compactMap(\.dayNumber).max(), 29)
        XCTAssertEqual(PhoneCalendarDayCell.slots(for: feb2025, calendar: monCal).compactMap(\.dayNumber).max(), 28)
    }

    // MARK: - Filtered-Day Isolation

    func testDayMemoriesAreScopedToVisibleFilteredDays() throws {
        let utc = fixedCalendar(timeZoneID: "UTC")
        let section = MomentsGridSection(
            id: "trip-1", chapterID: "trip-1", title: "Filtered",
            startDate: nil, endDate: nil, isShared: true,
            photos: [makePhoto(id: "p-visible", dayKey: "2026-10-14", writers: .me)]
        )
        let dayMemories = [
            ChapterReadCollectionMemory(id: "dm-visible", scope: .day, scopeKey: "2026-10-14", text: "Partner day note", isOwn: false),
            ChapterReadCollectionMemory(id: "dm-hidden", scope: .day, scopeKey: "2026-10-20", text: "Filtered out day", isOwn: true),
            ChapterReadCollectionMemory(id: "cm-trip", scope: .trip, scopeKey: "trip-1", text: "Whole chapter note", isOwn: true),
        ]

        let index = PhoneCalendarBuilder.build(sections: [section], dayMemories: dayMemories, calendar: utc)
        let oct = try XCTUnwrap(index.monthSummary(year: 2026, month: 10))
        XCTAssertEqual(oct.day(number: 14)?.writer, .both)
        XCTAssertNil(oct.day(number: 20), "Orphan day memory on a filtered-out day must not appear")
        XCTAssertEqual(PhoneCalendarBuilder.availableYears(from: index, activeYear: 2025), [2026, 2025])
    }

    // MARK: - Fixed Time Zones & DST Headings

    func testFixedTimeZonesAndDSTFormatting() throws {
        let utc = fixedCalendar(timeZoneID: "UTC")
        let instant = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 23, minute: 30)))
        let laCal = fixedCalendar(timeZoneID: "America/Los_Angeles")
        let tokyoCal = fixedCalendar(timeZoneID: "Asia/Tokyo")
        let santiagoCal = fixedCalendar(timeZoneID: "America/Santiago")

        let section = MomentsGridSection(
            id: "tz", chapterID: "tz", title: "TZ",
            startDate: nil, endDate: nil, isShared: false,
            photos: [makePhoto(id: "tz-1", dayKey: nil, date: instant)]
        )

        let laIndex = PhoneCalendarBuilder.build(sections: [section], dayMemories: [], calendar: laCal)
        let tokyoIndex = PhoneCalendarBuilder.build(sections: [section], dayMemories: [], calendar: tokyoCal)
        XCTAssertEqual(laIndex.monthSummary(year: 2026, month: 6)?.day(number: 15)?.photoCount, 1)
        XCTAssertNil(laIndex.monthSummary(year: 2026, month: 6)?.day(number: 16))
        XCTAssertEqual(tokyoIndex.monthSummary(year: 2026, month: 6)?.day(number: 16)?.photoCount, 1)
        XCTAssertNil(tokyoIndex.monthSummary(year: 2026, month: 6)?.day(number: 15))

        // Santiago spring-forward DST date must still format without day shift.
        let dstDay = try XCTUnwrap(CalendarDayKey(year: 2026, month: 9, day: 6))
        let heading = PhoneCalendarBuilder.dayHeading(for: dstDay, calendar: santiagoCal, locale: Locale(identifier: "en_US"))
        XCTAssertTrue(heading.contains("6"), "Expected day 6 in DST heading, got \(heading)")
    }

    // MARK: - 4,200-Photo Scale Check

    func testLargeLibraryAggregationScale4200Photos() {
        let utc = fixedCalendar(timeZoneID: "UTC")
        var photos: [MomentsPhotoEntry] = []
        photos.reserveCapacity(4_200)
        for i in 0..<4_200 {
            let month = (i % 12) + 1
            let day = (i % 28) + 1
            let key = String(format: "2026-%02d-%02d", month, day)
            let writer: PhoneWriters? = i % 5 == 0 ? .me : (i % 7 == 0 ? .partner : nil)
            photos.append(makePhoto(id: "scale-\(i)", dayKey: key, writers: writer, memories: writer == nil ? [] : ["Note \(i)"]))
        }
        let section = MomentsGridSection(
            id: "big", chapterID: "big", title: "Big",
            startDate: nil, endDate: nil, isShared: true, photos: photos
        )

        let index = PhoneCalendarBuilder.build(sections: [section], dayMemories: [], calendar: utc)
        XCTAssertEqual(index.totalPhotoCount, 4_200)
        XCTAssertEqual(index.yearSummary(year: 2026).photoCount, 4_200)
        XCTAssertEqual(index.yearSummary(year: 2026).months.count, 12)
    }

    // MARK: - Day Memory Entries, Light/Dark Tones & Accessibility

    func testDayMemoryEntriesMergeDeduplicateAndRespectLimit() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline && !session.shelf.isBuilt {
            _ = await session.shelf.refresh()
            if !session.shelf.isBuilt { try? await Task.sleep(for: .milliseconds(50)) }
        }
        XCTAssertTrue(session.shelf.isBuilt, "threeChapters shelf did not build")

        let utc = fixedCalendar(timeZoneID: "UTC")
        let inputs = MomentsGridProjection.inputs(from: session.shelf, actions: session.actions)
        let sections = MomentsGridProjection.sections(from: inputs, calendar: utc)
        let index = PhoneCalendarBuilder.build(sections: sections, dayMemories: [], calendar: utc)

        let writtenDay = try XCTUnwrap(
            index.daysByKey.values.first(where: { $0.writtenMemoryCount > 0 && $0.photoCount > 0 }),
            "threeChapters scenario should include at least one day with written memories"
        )
        let dayNotes = [
            ChapterReadCollectionMemory(id: "d1", scope: .day, scopeKey: writtenDay.dayKey.keyString, text: "Whole day note", isOwn: true),
            ChapterReadCollectionMemory(id: "d2", scope: .day, scopeKey: writtenDay.dayKey.keyString, text: "Whole day note", isOwn: true),
            ChapterReadCollectionMemory(id: "d3", scope: .day, scopeKey: writtenDay.dayKey.keyString, text: "Partner reflection", isOwn: false),
        ]

        let entries = PhoneCalendarBuilder.dayMemoryEntries(
            for: writtenDay, shelf: session.shelf, dayMemories: dayNotes, myName: "Lin", partnerName: "Max", limit: 4
        )
        XCTAssertGreaterThanOrEqual(entries.count, 3)
        XCTAssertLessThanOrEqual(entries.count, 4)
        XCTAssertEqual(entries[0].text, "Whole day note")
        XCTAssertEqual(entries[0].authorName, "Lin")
        XCTAssertEqual(entries[1].text, "Partner reflection")
        XCTAssertEqual(entries[1].authorName, "Max")
        XCTAssertEqual(entries.filter { $0.text == "Whole day note" }.count, 1, "Duplicate day notes should be deduplicated")
    }

    func testSeasonToneColorsAdaptAcrossLightAndDarkAppearances() {
        let lightTraits = UITraitCollection(userInterfaceStyle: .light)
        let darkTraits = UITraitCollection(userInterfaceStyle: .dark)
        let lightResolved = SeasonToneLevel.allCases.map { UIColor(PhoneCalendarBuilder.seasonToneColor(for: $0)).resolvedColor(with: lightTraits) }
        let darkResolved = SeasonToneLevel.allCases.map { UIColor(PhoneCalendarBuilder.seasonToneColor(for: $0)).resolvedColor(with: darkTraits) }

        XCTAssertEqual(lightResolved.count, 5)
        XCTAssertEqual(darkResolved.count, 5)
        XCTAssertNotEqual(lightResolved.first, lightResolved.last)
        XCTAssertNotEqual(darkResolved.first, darkResolved.last)
        XCTAssertNotEqual(lightResolved.first, darkResolved.first, "Empty tile tone should adapt between warm paper and warm night")
        XCTAssertNotEqual(lightResolved.last, darkResolved.last, "Rich tone should adapt between day and night accent")
    }

    func testDayCellAccessibilityLabelInThreeLanguages() throws {
        let utc = fixedCalendar(timeZoneID: "UTC")
        let key = try XCTUnwrap(CalendarDayKey(year: 2026, month: 10, day: 14))
        let cell = PhoneCalendarDayCell(
            id: key.keyString, dayKey: key, dayNumber: 14, coverPhotoID: "p1",
            photoCount: 3, writers: .both, primaryPlaceName: "Kyoto", seasonTone: .warm
        )
        let appBundle = Bundle.main
        for (lang, localeID, expectedWriter) in [
            ("en", "en_US", "Both wrote"),
            ("zh-Hans", "zh_CN", "两个人都写了"),
            ("de", "de_DE", "Beide haben geschrieben"),
        ] {
            let lprojPath = try XCTUnwrap(appBundle.path(forResource: lang, ofType: "lproj"), "Missing \(lang).lproj")
            let langBundle = try XCTUnwrap(Bundle(path: lprojPath))
            let label = PhoneCalendarBuilder.dayCellAccessibilityLabel(
                for: cell, calendar: utc, locale: Locale(identifier: localeID), bundle: langBundle
            )
            XCTAssertTrue(label.contains("Kyoto"), "Missing place in \(lang): \(label)")
            XCTAssertTrue(label.contains(expectedWriter), "Missing writer in \(lang): \(label)")
        }
    }
}
