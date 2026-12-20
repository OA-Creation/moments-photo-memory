import Foundation
import XCTest
import MomentsCore
@testable import Moments

/// The switch from placeholder bundle identifiers to the release one. Every
/// test uses its own defaults suite and synthetic paths; nothing touches the
/// real Application Support folder or the host's own defaults. The suite also
/// stands in for the app's own domain (its name is not a placeholder).
final class AppIdentityMigrationTests: XCTestCase {
    private let releaseID = "com.momentsphotomemory.Moments"
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "AppIdentityMigrationTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
    }

    func testPlaceholderIdentifiersAreRecognised() {
        XCTAssertTrue(AppIdentityMigration.isPlaceholder("org.example.Moments"))
        XCTAssertTrue(AppIdentityMigration.isPlaceholder("org.example.Moments.peoplepreview"))
        XCTAssertTrue(AppIdentityMigration.isPlaceholder(nil))
        XCTAssertFalse(AppIdentityMigration.isPlaceholder(releaseID))
    }

    func testImportPrefersThePreviewBuildsSettings() {
        let legacy: [String: [String: Any]] = [
            "org.example.Moments.peoplepreview": ["trip.cover": "photo-a", "people.ignored": ["g1", "g2"]],
            "org.example.Moments": ["trip.cover": "photo-b", "only.in.dev": true]
        ]
        let reader: (String) -> [String: Any]? = { (domain: String) -> [String: Any]? in legacy[domain] }

        let source = AppIdentityMigration.importLegacyPreferences(
            into: defaults, ownDomain: suiteName, readDomain: reader
        )

        XCTAssertEqual(source, "org.example.Moments.peoplepreview")
        XCTAssertEqual(defaults.string(forKey: "trip.cover"), "photo-a")
        XCTAssertEqual(defaults.stringArray(forKey: "people.ignored"), ["g1", "g2"])
        // Only one domain is copied, never a blend of two builds.
        XCTAssertNil(defaults.object(forKey: "only.in.dev"))
    }

    func testImportFallsBackToTheDevelopmentBuild() {
        let reader: (String) -> [String: Any]? = { (domain: String) -> [String: Any]? in
            domain == "org.example.Moments" ? ["only.in.dev": true] : nil
        }

        let source = AppIdentityMigration.importLegacyPreferences(
            into: defaults, ownDomain: suiteName, readDomain: reader
        )

        XCTAssertEqual(source, "org.example.Moments")
        XCTAssertTrue(defaults.bool(forKey: "only.in.dev"))
    }

    func testImportNeverOverwritesAndRunsOnce() {
        defaults.set("mine", forKey: "trip.cover")
        let ownDomain: String = suiteName
        var reads = 0
        let reader: (String) -> [String: Any]? = { (_: String) -> [String: Any]? in
            reads += 1
            return ["trip.cover": "old", "filter": "beach"]
        }

        // A value already in the suite counts as "set by this build".
        let first = AppIdentityMigration.importLegacyPreferences(
            into: defaults, ownDomain: ownDomain, readDomain: reader
        )
        let second = AppIdentityMigration.importLegacyPreferences(
            into: defaults, ownDomain: ownDomain, readDomain: reader
        )

        XCTAssertEqual(first, "org.example.Moments.peoplepreview")
        XCTAssertNil(second)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(defaults.string(forKey: "trip.cover"), "mine")
        XCTAssertEqual(defaults.string(forKey: "filter"), "beach")
    }

    func testImportRecordsAnEmptySourceWhenNoEarlierBuildRan() {
        let ownDomain: String = suiteName
        let reader: (String) -> [String: Any]? = { (_: String) -> [String: Any]? in nil }

        let source = AppIdentityMigration.importLegacyPreferences(
            into: defaults, ownDomain: ownDomain, readDomain: reader
        )

        XCTAssertEqual(source, "")
        XCTAssertEqual(defaults.string(forKey: AppIdentityMigration.importedFromKey), "")
    }

    func testPlaceholderBuildsNeverImport() {
        let reader: (String) -> [String: Any]? = { (_: String) -> [String: Any]? in ["x": 1] }

        let source = AppIdentityMigration.importLegacyPreferences(
            into: defaults, ownDomain: "org.example.Moments", readDomain: reader
        )

        XCTAssertNil(source)
        XCTAssertNil(defaults.object(forKey: "x"))
    }

    func testUnitTestHostNeverReadsLegacyPreferencesOrProbesThePreviewStore() {
        let id = AppIdentityMigration.unitTestHostID
        let source = AppIdentityMigration.importLegacyPreferences(into: defaults, ownDomain: id) { _ in
            XCTFail("The test host must never read a legacy domain")
            return nil
        }
        XCTAssertNil(source)
        XCTAssertNil(defaults.object(forKey: AppIdentityMigration.importedFromKey))

        defaults.set("Moments", forKey: AppIdentityMigration.storeFolderKey)
        let folder = AppIdentityMigration.storeFolderName(bundleIdentifier: id, defaults: defaults) { _ in
            XCTFail("The test host must never look for a real library")
            return false
        }
        XCTAssertEqual(folder, "Moments Unit Tests")
        XCTAssertEqual(defaults.string(forKey: AppIdentityMigration.storeFolderKey), "Moments")
    }

    func testReleaseBuildAdoptsThePreviewLibrary() {
        let exists: (String) -> Bool = { (folder: String) -> Bool in folder == "Moments People Preview" }

        let name = AppIdentityMigration.storeFolderName(
            bundleIdentifier: releaseID, defaults: defaults, storeExists: exists
        )

        XCTAssertEqual(name, "Moments People Preview")
        XCTAssertEqual(defaults.string(forKey: AppIdentityMigration.storeFolderKey), "Moments People Preview")
    }

    func testReleaseBuildWithoutPreviewLibraryUsesMoments() {
        let exists: (String) -> Bool = { (_: String) -> Bool in false }

        let name = AppIdentityMigration.storeFolderName(
            bundleIdentifier: releaseID, defaults: defaults, storeExists: exists
        )

        XCTAssertEqual(name, "Moments")
    }

    func testReleaseBuildKeepsItsFirstChoice() {
        let none: (String) -> Bool = { (_: String) -> Bool in false }
        let previewAppears: (String) -> Bool = { (folder: String) -> Bool in folder == "Moments People Preview" }

        let first = AppIdentityMigration.storeFolderName(
            bundleIdentifier: releaseID, defaults: defaults, storeExists: none
        )
        let later = AppIdentityMigration.storeFolderName(
            bundleIdentifier: releaseID, defaults: defaults, storeExists: previewAppears
        )

        XCTAssertEqual(first, "Moments")
        XCTAssertEqual(later, "Moments")
    }

    func testPlaceholderBuildsKeepTheirFoldersAndRecordNothing() {
        let exists: (String) -> Bool = { (_: String) -> Bool in true }

        let preview = AppIdentityMigration.storeFolderName(
            bundleIdentifier: "org.example.Moments.peoplepreview", defaults: defaults, storeExists: exists
        )
        let development = AppIdentityMigration.storeFolderName(
            bundleIdentifier: "org.example.Moments", defaults: defaults, storeExists: exists
        )

        XCTAssertEqual(preview, "Moments People Preview")
        XCTAssertEqual(development, "Moments")
        XCTAssertNil(defaults.object(forKey: AppIdentityMigration.storeFolderKey))
    }

    func testNotRecordingLeavesTheChoiceOpen() {
        let exists: (String) -> Bool = { (_: String) -> Bool in false }

        let name = AppIdentityMigration.storeFolderName(
            bundleIdentifier: releaseID, defaults: defaults, record: false, storeExists: exists
        )

        XCTAssertEqual(name, "Moments")
        XCTAssertNil(defaults.object(forKey: AppIdentityMigration.storeFolderKey))
    }

    func testARecordedFolderOfItsOwnIsHonoured() {
        defaults.set("Moments Sharing Test", forKey: AppIdentityMigration.storeFolderKey)
        let previewExists: (String) -> Bool = { (folder: String) -> Bool in folder == "Moments People Preview" }

        let name = AppIdentityMigration.storeFolderName(
            bundleIdentifier: "com.momentsphotomemory.Moments.sharingtest",
            defaults: defaults,
            storeExists: previewExists
        )

        XCTAssertEqual(name, "Moments Sharing Test")
        XCTAssertEqual(defaults.string(forKey: AppIdentityMigration.storeFolderKey), "Moments Sharing Test")
    }

    func testARecordedPathOrHiddenNameIsReplaced() {
        let none: (String) -> Bool = { (_: String) -> Bool in false }
        let unsafe: [String] = ["", " ", "../Elsewhere", "a/b", ".hidden", "..", "x:y", " Moments"]

        for value in unsafe {
            defaults.set(value, forKey: AppIdentityMigration.storeFolderKey)
            let name = AppIdentityMigration.storeFolderName(
                bundleIdentifier: releaseID, defaults: defaults, storeExists: none
            )
            XCTAssertEqual(name, "Moments", "recorded value \(value.debugDescription)")
        }
    }

    func testImportReadsARealLegacyDomain() throws {
        // A second suite stands in for the preview build's domain, read the
        // way the app reads it: through persistentDomain(forName:).
        let legacyName: String = "AppIdentityMigrationTests-legacy-\(UUID().uuidString)"
        let legacy: UserDefaults = try XCTUnwrap(UserDefaults(suiteName: legacyName))
        defer { legacy.removePersistentDomain(forName: legacyName) }
        legacy.setPersistentDomain(["trip.cover": "photo-a"], forName: legacyName)
        let reader: (String) -> [String: Any]? = { (domain: String) -> [String: Any]? in
            domain == "org.example.Moments.peoplepreview" ? legacy.persistentDomain(forName: legacyName) : nil
        }

        let source = AppIdentityMigration.importLegacyPreferences(
            into: defaults, ownDomain: suiteName, readDomain: reader
        )

        XCTAssertEqual(source, "org.example.Moments.peoplepreview")
        XCTAssertEqual(defaults.string(forKey: "trip.cover"), "photo-a")
    }

    func testPreviewFolderWithoutAStoreIsNotAdopted() throws {
        let support = FileManager.default.temporaryDirectory
            .appending(path: "AppIdentityMigrationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let previewFolder = support.appending(path: "Moments People Preview", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: previewFolder, withIntermediateDirectories: true)

        let folder = MomentsPersistence.defaultStoreFolder(
            applicationSupportDirectory: support,
            bundleIdentifier: releaseID,
            defaults: defaults
        )

        XCTAssertEqual(folder.lastPathComponent, "Moments")
    }

    func testDefaultStoreFolderLooksForThePreviewStoreOnDisk() throws {
        let support = FileManager.default.temporaryDirectory
            .appending(path: "AppIdentityMigrationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let previewFolder = support.appending(path: "Moments People Preview", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: previewFolder, withIntermediateDirectories: true)
        try Data().write(to: previewFolder.appending(path: "Moments.store"))

        let folder = MomentsPersistence.defaultStoreFolder(
            applicationSupportDirectory: support,
            bundleIdentifier: releaseID,
            defaults: defaults
        )

        XCTAssertEqual(folder.lastPathComponent, "Moments People Preview")
    }

    // MARK: - Files that are not the store

    func testReleaseAndPreviewBuildsKeepTheirFilesInMoments() {
        XCTAssertEqual(AppIdentityMigration.dataFolderName(forStoreFolder: "Moments"), "Moments")
        XCTAssertEqual(AppIdentityMigration.dataFolderName(forStoreFolder: "Moments People Preview"), "Moments")
    }

    func testASideBySideBuildKeepsItsFilesWithItsLibrary() {
        XCTAssertEqual(AppIdentityMigration.dataFolderName(forStoreFolder: "Moments Sharing Test"), "Moments Sharing Test")
    }

    private func makeSupportFolder() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "AppIdentityMigrationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    /// The release build reads the files the previous version left in
    /// `Moments`: the folder does not change.
    func testTheReleaseBuildStillReadsFilesThePreviousVersionWrote() async throws {
        let support: URL = makeSupportFolder()
        defer { try? FileManager.default.removeItem(at: support) }
        let old: URL = support.appending(path: "Moments", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let written = ImportGeocodeCache(fileURL: old.appending(path: "import-geocoding.json"))
        let point = GeoPoint(latitude: 0.3, longitude: 0.2)
        await written.insert(ImportGeocodeResult(city: "Synthetic City"), for: point)
        await written.persist()
        try Data("{}\n".utf8).write(to: old.appending(path: "trip-corrections.jsonl"))

        let folder: URL = MomentsPersistence.defaultAppDataFolder(
            applicationSupportDirectory: support,
            bundleIdentifier: releaseID,
            defaults: defaults
        )

        XCTAssertEqual(folder.standardizedFileURL, old.standardizedFileURL)
        let read = ImportGeocodeCache(fileURL: folder.appending(path: "import-geocoding.json"))
        let cached: ImportGeocodeResult? = await read.result(for: point)
        XCTAssertEqual(cached?.city, "Synthetic City")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appending(path: "trip-corrections.jsonl").path))
    }

    /// A release build that adopted the preview build's library keeps
    /// reading its other files from `Moments`, where both builds wrote them.
    func testAnAdoptedPreviewLibraryKeepsItsFilesInMoments() throws {
        let support: URL = makeSupportFolder()
        defer { try? FileManager.default.removeItem(at: support) }
        let previewFolder: URL = support.appending(path: "Moments People Preview", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: previewFolder, withIntermediateDirectories: true)
        try Data().write(to: previewFolder.appending(path: "Moments.store"))

        let storeFolder: URL = MomentsPersistence.defaultStoreFolder(
            applicationSupportDirectory: support,
            bundleIdentifier: releaseID,
            defaults: defaults
        )
        let folder: URL = MomentsPersistence.defaultAppDataFolder(
            applicationSupportDirectory: support,
            bundleIdentifier: releaseID,
            defaults: defaults
        )

        XCTAssertEqual(storeFolder.lastPathComponent, "Moments People Preview")
        XCTAssertEqual(folder.lastPathComponent, "Moments")
    }

    /// The preview build, placeholder builds and a recorded name that is not
    /// a plain folder name all keep their files in `Moments`, as before.
    func testOtherBuildsKeepTheirFilesInMoments() {
        let support: URL = makeSupportFolder()
        for identifier in ["org.example.Moments.peoplepreview", "org.example.Moments", nil] as [String?] {
            let folder: URL = MomentsPersistence.defaultAppDataFolder(
                applicationSupportDirectory: support,
                bundleIdentifier: identifier,
                defaults: defaults
            )
            XCTAssertEqual(folder.lastPathComponent, "Moments", identifier ?? "nil")
        }
        defaults.set("../elsewhere", forKey: AppIdentityMigration.storeFolderKey)
        let folder: URL = MomentsPersistence.defaultAppDataFolder(
            applicationSupportDirectory: support,
            bundleIdentifier: releaseID,
            defaults: defaults
        )
        XCTAssertEqual(folder.lastPathComponent, "Moments")
    }

    /// A sharing test build pointed at its own library never touches the
    /// release build's files, and nothing is created or moved to find out.
    func testASideBySideBuildUsesItsOwnFolder() throws {
        let support: URL = makeSupportFolder()
        defer { try? FileManager.default.removeItem(at: support) }
        defaults.set("Moments Sharing Test", forKey: AppIdentityMigration.storeFolderKey)

        let folder: URL = MomentsPersistence.defaultAppDataFolder(
            applicationSupportDirectory: support,
            bundleIdentifier: releaseID + ".sharingtest",
            defaults: defaults
        )

        XCTAssertEqual(folder.lastPathComponent, "Moments Sharing Test")
        XCTAssertNotEqual(folder.lastPathComponent, "Moments")
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.path), "Working out the folder must not create it")
    }

    func testThisBuildsFilesFollowTheRule() {
        let storeFolder: URL = MomentsPersistence.defaultStoreFolder()
        let expected: String = AppIdentityMigration.dataFolderName(forStoreFolder: storeFolder.lastPathComponent)

        XCTAssertEqual(MomentsPersistence.appDataFolder.lastPathComponent, expected)
        XCTAssertEqual(TripCorrectionLog.defaultFileURL().deletingLastPathComponent().standardizedFileURL, MomentsPersistence.appDataFolder.standardizedFileURL)
        XCTAssertEqual(ImportGeocodeCache.defaultFileURL.deletingLastPathComponent().standardizedFileURL, MomentsPersistence.appDataFolder.standardizedFileURL)
        XCTAssertEqual(FootprintsGeocodeCache.defaultFileURL().deletingLastPathComponent().standardizedFileURL, MomentsPersistence.appDataFolder.standardizedFileURL)
    }
}
