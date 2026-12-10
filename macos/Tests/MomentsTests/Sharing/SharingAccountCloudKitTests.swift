// high-risk: sharing: tests CloudKit account status and error mapping to SharingAccountAnswer
import CloudKit
import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// Checks `SharingController.accountAnswer` with real `CKAccountStatus`,
/// `CKError` and `URLError` values. No CloudKit requests are made.
final class SharingAccountCloudKitTests: XCTestCase {
    func testAccountStatusValuesMapToExpectedAnswers() {
        XCTAssertEqual(
            SharingController.accountAnswer(status: .available, userRecordName: "synthetic-user-1"),
            .signedIn("synthetic-user-1")
        )
        XCTAssertEqual(
            SharingController.accountAnswer(status: .available, userRecordName: nil),
            .couldNotTell(.other)
        )
        XCTAssertEqual(
            SharingController.accountAnswer(status: .available, userRecordName: ""),
            .couldNotTell(.other)
        )
        XCTAssertEqual(
            SharingController.accountAnswer(status: .noAccount),
            .signedOut
        )
        XCTAssertEqual(
            SharingController.accountAnswer(status: .restricted),
            .restricted
        )
        XCTAssertEqual(
            SharingController.accountAnswer(status: .temporarilyUnavailable),
            .needsSignInAgain
        )
        XCTAssertEqual(
            SharingController.accountAnswer(status: .couldNotDetermine),
            .couldNotTell(.other)
        )
    }

    func testCloudKitAndURLErrorsMapToExpectedAnswers() {
        let cases: [(error: any Error, expected: SharingAccountAnswer, label: String)] = [
            (CKError(.networkUnavailable), .couldNotTell(.offline), "CKError 3 networkUnavailable"),
            (CKError(.networkFailure), .couldNotTell(.offline), "CKError 4 networkFailure"),
            (CKError(.serviceUnavailable), .couldNotTell(.busy), "CKError 6 serviceUnavailable"),
            (CKError(.requestRateLimited), .couldNotTell(.busy), "CKError 7 requestRateLimited"),
            (CKError(.notAuthenticated), .needsSignInAgain, "CKError 9 notAuthenticated"),
            (CKError(.accountTemporarilyUnavailable), .needsSignInAgain, "CKError 36 accountTemporarilyUnavailable"),
            (URLError(.notConnectedToInternet), .couldNotTell(.offline), "NSURLError -1009 notConnectedToInternet"),
            (CKError(.internalError), .couldNotTell(.other), "CKError 1 internalError"),
            (CKError(.unknownItem), .couldNotTell(.other), "CKError 11 unknownItem"),
        ]
        for item in cases {
            XCTAssertEqual(SharingController.accountAnswer(error: item.error), item.expected, item.label)
        }
    }
}
