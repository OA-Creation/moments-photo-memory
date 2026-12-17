import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Tests for `ShareExtensionInbox`: App Group isolation in tests, draining
/// daily-couple / chapter / only-me batches (1–9 images), crash-recovery
/// idempotency, corrupt-batch rollback, zero temporary residue, and chapter
/// context publishing. Synthetic in-memory stores and temp folders only.
@MainActor
final class ShareExtensionInboxTests: XCTestCase {
    private var tempFolders: [URL] = []

    override func tearDown() async throws {
        for folder in tempFolders {
            try? FileManager.default.removeItem(at: folder)
        }
        tempFolders = []
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "ShareExtensionInboxTests-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempFolders.append(dir)
        return dir
    }

    private func makeContainer() throws -> ModelContainer {
        try MomentsPersistence.makeContainer(inMemory: true)
    }

    private func makeJPEG(width: Int = 200, height: Int = 150) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.68, green: 0.48, blue: 0.38, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        return try XCTUnwrap(SharedPreview.render(image, maxPixelSize: 512, stripMetadata: true)).data
    }

    func testLiveInboxReturnsNilInsideTestProcesses() {
        XCTAssertTrue(TestDataIsolationGuard.isTestProcess)
        XCTAssertNil(ShareExtensionInbox.live())
    }

    func testDrainDailyCoupleBatchCreatesMomentsPreviewsAndLeavesZeroResidue() async throws {
        let inboxDir = try makeTempDir("inbox-daily")
        let previewsDir = try makeTempDir("previews-daily")
        let inbox = ShareExtensionInbox(rootURL: inboxDir)
        let previews = SharedPreviewFiles(folder: previewsDir)
        let container = try makeContainer()
        let jpeg = try makeJPEG()
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)

        let images = (0..<3).map { _ in
            ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0, placeName: "Kyoto")
        }
        let batch = try inbox.queue.stageBatch(
            id: "daily-batch-1",
            destination: .dailyCouple,
            memoryText: "Sun shower by the coffee shop.",
            images: images,
            now: t0
        )

        let result = await inbox.drain(
            container: container,
            previews: previews,
            sharing: nil,
            authorDisplayName: "Me",
            dailyCirclesEnabled: true,
            now: t0
        )

        XCTAssertEqual(result, ShareExtensionDrainResult(importedBatches: 1, importedImages: 3, skippedDuplicates: 0, failedBatches: 0))
        XCTAssertTrue(inbox.queue.pendingBatches().isEmpty)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: inbox.queue.pendingURL.path)
        XCTAssertTrue(remaining.isEmpty, "Zero staged files should remain after commit")

        let readContext = ModelContext(container)
        let moments = try readContext.fetch(FetchDescriptor<DailyMoment>())
        XCTAssertEqual(moments.count, 3)
        for index in 0..<3 {
            let expectedID = batch.deterministicItemID(at: index)
            let m = try XCTUnwrap(moments.first { $0.id == expectedID })
            XCTAssertEqual(m.circleID, SyncModelCoding.coupleCircleID)
            XCTAssertEqual(m.remarkText, "Sun shower by the coffee shop.")
            XCTAssertEqual(m.placeName, "Kyoto")
            let previewURL = previews.url(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: expectedID))
            XCTAssertTrue(SharedPreviewFiles.isNonEmptyFile(at: previewURL))
        }
    }

    func testDrainDailyCoupleFallsBackToLocalLibraryWhenFlagIsOff() async throws {
        let inboxDir = try makeTempDir("inbox-fallback")
        let previewsDir = try makeTempDir("previews-fallback")
        let inbox = ShareExtensionInbox(rootURL: inboxDir)
        let previews = SharedPreviewFiles(folder: previewsDir)
        let container = try makeContainer()
        let jpeg = try makeJPEG()

        _ = try inbox.queue.stageBatch(
            id: "daily-off-1",
            destination: .dailyCouple,
            memoryText: "Saved even with daily circles off.",
            images: [ShareExtensionStagedImage(jpegData: jpeg)]
        )

        let result = await inbox.drain(
            container: container,
            previews: previews,
            sharing: nil,
            authorDisplayName: "Me",
            dailyCirclesEnabled: false
        )

        XCTAssertEqual(result.importedBatches, 1)
        XCTAssertEqual(result.importedImages, 1)
        let readContext = ModelContext(container)
        let items = try readContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.memories.first?.text, "Saved even with daily circles off.")
    }

    func testDrainChapterAndOnlyMeBatchesAndPreventDuplicateImportOnCrashReplay() async throws {
        let inboxDir = try makeTempDir("inbox-chapter")
        let previewsDir = try makeTempDir("previews-chapter")
        let inbox = ShareExtensionInbox(rootURL: inboxDir)
        let previews = SharedPreviewFiles(folder: previewsDir)
        let container = try makeContainer()
        let jpeg = try makeJPEG()
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)

        let seedContext = ModelContext(container)
        let trip = Trip(id: "trip-kyoto", name: "Autumn in Kyoto", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        seedContext.insert(trip)
        try seedContext.save()

        _ = try inbox.queue.stageBatch(
            id: "chapter-batch-1",
            destination: .chapter(id: trip.id, name: trip.name),
            memoryText: "Two photos from the alley.",
            images: [
                ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0),
                ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0),
            ],
            now: t0
        )

        let first = await inbox.drain(
            container: container,
            previews: previews,
            sharing: nil,
            authorDisplayName: "Me",
            dailyCirclesEnabled: true,
            now: t0
        )
        XCTAssertEqual(first.importedBatches, 1)
        XCTAssertEqual(first.importedImages, 2)
        XCTAssertEqual(first.skippedDuplicates, 0)

        // Simulate crash before removeBatch: re-stage same batchID and drain again.
        _ = try inbox.queue.stageBatch(
            id: "chapter-batch-1",
            destination: .chapter(id: trip.id, name: trip.name),
            memoryText: "Two photos from the alley.",
            images: [
                ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0),
                ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0),
            ],
            now: t0
        )

        let replay = await inbox.drain(
            container: container,
            previews: previews,
            sharing: nil,
            authorDisplayName: "Me",
            dailyCirclesEnabled: true,
            now: t0
        )
        XCTAssertEqual(replay.importedBatches, 1)
        XCTAssertEqual(replay.importedImages, 0)
        XCTAssertEqual(replay.skippedDuplicates, 2)
        XCTAssertTrue(inbox.queue.pendingBatches().isEmpty)

        // Also verify .onlyMe destination imports ungrouped media.
        _ = try inbox.queue.stageBatch(
            id: "only-me-1",
            destination: .onlyMe,
            memoryText: "",
            images: [ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0)],
            now: t0
        )
        let onlyMeResult = await inbox.drain(
            container: container,
            previews: previews,
            sharing: nil,
            authorDisplayName: "Me",
            dailyCirclesEnabled: true,
            now: t0
        )
        XCTAssertEqual(onlyMeResult.importedImages, 1)

        let readContext = ModelContext(container)
        let items = try readContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, 3)
        let chapterItems = items.filter { $0.trip?.id == trip.id }
        XCTAssertEqual(chapterItems.count, 2)
        let memories = try readContext.fetch(FetchDescriptor<Memory>())
        XCTAssertEqual(memories.count, 1)
        XCTAssertEqual(memories.first?.text, "Two photos from the alley.")
    }

    func testCorruptBatchRollsBackPreviewsAndKeepsStagedBatchForRetry() async throws {
        let inboxDir = try makeTempDir("inbox-corrupt")
        let previewsDir = try makeTempDir("previews-corrupt")
        let inbox = ShareExtensionInbox(rootURL: inboxDir)
        let previews = SharedPreviewFiles(folder: previewsDir)
        let container = try makeContainer()
        let goodJPEG = try makeJPEG()

        let batch = try inbox.queue.stageBatch(
            id: "partial-corrupt",
            destination: .onlyMe,
            memoryText: "Should roll back",
            images: [
                ShareExtensionStagedImage(jpegData: goodJPEG),
                ShareExtensionStagedImage(jpegData: Data("corrupt-not-jpeg".utf8)),
            ]
        )

        let result = await inbox.drain(
            container: container,
            previews: previews,
            sharing: nil,
            authorDisplayName: "Me",
            dailyCirclesEnabled: true
        )

        XCTAssertEqual(result.failedBatches, 1)
        XCTAssertEqual(result.importedImages, 0)
        // Preview written for image 0 must have been rolled back.
        XCTAssertFalse(SharedPreviewFiles.isNonEmptyFile(at: previews.url(mediaID: batch.deterministicItemID(at: 0))))
        // Staged batch remains untouched so nothing is silently lost.
        XCTAssertEqual(inbox.queue.pendingBatches().count, 1)
        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertTrue(items.isEmpty)
    }

    func testPublishContextSnapshotRoundTripsPartnerAndChapters() throws {
        let inboxDir = try makeTempDir("inbox-context")
        let inbox = ShareExtensionInbox(rootURL: inboxDir)
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)
        let timelineTrip = TimelineTrip(
            id: "trip-1",
            name: "Lisbon",
            days: [],
            startDate: t0,
            plannedEndDate: t0
        )
        let card = ChapterCard(chapter: timelineTrip, isShared: true)
        inbox.publishContextSnapshot(chapters: [card], partnerDisplayName: "Lina", now: t0)

        let loaded = try XCTUnwrap(inbox.queue.readContextSnapshot())
        XCTAssertEqual(loaded.partnerDisplayName, "Lina")
        XCTAssertEqual(loaded.chapters.count, 1)
        XCTAssertEqual(loaded.chapters[0].id, "trip-1")
        XCTAssertEqual(loaded.chapters[0].name, "Lisbon")
        XCTAssertTrue(loaded.chapters[0].isSharedWithPartner)
    }
}
