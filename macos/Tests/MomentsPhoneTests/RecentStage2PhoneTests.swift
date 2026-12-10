import Foundation
import MomentsCore
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for stage 2 of the iPhone Recent page: launch mode selection,
/// Photos permission transitions (`.authorized`, `.limited`, `.denied`,
/// `.restricted`, `.notDetermined`), change observation reloads, writer dot
/// mapping, day/local photo memory persistence, and day heading formatting.
@MainActor
final class RecentStage2PhoneTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        suites = []
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let name = "moments.test.recent.\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    func testLaunchModeSelectsLiveSyntheticOrInactive() {
        let live: RecentPhotosLaunchMode = RecentPhotosLaunchMode.reading(arguments: ["app"], environment: [:])
        XCTAssertEqual(live, .live)

        let stage1UITest: RecentPhotosLaunchMode = RecentPhotosLaunchMode.reading(
            arguments: ["app", "-MomentsUITesting"],
            environment: [:]
        )
        XCTAssertEqual(stage1UITest, .inactive)

        let unitHost: RecentPhotosLaunchMode = RecentPhotosLaunchMode.reading(
            arguments: ["app"],
            environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]
        )
        XCTAssertEqual(unitHost, .inactive)

        let limited: RecentPhotosLaunchMode = RecentPhotosLaunchMode.reading(
            arguments: ["app", "-MomentsUITesting", "-MomentsPhonePhotosAccess", "limited", "-MomentsPhoneLimitedCount", "7"],
            environment: [:]
        )
        XCTAssertEqual(limited, .synthetic(.limited, limitedCount: 7, includePeople: true))

        let noPeople: RecentPhotosLaunchMode = RecentPhotosLaunchMode.reading(
            arguments: ["app", "-MomentsPhonePhotosAccess", "authorized", "-MomentsPhoneNoRecentPeople"],
            environment: [:]
        )
        XCTAssertEqual(noPeople, .synthetic(.authorized, limitedCount: 4, includePeople: false))
    }

    func testWriterDotMapsEveryRecentPhotoWriterCase() {
        XCTAssertNil(RecentPhotoWriter.none.phoneWriters)
        XCTAssertEqual(RecentPhotoWriter.me.phoneWriters, .me)
        XCTAssertEqual(RecentPhotoWriter.partner.phoneWriters, .partner)
        XCTAssertEqual(RecentPhotoWriter.both.phoneWriters, .both)
    }

    func testControllerHandlesNotDeterminedToAuthorizedAndChangeReloads() async {
        let provider = MockRecentPhotosProvider(status: .notDetermined, requestResult: .authorized)
        provider.assetsToReturn = [
            RecentSystemAsset(localIdentifier: "a1", creationDate: Date(timeIntervalSince1970: 1_764_750_000)),
            RecentSystemAsset(localIdentifier: "a2", creationDate: Date(timeIntervalSince1970: 1_764_753_600)),
        ]
        let controller = RecentPhotosController(provider: provider)

        await controller.startIfNeeded()
        XCTAssertEqual(provider.requestCount, 1)
        XCTAssertEqual(controller.authorization, .authorized)
        XCTAssertFalse(controller.authorization.showsLimitedNotice)
        XCTAssertFalse(controller.authorization.showsDeniedNotice)
        XCTAssertEqual(controller.assets.count, 2)
        XCTAssertTrue(controller.hasLoadedOnce)

        // Simulating a Photos library change reloads assets.
        provider.assetsToReturn.append(
            RecentSystemAsset(localIdentifier: "a3", creationDate: Date(timeIntervalSince1970: 1_764_757_200))
        )
        provider.fireChange()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.assets.count, 3)
    }

    func testControllerHandlesLimitedDeniedAndForegroundUpgrade() async {
        let limitedProvider = MockRecentPhotosProvider(status: .limited)
        limitedProvider.assetsToReturn = [
            RecentSystemAsset(localIdentifier: "l1", creationDate: Date(timeIntervalSince1970: 1_764_750_000)),
        ]
        let limitedController = RecentPhotosController(provider: limitedProvider)
        await limitedController.startIfNeeded()
        XCTAssertTrue(limitedController.authorization.showsLimitedNotice)
        XCTAssertEqual(limitedController.assets.count, 1)
        limitedController.presentLimitedLibraryPicker()
        limitedController.openAppSettings()
        XCTAssertEqual(limitedProvider.limitedPickerCalls, 1)
        XCTAssertEqual(limitedProvider.openSettingsCalls, 1)

        // Denied -> user allows in Settings -> returning to foreground loads photos.
        let deniedProvider = MockRecentPhotosProvider(status: .denied)
        deniedProvider.assetsToReturn = [
            RecentSystemAsset(localIdentifier: "d1", creationDate: Date(timeIntervalSince1970: 1_764_750_000)),
        ]
        let deniedController = RecentPhotosController(provider: deniedProvider)
        await deniedController.startIfNeeded()
        XCTAssertTrue(deniedController.authorization.showsDeniedNotice)
        XCTAssertTrue(deniedController.assets.isEmpty)

        deniedProvider.authorizationStatus = .authorized
        await deniedController.refreshFromForeground()
        XCTAssertEqual(deniedController.authorization, .authorized)
        XCTAssertFalse(deniedController.authorization.showsDeniedNotice)
        XCTAssertFalse(deniedController.authorization.showsLimitedNotice)
        XCTAssertEqual(deniedController.assets.count, 1)
    }

    func testDayMemoryStorePersistsTrimsAndClearsEmptyEntries() {
        let defaults: UserDefaults = makeIsolatedDefaults()
        let store = RecentDayMemoryStore(persistsIn: defaults)
        store.saveDayMemory("  Walked by the harbor.  ", for: "2026-12-03")
        store.saveLocalPhotoMemory("  Golden hour light. ", for: "asset-1")

        XCTAssertEqual(store.dayMemory(for: "2026-12-03"), "Walked by the harbor.")
        XCTAssertEqual(store.localPhotoMemory(for: "asset-1"), "Golden hour light.")

        // Reloading from the same defaults retains saved memories.
        let reloaded = RecentDayMemoryStore(persistsIn: defaults)
        XCTAssertEqual(reloaded.dayMemory(for: "2026-12-03"), "Walked by the harbor.")
        XCTAssertEqual(reloaded.localPhotoMemory(for: "asset-1"), "Golden hour light.")

        // Saving whitespace clears the entry cleanly.
        reloaded.saveDayMemory("   \n ", for: "2026-12-03")
        reloaded.saveLocalPhotoMemory("", for: "asset-1")
        XCTAssertEqual(reloaded.dayMemory(for: "2026-12-03"), "")
        XCTAssertEqual(reloaded.localPhotoMemory(for: "asset-1"), "")
    }

    func testSyntheticProviderBuildsTodayOverflowChapterAndLimitedCap() async {
        let authorized = SyntheticRecentPhotosProvider(authorizationStatus: .authorized)
        let allAssets: [RecentSystemAsset] = await authorized.fetchRecentAssets(limit: 50)
        let groups: [RecentDayGroup] = RecentStage2Feed.groupByDay(
            photos: allAssets.map { (asset: RecentSystemAsset) in
                RecentLocalPhoto(
                    id: asset.id,
                    localAssetID: asset.localIdentifier,
                    libraryPhotoID: asset.libraryPhotoID,
                    date: asset.creationDate,
                    chapterID: asset.chapterID,
                    chapterName: asset.chapterName,
                    writers: asset.writers,
                    personIDs: asset.personIDs
                )
            }
        )
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].totalCount, 6)
        XCTAssertEqual(groups[0].collage.overflowCount, 3)
        XCTAssertEqual(groups[1].chapterID, DemoSeeder.thirdDemoTripID)

        let limited = SyntheticRecentPhotosProvider(authorizationStatus: .limited, limitedCount: 4)
        let limitedAssets: [RecentSystemAsset] = await limited.fetchRecentAssets(limit: 50)
        XCTAssertEqual(limitedAssets.count, 4)
    }

    func testDayDateFormatProducesNonEmptyLocalizedHeadings() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = utc.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 15))!
        let todayTitle = RecentDayDateFormat.title(for: now, relativeTo: now, calendar: utc, locale: Locale(identifier: "en_US"))
        XCTAssertFalse(todayTitle.isEmpty)
        XCTAssertTrue(todayTitle.localizedCaseInsensitiveContains("today"))

        let countText = RecentDayDateFormat.photoCount(6)
        XCTAssertTrue(countText.contains("6"))
    }
}

@MainActor
private final class MockRecentPhotosProvider: RecentPhotosProvider {
    var authorizationStatus: RecentPhotoAuthorization
    let requestResult: RecentPhotoAuthorization?
    var assetsToReturn: [RecentSystemAsset] = []
    private(set) var requestCount = 0
    private(set) var openSettingsCalls = 0
    private(set) var limitedPickerCalls = 0
    private var changeHandler: (@Sendable () -> Void)?

    init(status: RecentPhotoAuthorization, requestResult: RecentPhotoAuthorization? = nil) {
        self.authorizationStatus = status
        self.requestResult = requestResult
    }

    func requestAuthorization() async -> RecentPhotoAuthorization {
        requestCount += 1
        if let requestResult {
            authorizationStatus = requestResult
        }
        return authorizationStatus
    }

    func fetchRecentAssets(limit: Int) async -> [RecentSystemAsset] {
        guard authorizationStatus.canShowPhotos else { return [] }
        return Array(assetsToReturn.prefix(limit))
    }

    func cachedThumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) -> UIImage? { nil }
    func thumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) async -> UIImage? { nil }

    func observeChanges(_ handler: @escaping @Sendable () -> Void) -> (any PhotosChangeObservation)? {
        changeHandler = handler
        return MockObservation { [weak self] in
            Task { @MainActor in self?.changeHandler = nil }
        }
    }

    func fireChange() {
        changeHandler?()
    }

    func presentLimitedLibraryPicker() {
        limitedPickerCalls += 1
    }

    func openAppSettings() {
        openSettingsCalls += 1
    }
}

private final class MockObservation: PhotosChangeObservation {
    let onInvalidate: () -> Void
    init(onInvalidate: @escaping () -> Void) { self.onInvalidate = onInvalidate }
    func invalidate() { onInvalidate() }
}
