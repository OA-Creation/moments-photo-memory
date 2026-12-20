import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import MomentsPhone

/// Tests for `ShareExtensionInbox`: App Group isolation in tests, draining
/// daily-couple / chapter / only-me batches (1–9 images), crash-recovery
/// idempotency, corrupt-batch rollback, zero temporary residue, and chapter
/// context publishing. Synthetic in-memory stores and temp folders only.
@MainActor
final class ShareExtensionInboxTests: XCTestCase {
    private let identity = ShareExtensionIdentity(library: "test-library", share: "test-share")
    private var tempFolders: [URL] = []
    private var suiteNames: [String] = []

    override func tearDown() async throws {
        for suite in suiteNames {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        suiteNames = []
        for folder in tempFolders {
            try? FileManager.default.removeItem(at: folder)
        }
        tempFolders = []
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "ShareExtensionInboxTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        suiteNames.append(name)
        return defaults
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// Creates a real JPEG carrying EXIF, GPS, and TIFF metadata dictionaries
    /// so metadata-stripping tests are genuinely falsifiable.
    private func makeJPEGWithEXIFAndGPS(width: Int = 200, height: Int = 150) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.35, green: 0.55, blue: 0.72, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())

        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        let metadata: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.85,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 35.0116,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 135.7681,
                kCGImagePropertyGPSLongitudeRef: "E",
            ] as [CFString: Any],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:12:15 10:30:00",
                kCGImagePropertyExifLensModel: "Synthetic Test Lens 28mm",
                kCGImagePropertyExifUserComment: "Sensitive EXIF comment",
            ] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "SyntheticCamera",
                kCGImagePropertyTIFFModel: "SC-1",
            ] as [CFString: Any],
        ]
        CGImageDestinationAddImage(destination, image, metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "ShareExtensionInboxTests-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard dir.resolvingSymlinksInPath().deletingLastPathComponent().path ==
                FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path else {
            throw CocoaError(.fileWriteNoPermission)
        }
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

    func testHeldBatchImportsWhenItsOriginalIdentityIsCurrentAgain() async throws {
        let inbox = ShareExtensionInbox(rootURL: try makeTempDir("held-import"))
        let previews = SharedPreviewFiles(folder: try makeTempDir("held-import-previews"))
        let container = try makeContainer()
        let jpeg = try makeJPEG()
        _ = try inbox.queue.stageBatch(
            identity: identity, id: "held-import-batch", destination: .onlyMe,
            memoryText: "A synthetic held photo", images: [ShareExtensionStagedImage(jpegData: jpeg)]
        )

        inbox.refreshHeldBatches(currentIdentity: ShareExtensionIdentity(library: "other-library", share: "other-share"))
        XCTAssertEqual(inbox.heldBatchIDs, ["held-import-batch"])

        let result = await inbox.drain(
            currentIdentity: { self.identity }, container: container, previews: previews,
            sharing: nil, authorDisplayName: "Me", dailyCirclesEnabled: false
        )
        XCTAssertEqual(result.importedBatches, 1)
        XCTAssertEqual(result.importedImages, 1)
        XCTAssertTrue(inbox.queue.pendingBatches().isEmpty)
        XCTAssertTrue(inbox.queue.imageFileURL(batchID: "held-import-batch", fileName: "img-0.jpg").map { !FileManager.default.fileExists(atPath: $0.path) } ?? false)
    }

    func testDiscardHeldBatchRemovesOnlyItsInboxFiles() throws {
        let inbox = ShareExtensionInbox(rootURL: try makeTempDir("held-discard"))
        let jpeg = try makeJPEG()
        let current = ShareExtensionIdentity(library: "current-library", share: "current-share")
        _ = try inbox.queue.stageBatch(
            identity: identity, id: "held-discard-batch", destination: .onlyMe,
            memoryText: "Held synthetic photo", images: [ShareExtensionStagedImage(jpegData: jpeg)]
        )
        _ = try inbox.queue.stageBatch(
            identity: current, id: "eligible-sibling-batch", destination: .onlyMe,
            memoryText: "Still eligible", images: [ShareExtensionStagedImage(jpegData: jpeg)]
        )
        let heldImage = try XCTUnwrap(inbox.queue.imageFileURL(batchID: "held-discard-batch", fileName: "img-0.jpg"))
        let siblingImage = try XCTUnwrap(inbox.queue.imageFileURL(batchID: "eligible-sibling-batch", fileName: "img-0.jpg"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: heldImage.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: siblingImage.path))

        inbox.refreshHeldBatches(currentIdentity: current)
        XCTAssertEqual(inbox.heldBatchIDs, ["held-discard-batch"])
        inbox.discardHeldBatches(currentIdentity: current)

        XCTAssertFalse(FileManager.default.fileExists(atPath: heldImage.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: siblingImage.path))
        XCTAssertEqual(inbox.queue.pendingBatches().map(\.id), ["eligible-sibling-batch"])
        XCTAssertTrue(inbox.heldBatchIDs.isEmpty)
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
        let batch = try inbox.queue.stageBatch(identity: identity,
            id: "daily-batch-1",
            destination: .dailyCouple,
            memoryText: "Sun shower by the coffee shop.",
            images: images,
            now: t0
        )

        let result = await inbox.drain(currentIdentity: { self.identity },
            container: container,
            previews: previews,
            sharing: nil,
            authorDisplayName: "Me",
            dailyCirclesEnabled: true,
            now: t0, enqueueDailyMoments: { ids, _ in XCTAssertFalse(ids.isEmpty) }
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

        _ = try inbox.queue.stageBatch(identity: identity,
            id: "daily-off-1",
            destination: .dailyCouple,
            memoryText: "Saved even with daily circles off.",
            images: [ShareExtensionStagedImage(jpegData: jpeg)]
        )

        let result = await inbox.drain(currentIdentity: { self.identity },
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

        _ = try inbox.queue.stageBatch(identity: identity,
            id: "chapter-batch-1",
            destination: .chapter(id: trip.id, name: trip.name),
            memoryText: "Two photos from the alley.",
            images: [
                ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0),
                ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0),
            ],
            now: t0
        )

        let first = await inbox.drain(currentIdentity: { self.identity },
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
        _ = try inbox.queue.stageBatch(identity: identity,
            id: "chapter-batch-1",
            destination: .chapter(id: trip.id, name: trip.name),
            memoryText: "Two photos from the alley.",
            images: [
                ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0),
                ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0),
            ],
            now: t0
        )

        let replay = await inbox.drain(currentIdentity: { self.identity },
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
        _ = try inbox.queue.stageBatch(identity: identity,
            id: "only-me-1",
            destination: .onlyMe,
            memoryText: "",
            images: [ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0)],
            now: t0
        )
        let onlyMeResult = await inbox.drain(currentIdentity: { self.identity },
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

        let batch = try inbox.queue.stageBatch(identity: identity,
            id: "partial-corrupt",
            destination: .onlyMe,
            memoryText: "Should roll back",
            images: [
                ShareExtensionStagedImage(jpegData: goodJPEG),
                ShareExtensionStagedImage(jpegData: Data("corrupt-not-jpeg".utf8)),
            ]
        )

        let result = await inbox.drain(currentIdentity: { self.identity },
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
        inbox.publishContextSnapshot(identity: identity, chapters: [card], partnerDisplayName: "Lina", now: t0)

        let loaded = try XCTUnwrap(inbox.queue.readContextSnapshot())
        XCTAssertEqual(loaded.partnerDisplayName, "Lina")
        XCTAssertEqual(loaded.chapters.count, 1)
        XCTAssertEqual(loaded.chapters[0].id, "trip-1")
        XCTAssertEqual(loaded.chapters[0].name, "Lisbon")
        XCTAssertTrue(loaded.chapters[0].isSharedWithPartner)
    }

    func testLiveInboxDegradesToNilForMissingEmptyAndUnexpandedAppGroupWithoutTouchingContainer() throws {
        let tempContainer = try makeTempDir("live-container")

        for invalidValue in [nil, "", "   ", "$(MOMENTS_PHONE_APP_GROUP)", "com.momentsphotomemory.Moments"] {
            var providerCalled = false
            let inbox = ShareExtensionInbox.live(
                infoPlistValue: invalidValue,
                isTestProcess: false,
                containerURLProvider: { _ in
                    providerCalled = true
                    return tempContainer
                }
            )
            XCTAssertNil(inbox, "Expected nil for invalid App Group value \(String(describing: invalidValue))")
            XCTAssertFalse(providerCalled, "containerURL must never be called for invalid value \(String(describing: invalidValue))")
        }

        // Test processes must also short-circuit without calling containerURL.
        var calledInTestProcess = false
        XCTAssertNil(ShareExtensionInbox.live(
            infoPlistValue: ShareExtensionAppGroup.productionID,
            isTestProcess: true,
            containerURLProvider: { _ in
                calledInTestProcess = true
                return tempContainer
            }
        ))
        XCTAssertFalse(calledInTestProcess)

        // Valid configured identifier in a non-test process opens the inbox folder.
        var receivedGroupID: String?
        let liveInbox = try XCTUnwrap(ShareExtensionInbox.live(
            infoPlistValue: ShareExtensionAppGroup.productionID,
            isTestProcess: false,
            containerURLProvider: { groupID in
                receivedGroupID = groupID
                return tempContainer
            }
        ))
        XCTAssertEqual(receivedGroupID, ShareExtensionAppGroup.productionID)
        XCTAssertEqual(
            liveInbox.queue.rootURL.standardizedFileURL,
            tempContainer.appendingPathComponent(ShareExtensionQueue.inboxFolderName, isDirectory: true).standardizedFileURL
        )
    }

    func testDrainStripsEXIFGPSAndTIFFMetadataOnDiskForDailyAndChapterDestinations() async throws {
        let inboxDir = try makeTempDir("inbox-exif")
        let previewsDir = try makeTempDir("previews-exif")
        let inbox = ShareExtensionInbox(rootURL: inboxDir)
        let previews = SharedPreviewFiles(folder: previewsDir)
        let container = try makeContainer()
        let rawWithMetadata = try makeJPEGWithEXIFAndGPS()
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)

        // Falsifiability check: raw input actually contains GPS, EXIF, and TIFF dictionaries.
        let inputSource = try XCTUnwrap(CGImageSourceCreateWithData(rawWithMetadata as CFData, nil))
        let inputProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(inputSource, 0, nil) as? [CFString: Any])
        XCTAssertNotNil(inputProps[kCGImagePropertyGPSDictionary], "Fixture must carry GPS metadata")
        XCTAssertNotNil(inputProps[kCGImagePropertyExifDictionary], "Fixture must carry EXIF metadata")
        XCTAssertNotNil(inputProps[kCGImagePropertyTIFFDictionary], "Fixture must carry TIFF metadata")
        XCTAssertTrue(PersonAvatarFiles.hasSensitiveMetadata(rawWithMetadata))

        let dailyBatch = try inbox.queue.stageBatch(identity: identity,
            id: "exif-daily",
            destination: .dailyCouple,
            memoryText: "Daily GPS test",
            images: [ShareExtensionStagedImage(jpegData: rawWithMetadata, captureDate: t0, placeName: "Kyoto")],
            now: t0
        )
        let onlyMeBatch = try inbox.queue.stageBatch(identity: identity,
            id: "exif-onlyme",
            destination: .onlyMe,
            memoryText: "OnlyMe GPS test",
            images: [ShareExtensionStagedImage(jpegData: rawWithMetadata, captureDate: t0, placeName: "Osaka")],
            now: t0.addingTimeInterval(10)
        )

        let result = await inbox.drain(currentIdentity: { self.identity },
            container: container,
            previews: previews,
            sharing: nil,
            authorDisplayName: "Me",
            dailyCirclesEnabled: true,
            now: t0, enqueueDailyMoments: { ids, _ in XCTAssertFalse(ids.isEmpty) }
        )
        XCTAssertEqual(result.importedBatches, 2)
        XCTAssertEqual(result.importedImages, 2)

        let writtenURLs = [
            previews.url(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: dailyBatch.deterministicItemID(at: 0))),
            previews.url(mediaID: onlyMeBatch.deterministicItemID(at: 0)),
        ]
        for fileURL in writtenURLs {
            let diskData = try Data(contentsOf: fileURL)
            XCTAssertFalse(diskData.isEmpty)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(diskData as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            XCTAssertNil(props[kCGImagePropertyGPSDictionary], "GPS dictionary must be stripped on disk")
            XCTAssertNil(props[kCGImagePropertyTIFFDictionary], "TIFF dictionary must be stripped on disk")
            XCTAssertNil(props[kCGImagePropertyIPTCDictionary], "IPTC dictionary must be stripped on disk")
            XCTAssertFalse(PersonAvatarFiles.hasSensitiveMetadata(diskData), "No sensitive EXIF/GPS/TIFF metadata may remain on disk")
        }
    }

    func testDrainPreservesPlaceNameAndStampsTripUpdatedAtOnChapterAndOnlyMe() async throws {
        let inboxDir = try makeTempDir("inbox-place")
        let previewsDir = try makeTempDir("previews-place")
        let inbox = ShareExtensionInbox(rootURL: inboxDir)
        let previews = SharedPreviewFiles(folder: previewsDir)
        let container = try makeContainer()
        let jpeg = try makeJPEG()
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)
        let expandedCapture = t0.addingTimeInterval(3 * 86_400)
        let drainNow = t0.addingTimeInterval(5 * 86_400)

        let seedContext = ModelContext(container)
        let trip = Trip(id: "trip-place", name: "Kansai", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: "partner-id")
        seedContext.insert(trip)
        try seedContext.save()

        let chapterBatch = try inbox.queue.stageBatch(identity: identity,
            id: "place-chapter",
            destination: .chapter(id: trip.id, name: trip.name),
            memoryText: "",
            images: [ShareExtensionStagedImage(jpegData: jpeg, captureDate: expandedCapture, placeName: "Kyoto")],
            now: t0
        )
        let onlyMeBatch = try inbox.queue.stageBatch(identity: identity,
            id: "place-onlyme",
            destination: .onlyMe,
            memoryText: "",
            images: [ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0, placeName: "Osaka")],
            now: t0.addingTimeInterval(10)
        )

        let result = await inbox.drain(currentIdentity: { self.identity },
            container: container,
            previews: previews,
            sharing: nil,
            authorDisplayName: "Me",
            dailyCirclesEnabled: true,
            now: drainNow
        )
        XCTAssertEqual(result.importedBatches, 2)
        XCTAssertEqual(result.importedImages, 2)

        let readContext = ModelContext(container)
        let overrides = try readContext.fetch(FetchDescriptor<MomentsPhone.PlaceOverride>())
        let byMediaID = Dictionary(uniqueKeysWithValues: overrides.map { ($0.mediaID, $0.nameOverride) })
        XCTAssertEqual(byMediaID[chapterBatch.deterministicItemID(at: 0)], "Kyoto")
        XCTAssertEqual(byMediaID[onlyMeBatch.deterministicItemID(at: 0)], "Osaka")

        let fetchedTrip = try XCTUnwrap(SyncModelCoding.find(Trip.self, #Predicate { $0.id == "trip-place" }, in: readContext))
        XCTAssertEqual(fetchedTrip.endDate, Calendar.current.startOfDay(for: expandedCapture))
        XCTAssertEqual(fetchedTrip.updatedAt, drainNow)
        XCTAssertEqual(fetchedTrip.updatedBy, MomentsAccount.localID)
    }

    func testDrainSerializesConcurrentCallsWithoutOverlapOrDuplicateWork() async throws {
        let inboxDir = try makeTempDir("inbox-serial")
        let previewsDir = try makeTempDir("previews-serial")
        let inbox = ShareExtensionInbox(rootURL: inboxDir)
        let previews = SharedPreviewFiles(folder: previewsDir)
        let container = try makeContainer()
        let jpeg = try makeJPEG()
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)

        _ = try inbox.queue.stageBatch(identity: identity,
            id: "serial-1",
            destination: .dailyCouple,
            memoryText: "Serialized drain",
            images: [ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0)],
            now: t0
        )

        var enqueueCalls = 0
        var firstEnteredSync = false
        var releaseFirst: CheckedContinuation<Void, Never>?

        let firstTask = Task { @MainActor in
            await inbox.drain(currentIdentity: { self.identity },
                container: container,
                previews: previews,
                sharing: nil,
                authorDisplayName: "Me",
                dailyCirclesEnabled: true,
                now: t0,
                enqueueDailyMoments: { ids, _ in
                    enqueueCalls += 1
                    firstEnteredSync = true
                    XCTAssertEqual(ids, ["share-serial-1-0"])
                    await withCheckedContinuation { continuation in
                        releaseFirst = continuation
                    }
                }
            )
        }

        let reachedGate = await waitUntil { firstEnteredSync && releaseFirst != nil }
        XCTAssertTrue(reachedGate)

        // Start an overlapping second drain while the first is suspended before removeBatch.
        let secondTask = Task { @MainActor in
            await inbox.drain(currentIdentity: { self.identity },
                container: container,
                previews: previews,
                sharing: nil,
                authorDisplayName: "Me",
                dailyCirclesEnabled: true,
                now: t0,
                enqueueDailyMoments: { _, _ in
                    enqueueCalls += 1
                }
            )
        }

        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(inbox.queue.pendingBatches().count, 1, "Second drain must wait rather than deleting pending/ under first drain")

        releaseFirst?.resume()
        let firstResult = await firstTask.value
        let secondResult = await secondTask.value

        XCTAssertEqual(firstResult.importedBatches, 1)
        XCTAssertEqual(firstResult.importedImages, 1)
        XCTAssertEqual(secondResult, ShareExtensionDrainResult())
        XCTAssertEqual(enqueueCalls, 1)
        XCTAssertTrue(inbox.queue.pendingBatches().isEmpty)
    }

    func testDrainCrashReplayOfDailyCoupleStillEnqueuesDailySyncWithoutRedecoding() async throws {
        let inboxDir = try makeTempDir("inbox-replay-daily")
        let previewsDir = try makeTempDir("previews-replay-daily")
        let inbox = ShareExtensionInbox(rootURL: inboxDir)
        let previews = SharedPreviewFiles(folder: previewsDir)
        let container = try makeContainer()
        let jpeg = try makeJPEG()
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)

        let batch = try inbox.queue.stageBatch(identity: identity,
            id: "daily-replay-1",
            destination: .dailyCouple,
            memoryText: "Replay sync check",
            images: [ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0)],
            now: t0
        )

        // First drain persists DailyMoment into SwiftData (simulating crash before daily enqueue).
        let first = await inbox.drain(currentIdentity: { self.identity },
            container: container,
            previews: previews,
            sharing: nil,
            authorDisplayName: "Me",
            dailyCirclesEnabled: true,
            now: t0, enqueueDailyMoments: { ids, _ in XCTAssertFalse(ids.isEmpty) }
        )
        XCTAssertEqual(first.importedImages, 1)

        // Re-stage the same batch ID with unreadable image bytes to prove duplicate
        // detection runs BEFORE image decode and STILL re-enqueues daily sync.
        _ = try inbox.queue.stageBatch(identity: identity,
            id: batch.id,
            destination: .dailyCouple,
            memoryText: "Replay sync check",
            images: [ShareExtensionStagedImage(jpegData: Data("not-a-jpeg".utf8), captureDate: t0)],
            now: t0
        )

        var replayedIDs: [String] = []
        let replay = await inbox.drain(currentIdentity: { self.identity },
            container: container,
            previews: previews,
            sharing: nil,
            authorDisplayName: "Me",
            dailyCirclesEnabled: true,
            now: t0,
            enqueueDailyMoments: { ids, enabled in
                XCTAssertTrue(enabled)
                replayedIDs.append(contentsOf: ids)
            }
        )
        XCTAssertEqual(replay.importedBatches, 1)
        XCTAssertEqual(replay.importedImages, 0)
        XCTAssertEqual(replay.skippedDuplicates, 1)
        XCTAssertEqual(replay.failedBatches, 0)
        XCTAssertEqual(replayedIDs, [batch.deterministicItemID(at: 0)])
        XCTAssertTrue(inbox.queue.pendingBatches().isEmpty)
    }

    func testPoisonBatchIsQuarantinedAfterMaxAttempts() async throws {
        let inboxDir = try makeTempDir("inbox-poison")
        let previewsDir = try makeTempDir("previews-poison")
        let inbox = ShareExtensionInbox(rootURL: inboxDir)
        let previews = SharedPreviewFiles(folder: previewsDir)
        let container = try makeContainer()
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)

        _ = try inbox.queue.stageBatch(identity: identity,
            id: "poison-batch",
            destination: .onlyMe,
            memoryText: "Corrupt",
            images: [ShareExtensionStagedImage(jpegData: Data("corrupt-bytes".utf8), captureDate: t0)],
            now: t0
        )

        for attempt in 1..<ShareExtensionQueue.maxCorruptBatchAttempts {
            let res = await inbox.drain(currentIdentity: { self.identity },
                container: container, previews: previews, sharing: nil,
                authorDisplayName: "Me", dailyCirclesEnabled: true, now: t0
            )
            XCTAssertEqual(res.failedBatches, 1)
            XCTAssertEqual(res.quarantinedBatches, 0, "Attempt \(attempt) should stay pending")
            XCTAssertEqual(inbox.queue.pendingBatches().count, 1)
        }

        let finalAttempt = await inbox.drain(currentIdentity: { self.identity },
            container: container, previews: previews, sharing: nil,
            authorDisplayName: "Me", dailyCirclesEnabled: true, now: t0
        )
        XCTAssertEqual(finalAttempt.failedBatches, 1)
        XCTAssertEqual(finalAttempt.quarantinedBatches, 1)
        XCTAssertTrue(inbox.queue.pendingBatches().isEmpty)
        XCTAssertEqual(inbox.queue.quarantinedBatchIDs(), ["poison-batch"])

        // Subsequent drains do zero work.
        let subsequent = await inbox.drain(currentIdentity: { self.identity },
            container: container, previews: previews, sharing: nil,
            authorDisplayName: "Me", dailyCirclesEnabled: true, now: t0
        )
        XCTAssertEqual(subsequent, ShareExtensionDrainResult())

        // Transient I/O errors (e.g. preview destination temporarily unwritable)
        // must NOT consume the corrupt-batch retry budget or quarantine valid photos.
        let transientInbox = ShareExtensionInbox(rootURL: try makeTempDir("inbox-transient"))
        let blockedFile = try makeTempDir("blocked-parent").appendingPathComponent("not-a-dir")
        try Data("blocker".utf8).write(to: blockedFile)
        let brokenPreviews = SharedPreviewFiles(folder: blockedFile)
        _ = try transientInbox.queue.stageBatch(identity: identity,
            id: "transient-batch",
            destination: .onlyMe,
            memoryText: "Valid photo",
            images: [ShareExtensionStagedImage(jpegData: try makeJPEG(), captureDate: t0)],
            now: t0
        )
        for _ in 0...(ShareExtensionQueue.maxCorruptBatchAttempts + 1) {
            let res = await transientInbox.drain(currentIdentity: { self.identity },
                container: container, previews: brokenPreviews, sharing: nil,
                authorDisplayName: "Me", dailyCirclesEnabled: true, now: t0
            )
            XCTAssertEqual(res.failedBatches, 1)
            XCTAssertEqual(res.quarantinedBatches, 0)
        }
        XCTAssertEqual(transientInbox.queue.pendingBatches().count, 1, "Valid batch must stay pending on transient I/O errors")
        XCTAssertTrue(transientInbox.queue.quarantinedBatchIDs().isEmpty)
    }

    func testConnectedNewAccountCannotDrainPreviousLibrary() async throws {
        let root = try makeTempDir("account-switch")
        let library = PhoneLibrary(folder: root.appending(path: "library"))
        try library.prepare()
        try library.mark(owner: "account-a")
        let inbox = ShareExtensionInbox(rootURL: root.appending(path: "inbox"))
        let defaults = try makeDefaults()
        _ = try library.open(notices: defaults)
        let previous = ShareExtensionIdentity(library: try XCTUnwrap(library.inboxGeneration(defaults: defaults)), share: "local")
        inbox.publishContextSnapshot(identity: previous, chapters: [], partnerDisplayName: "Synthetic partner")
        let displayed = try XCTUnwrap(inbox.queue.readContextSnapshot())
        for destination in [ShareExtensionDestination.dailyCouple, .onlyMe] {
            try inbox.queue.stageBatch(identity: displayed.identity, destination: destination, memoryText: "Synthetic A",
                                       images: [.init(jpegData: try makeJPEG())])
        }
        let session = try await PhoneSession.openOwn(
            library: library, defaults: defaults, lookUp: { .signedIn("account-b") },
            shareInbox: inbox, sharePreviews: SharedPreviewFiles(folder: root.appending(path: "previews"))
        )
        let connected = await waitUntil { session.status.connection == .connected }
        XCTAssertTrue(connected)
        XCTAssertEqual(library.owner, "account-b")
        let current = try XCTUnwrap(inbox.queue.readContextSnapshot())
        XCTAssertNotEqual(current.identity.library, previous.library)
        XCTAssertFalse(displayed.identity.permits(.dailyCouple, current: current.identity))
        await session.drainShareInbox()
        let context = ModelContext(session.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<DailyMoment>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MediaItem>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Memory>()), 0)
        XCTAssertEqual(inbox.queue.pendingBatches().count, 2)
    }

    func testUnknownAccountChangeInvalidatesContextUntilReconfirmed() async throws {
        let root = try makeTempDir("unknown-change")
        let inbox = ShareExtensionInbox(rootURL: root.appending(path: "inbox"))
        var answer = PhoneAccount.Check.signedIn("account-a")
        let session = try await PhoneSession.openOwn(
            library: PhoneLibrary(folder: root.appending(path: "library")), defaults: makeDefaults(),
            lookUp: { answer }, shareInbox: inbox, sharePreviews: SharedPreviewFiles(folder: root.appending(path: "previews"))
        )
        let connected = await waitUntil { session.status.connection == .connected }
        XCTAssertTrue(connected)
        let displayed = try XCTUnwrap(inbox.queue.readContextSnapshot())
        answer = .unknown
        session.accountDidChange()
        let settled = await waitUntil { !session.isAsking }
        XCTAssertTrue(settled)
        session.publishShareInboxContext()
        XCTAssertNil(inbox.queue.readContextSnapshot())
        XCTAssertFalse(session.canDrainShareInbox)
        answer = .signedIn("account-a")
        session.askAgain()
        let verified = await waitUntil { !session.isAsking }
        XCTAssertTrue(verified)
        XCTAssertEqual(inbox.queue.readContextSnapshot()?.identity, displayed.identity)
    }

    func testPartnerChangeOrRecreatedShareCannotImportOrEnqueue() async throws {
        let root = try makeTempDir("partner-change")
        let inbox = ShareExtensionInbox(rootURL: root.appending(path: "inbox"))
        let container = try makeContainer()
        let sharing = SharingController(phonePushOnly: true)
        let store = try SyncStateStore(folder: root.appending(path: "sync"))
        func connect(_ partner: String, since: TimeInterval) async {
            sharing.testConfigureAccountSwitchState(
                container: container, accountID: "synthetic-owner", settingsStore: store,
                settings: .init(partnerAccountID: partner, role: .owner, sharingSince: Date(timeIntervalSince1970: since))
            )
            sharing.testInboxLookup = { ("synthetic-owner", partner, Date(timeIntervalSince1970: since)) }
            await sharing.verifyInboxShare()
        }
        func current() -> ShareExtensionIdentity {
            .init(library: identity.library, share: sharing.inboxShareGeneration)
        }
        await connect("first", since: 100)
        let displayed = current()
        XCTAssertNotNil(displayed.share)
        for destination in [ShareExtensionDestination.dailyCouple, .chapter(id: "trip", name: "Synthetic")] {
            try inbox.queue.stageBatch(identity: displayed, destination: destination, memoryText: "Synthetic",
                                       images: [.init(jpegData: try makeJPEG())])
        }
        var sends = 0
        for (partner, since) in [("second", 100.0), ("first", 200.0)] {
            await connect(partner, since: since)
            XCTAssertFalse(displayed.permits(.dailyCouple, current: current()))
            let result = await inbox.drain(
                currentIdentity: { current() }, container: container,
                previews: SharedPreviewFiles(folder: root.appending(path: "previews")),
                sharing: sharing, authorDisplayName: "Synthetic", dailyCirclesEnabled: true,
                enqueueDailyMoments: { ids, _ in sends += ids.count }
            )
            XCTAssertEqual(result, ShareExtensionDrainResult())
            XCTAssertEqual(sends, 0)
            XCTAssertEqual(inbox.queue.pendingBatches().count, 2)
            XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<DailyMoment>()), 0)
            XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 0)
        }
    }

    func testLegacyBatchIsHeldWithoutBlockingBoundBatch() async throws {
        let root = try makeTempDir("legacy")
        let inbox = ShareExtensionInbox(rootURL: root.appending(path: "inbox"))
        let jpeg = try makeJPEG()
        for id in ["old", "new"] {
            try inbox.queue.stageBatch(identity: identity, id: id, destination: .onlyMe,
                                       memoryText: "", images: [.init(jpegData: jpeg)])
        }
        let url = inbox.queue.pendingURL.appending(path: "old/manifest.json")
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        manifest.removeValue(forKey: "identity")
        try JSONSerialization.data(withJSONObject: manifest).write(to: url)
        let result = await inbox.drain(
            currentIdentity: { self.identity }, container: try makeContainer(),
            previews: SharedPreviewFiles(folder: root.appending(path: "previews")),
            sharing: nil, authorDisplayName: "Synthetic"
        )
        XCTAssertEqual(result.importedImages, 1)
        XCTAssertEqual(inbox.queue.pendingBatches().map(\.id), ["old"])
    }

    func testPhoneSessionRefusesDrainOnForeignAccountAndDrainsOnceSameAccountSettles() async throws {
        let jpeg = try makeJPEG()
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)

        // (A) Optimistic same-account launch where a foreign Apple Account answers late:
        // pending Share Extension batches must NEVER drain into the previous account's library.
        let foreignDefaults = try makeDefaults()
        let foreignLibFolder = try makeTempDir("foreign-lib")
        let foreignLibrary = PhoneLibrary(folder: foreignLibFolder)
        try foreignLibrary.prepare()
        try foreignLibrary.mark(owner: "account-a")
        foreignDefaults.set("account-a", forKey: PhoneAccount.lastSeenKey)

        let foreignInbox = ShareExtensionInbox(rootURL: try makeTempDir("foreign-inbox"))
        let foreignPreviews = SharedPreviewFiles(folder: try makeTempDir("foreign-previews"))
        foreignInbox.publishContextSnapshot(identity: identity, chapters: [], partnerDisplayName: "Previous")
        _ = try foreignInbox.queue.stageBatch(identity: identity,
            id: "foreign-batch",
            destination: .dailyCouple,
            memoryText: "Must stay staged",
            images: [ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0)],
            now: t0
        )

        let foreignSession = try await PhoneSession.openOwn(
            library: foreignLibrary,
            defaults: foreignDefaults,
            lookUp: {
                try? await Task.sleep(for: .milliseconds(120))
                return .signedIn("account-b")
            },
            shareInbox: foreignInbox,
            sharePreviews: foreignPreviews
        )
        let becameForeign = await waitUntil { foreignSession.status.connection == .otherAccount && !foreignSession.isAsking }
        XCTAssertTrue(becameForeign)
        XCTAssertFalse(foreignSession.canDrainShareInbox)
        XCTAssertNil(foreignInbox.queue.readContextSnapshot())

        let blockedDrain = await foreignSession.drainShareInbox()
        XCTAssertEqual(blockedDrain, ShareExtensionDrainResult())
        XCTAssertEqual(foreignInbox.queue.pendingBatches().count, 1, "Pending batch must remain intact for recovery")
        let foreignDailyCount = try ModelContext(foreignSession.container).fetch(FetchDescriptor<DailyMoment>()).count
        XCTAssertEqual(foreignDailyCount, 0)

        // (B) Same-account launch: once settle(.signedIn("account-a")) connects,
        // PhoneSession automatically drains the staged batch into the confirmed library.
        let sameDefaults = try makeDefaults()
        let sameLibFolder = try makeTempDir("same-lib")
        let sameLibrary = PhoneLibrary(folder: sameLibFolder)
        try sameLibrary.prepare()
        try sameLibrary.mark(owner: "account-a")
        sameDefaults.set("account-a", forKey: PhoneAccount.lastSeenKey)

        let sameInbox = ShareExtensionInbox(rootURL: try makeTempDir("same-inbox"))
        let samePreviews = SharedPreviewFiles(folder: try makeTempDir("same-previews"))
        _ = try sameLibrary.open(notices: sameDefaults)
        let generation = try XCTUnwrap(sameLibrary.inboxGeneration(defaults: sameDefaults))
        _ = try sameInbox.queue.stageBatch(
            identity: .init(library: generation, share: "local"),
            id: "same-batch",
            destination: .onlyMe,
            memoryText: "Drained once account confirmed",
            images: [ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0)],
            now: t0
        )

        let sameSession = try await PhoneSession.openOwn(
            library: sameLibrary,
            defaults: sameDefaults,
            lookUp: {
                try? await Task.sleep(for: .milliseconds(80))
                return .signedIn("account-a")
            },
            shareInbox: sameInbox,
            sharePreviews: samePreviews
        )
        let drained = await waitUntil {
            sameSession.status.connection == .connected && sameInbox.queue.pendingBatches().isEmpty
        }
        XCTAssertTrue(drained, "Staged batch should drain automatically once account ownership settles")
        let importedMedia = try ModelContext(sameSession.container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(importedMedia.count, 1)
    }

    func testInboxVerificationRetriesCoalescesAndRejectsLateAccountAnswer() async throws {
        let root = try makeTempDir("verify")
        let store = try SyncStateStore(folder: root.appending(path: "sync"))
        let container = try makeContainer()
        let controller = SharingController(phonePushOnly: true)
        let settings = SyncStateStore.Settings(partnerAccountID: "owner", role: .participant, zoneOwnerName: "owner")
        controller.testConfigureAccountSwitchState(
            container: container, accountID: "first", settingsStore: store, settings: settings
        )
        var requests = 0
        var publications: [String] = []
        controller.onInboxVerification = { token in
            if let token { publications.append(token) }
        }
        let date = Date(timeIntervalSince1970: 100)
        controller.testInboxLookup = {
            requests += 1
            if requests == 1 { throw CKError(.networkUnavailable) }
            return ("first", "owner", date)
        }
        await controller.verifyInboxShare()
        XCTAssertNil(controller.inboxShareGeneration)
        controller.requestInboxVerification()
        controller.requestInboxVerification()
        let published = await waitUntil { publications.count == 1 }
        XCTAssertTrue(published)
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(controller.inboxShareGeneration, publications.first)
        XCTAssertNil(controller.testSettingsSnapshot.sharingSince, "A lookup must not relabel cached participant state")
        var delayed: CheckedContinuation<Void, Never>?
        controller.testInboxLookup = {
            await withCheckedContinuation { delayed = $0 }
            return ("first", "owner", date)
        }
        let task = Task { await controller.verifyInboxShare() }
        let waiting = await waitUntil { delayed != nil }
        XCTAssertTrue(waiting)
        controller.testConfigureAccountSwitchState(
            container: container, accountID: "second", settingsStore: store, settings: settings
        )
        delayed?.resume()
        await task.value
        XCTAssertNil(controller.inboxShareGeneration)
        XCTAssertEqual(publications.count, 1)
    }
}
