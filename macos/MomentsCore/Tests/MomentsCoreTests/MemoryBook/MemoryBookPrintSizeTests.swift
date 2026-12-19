import XCTest
@testable import MomentsCore

final class MemoryBookPrintSizeTests: XCTestCase {
    func testFittedLandscapePhotoIsAskedAt300DpiForTheDrawnSize() {
        // 216 x 216 pt frame (3 in), 4:3 photo fitted: drawn 216 x 162 pt.
        let size = MemoryBookPrintSize.targetPixels(frameWidth: 216, frameHeight: 216, aspectRatio: 4.0 / 3.0, fills: false)
        XCTAssertEqual(size.width, 900)
        XCTAssertEqual(size.height, 675)
    }

    func testFittedPortraitPhotoIsLimitedByTheFrameHeight() {
        // 288 x 144 pt frame, 3:4 photo fitted: drawn 108 x 144 pt = 450 x 600 px.
        let size = MemoryBookPrintSize.targetPixels(frameWidth: 288, frameHeight: 144, aspectRatio: 3.0 / 4.0, fills: false)
        XCTAssertEqual(size.width, 450)
        XCTAssertEqual(size.height, 600)
        XCTAssertEqual(MemoryBookPrintSize.neededLongEdge(frameWidth: 288, frameHeight: 144, aspectRatio: 3.0 / 4.0, fills: false), 600)
    }

    func testFilledCoverPhotoCoversTheWholeFrame() {
        // A5 cover 420 x 595 pt, 4:3 photo cropped to fill: drawn 793.3 x 595 pt.
        let size = MemoryBookPrintSize.targetPixels(frameWidth: 420, frameHeight: 595, aspectRatio: 4.0 / 3.0, fills: true)
        XCTAssertEqual(size.height, 2_480)
        XCTAssertEqual(size.width, 3_306)
        XCTAssertGreaterThanOrEqual(Double(size.width) / 300 * 72, 420)
    }

    func testHugeFramesAreCappedAndTinyFramesHaveAFloor() {
        let huge = MemoryBookPrintSize.targetPixels(frameWidth: 2_000, frameHeight: 2_000, aspectRatio: 2, fills: true)
        XCTAssertEqual(max(huge.width, huge.height), MemoryBookPrintSize.maxLongEdge)
        XCTAssertEqual(huge.height, MemoryBookPrintSize.maxLongEdge / 2)
        let tiny = MemoryBookPrintSize.targetPixels(frameWidth: 2, frameHeight: 2, aspectRatio: 1, fills: false)
        XCTAssertEqual(tiny.width, MemoryBookPrintSize.minLongEdge)
        XCTAssertEqual(tiny.height, MemoryBookPrintSize.minLongEdge)
        let empty = MemoryBookPrintSize.targetPixels(frameWidth: 0, frameHeight: 0, aspectRatio: nil, fills: false)
        XCTAssertEqual(empty.width, MemoryBookPrintSize.minLongEdge)
        XCTAssertGreaterThan(empty.height, 0)
    }

    func testUnknownOrBrokenRatioFallsBackToFourByThree() {
        for ratio in [nil, 0, -1, Double.nan, Double.infinity] as [Double?] {
            let size = MemoryBookPrintSize.targetPixels(frameWidth: 216, frameHeight: 216, aspectRatio: ratio, fills: false)
            XCTAssertEqual(size.width, 900, "ratio \(String(describing: ratio))")
            XCTAssertEqual(size.height, 675, "ratio \(String(describing: ratio))")
        }
    }

    func testFullCopyAlwaysCountsAsFull() {
        XCTAssertEqual(MemoryBookPrintSize.outcome(fullCopyLongEdge: 3_000, fallbackLongEdge: nil, neededLongEdge: 1_200), .full)
        // A small original is still the best there is: not reported.
        XCTAssertEqual(MemoryBookPrintSize.outcome(fullCopyLongEdge: 480, fallbackLongEdge: 120, neededLongEdge: 1_200), .full)
        XCTAssertFalse(MemoryBookPrintSize.isLowerQuality(.full))
    }

    func testFallbackIsReportedOnlyWhenTooSmallForTheFrame() {
        // The blurry case: a 120 px optimized copy for a 1,200 px frame.
        let blurry = MemoryBookPrintSize.outcome(fullCopyLongEdge: nil, fallbackLongEdge: 120, neededLongEdge: 1_200)
        XCTAssertEqual(blurry, .fallbackLowQuality)
        XCTAssertTrue(MemoryBookPrintSize.isLowerQuality(blurry))
        // 150 dpi or better is good enough.
        let fine = MemoryBookPrintSize.outcome(fullCopyLongEdge: nil, fallbackLongEdge: 600, neededLongEdge: 1_200)
        XCTAssertEqual(fine, .fallbackGoodEnough)
        XCTAssertFalse(MemoryBookPrintSize.isLowerQuality(fine))
        XCTAssertEqual(MemoryBookPrintSize.outcome(fullCopyLongEdge: nil, fallbackLongEdge: 599, neededLongEdge: 1_200), .fallbackLowQuality)
        let missing = MemoryBookPrintSize.outcome(fullCopyLongEdge: nil, fallbackLongEdge: nil, neededLongEdge: 1_200)
        XCTAssertEqual(missing, .missing)
        XCTAssertTrue(MemoryBookPrintSize.isLowerQuality(missing))
    }
}
