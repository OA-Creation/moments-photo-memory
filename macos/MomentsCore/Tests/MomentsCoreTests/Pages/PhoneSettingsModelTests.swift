import XCTest
@testable import MomentsCore

/// Pure rules for the iPhone Settings screen (mock-up A7): partner status,
/// sync line priority, version formatting, and privacy-safe diagnostics.
final class PhoneSettingsModelTests: XCTestCase {
    func testJoinedShareWithChaptersShowsPartnerBadgeAndUpToDate() {
        let syncTime = Date(timeIntervalSince1970: 1_700_000_000)
        let inputs = PhoneSettingsRule.Inputs(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined),
            sharedChapterCount: 3,
            partnerName: "  Alex  ",
            lastSync: syncTime,
            appVersion: "1.0",
            buildNumber: "12"
        )
        let result = PhoneSettingsRule.presentation(inputs)

        XCTAssertEqual(result.partnerHeading, .partner(name: "Alex"))
        XCTAssertEqual(result.partnerSubtitle, .sharedChapters(3))
        XCTAssertEqual(result.partnerBadge, .joined)
        XCTAssertTrue(result.showsSyncRow)
        XCTAssertEqual(result.syncStatus, .upToDate(syncTime))
        XCTAssertFalse(result.syncIsProblem)
        XCTAssertEqual(result.versionText, "1.0 (12)")
    }

    func testBlankPartnerNameFallsBackToNilForDefaultLabel() {
        let inputs = PhoneSettingsRule.Inputs(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined),
            sharedChapterCount: 2,
            partnerName: "   "
        )
        let result = PhoneSettingsRule.presentation(inputs)

        XCTAssertEqual(result.partnerHeading, .partner(name: nil))
        XCTAssertEqual(result.partnerSubtitle, .sharedChapters(2))
        XCTAssertEqual(result.syncStatus, .upToDate(nil))
    }

    func testEmptyJoinedLibraryWithoutLastSyncWaitsForFirstSync() {
        let inputs = PhoneSettingsRule.Inputs(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined),
            sharedChapterCount: 0
        )
        let result = PhoneSettingsRule.presentation(inputs)

        XCTAssertEqual(result.partnerSubtitle, .sharedChapters(0))
        XCTAssertEqual(result.syncStatus, .waitingForFirstSync)
        XCTAssertFalse(result.syncIsProblem)
    }

    func testNotSharedSignedOutUnavailableAndCheckingHideSyncRow() {
        let notShared = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .none),
            sharedChapterCount: 0
        ))
        XCTAssertEqual(notShared.partnerHeading, .noSharedChapters)
        XCTAssertEqual(notShared.partnerBadge, .none)
        XCTAssertFalse(notShared.showsSyncRow)

        let signedOut = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedOut),
            sharedChapterCount: 0
        ))
        XCTAssertEqual(signedOut.partnerHeading, .signInToICloud)
        XCTAssertFalse(signedOut.showsSyncRow)

        let unavailable = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .unavailableInThisBuild),
            sharedChapterCount: 0
        ))
        XCTAssertEqual(unavailable.partnerHeading, .unavailableInThisBuild)
        XCTAssertFalse(unavailable.showsSyncRow)

        let checking = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .checking),
            sharedChapterCount: 0
        ))
        XCTAssertEqual(checking.partnerHeading, .checking)
        XCTAssertFalse(checking.showsSyncRow)
    }

    func testJoiningAndInvitedShowWaitingBadge() {
        let joining = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joining, incoming: 24),
            sharedChapterCount: 0
        ))
        XCTAssertEqual(joining.partnerHeading, .partner(name: nil))
        XCTAssertEqual(joining.partnerSubtitle, .joining)
        XCTAssertEqual(joining.partnerBadge, .waiting)
        XCTAssertTrue(joining.showsSyncRow)
        XCTAssertEqual(joining.syncStatus, .syncing(remaining: 24))
        XCTAssertFalse(joining.syncIsProblem)

        let invited = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .invited),
            sharedChapterCount: 2
        ))
        XCTAssertEqual(invited.partnerHeading, .invitationSent)
        XCTAssertEqual(invited.partnerSubtitle, .sharedChapters(2))
        XCTAssertEqual(invited.partnerBadge, .waiting)
        XCTAssertTrue(invited.showsSyncRow)
    }

    func testSyncStatusPriorityMatchesProblemsBeforeTransfer() {
        let baseFacts = SyncStatusFacts(
            account: .signedIn,
            sharing: .joined,
            isOnline: false,
            unsent: 3,
            incoming: 24,
            needsUpdate: true
        )

        let full = PhoneSettingsRule.presentation(.init(
            facts: baseFacts,
            sharedChapterCount: 3,
            storageFull: true,
            syncError: "CKError"
        ))
        XCTAssertEqual(full.syncStatus, .storageFull)
        XCTAssertTrue(full.syncIsProblem)

        let update = PhoneSettingsRule.presentation(.init(
            facts: baseFacts,
            sharedChapterCount: 3,
            storageFull: false
        ))
        XCTAssertEqual(update.syncStatus, .updateNeeded)
        XCTAssertTrue(update.syncIsProblem)

        let offline = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: false, unsent: 3, incoming: 12),
            sharedChapterCount: 3
        ))
        XCTAssertEqual(offline.syncStatus, .offline(unsent: 3))
        XCTAssertTrue(offline.syncIsProblem)

        let syncError = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, unsent: 2),
            sharedChapterCount: 3,
            syncError: "Temporary error"
        ))
        XCTAssertEqual(syncError.syncStatus, .error("Temporary error"))
        XCTAssertTrue(syncError.syncIsProblem)

        let incoming = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, unsent: 2, incoming: 12),
            sharedChapterCount: 3
        ))
        XCTAssertEqual(incoming.syncStatus, .syncing(remaining: 12))
        XCTAssertFalse(incoming.syncIsProblem)

        let waiting = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, unsent: 2),
            sharedChapterCount: 3
        ))
        XCTAssertEqual(waiting.syncStatus, .waitingToSend(2))
        XCTAssertFalse(waiting.syncIsProblem)
    }

    func testSyncDiagnosticsKeepsOnlyStatesCountsAndErrorCodes() {
        let last = Date(timeIntervalSince1970: 1_700_000_000)
        let diag = PhoneSettingsRule.syncDiagnostics(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, unsent: 4, incoming: 10),
            sharedChapterCount: 3,
            lastSync: last,
            lastSyncError: "CKErrorDomain/2 > CKErrorDomain/14",
            lastSharingError: "should be stripped because it has spaces"
        )

        XCTAssertEqual(diag.state, .sharedPartner)
        XCTAssertEqual(diag.sharedChapters, 3)
        XCTAssertTrue(diag.partnerJoined)
        XCTAssertEqual(diag.changesWaiting, 4)
        XCTAssertTrue(diag.isSyncing)
        XCTAssertEqual(diag.lastSync, last)
        XCTAssertEqual(diag.lastSyncError, "CKErrorDomain/2 > CKErrorDomain/14")
        XCTAssertNil(diag.lastSharingError)

        let report = DiagnosticsReport(
            appVersion: "0.10.0",
            buildNumber: "42",
            systemVersion: "26.0",
            systemName: "iOS",
            architecture: "arm64",
            language: "zh-Hans",
            createdAt: last,
            sync: diag,
            counts: [("chapters", 3), ("photos", 30)],
            events: []
        )
        let text = report.text
        XCTAssertTrue(text.contains("iOS: 26.0"))
        XCTAssertTrue(text.contains("state: shared (partner side)"))
        XCTAssertTrue(text.contains("shared chapters: 3"))
        XCTAssertTrue(text.contains("last sync error: CKErrorDomain/2 > CKErrorDomain/14"))
        XCTAssertFalse(text.contains("should be stripped"))

        let details = PhoneSettingsRule.uploadDetails(for: report, osVersion: "26.0.1")
        XCTAssertEqual(details, DiagnosticsUpload.Details(
            appVersion: "0.10.0 (42)",
            platform: "iOS 26.0.1 · arm64",
            language: "zh-Hans"
        ))
    }

    func testSyncDiagnosticsMapsEveryAccountAndSharingState() {
        XCTAssertEqual(
            PhoneSettingsRule.syncDiagnostics(facts: SyncStatusFacts(account: .unavailableInThisBuild), sharedChapterCount: 0).state,
            .unavailable
        )
        XCTAssertEqual(
            PhoneSettingsRule.syncDiagnostics(facts: SyncStatusFacts(account: .checking), sharedChapterCount: 0).state,
            .checking
        )
        XCTAssertEqual(
            PhoneSettingsRule.syncDiagnostics(facts: SyncStatusFacts(account: .signedOut), sharedChapterCount: 0).state,
            .signedOut
        )
        XCTAssertEqual(
            PhoneSettingsRule.syncDiagnostics(facts: SyncStatusFacts(account: .signedIn, sharing: .none), sharedChapterCount: 0).state,
            .notShared
        )
        XCTAssertEqual(
            PhoneSettingsRule.syncDiagnostics(facts: SyncStatusFacts(account: .signedIn, sharing: .invited), sharedChapterCount: 1).state,
            .invited
        )
        let joining = PhoneSettingsRule.syncDiagnostics(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joining),
            sharedChapterCount: 0
        )
        XCTAssertEqual(joining.state, .sharedPartner)
        XCTAssertFalse(joining.partnerJoined)
    }

    func testOwnZoneActiveShowsSyncRowEvenWhenNotSharedAndKeepsSharedCountSeparate() {
        let syncTime = Date(timeIntervalSince1970: 1_700_000_200)
        let notSharedOwnZone = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .none),
            sharedChapterCount: 0,
            lastSync: syncTime,
            ownZoneActive: true,
            totalChapterCount: 5
        ))
        XCTAssertEqual(notSharedOwnZone.partnerHeading, .noSharedChapters)
        XCTAssertEqual(notSharedOwnZone.partnerSubtitle, .none)
        XCTAssertTrue(notSharedOwnZone.showsSyncRow)
        XCTAssertEqual(notSharedOwnZone.syncStatus, .upToDate(syncTime))
        XCTAssertFalse(notSharedOwnZone.syncIsProblem)

        let ownZoneAndShared = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined),
            sharedChapterCount: 2,
            partnerName: "Sam",
            ownZoneActive: true,
            totalChapterCount: 9
        ))
        XCTAssertEqual(ownZoneAndShared.partnerSubtitle, .sharedChapters(2))
        XCTAssertTrue(ownZoneAndShared.showsSyncRow)
        XCTAssertEqual(ownZoneAndShared.syncStatus, .upToDate(nil))
    }
}
