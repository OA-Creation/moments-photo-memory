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

    func testUnavailableChannelDegradesGracefullyWithoutWriting() {
        let writer = WidgetSnapshotWriter(containerURL: nil, defaults: nil, reloadTimelines: {})
        XCTAssertFalse(writer.isAvailable)
        let snapshot = WidgetSnapshot(generatedAt: Date(timeIntervalSince1970: 1_765_880_000), calendarDayKey: "2026-12-17")
        XCTAssertFalse(writer.write(snapshot: snapshot))
        XCTAssertNil(writer.readSnapshot())
        XCTAssertNil(writer.readLockScreenSnapshot())
    }

    func testPrepareThumbnailJPEGDataDownscalesAndStripsEXIFAndGPS() throws {
        let largeImage = makeSyntheticImage(width: 1600, height: 1200)
        let jpegData = try XCTUnwrap(WidgetSnapshotWriter.prepareThumbnailJPEGData(from: largeImage, maxPixelSize: 400))
        XCTAssertLessThanOrEqual(jpegData.count, WidgetSnapshotWriter.maxThumbnailBytes)

        let info = try XCTUnwrap(ImageDecoding.propertiesAndThumbnail(from: jpegData, maxPixelSize: 400))
        XCTAssertEqual(info.pixelWidth, 400)
        XCTAssertEqual(info.pixelHeight, 300)
        XCTAssertNil(info.properties[kCGImagePropertyGPSDictionary])
        XCTAssertNil(info.properties[kCGImagePropertyTIFFDictionary])
        XCTAssertNil(info.properties[kCGImagePropertyIPTCDictionary])
        if let exif = info.properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            XCTAssertNil(exif[kCGImagePropertyExifDateTimeOriginal])
            XCTAssertNil(exif[kCGImagePropertyExifUserComment])
            XCTAssertNil(exif[kCGImagePropertyExifLensModel])
        }
    }

    func testLiveChannelUsesIsolatedTempStorageUnderTests() {
        let channel = WidgetSnapshotWriter.liveChannel()
        XCTAssertNotNil(channel.containerURL)
        if let url = channel.containerURL {
            XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(url))
        }
        XCTAssertEqual(channel.suiteName, WidgetSnapshotWriter.testDefaultsSuiteName)
    }

    private func makeSyntheticImage(width: Int, height: Int) -> CGImage {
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
        context.setFillColor(red: 0.78, green: 0.42, blue: 0.30, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }
}
