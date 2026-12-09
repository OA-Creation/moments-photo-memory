import XCTest
@testable import MomentsCore

/// Pure presentation logic for iPhone status notices, sync progress and
/// external links.
final class StatusPresentationTests: XCTestCase {
    func testSyncProgressStartsAtFloorAndAdvancesAsRemainingDrops() {
        var tracker = SyncProgressTracker()
        XCTAssertNil(tracker.update(remaining: nil))
        XCTAssertEqual(tracker.peak, 0)

        let first = tracker.update(remaining: 100)
        XCTAssertEqual(first ?? -1, SyncProgressTracker.minimumVisibleFraction, accuracy: 0.0001)
        XCTAssertEqual(tracker.peak, 100)

        // Still under the floor (5% done) stays at minimumVisibleFraction.
        let early = tracker.update(remaining: 95)
        XCTAssertEqual(early ?? -1, SyncProgressTracker.minimumVisibleFraction, accuracy: 0.0001)

        // Halfway done.
        let half = tracker.update(remaining: 50)
        XCTAssertEqual(half ?? -1, 0.5, accuracy: 0.0001)

        // If a larger batch arrives mid-sync, peak grows without crashing.
        let bigger = tracker.update(remaining: 200)
        XCTAssertEqual(tracker.peak, 200)
        XCTAssertEqual(bigger ?? -1, SyncProgressTracker.minimumVisibleFraction, accuracy: 0.0001)

        let almostDone = tracker.update(remaining: 20)
        XCTAssertEqual(almostDone ?? -1, 0.9, accuracy: 0.0001)

        // Completing resets peak so the next batch starts fresh.
        XCTAssertNil(tracker.update(remaining: 0))
        XCTAssertEqual(tracker.peak, 0)
        XCTAssertEqual(SyncProgressTracker.fraction(remaining: 0, peak: 50), 1)
    }

    func testJoiningKeepsSyncingNoticeAlongsideJoiningBanner() {
        let joining = DemoScenario.joining.facts
        XCTAssertEqual(
            StatusNoticePresentation.visibleNotices(for: joining),
            [.syncing(remaining: DemoScenario.syncingRemaining)]
        )
        XCTAssertEqual(StatusNoticePresentation.floatingNotices(for: joining), [])
        XCTAssertEqual(
            StatusNoticePresentation.inlineNotices(for: joining),
            [.syncing(remaining: DemoScenario.syncingRemaining)]
        )

        let joiningOffline = SyncStatusFacts(
            account: .signedIn,
            sharing: .joining,
            isOnline: false,
            unsent: 2,
            incoming: 24,
            needsUpdate: true
        )
        XCTAssertEqual(
            StatusNoticePresentation.visibleNotices(for: joiningOffline),
            [.updateNeeded, .offline(unsent: 2)]
        )
        XCTAssertEqual(
            StatusNoticePresentation.floatingNotices(for: joiningOffline),
            [.offline(unsent: 2)]
        )
        XCTAssertEqual(
            StatusNoticePresentation.inlineNotices(for: joiningOffline),
            [.updateNeeded]
        )
    }

    func testFloatingAndInlinePlacementMatchesAllDemoScenarios() {
        for scenario in [DemoScenario.empty, .threeChapters, .signedOut, .notShared] {
            XCTAssertEqual(StatusNoticePresentation.visibleNotices(for: scenario.facts), [])
            XCTAssertEqual(StatusNoticePresentation.floatingNotices(for: scenario.facts), [])
            XCTAssertEqual(StatusNoticePresentation.inlineNotices(for: scenario.facts), [])
        }

        XCTAssertEqual(StatusNoticePresentation.floatingNotices(for: DemoScenario.joining.facts), [])
        XCTAssertEqual(
            StatusNoticePresentation.inlineNotices(for: DemoScenario.joining.facts),
            [.syncing(remaining: DemoScenario.syncingRemaining)]
        )

        XCTAssertEqual(
            StatusNoticePresentation.floatingNotices(for: DemoScenario.offline.facts),
            [.offline(unsent: 3)]
        )
        XCTAssertEqual(StatusNoticePresentation.inlineNotices(for: DemoScenario.offline.facts), [])

        XCTAssertEqual(StatusNoticePresentation.floatingNotices(for: DemoScenario.syncing.facts), [])
        XCTAssertEqual(
            StatusNoticePresentation.inlineNotices(for: DemoScenario.syncing.facts),
            [.syncing(remaining: DemoScenario.syncingRemaining)]
        )

        XCTAssertEqual(StatusNoticePresentation.floatingNotices(for: DemoScenario.updateNeeded.facts), [])
        XCTAssertEqual(
            StatusNoticePresentation.inlineNotices(for: DemoScenario.updateNeeded.facts),
            [.updateNeeded]
        )
    }

    func testNoticePlacementIdentifiersSymbolsAndSyncingExtraction() {
        let notices: [StatusNotice] = [.updateNeeded, .offline(unsent: 3), .syncing(remaining: 12)]
        XCTAssertEqual(StatusNoticePresentation.placement(for: .offline(unsent: 0)), .floating)
        XCTAssertEqual(StatusNoticePresentation.placement(for: .syncing(remaining: 5)), .inline)
        XCTAssertEqual(StatusNoticePresentation.placement(for: .updateNeeded), .inline)

        XCTAssertEqual(StatusNoticePresentation.identifier(for: .updateNeeded), "status.updateNeeded")
        XCTAssertEqual(StatusNoticePresentation.identifier(for: .offline(unsent: 0)), "status.offline")
        XCTAssertEqual(StatusNoticePresentation.identifier(for: .syncing(remaining: 5)), "status.syncing")

        XCTAssertEqual(StatusNoticePresentation.symbolName(for: .updateNeeded), "arrow.up.circle")
        XCTAssertEqual(StatusNoticePresentation.symbolName(for: .offline(unsent: 1)), "icloud.slash")
        XCTAssertEqual(StatusNoticePresentation.symbolName(for: .syncing(remaining: 5)), "arrow.triangle.2.circlepath")

        XCTAssertEqual(StatusNoticePresentation.syncingRemaining(in: notices), 12)
        XCTAssertNil(StatusNoticePresentation.syncingRemaining(in: [.updateNeeded, .offline(unsent: 1)]))
    }

    func testExternalLinksUseExpectedSchemes() {
        XCTAssertEqual(PhoneExternalLinks.testFlightURL.scheme, "itms-beta")
        XCTAssertEqual(PhoneExternalLinks.testFlightAppStoreURL.scheme, "https")
        XCTAssertEqual(PhoneExternalLinks.testFlightAppStoreURL.host, "apps.apple.com")
    }
}
