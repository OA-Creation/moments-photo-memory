import Foundation
import MomentsCore
import XCTest

final class ShareExtensionLoadTests: XCTestCase {
    private func image(_ index: Int) -> ShareExtensionStagedImage {
        ShareExtensionStagedImage(jpegData: Data([UInt8(index)]))
    }

    func testPartialFailureOffersRetryAndRequiresExplicitChoice() async {
        var load = ShareExtensionLoad(count: 3)
        await load.fillMissing { index, _ in index == 1 ? nil : (self.image(index), nil) }
        XCTAssertEqual(load.failedCount, 1)
        XCTAssertTrue(load.canRetry)
        XCTAssertFalse(load.canSubmit)
        XCTAssertTrue(load.canSubmitPartial)
    }

    func testRetryOnlyFillsGapsInOriginalOrderAndRestoresLeadPreview() async {
        var load = ShareExtensionLoad(count: 4)
        await load.fillMissing { index, preview in
            index.isMultiple(of: 2) ? nil : (self.image(index), preview ? Data([1]) : nil)
        }
        XCTAssertEqual(load.previewJPEG, Data([1]))
        var attempts: [Int] = []
        await load.fillMissing { index, preview in
            attempts.append(index)
            XCTAssertEqual(preview, index == 0)
            return (self.image(index), preview ? Data([0]) : nil)
        }
        XCTAssertEqual(attempts, [0, 2])
        XCTAssertEqual(load.images, (0..<4).map(image))
        XCTAssertEqual(load.previewJPEG, Data([0]))
        XCTAssertTrue(load.canSubmit)
        XCTAssertFalse(load.canSubmitPartial)
        XCTAssertFalse(load.canRetry)
    }

    func testRepeatedFailureStillAllowsOnlyLoadedPhotos() async {
        var load = ShareExtensionLoad(count: 3)
        await load.fillMissing { index, _ in index == 1 ? nil : (self.image(index), nil) }
        await load.fillMissing { index, _ in
            XCTAssertEqual(index, 1)
            return nil
        }
        XCTAssertEqual(load.images, [image(0), image(2)])
        XCTAssertTrue(load.canRetry)
        XCTAssertTrue(load.canSubmitPartial)
        XCTAssertFalse(load.canSubmit)
    }

    func testAllFailedCanRetryButCannotSubmit() async {
        var load = ShareExtensionLoad(count: 2)
        await load.fillMissing { _, _ in nil }
        XCTAssertEqual(load.failedCount, 2)
        XCTAssertTrue(load.canRetry)
        XCTAssertFalse(load.canSubmit)
        XCTAssertFalse(load.canSubmitPartial)
    }

    func testAllLoadedCanSubmitWithoutRetry() async {
        var load = ShareExtensionLoad(count: 2)
        await load.fillMissing { index, _ in (self.image(index), nil) }
        XCTAssertEqual(load.images, [image(0), image(1)])
        XCTAssertTrue(load.canSubmit)
        XCTAssertFalse(load.canRetry)
        XCTAssertFalse(load.canSubmitPartial)
    }
}
