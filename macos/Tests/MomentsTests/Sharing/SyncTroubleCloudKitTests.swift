import CloudKit
import Foundation
import MomentsCore
import XCTest

/// `SyncTrouble.of(_:)` with the errors CloudKit and URL loading really
/// make, as they reach the sync engine. The package matches them by domain
/// and code without linking CloudKit, and its own tests build them by hand
/// (`SyncTroubleTests`); these check that the real ones look the same.
/// Synthetic record names only.
final class SyncTroubleCloudKitTests: XCTestCase {
    private let zoneID = CKRecordZone.ID(zoneName: "moments-shared", ownerName: CKCurrentUserDefaultName)

    func testCloudKitsDomainIsTheOneThePackageMatches() {
        XCTAssertEqual(CKError.errorDomain, SyncTrouble.cloudKitDomain)
        let bridged: NSError = CKError(.networkFailure) as NSError
        XCTAssertEqual(bridged.domain, SyncTrouble.cloudKitDomain)
    }

    func testCloudKitErrorsAreToldInTheAppsOwnWords() {
        let expected: [(code: CKError.Code, trouble: SyncTrouble?)] = [
            (.networkUnavailable, .offline),
            (.networkFailure, .offline),
            (.serviceUnavailable, .busy),
            (.requestRateLimited, .busy),
            (.zoneBusy, .busy),
            (.notAuthenticated, .signedOut),
            (.accountTemporarilyUnavailable, .signedOut),
            (.serverResponseLost, .busy),
            (.operationCancelled, nil),
            (.changeTokenExpired, nil),
            (.quotaExceeded, nil),
            (.zoneNotFound, nil),
            (.userDeletedZone, nil),
            (.serverRecordChanged, nil),
            (.unknownItem, nil),
            (.batchRequestFailed, nil),
            (.permissionFailure, .other),
            (.serverRejectedRequest, .other),
            (.invalidArguments, .other),
            (.internalError, .other),
        ]
        for item in expected {
            let error: CKError = CKError(item.code)
            XCTAssertEqual(SyncTrouble.of(error), item.trouble, "CKError \(item.code.rawValue)")
        }
    }

    func testAPartialFailureIsToldByItsMostSeriousItem() {
        let first: CKRecord.ID = CKRecord.ID(recordName: "synthetic-photo-1", zoneID: zoneID)
        let second: CKRecord.ID = CKRecord.ID(recordName: "synthetic-photo-2", zoneID: zoneID)
        let onlyBusy: [CKRecord.ID: CKError] = [first: CKError(.zoneBusy), second: CKError(.requestRateLimited)]
        let busy: CKError = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: onlyBusy])
        XCTAssertEqual(SyncTrouble.of(busy), .busy)

        let busyAndRefused: [CKRecord.ID: CKError] = [first: CKError(.zoneBusy), second: CKError(.permissionFailure)]
        let refused: CKError = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: busyAndRefused])
        XCTAssertEqual(SyncTrouble.of(refused), .other)

        let withItsBatch: [CKRecord.ID: CKError] = [first: CKError(.zoneBusy), second: CKError(.batchRequestFailed)]
        let batch: CKError = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: withItsBatch])
        XCTAssertEqual(SyncTrouble.of(batch), .busy, "an item that failed only with its batch says nothing")

        let full: CKError = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [first: CKError(.quotaExceeded)]])
        XCTAssertNil(SyncTrouble.of(full), "A full iCloud is said on its own, not as a sync problem")
    }

    func testNoConnectionFromURLLoadingIsOffline() {
        XCTAssertEqual(SyncTrouble.of(URLError(.notConnectedToInternet)), .offline)
        XCTAssertEqual(SyncTrouble.of(URLError(.networkConnectionLost)), .offline)
        XCTAssertEqual(SyncTrouble.of(URLError(.timedOut)), .offline)
        XCTAssertEqual(SyncTrouble.of(URLError(.cannotFindHost)), .offline)
        XCTAssertEqual(SyncTrouble.of(URLError(.badServerResponse)), .other)
    }

    /// maple chose to send CloudKit's own words in diagnostics (2026-12-08),
    /// with paths and identifiers taken out.
    func testCloudKitsOwnWordsGoIntoDiagnosticsWithPathsAndNamesTakenOut() {
        let record = CKRecord.ID(recordName: "memory-synthetic-1", zoneID: zoneID)
        let said = "recordName=memory-synthetic-1 could not be uploaded from /Volumes/Synthetic Disk/Library/photo.jpg"
        let error: CKError = CKError(.serviceUnavailable, userInfo: [NSLocalizedDescriptionKey: said])
        XCTAssertEqual(DiagnosticSanitizer.errorMessages(of: error), "recordName=<name> could not be uploaded from <path>")
        let partial: CKError = CKError(.partialFailure, userInfo: [
            NSLocalizedDescriptionKey: "Failed to modify some records",
            CKPartialErrorsByItemIDKey: [record: CKError(.zoneBusy, userInfo: [NSLocalizedDescriptionKey: "Zone busy"])],
        ])
        XCTAssertEqual(DiagnosticSanitizer.errorMessages(of: partial), "Failed to modify some records > Zone busy")
        let offline = URLError(.notConnectedToInternet, userInfo: [NSLocalizedDescriptionKey: "The Internet connection appears to be offline."])
        XCTAssertEqual(DiagnosticSanitizer.errorMessages(of: offline), "The Internet connection appears to be offline.")
    }
}
