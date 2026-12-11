import Foundation
import MomentsCore
import XCTest
@testable import MomentsPhone

@MainActor
final class PhoneSettingsSyncParityP4Tests: XCTestCase {
    func testStatusLayerTopPaddingPreventsTitleOverlapInOverlayAndInsetModes() {
        // Root tabs place StatusLayer inside `.safeAreaInset(edge: .top)` with
        // compact padding; keep that untouched because SwiftUI pushes content down.
        XCTAssertEqual(StatusLayer.resolvedTopPadding(requested: 8, isAccessibilitySize: false), 8)
        XCTAssertEqual(StatusLayer.resolvedTopPadding(requested: 8, isAccessibilitySize: true), 8)

        // Pushed pages overlay StatusLayer over ChapterReadTopBar / WritingPage
        // controls (PhoneMetrics.control = 44pt + vertical padding).
        let legacyOverlayRequest: CGFloat = PhoneMetrics.control + 12
        let standardOverlay: CGFloat = StatusLayer.resolvedTopPadding(
            requested: legacyOverlayRequest,
            isAccessibilitySize: false
        )
        let accessibilityOverlay: CGFloat = StatusLayer.resolvedTopPadding(
            requested: legacyOverlayRequest,
            isAccessibilitySize: true
        )
        XCTAssertGreaterThanOrEqual(standardOverlay, StatusLayer.defaultOverlayTopPadding)
        XCTAssertGreaterThanOrEqual(accessibilityOverlay, StatusLayer.accessibilityOverlayTopPadding)
        XCTAssertGreaterThan(accessibilityOverlay, standardOverlay)
    }

    func testPhoneUpdateChannelUsesAppStoreByDefaultAndTestFlightOnlyOnReleaseSandbox() {
        let appStore = PhoneUpdateChannel.current(receiptLastPathComponent: "receipt", isDebugBuild: false)
        XCTAssertEqual(appStore, .appStore)
        XCTAssertEqual(appStore.primaryURL.scheme, "itms-apps")
        XCTAssertEqual(appStore.fallbackURL.host, "apps.apple.com")
        XCTAssertFalse(appStore.buttonTitle.localizedCaseInsensitiveContains("TestFlight"))

        let debugSandbox = PhoneUpdateChannel.current(receiptLastPathComponent: "sandboxReceipt", isDebugBuild: true)
        XCTAssertEqual(debugSandbox, .appStore)

        let releaseTestFlight = PhoneUpdateChannel.current(receiptLastPathComponent: "sandboxReceipt", isDebugBuild: false)
        XCTAssertEqual(releaseTestFlight, .testFlight)
        XCTAssertEqual(releaseTestFlight.primaryURL, PhoneExternalLinks.testFlightURL)
        XCTAssertEqual(releaseTestFlight.fallbackURL, PhoneExternalLinks.testFlightAppStoreURL)
    }

    func testPhoneStatusManualSyncAvailabilityAndSafeNoOpInDemoMode() {
        let demoStatus = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true),
            ownZoneActive: true
        )
        XCTAssertFalse(demoStatus.canSyncNow)
        demoStatus.syncNow()

        let controller = SharingController()
        let liveStatus = PhoneStatus(sharing: controller, network: NetworkWatch())
        XCTAssertTrue(liveStatus.canSyncNow)
        liveStatus.syncNow()
    }
}
