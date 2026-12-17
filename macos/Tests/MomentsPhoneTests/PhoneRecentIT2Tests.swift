import MomentsCore
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

@MainActor
final class PhoneRecentIT2Tests: XCTestCase {
    private var tempSuiteNames: [String] = []

    override func tearDown() {
        for suiteName in tempSuiteNames {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        tempSuiteNames.removeAll()
        super.tearDown()
    }

    private func makeTempDefaults() -> UserDefaults {
        let suiteName = "moments.test.it2.dismiss.\(UUID().uuidString)"
        tempSuiteNames.append(suiteName)
        return UserDefaults(suiteName: suiteName)!
    }

    private static func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    func testTodayCardDismissStorePersistsAcrossReloadsAndExpiresNextDay() {
        let defaults = makeTempDefaults()
        let utc = Self.utcCalendar()
        let day1 = utc.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 10))!
        let day2 = utc.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 9))!

        let store = RecentTodayCardDismissStore(persistsIn: defaults)
        XCTAssertFalse(store.isDismissed(on: day1, calendar: utc))

        store.dismissToday(now: day1, calendar: utc)
        XCTAssertEqual(store.dismissedDayKey, "2026-12-17")
        XCTAssertEqual(defaults.string(forKey: TodayCardPolicy.storageKey(for: .onThisDay)), "2026-12-17")
        XCTAssertTrue(store.isDismissed(on: day1, calendar: utc))
        XCTAssertFalse(store.isDismissed(on: day2, calendar: utc))

        // Reloading from the same defaults preserves today's dismissal and expires tomorrow.
        let reloaded = RecentTodayCardDismissStore(persistsIn: defaults)
        XCTAssertTrue(reloaded.isDismissed(on: day1, calendar: utc))
        XCTAssertFalse(reloaded.isDismissed(on: day2, calendar: utc))
    }

    func testTodayCardDismissStoreLiveOrInMemoryRespectsModeWithIsolatedDefaults() {
        let defaults = makeTempDefaults()
        let utc = Self.utcCalendar()
        let day = utc.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 10))!
        let key = TodayCardPolicy.storageKey(for: .onThisDay)

        // Synthetic and inactive modes keep dismissals in memory and never write to defaults.
        let syntheticStore = RecentTodayCardDismissStore.liveOrInMemory(
            mode: .synthetic(.authorized, limitedCount: 4, includePeople: true),
            defaults: defaults
        )
        syntheticStore.dismissToday(now: day, calendar: utc)
        XCTAssertTrue(syntheticStore.isDismissed(on: day, calendar: utc))
        XCTAssertNil(defaults.string(forKey: key))

        let inactiveStore = RecentTodayCardDismissStore.liveOrInMemory(mode: .inactive, defaults: defaults)
        inactiveStore.dismissToday(now: day, calendar: utc)
        XCTAssertTrue(inactiveStore.isDismissed(on: day, calendar: utc))
        XCTAssertNil(defaults.string(forKey: key))

        // Live mode persists into the injected defaults suite and survives reload.
        let liveStore = RecentTodayCardDismissStore.liveOrInMemory(mode: .live, defaults: defaults)
        liveStore.dismissToday(now: day, calendar: utc)
        XCTAssertEqual(defaults.string(forKey: key), "2026-12-17")
        let reloaded = RecentTodayCardDismissStore.liveOrInMemory(mode: .live, defaults: defaults)
        XCTAssertTrue(reloaded.isDismissed(on: day, calendar: utc))
    }

    func testNotImportedHintPolicyShowsOnlyWhenUnimported() {
        XCTAssertTrue(RecentNotImportedHintPolicy.shouldShow(isImportedToLibrary: false))
        XCTAssertFalse(RecentNotImportedHintPolicy.shouldShow(isImportedToLibrary: true))
        XCTAssertFalse(RecentNotImportedHintPolicy.shouldShow(isImportedToLibrary: false, isEnabled: false))
        XCTAssertFalse(RecentNotImportedHintPolicy.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func testPhoneRouterShowMomentsPeopleFilterRoutesAndConsumesOnce() {
        let router = PhoneRouter()
        router.tab = .recent
        router.isShowingSettings = true
        router.isSelectingMoments = true
        router.momentsPath = [.photo("D0001", memoryID: nil)]

        router.showMomentsPeopleFilter()

        XCTAssertEqual(router.tab, .moments)
        XCTAssertFalse(router.isShowingSettings)
        XCTAssertFalse(router.isSelectingMoments)
        XCTAssertTrue(router.momentsPath.isEmpty)
        XCTAssertEqual(router.pendingMomentsFilterRequest, .people)

        XCTAssertEqual(router.consumePendingMomentsFilterRequest(), .people)
        XCTAssertNil(router.pendingMomentsFilterRequest)
        XCTAssertNil(router.consumePendingMomentsFilterRequest())

        // Unrelated navigation clears any stale pending filter request.
        router.showMomentsPeopleFilter()
        XCTAssertEqual(router.pendingMomentsFilterRequest, .people)
        router.showChaptersForJoining()
        XCTAssertEqual(router.tab, .chapters)
        XCTAssertNil(router.pendingMomentsFilterRequest)
    }

    func testChaptersFilterSheetInitialSubpageHook() {
        XCTAssertEqual(ChaptersFilterSheet.initialPath(for: nil), [])
        XCTAssertEqual(ChaptersFilterSheet.initialPath(for: .people), [.people])

        let people = [
            PhonePeople.Entry(id: "p1", name: "Alex", photoCount: 12, relation: nil, avatarFileURL: nil),
            PhonePeople.Entry(id: "p2", name: "Sam", photoCount: 8, relation: nil, avatarFileURL: nil)
        ]
        let host = UIHostingController(rootView: ChaptersFilterSheet(
            entries: [],
            people: people,
            initialFilter: .none,
            initialSubpage: .people,
            onApply: { _ in },
            onCancel: {}
        ))
        host.loadViewIfNeeded()
        XCTAssertNotNil(host.view)
    }
}
