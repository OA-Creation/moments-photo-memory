import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import QuartzCore
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// Headless unit tests and throughput micro-benchmarks for real camera-sized
/// (`4032x3024`) JPEG folder imports (`perf.import-rate`, target >= 100 photos/s).
@MainActor
final class FolderImportThroughputTests: XCTestCase {
    func testFastEXIFDateParserMatchesDateFormatterAcrossEdgeCases() throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"

        let validCases = [
            "1969:12:31 23:59:59",
            "1970:01:01 00:00:00",
            "1999:12:31 23:59:59",
            "2000:02:29 12:30:45",
            "2024:02:29 08:15:00",
            "2024:06:15 12:34:56",
            "2026:12:31 23:59:59",
            "2100:03:01 00:00:00",
        ]
        for raw in validCases {
            let expected = try XCTUnwrap(formatter.date(from: raw), "DateFormatter failed on \(raw)")
            let actual = try XCTUnwrap(MediaMetadataReader.parseEXIFUTCDate(raw), "Fast parser failed on \(raw)")
            XCTAssertEqual(actual.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.0001, "Mismatch for \(raw)")
        }

        let invalidCases = [
            "2023:02:29 10:00:00",
            "2100:02:29 10:00:00",
            "2024:13:01 10:00:00",
            "2024:04:31 10:00:00",
            "not-a-date",
            "",
        ]
        for raw in invalidCases {
            XCTAssertNil(MediaMetadataReader.parseEXIFUTCDate(raw), "Expected nil for \(raw)")
        }
    }

    func testSingleReadPhotoHashAndThumbnailMatchURLDecoding() throws {
        let folder = try makeNoIndexFolder(prefix: "moments-1e-single-read")
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder.appendingPathComponent("camera.jpg")
        try Self.writeCameraJPEG(at: url, width: 4032, height: 3024, seed: 7, dateString: "2024:07:04 14:22:10", latitude: 0.015, longitude: 0.025)

        let data = try Data(contentsOf: url)
        XCTAssertEqual(MediaMetadataReader.sha256(data: data), try MediaMetadataReader.sha256(url: url))

        let fromURL = try XCTUnwrap(ImageDecoding.propertiesAndThumbnail(at: url, maxPixelSize: 64))
        let fromData = try XCTUnwrap(ImageDecoding.propertiesAndThumbnail(from: data, maxPixelSize: 64))
        XCTAssertEqual(fromData.pixelWidth, fromURL.pixelWidth)
        XCTAssertEqual(fromData.pixelHeight, fromURL.pixelHeight)
        XCTAssertEqual(PerceptualHash.dHash(fromData.thumbnail), PerceptualHash.dHash(fromURL.thumbnail))
    }

    func testConcurrentFolderImportPreservesOrderUnreadableFilesAndThrottlesProgress() async throws {
        let folder = try makeNoIndexFolder(prefix: "moments-1e-concurrent")
        defer { try? FileManager.default.removeItem(at: folder) }

        let base = Date(timeIntervalSince1970: 1_767_225_600)
        // More than FolderImporter.parallelReadThreshold so concurrent reading runs.
        for index in 0..<24 {
            try SyntheticMediaFixture.writeJPEG(
                at: folder.appendingPathComponent(String(format: "IMG_%03d.jpg", index)),
                date: base.addingTimeInterval(Double(index) * 120),
                offset: "+00:00",
                latitude: 0.01,
                longitude: 0.02,
                marker: index + 1
            )
        }
        // Interleave unreadable files at known sorted positions.
        let unreadableNames = ["IMG_005_bad.jpg", "IMG_015_bad.jpg", "IMG_022_bad.jpg"]
        for name in unreadableNames {
            try Data("not-a-jpeg".utf8).write(to: folder.appendingPathComponent(name))
        }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = FolderImporter(
            geocoder: ThroughputSyntheticGeocoder(),
            geocodeCache: ImportGeocodeCache(),
            geocodeDelay: { true },
            timeZoneDelay: {},
            resumeStore: ImportResumeStore(directory: nil)
        )
        let recorded = ProgressRecorder()
        let summary = try await importer.importFolder(folder, container: container) { progress in
            recorded.record(progress)
        }

        XCTAssertEqual(summary.importedCount, 24)
        XCTAssertEqual(summary.unreadableFiles.map(\.lastPathComponent), unreadableNames, "Unreadable files must remain in folder order")

        let readingEvents = recorded.snapshot().filter { $0.phase == .readingMetadata && $0.completed > 0 }
        XCTAssertEqual(readingEvents.first?.completed, 1, "First completed file must always emit progress")
        XCTAssertEqual(readingEvents.last?.completed, 27, "Final completed file must always emit progress")
        XCTAssertLessThan(readingEvents.count, 27, "Progress callbacks should be throttled rather than emitted per file")
    }

    func testRealCameraSizedJPEGFolderImportThroughputExceeds100PhotosPerSecond() async throws {
        let root = try makeNoIndexFolder(prefix: "moments-1e-throughput")
        defer { try? FileManager.default.removeItem(at: root) }

        let photoFolder = root.appendingPathComponent("photos", isDirectory: true)
        try FileManager.default.createDirectory(at: photoFolder, withIntermediateDirectories: true)

        let count = 120
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let yearStart = Date(timeIntervalSince1970: 1_704_067_200)

        for index in 0..<count {
            let day = index / 8
            let away = (day / 3) % 6 == 5
            let lat = (away ? 0.35 : 0.01) + Double(index % 10) * 0.0005
            let lon = (away ? 0.42 : 0.02) + Double(index % 10) * 0.0005
            let dateString = formatter.string(from: yearStart.addingTimeInterval(Double(day) * 86_400 + Double(index % 8) * 1_500))
            try Self.writeCameraJPEG(
                at: photoFolder.appendingPathComponent(String(format: "IMG_%05d.jpg", index + 1)),
                width: 4032,
                height: 3024,
                seed: UInt64(index + 1),
                dateString: dateString,
                latitude: lat,
                longitude: lon
            )
        }

        // Measure serial baseline (maxConcurrentReads = 1) vs concurrent default on disk SwiftData stores.
        let serialStore = root.appendingPathComponent("Serial.store")
        let serialContainer = try MomentsPersistence.makeContainer(url: serialStore)
        let serialImporter = FolderImporter(
            geocoder: ThroughputSyntheticGeocoder(),
            geocodeCache: ImportGeocodeCache(),
            geocodeDelay: { true },
            timeZoneDelay: {},
            resumeStore: ImportResumeStore(directory: nil),
            maxConcurrentReads: 1
        )
        let serialStart = CACurrentMediaTime()
        let serialSummary = try await serialImporter.importFolder(photoFolder, container: serialContainer)
        let serialSeconds = CACurrentMediaTime() - serialStart
        let serialRate = Double(serialSummary.importedCount) / max(serialSeconds, 0.001)

        let parallelStore = root.appendingPathComponent("Parallel.store")
        let parallelContainer = try MomentsPersistence.makeContainer(url: parallelStore)
        let parallelImporter = FolderImporter(
            geocoder: ThroughputSyntheticGeocoder(),
            geocodeCache: ImportGeocodeCache(),
            geocodeDelay: { true },
            timeZoneDelay: {},
            resumeStore: ImportResumeStore(directory: nil)
        )
        let progressRecorder = ProgressRecorder()
        let parallelStart = CACurrentMediaTime()
        let parallelSummary = try await parallelImporter.importFolder(photoFolder, container: parallelContainer) { progress in
            progressRecorder.record(progress)
        }
        let parallelSeconds = CACurrentMediaTime() - parallelStart
        let parallelRate = Double(parallelSummary.importedCount) / max(parallelSeconds, 0.001)
        let progressCount = progressRecorder.snapshot().count

        print(String(
            format: "FOLDER-IMPORT-BENCH (%d x 4032x3024 JPEGs): concurrent(%d)=%.3f s (%.1f photos/s, %d progress events) vs serial=%.3f s (%.1f photos/s), speedup=%.2fx",
            count, FolderImporter.defaultReadConcurrency, parallelSeconds, parallelRate, progressCount, serialSeconds, serialRate, serialSeconds / max(parallelSeconds, 0.001)
        ))

        XCTAssertEqual(serialSummary.importedCount, count)
        XCTAssertEqual(parallelSummary.importedCount, count)
        XCTAssertEqual(parallelSummary.tripCount, serialSummary.tripCount)
        XCTAssertGreaterThanOrEqual(parallelRate, 100.0, "Real 4032x3024 JPEG folder import must sustain >= 100 photos/s (got \(String(format: "%.1f", parallelRate)))")
        XCTAssertLessThan(progressCount, count, "Progress callbacks must be throttled far below per-file emission")
    }

    // MARK: - Helpers

    private func makeNoIndexFolder(prefix: String) throws -> URL {
        let folder = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString).noindex", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder.appendingPathComponent(".metadata_never_index").path, contents: nil)
        return folder
    }

    private static func writeCameraJPEG(
        at url: URL,
        width: Int,
        height: Int,
        seed: UInt64,
        dateString: String,
        latitude: Double,
        longitude: Double
    ) throws {
        var state = seed &* 6364136223846793005 &+ 1442695040888963407
        func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let top = CGColor(red: next(), green: next(), blue: next(), alpha: 1)
        let bottom = CGColor(red: next(), green: next(), blue: next(), alpha: 1)
        let gradient = try XCTUnwrap(CGGradient(colorsSpace: colorSpace, colors: [top, bottom] as CFArray, locations: [0, 1]))
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: Double(width) * next(), y: Double(height)), options: [])
        for _ in 0..<8 {
            context.setFillColor(CGColor(red: next(), green: next(), blue: next(), alpha: 0.6))
            context.fill(CGRect(
                x: Double(width) * next(),
                y: Double(height) * next(),
                width: Double(width) * (0.05 + 0.3 * next()),
                height: Double(height) * (0.05 + 0.3 * next())
            ))
        }
        let image = try XCTUnwrap(context.makeImage())
        let properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: dateString,
                kCGImagePropertyExifDateTimeDigitized: dateString,
                kCGImagePropertyExifOffsetTimeOriginal: "+00:00",
            ],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: latitude,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: longitude,
                kCGImagePropertyGPSLongitudeRef: "E",
            ],
            kCGImageDestinationLossyCompressionQuality: 0.85,
        ]
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ImportProgress] = []

    func record(_ progress: ImportProgress) {
        lock.lock()
        events.append(progress)
        lock.unlock()
    }

    func snapshot() -> [ImportProgress] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private struct ThroughputSyntheticGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", timeZoneIdentifier: "UTC")
    }
}
