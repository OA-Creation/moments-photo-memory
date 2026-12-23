import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
final class SettingsSlimmingAndSyncParityP4Tests: XCTestCase {
    // MARK: - B-01 & B-02: Chapter kinds settings slimming

    func testChapterJudgeSettingsPresentationDefaultsAndManageCollapse() {
        XCTAssertEqual(ChapterJudgeSettingsPresentation.defaultAskLevel, .balanced)
        XCTAssertEqual(ChapterJudgeBook().askLevel, .balanced)
        XCTAssertFalse(ChapterJudgeSettingsPresentation.showsManageButton(exampleCount: 0))
        XCTAssertTrue(ChapterJudgeSettingsPresentation.showsManageButton(exampleCount: 1))
        XCTAssertTrue(ChapterJudgeSettingsPresentation.showsManageButton(exampleCount: 42))
    }

    // MARK: - B-03: Unified Your places settings & hidden engineering jargon

    func testKnownPlacesSettingsPresentationUnifiesSectionsAndHidesRadiusJargon() {
        XCTAssertEqual(KnownPlacesSettingsPresentation.sectionCount, 1)

        let title: String = KnownPlacesSettingsPresentation.notTripDisplayTitle(for: "Zurich")
        XCTAssertEqual(title, "Zurich")
        XCTAssertFalse(title.localizedCaseInsensitiveContains("within"))
        XCTAssertFalse(title.localizedCaseInsensitiveContains("km"))

        XCTAssertTrue(KnownPlacesSettingsPresentation.showsEmptyState(namedCount: 0, notTripCount: 0, foundCount: 0))
        XCTAssertFalse(KnownPlacesSettingsPresentation.showsEmptyState(namedCount: 1, notTripCount: 0, foundCount: 0))
        XCTAssertFalse(KnownPlacesSettingsPresentation.showsEmptyState(namedCount: 0, notTripCount: 1, foundCount: 0))
        XCTAssertFalse(KnownPlacesSettingsPresentation.showsEmptyState(namedCount: 0, notTripCount: 0, foundCount: 1))

        XCTAssertEqual(KnownPlaceBook().effectiveLivedThereDays, KnownPlaceBook.defaultLivedThereDays)
    }

    // MARK: - B-04: Sharing chapter list collapse threshold (<= 3 inline, > 3 collapsed)

    func testSharingChaptersCollapsePolicyThreshold() {
        XCTAssertEqual(SharingChaptersCollapsePolicy.inlineLimit, 3)
        XCTAssertFalse(SharingChaptersCollapsePolicy.shouldCollapse(count: 0))
        XCTAssertFalse(SharingChaptersCollapsePolicy.shouldCollapse(count: 1))
        XCTAssertFalse(SharingChaptersCollapsePolicy.shouldCollapse(count: 3))
        XCTAssertTrue(SharingChaptersCollapsePolicy.shouldCollapse(count: 4))
        XCTAssertTrue(SharingChaptersCollapsePolicy.shouldCollapse(count: 50))
    }

    // MARK: - B-06: Hide dead Apple Intelligence placeholder when unavailable

    func testAISettingsPresentationCollapsesDeadOnDevicePlaceholderWhenUnavailable() {
        let unavailable = AISettingsPresentation.display(
            onDeviceUnavailableReason: "Not available on this Mac right now.",
            storedEngine: .onDevice
        )
        XCTAssertFalse(unavailable.showsModelPicker)
        XCTAssertEqual(unavailable.effectiveEngine, .cloud)
        XCTAssertFalse(unavailable.showsOnDeviceUnavailablePlaceholder)

        let availableOnDevice = AISettingsPresentation.display(
            onDeviceUnavailableReason: nil,
            storedEngine: .onDevice
        )
        XCTAssertTrue(availableOnDevice.showsModelPicker)
        XCTAssertEqual(availableOnDevice.effectiveEngine, .onDevice)
        XCTAssertFalse(availableOnDevice.showsOnDeviceUnavailablePlaceholder)

        let availableCloud = AISettingsPresentation.display(
            onDeviceUnavailableReason: nil,
            storedEngine: .cloud
        )
        XCTAssertTrue(availableCloud.showsModelPicker)
        XCTAssertEqual(availableCloud.effectiveEngine, .cloud)
    }

    // MARK: - A-18: Own-zone sync visibility & combined status

    func testSharingSyncStatusCombinerSurfacesOwnZoneWhenNotShared() {
        let shared = CloudSyncEngine.Status(pendingCount: 9, lastSync: Date(timeIntervalSince1970: 100))
        let own = CloudSyncEngine.Status(
            pendingCount: 2,
            lastSync: Date(timeIntervalSince1970: 200),
            trouble: .busy,
            isSyncing: true
        )

        let notShared = SharingSyncStatusCombiner.combined(shared: shared, own: own, includeShared: false)
        XCTAssertEqual(notShared, own)
        XCTAssertTrue(SharingSyncStatusCombiner.showsOwnSyncSection(isOwnZoneActive: true, own: CloudSyncEngine.Status()))
        XCTAssertTrue(SharingSyncStatusCombiner.showsOwnSyncSection(isOwnZoneActive: false, own: own))
        XCTAssertFalse(SharingSyncStatusCombiner.showsOwnSyncSection(isOwnZoneActive: false, own: CloudSyncEngine.Status()))
    }

    /// The page speaks of the other person, so only the shared zone counts.
    func testTheCombinerKeepsOnlyTheSharedZonesWaitingRemovals() {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let waiting = CloudSyncEngine.Status(removalsSince: since)
        let none = CloudSyncEngine.Status()
        XCTAssertEqual(SharingSyncStatusCombiner.combined(shared: waiting, own: none, includeShared: true).removalsSince, since)
        XCTAssertNil(SharingSyncStatusCombiner.combined(shared: none, own: waiting, includeShared: true).removalsSince)
    }

    func testSharingSyncStatusCombinerMergesBothZonesByHighestSeverity() {
        var shared = CloudSyncEngine.Status()
        shared.pendingCount = 2
        shared.pendingMemoryIDs = ["m1"]
        shared.pendingCommentIDs = ["c1"]
        shared.lastSync = Date(timeIntervalSince1970: 1_000)
        shared.trouble = .offline

        var own = CloudSyncEngine.Status()
        own.pendingCount = 3
        own.pendingMemoryIDs = ["m2"]
        own.pendingCommentIDs = ["c2"]
        own.lastSync = Date(timeIntervalSince1970: 2_000)
        own.trouble = .notSavedHere
        own.storageFull = true
        own.isSyncing = true

        let merged = SharingSyncStatusCombiner.combined(shared: shared, own: own, includeShared: true)
        XCTAssertEqual(merged.pendingCount, 5)
        XCTAssertEqual(merged.pendingMemoryIDs, ["m1", "m2"])
        XCTAssertEqual(merged.pendingCommentIDs, ["c1", "c2"])
        XCTAssertEqual(merged.lastSync, Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(merged.trouble, .notSavedHere)
        XCTAssertTrue(merged.storageFull)
        XCTAssertTrue(merged.isSyncing)
    }
}
