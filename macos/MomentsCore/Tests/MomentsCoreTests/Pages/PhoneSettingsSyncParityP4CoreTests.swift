import Foundation
import MomentsCore
import XCTest

final class PhoneSettingsSyncParityP4CoreTests: XCTestCase {
    func testCanSyncNowForOwnZoneAndSharedStates() {
        let ownZoneOnly = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .none, isOnline: true),
            sharedChapterCount: 0,
            lastSync: Date(timeIntervalSince1970: 1_700_000_000),
            ownZoneActive: true,
            totalChapterCount: 4
        ))
        XCTAssertTrue(ownZoneOnly.showsSyncRow)
        XCTAssertTrue(ownZoneOnly.canSyncNow)
        XCTAssertFalse(ownZoneOnly.isSyncingNow)

        let sharedUpToDate = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true),
            sharedChapterCount: 3,
            lastSync: Date(timeIntervalSince1970: 1_700_000_000)
        ))
        XCTAssertTrue(sharedUpToDate.showsSyncRow)
        XCTAssertTrue(sharedUpToDate.canSyncNow)
        XCTAssertFalse(sharedUpToDate.isSyncingNow)
    }

    func testCanSyncNowDisabledWhileSyncingOfflineOrUpdateNeeded() {
        let syncing = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true),
            sharedChapterCount: 2,
            isSyncing: true
        ))
        XCTAssertFalse(syncing.canSyncNow)
        XCTAssertTrue(syncing.isSyncingNow)

        let incoming = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true, incoming: 5),
            sharedChapterCount: 2
        ))
        XCTAssertFalse(incoming.canSyncNow)
        XCTAssertTrue(incoming.isSyncingNow)

        let offline = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: false, unsent: 2),
            sharedChapterCount: 2
        ))
        XCTAssertFalse(offline.canSyncNow)
        XCTAssertFalse(offline.isSyncingNow)

        let updateNeeded = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true, needsUpdate: true),
            sharedChapterCount: 2
        ))
        XCTAssertFalse(updateNeeded.canSyncNow)
        XCTAssertFalse(updateNeeded.isSyncingNow)

        let signedOut = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedOut, sharing: .none, isOnline: true),
            sharedChapterCount: 0
        ))
        XCTAssertFalse(signedOut.showsSyncRow)
        XCTAssertFalse(signedOut.canSyncNow)
    }

    func testCanSyncNowAllowsManualRetryOnOnlineStorageFullOrSyncError() {
        let storageFull = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true),
            sharedChapterCount: 2,
            storageFull: true
        ))
        XCTAssertTrue(storageFull.canSyncNow)
        XCTAssertFalse(storageFull.isSyncingNow)

        let syncError = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true),
            sharedChapterCount: 2,
            syncError: "iCloud is busy right now. Moments tries again later."
        ))
        XCTAssertTrue(syncError.canSyncNow)
        XCTAssertFalse(syncError.isSyncingNow)
    }
}
