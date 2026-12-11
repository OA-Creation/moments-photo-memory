import XCTest
@testable import MomentsCore

final class TextureSizeBucketM0Tests: XCTestCase {
    func testPhoneFullScreenLongEdgeCapsAt2048ForThreeXDisplays() {
        // iPhone 16 / 15 Pro (393x852 @ 3x = 2556 -> capped at 2048)
        XCTAssertEqual(
            TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: 393, screenHeightPoints: 852, scale: 3),
            2048
        )
        // iPhone 16 Pro Max (440x956 @ 3x = 2868 -> capped at 2048)
        XCTAssertEqual(
            TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: 440, screenHeightPoints: 956, scale: 3),
            2048
        )
    }

    func testPhoneFullScreenLongEdgeComputesExactPixelsBelowCap() {
        // iPhone SE (375x667 @ 2x = 1334)
        XCTAssertEqual(
            TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: 375, screenHeightPoints: 667, scale: 2),
            1334
        )
        // 390x844 @ 2x = 1688
        XCTAssertEqual(
            TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: 390, screenHeightPoints: 844, scale: 2),
            1688
        )
        // Fractional rounding: 852.4 * 2 = 1704.8 -> 1705
        XCTAssertEqual(
            TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: 393.5, screenHeightPoints: 852.4, scale: 2),
            1705
        )
    }

    func testPhoneFullScreenLongEdgeIsOrientationAndScaleClampInvariant() {
        let portrait = TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: 375, screenHeightPoints: 667, scale: 2)
        let landscape = TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: 667, screenHeightPoints: 375, scale: 2)
        XCTAssertEqual(portrait, landscape)
        // Scale below 1 clamps to 1
        XCTAssertEqual(
            TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: 320, screenHeightPoints: 568, scale: 0.5),
            568
        )
    }

    func testPhoneFullScreenLongEdgeHandlesInvalidInputsSafely() {
        XCTAssertEqual(
            TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: 0, screenHeightPoints: 0, scale: 3),
            0
        )
        XCTAssertEqual(
            TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: -100, screenHeightPoints: -200, scale: 3),
            0
        )
        XCTAssertEqual(
            TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: .nan, screenHeightPoints: 852, scale: 3),
            2048
        )
        XCTAssertEqual(
            TextureSizeBucket.phoneFullScreenLongEdge(screenWidthPoints: .infinity, screenHeightPoints: .infinity, scale: .infinity),
            0
        )
    }

    func testChapterCoverPixelBucketsMatchSpecification() {
        XCTAssertEqual(TextureSizeBucket.phoneChapterCoverPixels.width, 1320)
        XCTAssertEqual(TextureSizeBucket.phoneChapterCoverPixels.height, 960)
        XCTAssertEqual(TextureSizeBucket.macChapterCoverPixels.width, 1600)
        XCTAssertEqual(TextureSizeBucket.macChapterCoverPixels.height, 720)
    }
}
