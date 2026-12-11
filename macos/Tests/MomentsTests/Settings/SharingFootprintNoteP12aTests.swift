import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
final class SharingFootprintNoteP12aTests: XCTestCase {
    func testCloudSyncFootprintSumsOnlySharedPreviewsAndSyncDirectories() throws {
        let root: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SharingFootprint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertEqual(CloudSyncFootprint.directoryNames, ["SharedPreviews", "Sync"])
        XCTAssertEqual(CloudSyncFootprint.totalBytes(storeFolder: root), 0)

        let previewsDir: URL = root.appendingPathComponent("SharedPreviews", isDirectory: true)
        let syncSubdir: URL = root
            .appendingPathComponent("Sync", isDirectory: true)
            .appendingPathComponent("owner", isDirectory: true)
        let unrelatedDir: URL = root.appendingPathComponent("Thumbnails", isDirectory: true)
        try FileManager.default.createDirectory(at: previewsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: syncSubdir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)

        try Data(repeating: 0xAA, count: 12_345).write(to: previewsDir.appendingPathComponent("preview-1.jpg"))
        try Data(repeating: 0xBB, count: 6_789).write(to: previewsDir.appendingPathComponent("preview-2.jpg"))
        try Data(repeating: 0xCC, count: 2_048).write(to: syncSubdir.appendingPathComponent("state.json"))
        // Sibling store and thumbnail caches must never inflate the sync cache figure.
        try Data(repeating: 0xDD, count: 50_000).write(to: root.appendingPathComponent("Moments.store"))
        try Data(repeating: 0xEE, count: 25_000).write(to: unrelatedDir.appendingPathComponent("thumb.jpg"))

        XCTAssertEqual(CloudSyncFootprint.totalBytes(storeFolder: root), 12_345 + 6_789 + 2_048)
    }

    func testSharingCloudFootprintNoteMeasureBytesOffMainAndGuardsTestProcess() async throws {
        let root: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SharingFootprintAsync-\(UUID().uuidString)", isDirectory: true)
        let syncDir: URL = root.appendingPathComponent("Sync", isDirectory: true)
        try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data(repeating: 0x01, count: 3_072).write(to: syncDir.appendingPathComponent("engine.state"))

        let measured: Int64 = await SharingCloudFootprintNote.measureBytes(storeFolder: root)
        XCTAssertEqual(measured, 3_072)

        let guarded: Int64 = await SharingCloudFootprintNote.measureBytes(storeFolder: nil, isTestProcess: true)
        XCTAssertEqual(guarded, 0)
    }

    func testSharingCloudFootprintNoteCaptionFormattingAndIdentifier() {
        XCTAssertEqual(SharingCloudFootprintNote.accessibilityIdentifier, "sharing.cloud-footprint")
        XCTAssertEqual(
            CloudSyncFootprint.formattedSize(bytes: -42),
            CloudSyncFootprint.formattedSize(bytes: 0)
        )

        let sampleBytes: Int64 = 12_500_000
        let expectedSize: String = CloudSyncFootprint.formattedSize(bytes: sampleBytes)
        XCTAssertFalse(expectedSize.isEmpty)

        let caption: String = SharingCloudFootprintNote.caption(bytes: sampleBytes)
        XCTAssertTrue(caption.contains(expectedSize), "caption missing formatted size \(expectedSize): \(caption)")
        XCTAssertTrue(caption.contains("iCloud"), "caption should reassure about Apple iCloud Photos: \(caption)")
    }
}
