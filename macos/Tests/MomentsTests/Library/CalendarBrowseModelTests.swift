import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// Unit tests for Batch 5 Wave 1 PR FC3 (product #41):
/// Mac Moments calendar cell model (two-dot rule, empty days, month edges,
/// fixed time zones), 4,000-photo aggregation, and trilingual `MainWindow` strings.
@MainActor
final class CalendarBrowseModelTests: XCTestCase {
    private func fixedCalendar(timeZoneID: String, firstWeekday: Int = 2) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: timeZoneID) ?? TimeZone(secondsFromGMT: 0)!
        cal.firstWeekday = firstWeekday
        return cal
    }

    // MARK: - Two-dot rule

    func testDotStyleReflectsMemoryWritersAndDualPhotoContributors() {
        // Single-person photos without memories show no dot.
        XCTAssertEqual(CalendarDayCellModel.resolveDot(writer: .none, hasOwnPhoto: true, hasPartnerPhoto: false), .none)
        // Partner-only photo without memories shows no dot.
        XCTAssertEqual(CalendarDayCellModel.resolveDot(writer: .none, hasOwnPhoto: false, hasPartnerPhoto: true), .none)
        // Own memory only -> terracotta dot.
        XCTAssertEqual(CalendarDayCellModel.resolveDot(writer: .me, hasOwnPhoto: true, hasPartnerPhoto: false), .me)
        // Partner memory only -> plum dot.
        XCTAssertEqual(CalendarDayCellModel.resolveDot(writer: .partner, hasOwnPhoto: true, hasPartnerPhoto: false), .partner)
        // Both wrote memories -> split two-color dot.
        XCTAssertEqual(CalendarDayCellModel.resolveDot(writer: .both, hasOwnPhoto: true, hasPartnerPhoto: false), .both)
        // Both contributed photos on the same day -> split two-color dot even with zero memories.
        XCTAssertEqual(CalendarDayCellModel.resolveDot(writer: .none, hasOwnPhoto: true, hasPartnerPhoto: true), .both)
        XCTAssertEqual(CalendarDayCellModel.resolveDot(writer: .me, hasOwnPhoto: true, hasPartnerPhoto: true), .both)
    }

    // MARK: - Empty days, month edges & leap years

    func testMonthGridSlotsRespectFirstWeekdayEmptyDaysAndLeapYearEdges() throws {
        // Oct 2026 starts on Thursday (weekday 5) and has 31 days.
        let monCal = fixedCalendar(timeZoneID: "UTC", firstWeekday: 2) // Monday first -> 3 leading blanks
        let sunCal = fixedCalendar(timeZoneID: "UTC", firstWeekday: 1) // Sunday first -> 4 leading blanks

        let input = CalendarAggregationInput(
            photos: [
                CalendarPhotoItem(id: "p1", localDayKey: "2026-10-14", hasOwnMemory: true, placeName: "Kyoto"),
                CalendarPhotoItem(id: "p2", localDayKey: "2026-10-14", hasPartnerMemory: false, placeName: "Kyoto"),
                CalendarPhotoItem(id: "p3", localDayKey: "2026-10-31", hasPartnerMemory: true),
            ],
            dayMemories: [],
            ownPhotoByID: ["p1": true, "p2": false, "p3": true]
        )
        let snapshot = CalendarBrowseBuilder.build(input: input, calendar: monCal)
        let oct = try XCTUnwrap(snapshot.index.monthSummary(year: 2026, month: 10))

        let monSlots = CalendarDayCellModel.slots(for: oct, contributorsByDay: snapshot.contributorsByDay, calendar: monCal)
        XCTAssertEqual(monSlots.count, 3 + 31)
        XCTAssertTrue(monSlots.prefix(3).allSatisfy { $0.dayKey == nil && !$0.hasPhotos })

        let sunSlots = CalendarDayCellModel.slots(for: oct, contributorsByDay: snapshot.contributorsByDay, calendar: sunCal)
        XCTAssertEqual(sunSlots.count, 4 + 31)
        XCTAssertTrue(sunSlots.prefix(4).allSatisfy { $0.dayKey == nil })

        // Empty day has dayNumber, zero photos, no dot.
        let day1 = try XCTUnwrap(monSlots.first(where: { $0.dayNumber == 1 }))
        XCTAssertFalse(day1.hasPhotos)
        XCTAssertEqual(day1.dotStyle, .none)

        // Oct 14 has own + partner photo -> `.both` dot and cover photo.
        let day14 = try XCTUnwrap(monSlots.first(where: { $0.dayNumber == 14 }))
        XCTAssertEqual(day14.photoCount, 2)
        XCTAssertEqual(day14.dotStyle, .both)
        XCTAssertEqual(day14.primaryPlaceName, "Kyoto")
        XCTAssertNotNil(day14.coverPhotoID)

        // Oct 31 has partner memory only -> `.partner` dot.
        let day31 = try XCTUnwrap(monSlots.first(where: { $0.dayNumber == 31 }))
        XCTAssertEqual(day31.dotStyle, .partner)

        // Leap year Feb 2024 (29 days) vs non-leap Feb 2025 (28 days).
        let feb2024 = try XCTUnwrap(snapshot.index.monthSummary(year: 2024, month: 2))
        let feb2025 = try XCTUnwrap(snapshot.index.monthSummary(year: 2025, month: 2))
        XCTAssertEqual(CalendarDayCellModel.slots(for: feb2024, calendar: monCal).compactMap(\.dayNumber).max(), 29)
        XCTAssertEqual(CalendarDayCellModel.slots(for: feb2025, calendar: monCal).compactMap(\.dayNumber).max(), 28)
    }

    // MARK: - Fixed time zones & localDayKey vs dateWasCorrected

    func testTimeZoneDayBucketingAndCorrectedDatePrecedence() throws {
        // 2026-06-15 23:30 UTC is 2026-06-15 in Los Angeles (-07:00) and 2026-06-16 in Tokyo (+09:00).
        let utc = fixedCalendar(timeZoneID: "UTC")
        let instant = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 23, minute: 30)))

        let laCal = fixedCalendar(timeZoneID: "America/Los_Angeles")
        let tokyoCal = fixedCalendar(timeZoneID: "Asia/Tokyo")

        let uncorrectedInput = CalendarAggregationInput(
            photos: [CalendarPhotoItem(id: "tz-1", localDayKey: nil, dateWasCorrected: false, captureDate: instant)],
            dayMemories: [],
            ownPhotoByID: ["tz-1": true]
        )
        let laSnap = CalendarBrowseBuilder.build(input: uncorrectedInput, calendar: laCal)
        let tokyoSnap = CalendarBrowseBuilder.build(input: uncorrectedInput, calendar: tokyoCal)
        XCTAssertEqual(laSnap.index.monthSummary(year: 2026, month: 6)?.day(number: 15)?.photoCount, 1)
        XCTAssertNil(laSnap.index.monthSummary(year: 2026, month: 6)?.day(number: 16))
        XCTAssertEqual(tokyoSnap.index.monthSummary(year: 2026, month: 6)?.day(number: 16)?.photoCount, 1)
        XCTAssertNil(tokyoSnap.index.monthSummary(year: 2026, month: 6)?.day(number: 15))

        // When dateWasCorrected == true, captureDate overrides stale localDayKey.
        let correctedInput = CalendarAggregationInput(
            photos: [CalendarPhotoItem(id: "tz-2", localDayKey: "2026-06-01", dateWasCorrected: true, captureDate: instant)],
            dayMemories: [],
            ownPhotoByID: ["tz-2": true]
        )
        let correctedSnap = CalendarBrowseBuilder.build(input: correctedInput, calendar: tokyoCal)
        XCTAssertNil(correctedSnap.index.monthSummary(year: 2026, month: 6)?.day(number: 1))
        XCTAssertEqual(correctedSnap.index.monthSummary(year: 2026, month: 6)?.day(number: 16)?.photoCount, 1)
    }

    // MARK: - 4,000+ photo aggregation scale check

    func testFourThousandPhotosAggregateCleanlyAcrossYearOverview() {
        let cal = fixedCalendar(timeZoneID: "UTC")
        let start = cal.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 9))!
        var photos: [CalendarPhotoItem] = []
        var owners: [String: Bool] = [:]
        photos.reserveCapacity(4_200)
        owners.reserveCapacity(4_200)

        for i in 0..<4_200 {
            let dayOffset = i % 365
            let date = cal.date(byAdding: .day, value: dayOffset, to: start)!
            let id = "bulk-\(i)"
            owners[id] = (i % 7 != 0)
            photos.append(CalendarPhotoItem(
                id: id,
                captureDate: date,
                hasOwnMemory: i % 15 == 0,
                hasPartnerMemory: i % 25 == 0
            ))
        }

        let snapshot = CalendarBrowseBuilder.build(
            input: CalendarAggregationInput(photos: photos, dayMemories: [], ownPhotoByID: owners),
            calendar: cal
        )
        let year = snapshot.index.yearSummary(year: 2026)
        XCTAssertEqual(year.months.count, 12)
        XCTAssertEqual(year.photoCount, 4_200)
        XCTAssertGreaterThan(year.writtenMemoryCount, 0)
        XCTAssertTrue(year.months.allSatisfy { $0.dayTones().contains { $0 != .empty } })
    }

    // MARK: - Trilingual MainWindow strings

    func testMainWindowFC3StringsResolveInThreeLanguages() throws {
        let appBundle = Bundle.main
        let expected: [(key: String, zh: String, de: String)] = [
            ("Grid", "网格", "Raster"),
            ("Calendar", "月历", "Kalender"),
            ("Today", "今天", "Heute"),
            ("Through the Year", "四季时光", "Im Lauf des Jahres"),
            ("Day overview", "当日快览", "Tagesblick"),
            ("Written by me", "我写了回忆", "Von mir geschrieben"),
            ("Written by partner", "对方写了回忆", "Vom Partner geschrieben"),
            ("Click any day to browse its photos and memories.", "点任意一天翻看当天照片与回忆。", "Klicke auf einen Tag, um Fotos und Erinnerungen anzusehen."),
            ("No memories written for this day yet.", "这一天还没有写回忆。", "Für diesen Tag wurden noch keine Erinnerungen geschrieben."),
            ("Back to %@", "回到%@", "Zurück zu %@"),
            ("Click any month to look back.", "点任意月份，翻回那段日子。", "Klicke auf einen Monat, um zurückzublättern."),
            ("Light", "浅", "Hell"),
            ("Rich", "深", "Intensiv"),
            ("View mode", "浏览方式", "Ansichtsmodus"),
        ]
        for (lang, pick): (String, ((key: String, zh: String, de: String)) -> String) in [
            ("en", { $0.key }),
            ("zh-Hans", { $0.zh }),
            ("de", { $0.de }),
        ] {
            let lprojPath = try XCTUnwrap(appBundle.path(forResource: lang, ofType: "lproj"), "Missing \(lang).lproj")
            let langBundle = try XCTUnwrap(Bundle(path: lprojPath))
            for item in expected {
                XCTAssertEqual(
                    L10nTable.mainWindow.localized(item.key, bundle: langBundle),
                    pick(item),
                    "Unexpected \(lang) value for \(item.key)"
                )
            }
        }
    }

    // MARK: - Review part 1: data correctness

    func testRebuildIdentityMovesOnGridGenerationPlaceRevisionAndCalendarChanges() {
        // Switching between two filters with identical photo counts bumps gridGeneration.
        let filterAKey = CalendarRebuildIdentity.key(gridGeneration: 10, memoriesKey: 3, libraryRowsRevision: 7, placeRevision: 2)
        let filterBKey = CalendarRebuildIdentity.key(gridGeneration: 11, memoriesKey: 3, libraryRowsRevision: 7, placeRevision: 2)
        XCTAssertNotEqual(filterAKey, filterBKey)

        // Renaming or moving a place bumps placeRevision and invalidates calendar titles.
        let renamedPlaceKey = CalendarRebuildIdentity.key(gridGeneration: 10, memoriesKey: 3, libraryRowsRevision: 7, placeRevision: 3)
        XCTAssertNotEqual(filterAKey, renamedPlaceKey)

        // Live environment calendar changes (time zone or first weekday) invalidate taskKey.
        let laMon = fixedCalendar(timeZoneID: "America/Los_Angeles", firstWeekday: 2)
        let tokyoMon = fixedCalendar(timeZoneID: "Asia/Tokyo", firstWeekday: 2)
        let tokyoSun = fixedCalendar(timeZoneID: "Asia/Tokyo", firstWeekday: 1)

        let taskLA = CalendarRebuildIdentity.taskKey(baseKey: filterAKey, calendar: laMon)
        let taskTokyo = CalendarRebuildIdentity.taskKey(baseKey: filterAKey, calendar: tokyoMon)
        let taskTokyoSun = CalendarRebuildIdentity.taskKey(baseKey: filterAKey, calendar: tokyoSun)
        XCTAssertNotEqual(taskLA, taskTokyo)
        XCTAssertNotEqual(taskTokyo, taskTokyoSun)
    }

    func testDayScopedMemoriesDoNotLeakForDaysWithoutVisiblePhotos() throws {
        let cal = fixedCalendar(timeZoneID: "UTC")
        let input = CalendarAggregationInput(
            photos: [
                CalendarPhotoItem(id: "p1", localDayKey: "2026-10-14", placeName: "Kyoto"),
            ],
            dayMemories: [
                // Day with a visible photo: should remain attached.
                CalendarDayMemoryItem(dayKey: "2026-10-14", isOwn: true, count: 1),
                // Days excluded by an active filter: must not leak into Month or Through the Year.
                CalendarDayMemoryItem(dayKey: "2026-10-02", isOwn: false, count: 2),
                CalendarDayMemoryItem(dayKey: "2026-08-03", isOwn: true, count: 1),
            ],
            ownPhotoByID: ["p1": true]
        )

        let snapshot = CalendarBrowseBuilder.build(input: input, calendar: cal)
        let oct = try XCTUnwrap(snapshot.index.monthSummary(year: 2026, month: 10))
        let aug = try XCTUnwrap(snapshot.index.monthSummary(year: 2026, month: 8))
        let year = snapshot.index.yearSummary(year: 2026)

        // Visible day keeps its day-scoped memory and writer dot.
        let day14 = try XCTUnwrap(oct.day(number: 14))
        XCTAssertEqual(day14.photoCount, 1)
        XCTAssertEqual(day14.writtenMemoryCount, 1)
        XCTAssertEqual(day14.writer, .me)

        // Filtered-out days create no buckets, no dots, no selection, and no Through the Year warmth.
        XCTAssertNil(oct.day(number: 2))
        XCTAssertNil(aug.day(number: 3))
        XCTAssertEqual(aug.photoCount, 0)
        XCTAssertEqual(aug.writtenMemoryCount, 0)
        XCTAssertTrue(aug.dayTones().allSatisfy { $0 == .empty })
        XCTAssertEqual(year.writtenMemoryCount, 1)

        // Navigating to an empty month never picks a filtered-out day memory.
        let today = try XCTUnwrap(CalendarDayKey(year: 2026, month: 8, day: 15))
        XCTAssertNil(aug.defaultSelectedDayKey(today: today))

        // Defensive check: dayMemoryEntries never leaks day-scoped memories for a zero-photo summary.
        let rawIndex = CalendarMemorySummary.aggregate(
            photos: [],
            dayMemories: [CalendarDayMemoryItem(dayKey: "2026-08-03", isOwn: true, count: 1)],
            calendar: cal
        )
        let zeroPhotoDay = try XCTUnwrap(rawIndex.monthSummary(year: 2026, month: 8)?.day(number: 3))
        XCTAssertEqual(zeroPhotoDay.photoCount, 0)
        let strayDayMemory = CollectionMemory(scope: .day, scopeKey: "2026-08-03", text: "Unfiltered memory")
        XCTAssertTrue(CalendarBrowseBuilder.dayMemoryEntries(for: zeroPhotoDay, memories: [], dayMemories: [strayDayMemory]).isEmpty)
    }

    func testHeadingFormattersHonorInjectedCalendarTimeZoneAcrossDSTBoundaries() throws {
        let locale = Locale(identifier: "en_US")
        let oct2026 = try XCTUnwrap(CalendarYearMonth(year: 2026, month: 10))
        let oct1 = try XCTUnwrap(CalendarDayKey(year: 2026, month: 10, day: 1))
        // 2026-09-06 is a midnight DST spring-forward boundary in America/Santiago (00:00 -> 01:00).
        let sep2026 = try XCTUnwrap(CalendarYearMonth(year: 2026, month: 9))
        let dstDay = try XCTUnwrap(CalendarDayKey(year: 2026, month: 9, day: 6))

        for tzID in ["America/Los_Angeles", "UTC", "Asia/Tokyo", "America/Santiago"] {
            let cal = fixedCalendar(timeZoneID: tzID)
            XCTAssertEqual(
                CalendarBrowseBuilder.monthTitle(for: oct2026, calendar: cal, locale: locale),
                "October 2026",
                "monthTitle shifted in \(tzID)"
            )
            XCTAssertEqual(
                CalendarBrowseBuilder.shortMonthTitle(for: oct2026, calendar: cal, locale: locale),
                "October",
                "shortMonthTitle shifted in \(tzID)"
            )
            XCTAssertEqual(
                CalendarBrowseBuilder.dayHeading(for: oct1, calendar: cal, locale: locale),
                "Oct 1",
                "dayHeading(2026-10-01) shifted in \(tzID)"
            )
            XCTAssertEqual(
                CalendarBrowseBuilder.monthTitle(for: sep2026, calendar: cal, locale: locale),
                "September 2026",
                "monthTitle(Sep 2026) shifted in \(tzID)"
            )
            XCTAssertEqual(
                CalendarBrowseBuilder.dayHeading(for: dstDay, calendar: cal, locale: locale),
                "Sep 6",
                "dayHeading(2026-09-06 DST) shifted in \(tzID)"
            )
        }
    }

    func testBrowseModeForcesGridAndShowsZoomControlWhenLibraryScopeIsActive() {
        XCTAssertEqual(MomentsBrowseMode.grid.effectiveMode(hasLibraryScope: false), .grid)
        XCTAssertEqual(MomentsBrowseMode.calendar.effectiveMode(hasLibraryScope: false), .calendar)
        XCTAssertEqual(MomentsBrowseMode.grid.effectiveMode(hasLibraryScope: true), .grid)
        XCTAssertEqual(MomentsBrowseMode.calendar.effectiveMode(hasLibraryScope: true), .grid)

        XCTAssertTrue(MomentsBrowseMode.grid.effectiveMode(hasLibraryScope: false).showsZoomControl)
        XCTAssertFalse(MomentsBrowseMode.calendar.effectiveMode(hasLibraryScope: false).showsZoomControl)
        XCTAssertTrue(MomentsBrowseMode.calendar.effectiveMode(hasLibraryScope: true).showsZoomControl)
    }

    // MARK: - Review part 2: plurals & VoiceOver

    func testSingularAndPluralCalendarStringsInThreeLanguages() throws {
        let appBundle = Bundle.main
        let cases: [(lang: String, localeID: String, oneCTA: String, multiCTA: String, onePhoto: String, oneMemory: String)] = [
            ("en", "en_US", "Browse 1 photo from this day", "Browse 3 photos from this day", "1 photo", "1 memory"),
            ("de", "de_DE", "1 Foto dieses Tages ansehen", "3 Fotos dieses Tages ansehen", "1 Foto", "1 Erinnerung"),
            ("zh-Hans", "zh_CN", "翻看这一天的 1 张照片", "翻看这一天的 3 张照片", "1 张照片", "1 条回忆"),
        ]
        for c in cases {
            let lprojPath = try XCTUnwrap(appBundle.path(forResource: c.lang, ofType: "lproj"), "Missing \(c.lang).lproj")
            let langBundle = try XCTUnwrap(Bundle(path: lprojPath))
            let loc = Locale(identifier: c.localeID)
            XCTAssertEqual(String(localized: "Browse \(1) photos from this day", table: "MainWindow", bundle: langBundle, locale: loc), c.oneCTA)
            XCTAssertEqual(String(localized: "Browse \(3) photos from this day", table: "MainWindow", bundle: langBundle, locale: loc), c.multiCTA)
            XCTAssertEqual(String(localized: "\(1) photos", bundle: langBundle, locale: loc), c.onePhoto)
            XCTAssertEqual(String(localized: "\(1) memories", bundle: langBundle, locale: loc), c.oneMemory)
        }
    }

    func testDayCellAccessibilityLabelComposesDateCountPlaceAndWriterStatus() throws {
        let cal = fixedCalendar(timeZoneID: "UTC")
        let enBundle = try XCTUnwrap(Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        let enLocale = Locale(identifier: "en_US")
        let oct1 = try XCTUnwrap(CalendarDayKey(year: 2026, month: 10, day: 1))
        let oct14 = try XCTUnwrap(CalendarDayKey(year: 2026, month: 10, day: 14))

        let emptyCell = CalendarDayCellModel(id: oct1.id, dayKey: oct1, dayNumber: 1, coverPhotoID: nil, photoCount: 0, dotStyle: .none, primaryPlaceName: nil, seasonTone: .empty)
        XCTAssertEqual(CalendarBrowseBuilder.dayCellAccessibilityLabel(for: emptyCell, calendar: cal, locale: enLocale, bundle: enBundle), "Oct 1")

        let populatedCell = CalendarDayCellModel(id: oct14.id, dayKey: oct14, dayNumber: 14, coverPhotoID: "p1", photoCount: 1, dotStyle: .both, primaryPlaceName: "Kyoto", seasonTone: .soft)
        XCTAssertEqual(
            CalendarBrowseBuilder.dayCellAccessibilityLabel(for: populatedCell, calendar: cal, locale: enLocale, bundle: enBundle),
            "Oct 14, 1 photo, Kyoto, Both wrote"
        )
    }
}
