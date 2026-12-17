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

    func testAppGroupConfiguredIdentifierFailsClosedWhenUnsetEmptyOrUnexpanded() {
        XCTAssertEqual(
            ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: "group.com.momentsphotomemory.Moments"),
            ShareExtensionAppGroup.productionID
        )
        XCTAssertEqual(
            ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: "  group.com.momentsphotomemory.Moments  "),
            ShareExtensionAppGroup.productionID
        )
        XCTAssertNil(ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: nil))
        XCTAssertNil(ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: ""))
        XCTAssertNil(ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: "   \n  "))
        XCTAssertNil(ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: "$(MOMENTS_PHONE_APP_GROUP)"))
        XCTAssertNil(ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: "group.$(MOMENTS_PHONE_APP_GROUP)"))
        XCTAssertNil(ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: "group."))
        XCTAssertNil(ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: "com.momentsphotomemory.Moments"))
        XCTAssertNil(ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: "group.bad id"))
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

    func testStageBatchRefusesToOverwriteExistingBatchID() throws {
        let queue = ShareExtensionQueue(rootURL: tempRoot)
        let originalBytes = Data([0xFF, 0xD8, 0xAA, 0xFF, 0xD9])
        let collidingBytes = Data([0xFF, 0xD8, 0xBB, 0xFF, 0xD9])
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)

        let original = try queue.stageBatch(
            id: "collision-1",
            destination: .dailyCouple,
            memoryText: "Original memory",
            images: [ShareExtensionStagedImage(jpegData: originalBytes)],
            now: t0
        )

        XCTAssertThrowsError(try queue.stageBatch(
            id: "collision-1",
            destination: .onlyMe,
            memoryText: "Overwriting memory",
            images: [ShareExtensionStagedImage(jpegData: collidingBytes)],
            now: t0.addingTimeInterval(60)
        )) { error in
            XCTAssertEqual(error as? ShareExtensionQueueError, .duplicateBatchID)
        }

        XCTAssertEqual(queue.pendingBatches(), [original])
        let imgURL = try XCTUnwrap(queue.imageFileURL(batchID: "collision-1", fileName: "img-0.jpg"))
        XCTAssertEqual(try Data(contentsOf: imgURL), originalBytes, "Existing staged photos must not be overwritten")
        let stagingLeftovers = try FileManager.default.contentsOfDirectory(atPath: queue.pendingURL.path)
            .filter { $0.hasPrefix(".staging-") }
        XCTAssertTrue(stagingLeftovers.isEmpty)
    }

    func testSweepOrphanedStagingRemovesOldCorruptManifestDirectoriesButKeepsValidPendingBatches() throws {
        let queue = ShareExtensionQueue(rootURL: tempRoot)
        let fm = FileManager.default
        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        let now = Date(timeIntervalSince1970: 1_700_001_000)

        let valid = try queue.stageBatch(
            id: "valid-old",
            destination: .dailyCouple,
            memoryText: "Keep me",
            images: [ShareExtensionStagedImage(jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]))],
            now: oldDate
        )
        let validDir = queue.pendingURL.appendingPathComponent(valid.id, isDirectory: true)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: validDir.path)

        let corruptOld = queue.pendingURL.appendingPathComponent("corrupt-old", isDirectory: true)
        try fm.createDirectory(at: corruptOld, withIntermediateDirectories: true)
        try Data("bad-json".utf8).write(to: corruptOld.appendingPathComponent("manifest.json"))
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: corruptOld.path)

        let swept = queue.sweepOrphanedStaging(olderThan: 60, now: now)
        XCTAssertEqual(swept, 1)
        XCTAssertFalse(fm.fileExists(atPath: corruptOld.path))
        XCTAssertTrue(fm.fileExists(atPath: validDir.path))
        XCTAssertEqual(queue.pendingBatches(), [valid])
    }

    func testQuarantineCapsPoisonRetriesAndBoundsQuarantineFolder() throws {
        let queue = ShareExtensionQueue(rootURL: tempRoot)
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)
        let bytes = Data([0xFF, 0xD8, 0xFF, 0xD9])

        _ = try queue.stageBatch(id: "poison-1", memoryText: "", images: [ShareExtensionStagedImage(jpegData: bytes)], now: t0)
        for attempt in 1..<ShareExtensionQueue.maxCorruptBatchAttempts {
            XCTAssertFalse(queue.recordCorruptAttempt(batchID: "poison-1", now: t0), "Attempt \(attempt) should stay pending")
            XCTAssertEqual(queue.pendingBatches().count, 1)
        }
        XCTAssertTrue(queue.recordCorruptAttempt(batchID: "poison-1", now: t0))
        XCTAssertTrue(queue.pendingBatches().isEmpty)
        XCTAssertEqual(queue.quarantinedBatchIDs(), ["poison-1"])

        // Quarantine folder must stay bounded to maxQuarantinedBatches.
        for i in 0..<(ShareExtensionQueue.maxQuarantinedBatches + 3) {
            let id = String(format: "extra-%02d", i)
            _ = try queue.stageBatch(id: id, memoryText: "", images: [ShareExtensionStagedImage(jpegData: bytes)], now: t0)
            XCTAssertTrue(queue.quarantineBatch(id: id, now: t0.addingTimeInterval(TimeInterval(i + 1))))
        }
        XCTAssertEqual(queue.quarantinedBatchIDs().count, ShareExtensionQueue.maxQuarantinedBatches)
    }

    func testIsolationGuardRejectsProductionAppGroupContainer() {
        let prodInbox = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/\(ShareExtensionAppGroup.productionID)/\(ShareExtensionQueue.inboxFolderName)", isDirectory: true)
        let queue = ShareExtensionQueue(rootURL: prodInbox)

        var failures: [String] = []
        TestDataIsolationGuard.withFailureHandler({ message, _, _ in
            failures.append(message)
        }) {
            // Each call triggers the guard before touching the filesystem.
            _ = try? queue.stageBatch(id: "guard-check", memoryText: "", images: [])
            try? queue.removeBatch(id: "../noop")
            _ = queue.recordCorruptAttempt(batchID: "../noop")
        }
        XCTAssertEqual(failures.count, 3)
    }
}
