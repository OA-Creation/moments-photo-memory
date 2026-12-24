import XCTest
@testable import MomentsCore

final class AppSoundTests: XCTestCase {
    func testATestRunIsSilentAndTheAppIsHeard() {
        #if DEBUG
        XCTAssertTrue(AppSound.isSilenced)
        XCTAssertEqual(AppSound.volume(0.35), 0)
        #endif
        XCTAssertEqual(AppSound.volume(0.35, silenced: false), 0.35)
        XCTAssertEqual(AppSound.volume(0.35, silenced: true), 0)
    }
}
