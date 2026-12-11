import Foundation
import MomentsCore
import XCTest
@testable import MomentsPhone

/// W1 iPhone status & diagnostics resilience tests (S-07):
/// - `PhoneStatus.combinedTrouble` / `syncErrorMessage` picks higher severity
///   so `.offline` on `shared` never masks `.notSavedHere` or `.signedOut` on `ownSync`;
/// - `PhoneStatus.combinedErrorCode` picks the error code of the more severe zone;
/// - `PhoneDiagnosticsReportBuilder.build` carries `isOwner`, `lastSyncError`,
///   `lastSharingError`, and `ownSync`.
@MainActor
final class PhoneStatusResilienceW1Tests: XCTestCase {
    func testCombinedSyncErrorPicksHigherSeverityAcrossZones() {
        // Mild `.offline` on shared MUST NOT mask severe `.notSavedHere` on ownSync.
        XCTAssertEqual(
            PhoneStatus.combinedTrouble(shared: .offline, own: .notSavedHere),
            .notSavedHere
        )
        XCTAssertNotNil(
            PhoneStatus.syncErrorMessage(shared: .offline, own: .notSavedHere),
            "offline on shared must never swallow notSavedHere on ownSync"
        )

        // `.busy` on shared + `.signedOut` on ownSync -> picks `.signedOut`.
        XCTAssertEqual(
            PhoneStatus.combinedTrouble(shared: .busy, own: .signedOut),
            .signedOut
        )

        // Offline alone (or on both) stays suppressed as an error string.
        XCTAssertNil(PhoneStatus.syncErrorMessage(shared: .offline, own: .offline))
        XCTAssertNil(PhoneStatus.syncErrorMessage(shared: nil, own: nil))
    }

    func testCombinedErrorCodePrefersHigherSeverityOrStorageFullZone() {
        var shared = CloudSyncEngine.Status()
        shared.trouble = .offline
        shared.lastErrorCode = "CKErrorDomain/4"

        var own = CloudSyncEngine.Status()
        own.trouble = .notSavedHere
        own.lastErrorCode = "NSCocoaErrorDomain/1570"

        XCTAssertEqual(PhoneStatus.combinedErrorCode(shared: shared, own: own), "NSCocoaErrorDomain/1570")

        var idleShared = CloudSyncEngine.Status()
        idleShared.lastErrorCode = nil
        var fullOwn = CloudSyncEngine.Status()
        fullOwn.storageFull = true
        fullOwn.lastErrorCode = "CKErrorDomain/25"
        XCTAssertEqual(PhoneStatus.combinedErrorCode(shared: idleShared, own: fullOwn), "CKErrorDomain/25")
    }

    func testPhoneDiagnosticsReportBuilderCarriesOwnerRoleErrorsAndOwnSync() {
        let now = Date(timeIntervalSince1970: 1_700_001_000)
        let own = SyncDiagnostics.OwnZone(
            isActive: true,
            changesWaiting: 3,
            isSyncing: false,
            storageFull: false,
            lastSync: now,
            lastSyncError: "CKErrorDomain/34"
        )
        let report = PhoneDiagnosticsReportBuilder.build(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, unsent: 2),
            cards: [],
            isOwner: true,
            lastSync: now,
            isSyncing: false,
            lastSyncError: "CKErrorDomain/4",
            lastSharingError: "CKErrorDomain/9",
            ownSync: own,
            now: now
        )
        let text = report.text
        XCTAssertTrue(text.contains("  state: shared (owner side)\n"), text)
        XCTAssertTrue(text.contains("  last sync error: CKErrorDomain/4\n"), text)
        XCTAssertTrue(text.contains("  last sharing error: CKErrorDomain/9\n"), text)
        XCTAssertTrue(text.contains("  own zone active: yes\n"), text)
        XCTAssertTrue(text.contains("  own changes waiting: 3\n"), text)
        XCTAssertTrue(text.contains("  own last sync error: CKErrorDomain/34\n"), text)
    }
}
