import Foundation
import MomentsCore
import XCTest

final class TestDataIsolationGuardTests: XCTestCase {
    func testGuardTriggersOnRealUserDataPathsDefaultsAndKeychain() {
        XCTAssertTrue(TestDataIsolationGuard.isTestProcess)

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Caches", isDirectory: true)
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)

        let realURLs: [URL] = [
            appSupport.appendingPathComponent("Moments/Moments.store"),
            appSupport.appendingPathComponent("Moments People Preview/Moments.store"),
            appSupport.appendingPathComponent("Moments Films", isDirectory: true),
            caches.appendingPathComponent("BoundPersonPrototypes/prototypes-v1.json"),
            caches.appendingPathComponent("ChapterFilms", isDirectory: true),
            home.appendingPathComponent("Library/Containers/com.momentsphotomemory.Moments/Data"),
            home.appendingPathComponent("Library/Group Containers/group.com.momentsphotomemory.moments"),
            URL(fileURLWithPath: "/Users/Shared/MomentsLab/store"),
        ]

        var failures: [String] = []
        TestDataIsolationGuard.withFailureHandler({ message, _, _ in
            failures.append(message)
        }) {
            for url in realURLs {
                TestDataIsolationGuard.assertSafeFileURL(url, purpose: "unit-test-real-url")
            }
            TestDataIsolationGuard.assertSafeUserDefaults(.standard, purpose: "unit-test-standard-defaults")
            let isolatedDefaults = UserDefaults(suiteName: "test-suite-\(UUID().uuidString)")!
            TestDataIsolationGuard.assertSafeUserDefaults(
                isolatedDefaults,
                suiteName: "com.momentsphotomemory.Moments",
                purpose: "unit-test-production-suite"
            )
            for service in ["Moments AI", "Moments OwnZone", "Moments Film"] {
                TestDataIsolationGuard.assertSafeKeychainService(service, purpose: "unit-test-keychain")
            }
            // FilmFolder(root:) performs zero disk I/O in init and must wire directly into the guard.
            _ = FilmFolder(root: appSupport.appendingPathComponent("Moments Films", isDirectory: true))
        }

        XCTAssertEqual(failures.count, realURLs.count + 2 + 3 + 1)
        XCTAssertTrue(failures.allSatisfy { $0.contains("Test data isolation violation") })
    }

    func testGuardAllowsTemporaryDirectoriesIsolatedSuitesAndNonProductionKeychain() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-guard-safe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let suiteName = "moments-guard-safe-\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        var failures: [String] = []
        try TestDataIsolationGuard.withFailureHandler({ message, _, _ in
            failures.append(message)
        }) {
            TestDataIsolationGuard.assertSafeFileURL(tempRoot.appendingPathComponent("Moments.store"), purpose: "temp-store")
            TestDataIsolationGuard.assertSafeFileURL(URL(fileURLWithPath: "/tmp/moments-synthetic/Sync", isDirectory: true), purpose: "tmp-sync")
            TestDataIsolationGuard.assertSafeUserDefaults(isolatedDefaults, suiteName: suiteName, purpose: "temp-defaults")
            TestDataIsolationGuard.assertSafeKeychainService("Moments Test Isolated Service", purpose: "temp-keychain")

            // Real Core storage entry points must succeed on temporary directories.
            _ = try SyncStateStore(folder: tempRoot.appendingPathComponent("Sync", isDirectory: true))
            _ = FilmFolder(root: tempRoot.appendingPathComponent("Films", isDirectory: true))
        }

        XCTAssertTrue(failures.isEmpty, "Unexpected isolation failures: \(failures)")
    }

    func testProcessDetectionCoversXCTestAndLaunchArguments() {
        XCTAssertFalse(TestDataIsolationGuard.isTestProcess(arguments: ["/Applications/Moments.app"], environment: [:], hasXCTestClass: false))
        XCTAssertTrue(TestDataIsolationGuard.isTestProcess(arguments: [], environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"], hasXCTestClass: false))
        XCTAssertTrue(TestDataIsolationGuard.isTestProcess(arguments: [], environment: [:], hasXCTestClass: true))
        // Linux swift test binaries end in .xctest, /xctest, or /swiftpm-testing-helper without XCTestConfigurationFilePath or ObjC runtime.
        for binary in [
            "/workspace/.build/debug/MomentsCorePackageTests.xctest",
            "/usr/bin/xctest",
            "/usr/libexec/swift/pm/swiftpm-testing-helper",
        ] {
            XCTAssertTrue(TestDataIsolationGuard.isTestProcess(arguments: [binary], environment: [:], hasXCTestClass: false), "Expected \(binary) to mark test process")
        }
        for flag in ["-MomentsUITesting", "-MomentsUITestStoreDirectory", "-MomentsPhoneScenario", "-MomentsPhoneShowcase"] {
            XCTAssertTrue(TestDataIsolationGuard.isTestProcess(arguments: ["Moments", flag], environment: [:], hasXCTestClass: false), "Expected \(flag) to mark test process")
        }
    }

    func testGuardFallsBackToHomeLibrarySubpathsWhenSystemDirectoriesAreNil() {
        let fakeHome = URL(fileURLWithPath: "/synthetic-home", isDirectory: true)
        let fakeTemp = URL(fileURLWithPath: "/synthetic-tmp", isDirectory: true)
        let realPaths = [
            fakeHome.appendingPathComponent("Library/Application Support/Moments/Moments.store"),
            fakeHome.appendingPathComponent("Library/Caches/BoundPersonPrototypes/prototypes-v1.json"),
            fakeHome.appendingPathComponent("Library/Caches/ChapterFilms/ch1.mp4"),
        ]
        for url in realPaths {
            XCTAssertTrue(
                TestDataIsolationGuard.isRealUserDataURL(
                    url,
                    applicationSupportDirectory: nil,
                    cachesDirectory: nil,
                    temporaryDirectory: fakeTemp,
                    homeDirectory: fakeHome
                ),
                "Expected fallback guard to flag \(url.lastPathComponent)"
            )
        }
        XCTAssertFalse(
            TestDataIsolationGuard.isRealUserDataURL(
                fakeTemp.appendingPathComponent("Moments.store"),
                applicationSupportDirectory: nil,
                cachesDirectory: nil,
                temporaryDirectory: fakeTemp,
                homeDirectory: fakeHome
            )
        )
    }
}
