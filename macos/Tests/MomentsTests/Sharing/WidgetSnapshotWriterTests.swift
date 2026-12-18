import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import XCTest
@testable import Moments

final class WidgetSnapshotWriterTests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-widget-writer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "moments-widget-writer-tests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    func testWriteRoundTripsFullAndRedactedSnapshotsAndPrunesStaleThumbnails() throws {
        var reloadCount = 0
        let writer = WidgetSnapshotWriter(
            containerURL: tempRoot,
            defaults: defaults,
            defaultsSuiteName: suiteName,
            reloadTimelines: { reloadCount += 1 }
        )

        let now = Date(timeIntervalSince1970: 1_765_880_000)
        let firstThumb = try XCTUnwrap(WidgetSnapshotWriter.prepareThumbnailJPEGData(from: makeSyntheticImage(width: 800, height: 600)))
        let snapshot1 = WidgetSnapshot(
            generatedAt: now,
            calendarDayKey: "2026-12-17",
            onThisDay: [
                WidgetOnThisDayItem(
                    id: "otd-1",
                    photoID: "photo-1",
                    year: 2024,
                    yearsAgo: 2,
                    placeTitle: "Kyoto · Kiyomizu",
                    coarseCity: "Kyoto",
                    dateDisplay: "2024-11-14",
                    thumbnailFilename: "otd-1.jpg",
                    ownMemory: WidgetMemoryLine(authorInitial: "M", snippet: "Warm hojicha at sunset", isOwn: true)
                ),
            ],
            latestFromPartner: WidgetPartnerMomentItem(
                id: "partner-1",
                photoID: "photo-2",
                memoryID: "mem-2",
                authorInitial: "S",
                partnerDisplayName: "PartnerSecretName",
                memorySnippet: "Private snow memory text",
                placeTitle: "Otaru",
                writtenAt: now.addingTimeInterval(-300),
                thumbnailFilename: "partner-1.jpg"
            )
        )

        XCTAssertTrue(writer.write(snapshot: snapshot1, thumbnailDataByFilename: [
            "otd-1.jpg": firstThumb,
            "partner-1.jpg": firstThumb,
            "unreferenced.jpg": firstThumb,
            "../evil.jpg": firstThumb,
        ]))
        XCTAssertEqual(reloadCount, 1)
        XCTAssertEqual(WidgetSnapshotStoreReader.snapshotRevision(in: defaults), 1)

        // Full snapshot round-trip.
        let loaded = try XCTUnwrap(writer.readSnapshot())
        XCTAssertEqual(loaded.onThisDay.count, 1)
        XCTAssertEqual(loaded.latestFromPartner?.memorySnippet, "Private snow memory text")
        XCTAssertNotNil(WidgetSnapshotStoreReader.thumbnailURL(filename: "otd-1.jpg", in: tempRoot))
        XCTAssertNotNil(WidgetSnapshotStoreReader.thumbnailURL(filename: "partner-1.jpg", in: tempRoot))
        XCTAssertNil(WidgetSnapshotStoreReader.thumbnailURL(filename: "unreferenced.jpg", in: tempRoot))

        // Lock-screen snapshot on disk contains zero private text or partner name.
        let lockURL = WidgetAppGroupChannel.lockScreenSnapshotURL(in: tempRoot)
        let lockRaw = try String(contentsOf: lockURL, encoding: .utf8)
        XCTAssertFalse(lockRaw.contains("Warm hojicha at sunset"))
        XCTAssertFalse(lockRaw.contains("Private snow memory text"))
        XCTAssertFalse(lockRaw.contains("PartnerSecretName"))
        let lockDecoded = try XCTUnwrap(writer.readLockScreenSnapshot())
        XCTAssertEqual(lockDecoded.onThisDay?.coarseCity, "Kyoto")
        XCTAssertEqual(lockDecoded.latestFromPartner?.hasNewMemory, true)

        // Second write with fewer thumbnails prunes the old thumbnail file.
        let snapshot2 = WidgetSnapshot(
            generatedAt: now.addingTimeInterval(60),
            calendarDayKey: "2026-12-17",
            onThisDay: [
                WidgetOnThisDayItem(
                    id: "otd-2",
                    photoID: "photo-3",
                    year: 2023,
                    yearsAgo: 3,
                    placeTitle: "Kamakura",
                    coarseCity: "Kamakura",
                    dateDisplay: "2023-12-17",
                    thumbnailFilename: "otd-2.jpg"
                ),
            ]
        )
        XCTAssertTrue(writer.write(snapshot: snapshot2, thumbnailDataByFilename: ["otd-2.jpg": firstThumb]))
        XCTAssertNil(WidgetSnapshotStoreReader.thumbnailURL(filename: "otd-1.jpg", in: tempRoot))
        XCTAssertNil(WidgetSnapshotStoreReader.thumbnailURL(filename: "partner-1.jpg", in: tempRoot))
        XCTAssertNotNil(WidgetSnapshotStoreReader.thumbnailURL(filename: "otd-2.jpg", in: tempRoot))
        XCTAssertEqual(WidgetSnapshotStoreReader.snapshotRevision(in: defaults), 2)
    }

    func testAlwaysHideLockScreenToggleRewritesPolicyAndClearRemovesAllFiles() throws {
        var reloadCount = 0
        let writer = WidgetSnapshotWriter(
            containerURL: tempRoot,
            defaults: defaults,
            defaultsSuiteName: suiteName,
            reloadTimelines: { reloadCount += 1 }
        )
        let snapshot = WidgetSnapshot(
            generatedAt: Date(timeIntervalSince1970: 1_765_880_000),
            calendarDayKey: "2026-12-17",
            latestFromPartner: WidgetPartnerMomentItem(
                id: "p1",
                photoID: "photo-1",
                authorInitial: "S",
                partnerDisplayName: "Partner",
                memorySnippet: "A quiet evening",
                writtenAt: Date(timeIntervalSince1970: 1_765_879_000)
            )
        )
        XCTAssertTrue(writer.write(snapshot: snapshot))
        XCTAssertFalse(writer.alwaysHideTextOnLockScreen)
        XCTAssertFalse(try XCTUnwrap(writer.readSnapshot()).privacyPolicy.alwaysHideTextOnLockScreen)

        writer.setAlwaysHideTextOnLockScreen(true)
        XCTAssertTrue(writer.alwaysHideTextOnLockScreen)
        XCTAssertTrue(try XCTUnwrap(writer.readSnapshot()).privacyPolicy.alwaysHideTextOnLockScreen)
        XCTAssertEqual(reloadCount, 2)

        writer.clearSnapshot()
        XCTAssertNil(writer.readSnapshot())
        XCTAssertNil(writer.readLockScreenSnapshot())
        XCTAssertEqual(WidgetSnapshotStoreReader.snapshotRevision(in: defaults), 0)
        XCTAssertEqual(reloadCount, 3)
    }

    func testUnavailableChannelDegradesGracefullyWithoutWritingOrReloading() {
        var reloadCount = 0
        let writer = WidgetSnapshotWriter(containerURL: nil, defaults: nil, reloadTimelines: { reloadCount += 1 })
        XCTAssertFalse(writer.isAvailable)
        let snapshot = WidgetSnapshot(generatedAt: Date(timeIntervalSince1970: 1_765_880_000), calendarDayKey: "2026-12-17")
        XCTAssertFalse(writer.write(snapshot: snapshot))
        writer.setAlwaysHideTextOnLockScreen(true)
        writer.clearSnapshot()
        XCTAssertEqual(reloadCount, 0, "Unavailable writer must never trigger WidgetCenter reloads")
        XCTAssertNil(writer.readSnapshot())
        XCTAssertNil(writer.readLockScreenSnapshot())
    }

    func testResolveAppGroupIDDegradesUnsignedIOSAndUnentitledMacToNil() {
        // iOS: empty, nil, or unexpanded Info.plist key MUST return nil (no bundle-id fallback).
        XCTAssertNil(WidgetSnapshotWriter.resolveAppGroupID(
            infoPlistValue: nil, bundleIdentifier: "com.momentsphotomemory.Moments", isMacOS: false, entitlementCheck: { _ in true }
        ))
        XCTAssertNil(WidgetSnapshotWriter.resolveAppGroupID(
            infoPlistValue: "", bundleIdentifier: "com.momentsphotomemory.Moments.dev", isMacOS: false, entitlementCheck: { _ in true }
        ))
        XCTAssertNil(WidgetSnapshotWriter.resolveAppGroupID(
            infoPlistValue: "$(MOMENTS_PHONE_APP_GROUP)", bundleIdentifier: "com.momentsphotomemory.Moments", isMacOS: false, entitlementCheck: { _ in true }
        ))
        XCTAssertEqual(WidgetSnapshotWriter.resolveAppGroupID(
            infoPlistValue: "group.com.momentsphotomemory.Moments", bundleIdentifier: "com.momentsphotomemory.Moments", isMacOS: false, entitlementCheck: { _ in false }
        ), "group.com.momentsphotomemory.Moments")

        // macOS: requires entitlement check even when Info.plist key is populated.
        XCTAssertNil(WidgetSnapshotWriter.resolveAppGroupID(
            infoPlistValue: "group.com.momentsphotomemory.Moments", bundleIdentifier: "com.momentsphotomemory.Moments", isMacOS: true, entitlementCheck: { _ in false }
        ))
        XCTAssertEqual(WidgetSnapshotWriter.resolveAppGroupID(
            infoPlistValue: "group.com.momentsphotomemory.Moments", bundleIdentifier: "com.momentsphotomemory.Moments", isMacOS: true, entitlementCheck: { $0 == "group.com.momentsphotomemory.Moments" }
        ), "group.com.momentsphotomemory.Moments")
    }

    func testWriteEnforcesFailClosedEXIFGPSStrippingAndRejectsMalformedOrOversizedThumbnails() throws {
        let writer = WidgetSnapshotWriter(containerURL: tempRoot, defaults: defaults, defaultsSuiteName: suiteName, reloadTimelines: {})
        let metadataJPEG = try makeJPEGWithGPSAndEXIF(width: 240, height: 180)
        // Falsifiability check: prove the input JPEG actually carries GPS, EXIF, and TIFF before write().
        let inputInfo = try XCTUnwrap(ImageDecoding.propertiesAndThumbnail(from: metadataJPEG, maxPixelSize: 240))
        XCTAssertNotNil(inputInfo.properties[kCGImagePropertyGPSDictionary], "Test fixture must contain GPS metadata")
        XCTAssertNotNil(inputInfo.properties[kCGImagePropertyTIFFDictionary], "Test fixture must contain TIFF metadata")
        let inputExif = try XCTUnwrap(inputInfo.properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
        XCTAssertEqual(inputExif[kCGImagePropertyExifUserComment] as? String, "SECRET_GPS_EXIF_COMMENT")

        let now = Date(timeIntervalSince1970: 1_765_880_000)
        let snapshot = WidgetSnapshot(
            generatedAt: now,
            calendarDayKey: "2026-12-17",
            onThisDay: [
                WidgetOnThisDayItem(id: "o1", photoID: "p1", year: 2024, yearsAgo: 2, placeTitle: "Kyoto", dateDisplay: "2024-11-14", thumbnailFilename: "with-exif.jpg"),
                WidgetOnThisDayItem(id: "o2", photoID: "p2", year: 2023, yearsAgo: 3, placeTitle: "Nara", dateDisplay: "2023-11-14", thumbnailFilename: "malformed.jpg"),
                WidgetOnThisDayItem(id: "o3", photoID: "p3", year: 2022, yearsAgo: 4, placeTitle: "Kobe", dateDisplay: "2022-11-14", thumbnailFilename: "oversized.jpg"),
            ]
        )
        let nonJPEG = Data("not-a-jpeg-file-payload".utf8)
        let oversized = Data(repeating: 0xFF, count: WidgetSnapshotWriter.maxThumbnailBytes + 64)
        XCTAssertTrue(writer.write(snapshot: snapshot, thumbnailDataByFilename: [
            "with-exif.jpg": metadataJPEG,
            "malformed.jpg": nonJPEG,
            "oversized.jpg": oversized,
        ]))

        // Written thumbnail must have ZERO GPS, TIFF, IPTC, or EXIF camera/comment/date metadata.
        let writtenURL = try XCTUnwrap(WidgetSnapshotStoreReader.thumbnailURL(filename: "with-exif.jpg", in: tempRoot))
        let writtenData = try Data(contentsOf: writtenURL)
        let writtenInfo = try XCTUnwrap(ImageDecoding.propertiesAndThumbnail(from: writtenData, maxPixelSize: 240))
        XCTAssertNil(writtenInfo.properties[kCGImagePropertyGPSDictionary])
        XCTAssertNil(writtenInfo.properties[kCGImagePropertyTIFFDictionary])
        XCTAssertNil(writtenInfo.properties[kCGImagePropertyIPTCDictionary])
        if let exif = writtenInfo.properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            XCTAssertNil(exif[kCGImagePropertyExifDateTimeOriginal])
            XCTAssertNil(exif[kCGImagePropertyExifUserComment])
            XCTAssertNil(exif[kCGImagePropertyExifLensModel])
        }
        // Malformed and oversized thumbnails must be rejected fail-closed.
        XCTAssertNil(WidgetSnapshotStoreReader.thumbnailURL(filename: "malformed.jpg", in: tempRoot))
        XCTAssertNil(WidgetSnapshotStoreReader.thumbnailURL(filename: "oversized.jpg", in: tempRoot))
    }

    func testPrepareThumbnailJPEGDataRedrawsSmallAndLargeImagesInSRGBWithoutAlpha() throws {
        let largeImage = makeSyntheticImage(width: 1600, height: 1200)
        let largeJPEG = try XCTUnwrap(WidgetSnapshotWriter.prepareThumbnailJPEGData(from: largeImage, maxPixelSize: 400))
        XCTAssertLessThanOrEqual(largeJPEG.count, WidgetSnapshotWriter.maxThumbnailBytes)
        let largeInfo = try XCTUnwrap(ImageDecoding.propertiesAndThumbnail(from: largeJPEG, maxPixelSize: 400))
        XCTAssertEqual(largeInfo.pixelWidth, 400)
        XCTAssertEqual(largeInfo.pixelHeight, 300)
        XCTAssertNil(largeInfo.properties[kCGImagePropertyGPSDictionary])

        // Even when <= maxPixelSize, transparent pixels must be matted on white sRGB (not black).
        let smallTransparent = makeSyntheticImage(width: 100, height: 80, alpha: 0.0)
        let smallJPEG = try XCTUnwrap(WidgetSnapshotWriter.prepareThumbnailJPEGData(from: smallTransparent, maxPixelSize: 400))
        let decodedSmall = try XCTUnwrap(ImageDecoding.image(from: smallJPEG))
        XCTAssertEqual(decodedSmall.width, 100)
        XCTAssertEqual(decodedSmall.height, 80)
        var pixel = [UInt8](repeating: 0, count: 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let probe = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        probe.draw(decodedSmall, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertGreaterThan(pixel[0], 240, "Transparent small image must matte onto white sRGB")
        XCTAssertGreaterThan(pixel[1], 240)
        XCTAssertGreaterThan(pixel[2], 240)
    }

    func testLiveChannelUsesIsolatedTempStorageUnderTests() {
        let channel = WidgetSnapshotWriter.liveChannel()
        XCTAssertNotNil(channel.containerURL)
        if let url = channel.containerURL {
            XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(url))
        }
        XCTAssertEqual(channel.suiteName, WidgetSnapshotWriter.testDefaultsSuiteName)
    }

    func testWriteEpochAbortsStaleWriteAfterClearOrInvalidate() throws {
        XCTAssertTrue(
            tempRoot.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path),
            "Test storage must stay inside temporaryDirectory"
        )
        final class ReloadBox: @unchecked Sendable {
            private let lock = NSLock(); private(set) var count = 0
            func inc() { lock.lock(); count += 1; lock.unlock() }
        }
        let reloads = ReloadBox()
        let writer = WidgetSnapshotWriter(
            containerURL: tempRoot, defaults: defaults, defaultsSuiteName: suiteName,
            reloadTimelines: { reloads.inc() }
        )
        let now = Date(timeIntervalSince1970: 1_765_880_000)
        let thumbJPEG = try XCTUnwrap(WidgetSnapshotWriter.prepareThumbnailJPEGData(from: makeSyntheticImage(width: 120, height: 90)))
        let accountASnapshot = WidgetSnapshot(
            generatedAt: now, calendarDayKey: "2026-12-17",
            latestFromPartner: WidgetPartnerMomentItem(
                id: "m-a", photoID: "p-a", memoryID: "m-a", authorInitial: "A",
                partnerDisplayName: "PartnerA", memorySnippet: "Account A secret",
                writtenAt: now, thumbnailFilename: "thumb-a.jpg"
            )
        )
        let epochBeforeClear = writer.currentWriteEpoch
        XCTAssertTrue(writer.write(snapshot: accountASnapshot, thumbnailDataByFilename: ["thumb-a.jpg": thumbJPEG], expectedEpoch: epochBeforeClear))
        XCTAssertEqual(reloads.count, 1)
        XCTAssertNotNil(WidgetSnapshotStoreReader.thumbnailURL(filename: "thumb-a.jpg", in: tempRoot))

        // clearSnapshot() advances writeEpoch and removes files; a late stale write with the old epoch must abort.
        writer.clearSnapshot()
        XCTAssertEqual(reloads.count, 2)
        XCTAssertNotEqual(writer.currentWriteEpoch, epochBeforeClear)
        XCTAssertFalse(
            writer.write(snapshot: accountASnapshot, thumbnailDataByFilename: ["thumb-a.jpg": thumbJPEG], expectedEpoch: epochBeforeClear),
            "Stale write from before clearSnapshot() must be rejected under ioLock"
        )
        XCTAssertEqual(reloads.count, 2, "Rejected stale write must not trigger timeline reload")
        XCTAssertNil(writer.readSnapshot())
        XCTAssertNil(writer.readLockScreenSnapshot())
        XCTAssertNil(WidgetSnapshotStoreReader.thumbnailURL(filename: "thumb-a.jpg", in: tempRoot))

        // invalidatePendingWrites() advances writeEpoch without deleting a newer snapshot, blocking older writes.
        let epochForAccountB = writer.currentWriteEpoch
        let accountBSnapshot = WidgetSnapshot(
            generatedAt: now.addingTimeInterval(60), calendarDayKey: "2026-12-17",
            latestFromPartner: WidgetPartnerMomentItem(
                id: "m-b", photoID: "p-b", memoryID: "m-b", authorInitial: "B",
                partnerDisplayName: "PartnerB", memorySnippet: "Account B fresh", writtenAt: now
            )
        )
        XCTAssertTrue(writer.write(snapshot: accountBSnapshot, expectedEpoch: epochForAccountB))
        writer.invalidatePendingWrites()
        XCTAssertFalse(writer.write(snapshot: accountASnapshot, expectedEpoch: epochForAccountB))
        XCTAssertEqual(writer.readSnapshot()?.latestFromPartner?.memoryID, "m-b")
    }

    private func makeJPEGWithGPSAndEXIF(width: Int, height: Int) throws -> Data {
        let image = makeSyntheticImage(width: width, height: height)
        let output = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil))
        let metadata: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.85,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 35.0116,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 135.7681,
                kCGImagePropertyGPSLongitudeRef: "E",
            ] as [CFString: Any],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2024:11:14 16:20:00",
                kCGImagePropertyExifUserComment: "SECRET_GPS_EXIF_COMMENT",
                kCGImagePropertyExifLensModel: "Synthetic 50mm",
            ] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "SyntheticCam",
                kCGImagePropertyTIFFModel: "Model X",
            ] as [CFString: Any],
        ]
        CGImageDestinationAddImage(dest, image, metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return output as Data
    }

    private func makeSyntheticImage(width: Int, height: Int, alpha: CGFloat = 1.0) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(red: 0.78, green: 0.42, blue: 0.30, alpha: alpha)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }
}
