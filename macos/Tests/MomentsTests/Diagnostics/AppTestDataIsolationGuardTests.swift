import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
final class AppTestDataIsolationGuardTests: XCTestCase {
    func testAppSingletonsAndStoresAreIsolatedDuringTests() {
        XCTAssertTrue(TestDataIsolationGuard.isTestProcess)

        // UserDefaults factories must never point to UserDefaults.standard during tests.
        XCTAssertTrue(AISettings.store !== UserDefaults.standard)
        XCTAssertTrue(TranslationSettings.store !== UserDefaults.standard)
        XCTAssertTrue(ScreenshotImportChoice.store !== UserDefaults.standard)

        // Keychain helpers must stay in memory during tests.
        XCTAssertTrue(AIKeychain.keepsKeysInMemory)
        XCTAssertTrue(OwnZoneKeychain.keepsKeysInMemory)

        // On-disk caches and logs must resolve outside real Application Support.
        XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(TripCorrectionLog.shared.fileURL))
        XCTAssertNil(ImportGeocodeCache.liveFileURL)
        XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(FootprintsGeocodeCache.liveFileURL()))
        XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(TranslationCache.liveDirectoryURL()))
        if let thumbDir = ThumbnailCache.diskCacheDirectory {
            XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(thumbDir))
        }
        if let previews = SharedPreviewFiles.standard {
            XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(previews.folder))
        }
        if let avatars = PersonAvatarFiles.standard {
            XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(avatars.folder))
        }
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
