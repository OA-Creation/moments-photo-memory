import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// Unit tests for Batch 5 Wave 1 PR FC2 (product #40):
/// Mac filter inline people ordering/partitioning, multi-select toggling,
/// flat date quick picks reusing `MomentsCore.DateQuickPreset`, and trilingual
/// `MainWindow` strings. All data is synthetic.
@MainActor
final class LibraryFilterPeopleAndDateTests: XCTestCase {
    private func makeCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int = 12, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    // MARK: - People ordering & inline/overflow partitioning

    func testPeopleOrderingPrioritizesMeThenPartnerThenMostPhotosThenName() {
        let input: [LibraryFilterPersonChip] = [
            LibraryFilterPersonChip(id: "p-zoe", name: "Zoe", photoCount: 15, relationRank: 2),
            LibraryFilterPersonChip(id: "p-partner", name: "Lin", photoCount: 5, relationRank: 1, isPartner: true),
            LibraryFilterPersonChip(id: "p-ben", name: "Ben", photoCount: 42, relationRank: 2),
            LibraryFilterPersonChip(id: "p-me", name: "Chuan", photoCount: 2, relationRank: 0),
            LibraryFilterPersonChip(id: "p-amy", name: "Amy", photoCount: 15, relationRank: 2),
        ]

        let ordered = LibraryFilterPeoplePartition.ordered(input)
        XCTAssertEqual(ordered.map(\.id), ["p-me", "p-partner", "p-ben", "p-amy", "p-zoe"])
    }

    func testPeoplePartitionSplitsInlineAndOverflowAndCountsHiddenSelections() {
        let people = (1...9).map { index in
            LibraryFilterPersonChip(
                id: "p-\(index)",
                name: "Person \(index)",
                photoCount: 100 - index,
                relationRank: index == 1 ? 0 : (index == 2 ? 1 : 2),
                isPartner: index == 2
            )
        }

        // At or below cap: all inline, no More button.
        let small = LibraryFilterPeoplePartition.partition(Array(people.prefix(6)), maxInline: 6)
        XCTAssertEqual(small.inline.count, 6)
        XCTAssertTrue(small.overflow.isEmpty)
        XCTAssertFalse(small.hasMore)
        XCTAssertEqual(small.overflowSelectedCount(in: ["p-1", "p-2"]), 0)

        // Above cap: first 6 inline, remaining 3 behind More ›.
        let split = LibraryFilterPeoplePartition.partition(people, maxInline: 6)
        XCTAssertEqual(split.inline.map(\.id), ["p-1", "p-2", "p-3", "p-4", "p-5", "p-6"])
        XCTAssertEqual(split.overflow.map(\.id), ["p-7", "p-8", "p-9"])
        XCTAssertEqual(split.all.count, 9)
        XCTAssertTrue(split.hasMore)

        // Selections in inline do not count toward More badge; overflow selections do.
        XCTAssertEqual(split.overflowSelectedCount(in: ["p-1", "p-2"]), 0)
        XCTAssertEqual(split.overflowSelectedCount(in: ["p-1", "p-7", "p-9"]), 2)

        // Search inside More › matches localized names cleanly.
        XCTAssertEqual(LibraryFilterPeoplePartition.matching(split.all, query: "  ").count, 9)
        XCTAssertEqual(LibraryFilterPeoplePartition.matching(split.all, query: "person 8").map(\.id), ["p-8"])
    }

    // MARK: - LibraryFilterState multi-select & date quick picks

    func testFilterStateTogglePersonAndDateQuickPresets() throws {
        let suiteName = "moments.test.fc2.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = LibraryFilterState(defaults: defaults)
        let calendar = makeCalendar()
        let reference = makeDate(year: 2026, month: 12, day: 17, calendar: calendar)

        // Multi-select toggling adds/removes without dropping other people.
        state.togglePerson("alex")
        state.togglePerson("sam")
        XCTAssertEqual(LibraryFilterKeys.decodePersonIDs(state.personFilterID), ["alex", "sam"])
        state.togglePerson("alex")
        XCTAssertEqual(LibraryFilterKeys.decodePersonIDs(state.personFilterID), ["sam"])

        // Last 30 days preset sets the inclusive 30-day range and classifies as `.preset(.last30Days)`.
        state.applyDateQuickPreset(.last30Days, relativeTo: reference, calendar: calendar)
        XCTAssertEqual(
            LibraryFilterDateHelper.selection(
                fromInterval: state.fromDateInterval,
                toInterval: state.toDateInterval,
                relativeTo: reference,
                calendar: calendar
            ),
            .preset(.last30Days)
        )
        XCTAssertEqual(state.dateModeRaw, DateFilterMode.days.rawValue)
        XCTAssertEqual(
            LibraryFilterDateHelper.displayLabel(
                fromInterval: state.fromDateInterval,
                toInterval: state.toDateInterval,
                modeRaw: state.dateModeRaw,
                relativeTo: reference,
                calendar: calendar
            ),
            LibraryFilterDateHelper.presetTitle(.last30Days)
        )

        // Switching directly to Last year updates range & classifies as `.preset(.lastYear)`.
        state.applyDateQuickPreset(.lastYear, relativeTo: reference, calendar: calendar)
        XCTAssertEqual(
            LibraryFilterDateHelper.selection(
                fromInterval: state.fromDateInterval,
                toInterval: state.toDateInterval,
                relativeTo: reference,
                calendar: calendar
            ),
            .preset(.lastYear)
        )
        XCTAssertEqual(state.dateModeRaw, DateFilterMode.year.rawValue)

        // Tapping the active preset again clears the date filter.
        state.applyDateQuickPreset(.lastYear, relativeTo: reference, calendar: calendar)
        XCTAssertEqual(state.fromDateInterval, 0)
        XCTAssertEqual(state.toDateInterval, 0)
        XCTAssertEqual(
            LibraryFilterDateHelper.selection(
                fromInterval: state.fromDateInterval,
                toInterval: state.toDateInterval,
                relativeTo: reference,
                calendar: calendar
            ),
            .none
        )

        // Custom range classifies as `.custom` and formats via `DateFilterMode.label`.
        let oct14 = makeDate(year: 2026, month: 10, day: 14, hour: 0, calendar: calendar)
        let oct18 = makeDate(year: 2026, month: 10, day: 18, hour: 0, calendar: calendar)
        state.fromDateInterval = oct14.timeIntervalSince1970
        state.toDateInterval = oct18.timeIntervalSince1970
        state.dateModeRaw = DateFilterMode.days.rawValue
        XCTAssertEqual(
            LibraryFilterDateHelper.selection(
                fromInterval: state.fromDateInterval,
                toInterval: state.toDateInterval,
                relativeTo: reference,
                calendar: calendar
            ),
            .custom
        )
        XCTAssertEqual(
            LibraryFilterDateHelper.displayLabel(
                fromInterval: state.fromDateInterval,
                toInterval: state.toDateInterval,
                modeRaw: state.dateModeRaw,
                relativeTo: reference,
                calendar: calendar
            ),
            DateFilterMode.label(from: oct14, to: oct18, modeRaw: DateFilterMode.days.rawValue)
        )
    }

    func testMainWindowFC2StringsResolveInThreeLanguages() throws {
        let appBundle = Bundle.main
        let expected: [(key: String, zh: String, de: String)] = [
            ("Last 30 days", "近 30 天", "Letzte 30 Tage"),
            ("Last year", "去年", "Letztes Jahr"),
            ("Custom…", "自定义…", "Eigener Zeitraum …"),
            ("Other filters", "其他条件", "Weitere Filter"),
            ("Custom date range", "自定义日期范围", "Eigener Zeitraum"),
            ("More (%lld)", "更多（%lld）", "Mehr (%lld)"),
            ("%lld selected (together)", "已选 %lld 人（同框）", "%lld ausgewählt (gemeinsam)"),
            ("Pick one or more", "点选多人同框", "Eine oder mehrere wählen"),
            ("Search people", "搜索人物", "Personen suchen"),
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
                    "Unexpected \(lang) translation for \(item.key)"
                )
            }
        }
    }
}
