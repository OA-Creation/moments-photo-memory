import XCTest
@testable import MomentsCore

/// What the large viewer says when a load came back without the original:
/// each case is a made-up load result, never a real file or Photos.
final class OriginalProblemTests: XCTestCase {
    private func say(_ whereabouts: OriginalWhereabouts, online: Bool = true) -> OriginalProblem? {
        OriginalProblem.diagnose(whereabouts, isOnline: online)
    }

    func testAPhotoInICloudNeedsTheNetworkOnlyWhenTheMacIsOffline() {
        XCTAssertEqual(say(.photos(access: .full, exists: true), online: false), .needsNetwork)
        XCTAssertNil(say(.photos(access: .full, exists: true), online: true),
                     "online, a download that failed is not the network's fault")
    }

    func testWithoutPhotosAccessItSaysSoOnlineOrNot() {
        XCTAssertEqual(say(.photos(access: .notAllowed, exists: nil), online: true), .noPhotosAccess)
        XCTAssertEqual(say(.photos(access: .notAllowed, exists: nil), online: false), .noPhotosAccess)
    }

    func testAPhotoOutsideTheOnesPickedIsNoAccessNotGone() {
        XCTAssertEqual(say(.photos(access: .limited, exists: false)), .noPhotosAccess)
        XCTAssertEqual(say(.photos(access: .limited, exists: nil)), .noPhotosAccess)
        XCTAssertEqual(say(.photos(access: .limited, exists: true), online: false), .needsNetwork)
    }

    func testAPhotoDeletedInPhotosIsGone() {
        XCTAssertEqual(say(.photos(access: .full, exists: false), online: true), .gone)
        XCTAssertEqual(say(.photos(access: .full, exists: false), online: false), .gone)
    }

    func testAFileSaysWhereItIs() {
        XCTAssertEqual(say(.file(.diskNotConnected)), .diskNotConnected)
        XCTAssertEqual(say(.file(.missing), online: false), .gone, "a file never needs the network")
        XCTAssertNil(say(.file(.present), online: false), "a file that is there but didn't open names no reason")
    }

    func testNothingToSayWithoutAnOriginalAnywhere() {
        XCTAssertNil(say(.nowhere, online: true))
        XCTAssertNil(say(.nowhere, online: false))
    }

    func testTryAgainOnlyWhereItCanHelp() {
        let offered: [OriginalProblem] = OriginalProblem.allCases.filter { (problem: OriginalProblem) -> Bool in problem.offersRetry }
        XCTAssertEqual(offered, [.needsNetwork, .noPhotosAccess])
    }
}
