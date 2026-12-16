import Foundation
import MomentsCore
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

@MainActor
final class PhoneSettings2C1Tests: XCTestCase {
    func testSyncAccessibilityUsesContainForProblemStatesAndCombineForInlineStates() {
        XCTAssertTrue(SettingsPage.usesContainedSyncAccessibility(for: .storageFull))
        XCTAssertTrue(SettingsPage.usesContainedSyncAccessibility(for: .updateNeeded))
        XCTAssertTrue(SettingsPage.usesContainedSyncAccessibility(for: .error("Temporary error")))

        XCTAssertFalse(SettingsPage.usesContainedSyncAccessibility(for: .offline(unsent: 0)))
        XCTAssertFalse(SettingsPage.usesContainedSyncAccessibility(for: .syncing(remaining: 3)))
        XCTAssertFalse(SettingsPage.usesContainedSyncAccessibility(for: .waitingToSend(2)))
        XCTAssertFalse(SettingsPage.usesContainedSyncAccessibility(for: .upToDate(Date())))
        XCTAssertFalse(SettingsPage.usesContainedSyncAccessibility(for: .waitingForFirstSync))
    }

    func testSettingsAndPushedSubpagesHostCleanly() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        let shelf = ChapterShelf(store: store, decisions: LibraryDecisions.shared)
        let status = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true),
            ownZoneActive: true
        )

        let settingsHost = UIHostingController(
            rootView: SettingsPage(syncError: "Could not reach iCloud")
                .environment(status)
                .environment(shelf)
        )
        settingsHost.loadViewIfNeeded()
        XCTAssertNotNil(settingsHost.view)

        let pushedAIHost = UIHostingController(rootView: PhoneAIModelSheet(isPushed: true))
        pushedAIHost.loadViewIfNeeded()
        XCTAssertNotNil(pushedAIHost.view)

        let report = PhoneDiagnosticsReportBuilder.build(facts: status.facts, cards: [])
        let pushedDiagnosticsHost = UIHostingController(
            rootView: PhoneSendDiagnosticsSheet(report: report, isPushed: true)
        )
        pushedDiagnosticsHost.loadViewIfNeeded()
        XCTAssertNotNil(pushedDiagnosticsHost.view)

        let standaloneDiagnosticsHost = UIHostingController(
            rootView: PhoneSendDiagnosticsSheet(report: report, isPushed: false)
        )
        standaloneDiagnosticsHost.loadViewIfNeeded()
        XCTAssertNotNil(standaloneDiagnosticsHost.view)
    }
}
