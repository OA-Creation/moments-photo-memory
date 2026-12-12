import XCTest
@testable import MomentsPhone

final class PhoneMediaPlaybackTaskKeyTests: XCTestCase {
    private func info(_ id: String, local: String? = "L1", duration: Double? = 12) -> PhoneMediaPlaybackInfo {
        PhoneMediaPlaybackInfo(
            photoID: id, kind: .video, duration: duration, isOwnPhoto: true,
            photosLocalIdentifier: local, photosCloudIdentifier: "C1"
        )
    }

    func testSameMediaGivesSameKeyWhateverTheShelfRevision() {
        // A sync refresh rebuilds equal info; the key must not move.
        XCTAssertEqual(
            PhoneMediaPlaybackTaskKey.make(photoID: "a", info: info("a")),
            PhoneMediaPlaybackTaskKey.make(photoID: "a", info: info("a"))
        )
    }

    func testChangingPhotoOrMediaChangesKey() {
        let base = PhoneMediaPlaybackTaskKey.make(photoID: "a", info: info("a"))
        XCTAssertNotEqual(base, PhoneMediaPlaybackTaskKey.make(photoID: "b", info: info("b")))
        XCTAssertNotEqual(base, PhoneMediaPlaybackTaskKey.make(photoID: "a", info: info("a", local: "L2")))
        XCTAssertNotEqual(base, PhoneMediaPlaybackTaskKey.make(photoID: "a", info: info("a", duration: 20)))
        XCTAssertNotEqual(base, PhoneMediaPlaybackTaskKey.make(photoID: "a", info: nil))
    }
}
