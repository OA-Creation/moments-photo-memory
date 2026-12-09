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
        XCTAssertEqual(say(.photos(access: .full, exists: true), online: true), .couldNotOpen,
                       "online, a download that failed is not the network's fault")
    }

    /// When Photos can't say whether it still has the photo, it is not called
    /// gone: offline the network is why, online nothing it can name.
    func testAPhotoPhotosCannotFindForSureIsNotGone() {
        XCTAssertEqual(say(.photos(access: .full, exists: nil), online: false), .needsNetwork)
        XCTAssertEqual(say(.photos(access: .full, exists: nil), online: true), .couldNotOpen)
    }

    func testWithoutPhotosAccessItSaysSoOnlineOrNot() {
        XCTAssertEqual(say(.photos(access: .notAllowed, exists: nil), online: true), .noPhotosAccess)
        XCTAssertEqual(say(.photos(access: .notAllowed, exists: nil), online: false), .noPhotosAccess)
    }

    func testAPhotoOutsideTheOnesPickedIsNoAccessNotGone() {
        XCTAssertEqual(say(.photos(access: .limited, exists: false)), .noPhotosAccess)
        XCTAssertEqual(say(.photos(access: .limited, exists: nil)), .noPhotosAccess)
        XCTAssertEqual(say(.photos(access: .limited, exists: true), online: false), .needsNetwork)
        XCTAssertEqual(say(.photos(access: .limited, exists: true), online: true), .couldNotOpen)
    }

    func testAPhotoDeletedInPhotosIsGone() {
        XCTAssertEqual(say(.photos(access: .full, exists: false), online: true), .gone)
        XCTAssertEqual(say(.photos(access: .full, exists: false), online: false), .gone)
    }

    func testAFileSaysWhereItIs() {
        XCTAssertEqual(say(.file(.diskNotConnected)), .diskNotConnected)
        XCTAssertEqual(say(.file(.missing), online: false), .gone, "a file never needs the network")
        XCTAssertEqual(say(.file(.present), online: false), .couldNotOpen,
                       "a file that is there but didn't open says it couldn't open, never the network")
        XCTAssertEqual(say(.file(.present), online: true), .couldNotOpen)
    }

    func testNothingToSayWithoutAnOriginalAnywhere() {
        XCTAssertNil(say(.nowhere, online: true))
        XCTAssertNil(say(.nowhere, online: false))
    }

    func testTryAgainOnlyWhereItCanHelp() {
        let offered: [OriginalProblem] = OriginalProblem.allCases.filter { (problem: OriginalProblem) -> Bool in problem.offersRetry }
        XCTAssertEqual(offered, [.needsNetwork, .noPhotosAccess, .couldNotOpen])
    }

    /// Every load that came back without an original it could have had says
    /// something; only a photo with no original here says nothing.
    func testOnlyAPhotoWithoutAnOriginalHereSaysNothing() {
        let accesses: [OriginalWhereabouts.PhotosAccess] = [.full, .limited, .notAllowed]
        let answers: [Bool?] = [true, false, nil]
        var places: [OriginalWhereabouts] = [.file(.diskNotConnected), .file(.missing), .file(.present)]
        for access in accesses {
            for exists in answers { places.append(.photos(access: access, exists: exists)) }
        }
        for place in places {
            for online in [true, false] {
                XCTAssertNotNil(say(place, online: online), "\(place) online \(online) says nothing")
            }
        }
    }
}
