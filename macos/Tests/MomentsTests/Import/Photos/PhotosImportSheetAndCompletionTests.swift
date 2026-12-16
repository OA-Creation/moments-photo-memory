import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Verifies 2-B1a-2 (`KlaraGraff/2b1a2-import-sheet`):
/// - Unified Photos completion status bar auto-dismisses after timeout and pauses while hovered
/// - Folder multi-select queues multiple selected folders in order
@MainActor
final class PhotosImportSheetAndCompletionTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_767_225_600)

    private func makeDefaults() throws -> UserDefaults {
        let name = "Moments-PhotosSheetCompletionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    func testCompletedPhotosStatusResultAutoDismissesUnlessHovered() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let source = SheetTestPhotosSource(assets: [
            PhotosAssetDescriptor(
                localIdentifier: "synthetic-sheet-done-1",
                creationDate: baseDate,
                mediaType: .image,
                pixelWidth: 1200,
                pixelHeight: 800
            )
        ])
        let importer = PhotosImporter(
            source: source,
            geocoder: SheetTestGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil)
        )
        let controller = PhotosImportController(
            importer: importer,
            userDefaults: try makeDefaults(),
            statusResultShownFor: .milliseconds(250)
        )
        controller.configure(container: container)

        controller.start(selection: .all)
        try await waitFor(controller) { $0.state == .finished }
        XCTAssertEqual(controller.statusResult, .finished(importedCount: 1, skippedCount: 0))
        XCTAssertTrue(PhotosImportStatusRows.hasContent(controller))

        controller.statusResultIsHovered = true
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(controller.statusResult, .finished(importedCount: 1, skippedCount: 0), "hover must keep completion bar visible")

        controller.statusResultIsHovered = false
        try await waitFor(controller) { $0.statusResult == nil }
        XCTAssertFalse(PhotosImportStatusRows.hasContent(controller))
        XCTAssertTrue(controller.importedItemIDsResult.isEmpty)
    }

    func testMultiSelectedFoldersQueueAndImportTogether() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-multiselect-\(UUID().uuidString)", isDirectory: true)
        let firstFolder = root.appendingPathComponent("synthetic-2024", isDirectory: true)
        let secondFolder = root.appendingPathComponent("synthetic-2025", isDirectory: true)
        try FileManager.default.createDirectory(at: firstFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondFolder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        try SyntheticMediaFixture.writeJPEG(at: firstFolder.appendingPathComponent("a.jpg"), date: baseDate, marker: 1)
        try SyntheticMediaFixture.writeJPEG(at: secondFolder.appendingPathComponent("b.jpg"), date: baseDate.addingTimeInterval(3600), marker: 2)

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = ImportController(
            userDefaults: try makeDefaults(),
            makeImporter: {
                FolderImporter(
                    geocoder: SheetTestGeocoder(),
                    geocodeCache: ImportGeocodeCache(fileURL: nil),
                    resumeStore: ImportResumeStore(directory: nil)
                )
            }
        )
        controller.configure(container: container, startsBackgroundWork: false)

        controller.start([.folder(firstFolder), .folder(secondFolder)])
        for _ in 0..<300 where controller.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(controller.state, .finished)
        XCTAssertEqual(controller.line.imported.map(\.entry.name), ["synthetic-2024", "synthetic-2025"])
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 2)
    }

    private func waitFor(
        _ controller: PhotosImportController,
        _ predicate: @escaping (PhotosImportController) -> Bool
    ) async throws {
        for _ in 0..<300 {
            if predicate(controller) { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for PhotosImportController")
    }
}

private final class SheetTestPhotosSource: PhotosAssetSource, @unchecked Sendable {
    var assets: [PhotosAssetDescriptor]

    init(assets: [PhotosAssetDescriptor]) {
        self.assets = assets
    }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { assets }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation { SheetTestObservation() }
    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? { nil }
}

private final class SheetTestObservation: PhotosChangeObservation {
    func invalidate() {}
}

private struct SheetTestGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", timeZoneIdentifier: "UTC")
    }
}
