import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
final class AppTestDataIsolationGuardTests: XCTestCase {
    func testRunningHostHasAnIsolatedIdentity() throws {
        let id = try XCTUnwrap(Bundle.main.bundleIdentifier)
        XCTAssertNotEqual(id, "com.momentsphotomemory.Moments")
        XCTAssertFalse(TestDataIsolationGuard.productionDefaultsSuites.contains(id))
        XCTAssertEqual(id, AppIdentityMigration.unitTestHostID)
        XCTAssertTrue(UnitTestHostDelegate.isUnitTestHost)
        XCTAssertTrue(AppIdentityMigration.isTestProcess)
        for key in ["MomentsAppGroupIdentifier", "MomentsCloudKitContainerIdentifier"] {
            XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "", "", key)
        }
    }

    func testAppSingletonsAndStoresAreIsolatedDuringTests() {
        XCTAssertTrue(TestDataIsolationGuard.isTestProcess)

        // UserDefaults factories must never point to UserDefaults.standard during tests.
        XCTAssertTrue(AISettings.store !== UserDefaults.standard)
        XCTAssertTrue(TranslationSettings.store !== UserDefaults.standard)
        XCTAssertTrue(ScreenshotImportChoice.store !== UserDefaults.standard)

        // Keychain helpers must stay in memory during tests.
        XCTAssertTrue(AIKeychain.keepsKeysInMemory)
        XCTAssertTrue(OwnZoneKeychain.keepsKeysInMemory)

        // On-disk caches and logs must resolve outside real Application Support and Caches.
        XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(TripCorrectionLog.shared.fileURL))
        XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(TripCorrectionLog(fileURL: nil).fileURL))
        XCTAssertNil(ImportGeocodeCache.liveFileURL)
        XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(FootprintsGeocodeCache.liveFileURL()))
        XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(TranslationCache.liveDirectoryURL()))
        XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(OnDemandCloudMediaStore.defaultCacheFolder))
        XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(ChapterFilmCache.default().directory))
        XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(BoundPersonPrototypeCache.liveFileURL))
        XCTAssertTrue(TestDataIsolationGuard.isRealUserDataURL(BoundPersonPrototypeCache.defaultFileURL))
        if let thumbDir = ThumbnailCache.diskCacheDirectory {
            XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(thumbDir))
        }
        let previews = SharedPreviewFiles.standard
        XCTAssertNotNil(previews)
        if let previews {
            XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(previews.folder))
        }
        let avatars = PersonAvatarFiles.standard
        XCTAssertNotNil(avatars)
        if let avatars {
            XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(avatars.folder))
        }
    }

    func testDefaultFilmCacheAndGuardTriggersForRealCachesAndPreviews() throws {
        // ChapterFilmCache.default() must safely prepare its isolated temp directory without tripping the guard.
        var defaultFailures: [String] = []
        try TestDataIsolationGuard.withFailureHandler({ message, _, _ in
            defaultFailures.append(message)
        }) {
            try ChapterFilmCache.default().prepareDirectory()
        }
        XCTAssertTrue(defaultFailures.isEmpty, "ChapterFilmCache.default() tripped guard: \(defaultFailures)")

        // Real Caches and SharedPreviews/PersonAvatars defaultFolder URLs must trip the guard.
        let realCaches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appending(path: "Library/Caches", directoryHint: .isDirectory)
        var realFailures: [String] = []
        TestDataIsolationGuard.withFailureHandler({ message, _, _ in
            realFailures.append(message)
        }) {
            TestDataIsolationGuard.assertSafeFileURL(realCaches.appending(path: "ChapterFilms", directoryHint: .isDirectory), purpose: "ChapterFilmCache")
            TestDataIsolationGuard.assertSafeFileURL(BoundPersonPrototypeCache.defaultFileURL, purpose: "BoundPersonPrototypeCache")
            if let folder = SharedPreviewFiles.defaultFolder {
                TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "SharedPreviewFiles")
            }
            if let folder = PersonAvatarFiles.defaultFolder {
                TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "PersonAvatarFiles")
            }
        }
        XCTAssertEqual(realFailures.count, 4)
    }

    func testGuardTriggersForDefaultStoreAndAllowsTempStore() throws {
        let realStoreFolder = MomentsPersistence.defaultStoreFolder()
        let realStoreURL = realStoreFolder.appending(path: "Moments.store")

        var failures: [String] = []
        TestDataIsolationGuard.withFailureHandler({ message, _, _ in
            failures.append(message)
        }) {
            TestDataIsolationGuard.assertSafeFileURL(realStoreURL, purpose: "SwiftData store")
        }
        XCTAssertEqual(failures.count, 1)

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "moments-app-guard-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var tempFailures: [String] = []
        try TestDataIsolationGuard.withFailureHandler({ message, _, _ in
            tempFailures.append(message)
        }) {
            _ = try MomentsPersistence.makeContainer(inMemory: false, url: tempDir.appending(path: "Moments.store"))
        }
        XCTAssertTrue(tempFailures.isEmpty, "Unexpected failures on temp store: \(tempFailures)")
    }
}
