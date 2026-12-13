import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Screenshots are left out of imports, from Apple Photos or from a folder,
/// unless the person ticks "Also import screenshots"; then they come in as
/// ordinary photos. Ones a version before this imported stay in the store
/// untouched.
@MainActor
final class ScreenshotImportSkipTests: XCTestCase {
    /// Settings for one test, never the app's own.
    private func makeTestDefaults() throws -> UserDefaults {
        let name = "Moments-ScreenshotImportSkipTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    private let date = Date(timeIntervalSince1970: 1_767_225_600)

    private func photo(_ id: String, offset: TimeInterval = 0) -> PhotosAssetDescriptor {
        PhotosAssetDescriptor(localIdentifier: id, creationDate: date.addingTimeInterval(offset), mediaType: .image, pixelWidth: 100, pixelHeight: 80)
    }

    private func screenshot(_ id: String, offset: TimeInterval = 0) -> PhotosAssetDescriptor {
        PhotosAssetDescriptor(localIdentifier: id, creationDate: date.addingTimeInterval(offset), mediaType: .image, mediaSubtypes: [.screenshot], pixelWidth: 1_170, pixelHeight: 2_532)
    }

    func testPhotosImportAndItsCountLeaveScreenshotsOut() async throws {
        let source = ScreenshotSkipPhotosSource(assets: [photo("synthetic-photo"), screenshot("synthetic-shot", offset: 60)])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = PhotosImporter(source: source, geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())

        let preview = try await importer.preview(selection: .all)
        XCTAssertEqual(preview.count, 1)

        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 1)
        XCTAssertEqual(summary.skippedCount, 0, "a screenshot is not 'already present'")
        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.compactMap(\.photosLocalIdentifier), ["synthetic-photo"])
    }

    func testAnAlbumOfOnlyScreenshotsImportsNothing() async throws {
        let source = ScreenshotSkipPhotosSource(assets: [screenshot("synthetic-shot-a"), screenshot("synthetic-shot-b", offset: 60)])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = PhotosImporter(source: source, geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())

        do {
            _ = try await importer.importPhotos(selection: .all, container: container)
            XCTFail("expected no assets")
        } catch let error as PhotosImportError {
            XCTAssertEqual(error, .noAssets)
        }
        XCTAssertTrue(try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).isEmpty)
    }

    func testAScreenshotImportedBeforeStaysAsItWas() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let old = MediaItem(id: "synthetic-old-shot", captureDate: date, width: 1_170, height: 2_532, isScreenshot: true, source: .photos, title: "old", updatedAt: date)
        old.photosLocalIdentifier = "synthetic-shot"
        context.insert(old)
        try context.save()

        let source = ScreenshotSkipPhotosSource(assets: [photo("synthetic-photo"), screenshot("synthetic-shot")])
        let importer = PhotosImporter(source: source, geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())
        _ = try await importer.importPhotos(selection: .all, container: container)
        // A change to the screenshot in Apple Photos: nothing to bring in.
        // A refresh by identifiers that leaves every asset out ends as an
        // empty import, not a "no assets" error (#539), so a background
        // refresh of only screenshots or partner-saved photos never fails.
        let refresh: ImportSummary = try await importer.importPhotos(selection: .identifiers(["synthetic-shot"]), container: container)
        XCTAssertEqual(refresh.importedCount, 0)
        XCTAssertTrue(refresh.importedItemIDs.isEmpty)
        XCTAssertTrue(refresh.trips.isEmpty)
        XCTAssertTrue(refresh.joined.isEmpty)

        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        let kept = try XCTUnwrap(items.first { $0.id == "synthetic-old-shot" })
        XCTAssertTrue(kept.isScreenshot)
        XCTAssertNil(kept.deletedAt)
        XCTAssertEqual(kept.title, "old")
        XCTAssertEqual(kept.updatedAt, date, "an old screenshot is not refreshed either")
        XCTAssertEqual(items.count, 2)
    }

    /// A screen image Photos never marked (hidden by `ScreenImageSweep`)
    /// stays hidden when Apple Photos reports a change to it.
    func testARefreshKeepsAScreenImageHidden() async throws {
        let source = ScreenshotSkipPhotosSource(assets: [photo("synthetic-saved-page")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = PhotosImporter(source: source, geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())
        _ = try await importer.importPhotos(selection: .all, container: container)

        let context = ModelContext(container)
        let saved = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>()).first)
        saved.isScreenshot = true
        try context.save()

        _ = try await importer.importPhotos(selection: .identifiers(["synthetic-saved-page"]), container: container)

        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, 1)
        XCTAssertTrue(items[0].isScreenshot)
    }

    func testANewScreenshotInApplePhotosIsNotOfferedAsANewPhoto() async throws {
        let source = ScreenshotSkipPhotosSource(assets: [photo("synthetic-existing")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = PhotosImporter(source: source, geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())
        let controller = PhotosImportController(importer: importer, userDefaults: try makeTestDefaults())
        controller.configure(container: container)
        controller.start(selection: .all)
        try await waitFor { controller.state == .finished }

        source.assets += [screenshot("synthetic-new-shot", offset: 60), photo("synthetic-new-photo", offset: 120)]
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-new-shot", "synthetic-new-photo"]))
        try await waitFor { !controller.pendingNewAssetIdentifiers.isEmpty }
        XCTAssertEqual(controller.pendingNewAssetIdentifiers, ["synthetic-new-photo"])
    }

    func testFolderImportLeavesScreenshotFileNamesOut() async throws {
        let folder = try SyntheticMediaFixture.makeFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("IMG_0001.jpg"), date: date, marker: 1)
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("Screenshot 2026-01-01 at 10.00.00.jpg"), date: date.addingTimeInterval(60), marker: 2)
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("截屏2026-01-01 10.01.00.jpg"), date: date.addingTimeInterval(120), marker: 3)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = FolderImporter(geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())

        let summary = try await importer.importFolder(folder, container: container)
        XCTAssertEqual(summary.importedCount, 1)
        XCTAssertEqual(summary.skippedCount, 0)
        let items = try container.mainContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.map(\.title), ["IMG_0001.jpg"])
        XCTAssertFalse(items[0].isScreenshot)
    }

    func testAFolderOfOnlyScreenshotsBringsNothingInAndCountsThem() async throws {
        let folder = try SyntheticMediaFixture.makeFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("Screenshot_2026-01-01.jpg"), date: date, marker: 1)
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("截屏2026-01-01 10.01.00.jpg"), date: date, marker: 2)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = FolderImporter(geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())

        // Not a failure: nothing to try again, the status line says why.
        let summary = try await importer.importFolder(folder, container: container)
        XCTAssertEqual(summary.importedCount, 0)
        XCTAssertEqual(summary.screenshotCount, 2)
        XCTAssertEqual(summary.unreadableFiles, [])
        XCTAssertTrue(try container.mainContext.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        XCTAssertTrue(try container.mainContext.fetch(FetchDescriptor<ImportSource>()).isEmpty, "a folder nothing came from is not a source")
    }

    // MARK: - "Also import screenshots" (maple 2026-12-06)

    /// Ticks the box for one test, and unticks it after.
    private func tickAlsoImportScreenshots() {
        ScreenshotImportChoice.set(true)
        addTeardownBlock { ScreenshotImportChoice.store.removeObject(forKey: ScreenshotImportChoice.key) }
    }

    func testTheBoxStartsUnticked() throws {
        let defaults: UserDefaults = try makeTestDefaults()
        XCTAssertFalse(ScreenshotImportChoice.includesScreenshots(defaults))
        XCTAssertFalse(ScreenshotImportChoice.hintSeen(defaults), "the first import says what the box is for")
    }

    func testTheCountSaysHowManyScreenshotsAreLeftOut() async throws {
        let source = ScreenshotSkipPhotosSource(assets: [photo("synthetic-photo"), screenshot("synthetic-shot", offset: 60)])
        let importer = PhotosImporter(source: source, geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())

        let preview: PhotosImportPreview = try await importer.preview(selection: .all)
        XCTAssertEqual(preview.count, 1)
        XCTAssertEqual(preview.screenshotCount, 1)
        XCTAssertFalse(preview.includesScreenshots)
    }

    func testWithTheBoxTickedPhotosScreenshotsComeInAsOrdinaryPhotos() async throws {
        tickAlsoImportScreenshots()
        let source = ScreenshotSkipPhotosSource(assets: [photo("synthetic-photo"), screenshot("synthetic-shot", offset: 60)])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = PhotosImporter(source: source, geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())

        let preview: PhotosImportPreview = try await importer.preview(selection: .all)
        XCTAssertEqual(preview.count, 2)
        XCTAssertEqual(preview.screenshotCount, 0)
        XCTAssertTrue(preview.includesScreenshots)

        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 2)
        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        let shot: MediaItem = try XCTUnwrap(items.first { (item: MediaItem) -> Bool in item.photosLocalIdentifier == "synthetic-shot" })
        XCTAssertFalse(shot.isScreenshot, "a screenshot asked for shows like any photo")
        XCTAssertTrue(ScreenImageRecordStore.record().isKept(shot.id), "the screen-image sweep must never hide it")
    }

    func testWithTheBoxTickedANewScreenshotIsOfferedAsANewPhoto() async throws {
        tickAlsoImportScreenshots()
        let source = ScreenshotSkipPhotosSource(assets: [photo("synthetic-existing")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = PhotosImporter(source: source, geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())
        let controller = PhotosImportController(importer: importer, userDefaults: try makeTestDefaults())
        controller.configure(container: container)
        controller.start(selection: .all)
        try await waitFor { controller.state == .finished }

        source.assets += [screenshot("synthetic-new-shot", offset: 60)]
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-new-shot"]))
        try await waitFor { !controller.pendingNewAssetIdentifiers.isEmpty }
        XCTAssertEqual(controller.pendingNewAssetIdentifiers, ["synthetic-new-shot"])
    }

    func testAFolderImportHandsBackTheScreenshotsItLeftOut() async throws {
        let folder = try SyntheticMediaFixture.makeFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        let shot: URL = folder.appendingPathComponent("Screenshot 2026-01-01 at 10.00.00.jpg")
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("IMG_0001.jpg"), date: date, marker: 1)
        try SyntheticMediaFixture.writeJPEG(at: shot, date: date.addingTimeInterval(60), marker: 2)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = FolderImporter(geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())

        let summary = try await importer.importFolder(folder, includingScreenshots: false, container: container)
        XCTAssertEqual(summary.screenshotCount, 1)
        XCTAssertEqual(summary.screenshotFiles.map(\.lastPathComponent), [shot.lastPathComponent])

        // "Also Import": just those files, after all.
        let after = try await importer.importFiles(summary.screenshotFiles, in: folder, includingScreenshots: true, container: container)
        XCTAssertEqual(after.importedCount, 1)
        XCTAssertEqual(after.screenshotCount, 0)
        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(Set(items.map(\.title)), ["IMG_0001.jpg", shot.lastPathComponent])
        let brought: MediaItem = try XCTUnwrap(items.first { (item: MediaItem) -> Bool in item.title == shot.lastPathComponent })
        XCTAssertFalse(brought.isScreenshot)
        XCTAssertTrue(ScreenImageRecordStore.record().isKept(brought.id), "the screen-image sweep must never hide it")
    }

    func testWithTheBoxTickedAFolderOfOnlyScreenshotsComesIn() async throws {
        let folder = try SyntheticMediaFixture.makeFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("Screenshot_2026-01-01.jpg"), date: date, marker: 1)
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("微信截图_20260101.jpg"), date: date.addingTimeInterval(60), marker: 2)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = FolderImporter(geocoder: ScreenshotSkipGeocoder(), geocodeCache: ImportGeocodeCache())

        let summary = try await importer.importFolder(folder, includingScreenshots: true, container: container)
        XCTAssertEqual(summary.importedCount, 2)
        XCTAssertEqual(summary.screenshotCount, 0)
        XCTAssertEqual(summary.screenshotFiles, [])
        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.filter { (item: MediaItem) -> Bool in item.isScreenshot }.count, 0)
    }

    private func waitFor(_ predicate: @escaping () -> Bool) async throws {
        for _ in 0..<300 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out")
    }
}

private struct ScreenshotSkipGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City")
    }
}

private final class ScreenshotSkipObservation: PhotosChangeObservation {
    func invalidate() {}
}

private final class ScreenshotSkipPhotosSource: PhotosAssetSource {
    var assets: [PhotosAssetDescriptor]
    private var changeHandler: (@Sendable (PhotosChangeEvent) -> Void)?

    init(assets: [PhotosAssetDescriptor]) {
        self.assets = assets
    }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }

    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }

    func fetchAlbums() async throws -> [PhotosAlbumDescriptor] { [] }

    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        switch selection {
        case .identifiers(let ids):
            let wanted = Set(ids)
            return assets.filter { wanted.contains($0.localIdentifier) }
        default:
            return assets
        }
    }

    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        changeHandler = handler
        return ScreenshotSkipObservation()
    }

    func emit(_ event: PhotosChangeEvent) {
        changeHandler?(event)
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? { nil }
}
