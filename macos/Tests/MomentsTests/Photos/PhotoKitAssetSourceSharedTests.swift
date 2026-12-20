import CoreGraphics
import Foundation
import MomentsCore
import Photos
import XCTest
@testable import Moments

/// The face scan and the burst analysis load thousands of photos. Every
/// `PhotoKitAssetSource` builds a `PHCachingImageManager`, so both paths must
/// reuse the one shared source instead of making a new one per photo.
final class PhotoKitAssetSourceSharedTests: XCTestCase {
    @MainActor
    func testHostNeverChecksOrRequestsSystemPhotosPermission() async throws {
        XCTAssertTrue(UnitTestHostDelegate.isUnitTestHost)
        XCTAssertTrue(TestDataIsolationGuard.isTestProcess)
        XCTAssertFalse(PhotoKitAccess.isEnabled)
        let access = PhotoKitAccess(
            readStatus: {
                XCTFail("The test host queried system Photos authorization")
                return .notDetermined
            },
            requestAccess: {
                XCTFail("The test host requested system Photos authorization")
                return .authorized
            }
        )
        let source = PhotoKitAssetSource(imageRequester: nil, access: access)
        let importer = PhotosImporter(source: source)
        let suite = "Moments-PhotoKitIsolation-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PhotosImportController(importer: importer, userDefaults: defaults)
        controller.configure(container: try MomentsPersistence.makeContainer(inMemory: true))
        await controller.catchUpAtLaunch()
        let importStatus = await importer.requestAccess()
        let directStatus = await source.requestAuthorization()
        XCTAssertEqual(importStatus, .denied)
        XCTAssertEqual(directStatus, .denied)

        let partner = LivePartnerPhotosLibraryClient(access: access)
        XCTAssertEqual(partner.permissionState(), .denied)
        let partnerStatus = await partner.requestReadWritePermission()
        XCTAssertEqual(partnerStatus, .denied)
    }

    func testHostCannotFetchOrObserveEvenWithANonemptyIdentifier() async throws {
        guard !PhotoKitAccess.isEnabled else { return XCTFail("Live Photos access in a test process") }
        let source = PhotoKitAssetSource.shared
        XCTAssertEqual(source.authorizationStatus, .denied)
        let token = source.observeChanges { _ in XCTFail("Unexpected Photos change") }
        token.invalidate()
        let albums = try await source.fetchAlbums()
        let assets = try await source.fetchAssets(selection: .all)
        let identifiers = try await source.presentLocalIdentifiers(["synthetic"])
        let mappings = await source.localIdentifiers(forCloudIdentifiers: ["synthetic"])
        let image = await source.thumbnailImage(
            forLocalIdentifier: "synthetic", targetSize: CGSize(width: 16, height: 16), networkAccessAllowed: true
        )
        XCTAssertTrue(albums.isEmpty)
        XCTAssertTrue(assets.isEmpty)
        XCTAssertTrue(identifiers.isEmpty)
        XCTAssertTrue(mappings.isEmpty)
        XCTAssertNil(image)
        XCTAssertNil(source.currentChangeToken())
    }

    func testSharedSourceIsOneInstance() {
        let first: PhotoKitAssetSource = PhotoKitAssetSource.shared
        let second: PhotoKitAssetSource = PhotoKitAssetSource.shared
        XCTAssertTrue(first === second)
    }

    /// A media item with neither a Photos identifier nor a bookmark has no
    /// image behind it, so the loader gives up without reading anything.
    func testLoaderReturnsNilWithoutAPhotoOrABookmark() async {
        let descriptor = PeopleMediaDescriptor(
            id: "synthetic-no-source",
            bookmarkData: nil,
            photosLocalIdentifier: nil
        )
        let image: CGImage? = await PeopleImageLoader.load(descriptor, allowDownload: false)
        XCTAssertNil(image)
    }
}
