import CloudKit
import XCTest
@testable import Moments

/// What the person is told when Apple cannot look up the address they typed.
final class InvitationProblemTests: XCTestCase {
    private func cloudKit(_ code: CKError.Code, items: [any Error] = []) -> NSError {
        var info: [String: Any] = [:]
        if !items.isEmpty {
            info[CKPartialErrorsByItemIDKey] = Dictionary(uniqueKeysWithValues: items.enumerated().map { (offset: Int, item: any Error) -> (AnyHashable, any Error) in
                (AnyHashable("item-\(offset)"), item)
            })
        }
        return NSError(domain: CKErrorDomain, code: code.rawValue, userInfo: info)
    }

    func testSaysWhetherTheAddressOrTheConnectionIsTheProblem() {
        XCTAssertEqual(InvitationProblem(lookup: cloudKit(.unknownItem)), .noSuchAccount)
        XCTAssertEqual(InvitationProblem(lookup: cloudKit(.partialFailure, items: [cloudKit(.unknownItem)])), .noSuchAccount)
        XCTAssertEqual(InvitationProblem(lookup: cloudKit(.networkUnavailable)), .offline)
        XCTAssertEqual(InvitationProblem(lookup: URLError(.notConnectedToInternet)), .offline)
        // Neither: shown as the general failure, not blamed on the address.
        XCTAssertNil(InvitationProblem(lookup: cloudKit(.notAuthenticated)))
        XCTAssertNil(InvitationProblem(lookup: cloudKit(.serverRejectedRequest)))
    }

    @MainActor
    func testWithoutICloudNothingIsMadeAndTheAddressIsNotRepeated() async {
        let controller = SharingController(phonePushOnly: false)
        let link = await controller.invitationLink(tripIDs: ["trip"], address: "partner@example.com")
        XCTAssertNil(link)
        XCTAssertEqual(controller.phase, SharingController(phonePushOnly: false).phase)
        XCTAssertFalse((controller.lastError ?? "").contains("example.com"))
        XCTAssertFalse((controller.lastErrorCode ?? "").contains("example.com"))
    }
}
