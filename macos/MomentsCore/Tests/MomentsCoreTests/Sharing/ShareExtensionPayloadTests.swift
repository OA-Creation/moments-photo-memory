import Foundation
@testable import MomentsCore
import XCTest

final class ShareExtensionPayloadTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-se-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testAppGroupResolutionPrefersInfoPlistAndMatchesDevAndProduction() {
        XCTAssertEqual(
            ShareExtensionAppGroup.resolve(
                infoPlistValue: "group.com.momentsphotomemory.Moments",
                bundleIdentifier: "com.momentsphotomemory.Moments.dev.ShareExtension"
            ),
            ShareExtensionAppGroup.productionID
        )
        XCTAssertEqual(
            ShareExtensionAppGroup.resolve(
                infoPlistValue: "$(MOMENTS_PHONE_APP_GROUP)",
                bundleIdentifier: "com.momentsphotomemory.Moments.dev.ShareExtension"
            ),
            ShareExtensionAppGroup.devID
        )
        XCTAssertEqual(
            ShareExtensionAppGroup.resolve(
                infoPlistValue: nil,
                bundleIdentifier: "com.momentsphotomemory.Moments.ShareExtension"
            ),
            ShareExtensionAppGroup.productionID
        )
        XCTAssertEqual(
            ShareExtensionAppGroup.resolve(
                infoPlistValue: "",
                bundleIdentifier: "com.momentsphotomemory.Moments.dev"
            ),
            ShareExtensionAppGroup.devID
        )
    }

    func testDefaultDestinationIsDailyCoupleAndCtaTracksDestination() {
        XCTAssertEqual(ShareExtensionDestination.default, .dailyCouple)
        XCTAssertTrue(ShareExtensionDestination.dailyCouple.isSendAction)
        XCTAssertFalse(ShareExtensionDestination.chapter(id: "t1", name: "Kyoto").isSendAction)
        XCTAssertFalse(ShareExtensionDestination.onlyMe.isSendAction)
    }

    func testStageAndReadRoundTripRespects1To9ImageCap() throws {
        let queue = ShareExtensionQueue(rootURL: tempRoot)
        XCTAssertThrowsError(try queue.stageBatch(memoryText: "Empty", images: [])) { error in
            XCTAssertEqual(error as? ShareExtensionQueueError, .emptyImages)
        }

        let ten = (0..<10).map { _ in ShareExtensionStagedImage(jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9])) }
        XCTAssertThrowsError(try queue.stageBatch(memoryText: "Too many", images: ten)) { error in
            XCTAssertEqual(error as? ShareExtensionQueueError, .tooManyImages(count: 10, max: 9))
        }

        let clamped = ShareExtensionQueue.clampImages(ten)
        XCTAssertEqual(clamped.kept.count, 9)
        XCTAssertEqual(clamped.droppedCount, 1)

        let t0 = Date(timeIntervalSince1970: 1_735_000_000)
        let batch = try queue.stageBatch(
            id: "batch-nine",
            destination: .dailyCouple,
            memoryText: "  Warm rain by the cafe  ",
            images: clamped.kept,
            now: t0
        )
        XCTAssertEqual(batch.images.count, 9)
        XCTAssertEqual(batch.memoryText, "Warm rain by the cafe")
        XCTAssertEqual(batch.deterministicItemID(at: 0), "share-batch-nine-0")

        let listed = queue.pendingBatches()
        XCTAssertEqual(listed, [batch])
        for entry in batch.images {
            let url = try XCTUnwrap(queue.imageFileURL(batchID: batch.id, fileName: entry.fileName))
            XCTAssertEqual(try Data(contentsOf: url), Data([0xFF, 0xD8, 0xFF, 0xD9]))
        }

        try queue.removeBatch(id: batch.id)
        XCTAssertTrue(queue.pendingBatches().isEmpty)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: queue.pendingURL.path)
        XCTAssertTrue(remaining.isEmpty, "Zero temp residue expected after removeBatch")
    }

    func testIncompleteStagingAndCorruptManifestAreIgnoredAndSwept() throws {
        let queue = ShareExtensionQueue(rootURL: tempRoot)
        let fm = FileManager.default
        try fm.createDirectory(at: queue.pendingURL, withIntermediateDirectories: true)

        // Simulate a crashed staging directory without move to final.
        let orphan = queue.pendingURL.appendingPathComponent(".staging-crashed", isDirectory: true)
        try fm.createDirectory(at: orphan, withIntermediateDirectories: true)
        try Data([0x01, 0x02]).write(to: orphan.appendingPathComponent("img-0.jpg"))
        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: orphan.path)

        // Simulate a corrupt manifest directory.
        let corrupt = queue.pendingURL.appendingPathComponent("corrupt-id", isDirectory: true)
        try fm.createDirectory(at: corrupt, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: corrupt.appendingPathComponent("manifest.json"))

        XCTAssertTrue(queue.pendingBatches().isEmpty)
        let swept = queue.sweepOrphanedStaging(olderThan: 60, now: Date(timeIntervalSince1970: 1_700_001_000))
        XCTAssertEqual(swept, 1)
        XCTAssertFalse(fm.fileExists(atPath: orphan.path))
    }

    func testPathTraversalRejected() {
        let queue = ShareExtensionQueue(rootURL: tempRoot)
        XCTAssertNil(queue.imageFileURL(batchID: "../escape", fileName: "img-0.jpg"))
        XCTAssertNil(queue.imageFileURL(batchID: "ok", fileName: "../secret.json"))
        XCTAssertNil(queue.imageFileURL(batchID: ".staging-x", fileName: "img-0.jpg"))
        XCTAssertThrowsError(try queue.stageBatch(
            id: "../bad",
            memoryText: "",
            images: [ShareExtensionStagedImage(jpegData: Data([0x01]))]
        ))
    }

    func testContextSnapshotRoundTripCapsChapters() throws {
        let queue = ShareExtensionQueue(rootURL: tempRoot)
        let chapters = (0..<50).map {
            ShareExtensionChapterSummary(id: "c-\($0)", name: "Trip \($0)", isSharedWithPartner: $0 % 2 == 0, dateRangeText: "May \($0)")
        }
        let snapshot = ShareExtensionContextSnapshot(
            updatedAt: Date(timeIntervalSince1970: 1_735_000_000),
            partnerDisplayName: "Lina",
            chapters: chapters
        )
        try queue.writeContextSnapshot(snapshot)
        let loaded = try XCTUnwrap(queue.readContextSnapshot())
        XCTAssertEqual(loaded.partnerDisplayName, "Lina")
        XCTAssertEqual(loaded.chapters.count, ShareExtensionQueue.maxPublishedChapters)
        XCTAssertEqual(loaded.chapters.first?.id, "c-0")
    }
}
