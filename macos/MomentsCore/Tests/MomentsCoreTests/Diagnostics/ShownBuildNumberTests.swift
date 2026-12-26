import XCTest
@testable import MomentsCore

final class ShownBuildNumberTests: XCTestCase {
    func testATestBuildShowsItsCommitCountAndAReleaseItsOwnNumber() {
        XCTAssertEqual(ShownBuildNumber.from(["CFBundleVersion": "1", "MomentsTestBuildNumber": "1071"]), "1071")
        XCTAssertEqual(ShownBuildNumber.from(["CFBundleVersion": "1064"]), "1064")
        XCTAssertEqual(ShownBuildNumber.from(nil), "0")
    }
}
