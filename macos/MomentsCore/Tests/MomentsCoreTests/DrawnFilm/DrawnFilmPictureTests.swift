import Foundation
import XCTest
@testable import MomentsCore

/// A picture sent for a drawn film carries nothing but the picture.
final class DrawnFilmPictureTests: XCTestCase {
    private func jpeg(width: Int = 512, blocks: [UInt8] = [], after: [UInt8] = []) -> Data {
        let size: [UInt8] = [0xFF, 0xC0, 0, 8, 8, 1, 0, UInt8(width >> 8), UInt8(width & 255), 0]
        return Data([0xFF, 0xD8] + blocks + size.replacingLength() + [0xFF, 0xDA, 0, 2, 7, 0xFF, 0, 9, 0xFF, 0xD9] + after)
    }

    func testAPictureLosesEverythingButThePicture() throws {
        let secret = Array("Exif GPS /Users/x IMG_1.jpg".utf8)
        for marker: UInt8 in [0xE0, 0xE1, 0xE2, 0xED, 0xFE] {
            let block: [UInt8] = [0xFF, marker, 0, UInt8(secret.count + 2)] + secret
            let clean = try XCTUnwrap(DrawnFilmPicture(cleaning: jpeg(blocks: block, after: secret)))
            XCTAssertEqual(clean.jpeg, jpeg(), "marker \(marker)")
        }
    }

    func testAPictureTooLargeOrBrokenIsNotSent() {
        XCTAssertNil(DrawnFilmPicture(cleaning: jpeg(width: 513)))
        XCTAssertNil(DrawnFilmPicture(cleaning: jpeg().dropLast(2)))
        XCTAssertNil(DrawnFilmPicture(cleaning: Data("not a picture".utf8)))
    }
}

private extension [UInt8] {
    /// The block with its own length written into it.
    func replacingLength() -> [UInt8] {
        var block = self
        block[3] = UInt8(count - 2)
        return block
    }
}
