import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// The iPhone app's shell: the identity of the test app, the iCloud guard of
/// unsigned builds, and the shared data layer running on iOS.
final class PhoneShellTests: XCTestCase {
    @MainActor
    func testUnsignedBuildNamesNoICloudContainer() {
        let key = SharingController.containerInfoKey
        let value = Bundle.main.object(forInfoDictionaryKey: key) as? String
        XCTAssertEqual(value?.trimmingCharacters(in: .whitespaces), "", "an unsigned build must not name a container")
        XCTAssertNil(SharingController.configuredContainerIdentifier)
    }

    @MainActor
    func testUnsignedBuildNamesNoAppGroup() {
        let value = Bundle.main.object(forInfoDictionaryKey: ShareExtensionAppGroup.infoPlistKey) as? String
        XCTAssertEqual(value?.trimmingCharacters(in: .whitespaces), "", "an unsigned build must not name an App Group")
        XCTAssertNil(ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: value))
    }

    func testCommittedBuildIsTheTestApp() {
        let identifier = Bundle.main.bundleIdentifier ?? ""
        XCTAssertTrue(identifier.hasSuffix(".dev"), "committed builds use the test app's identifier, got \(identifier)")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "Moments 测试版")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "ITSAppUsesNonExemptEncryption") as? Bool, false)
    }

    func testPrivacyManifestShipsInTheApp() {
        XCTAssertNotNil(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
    }

    @MainActor
    func testSharedStoreOpensOnIPhone() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let trip = Trip(name: "Synthetic trip")
        context.insert(trip)
        context.insert(MediaItem(captureDate: Date(timeIntervalSinceReferenceDate: 0), trip: trip))
        try context.save()
        let trips = try context.fetch(FetchDescriptor<Trip>())
        XCTAssertEqual(trips.map(\.name), ["Synthetic trip"])
        XCTAssertEqual(trips.first?.items.count, 1)
    }

    func testTabsAreTheThreeEntriesOfTheMockUp() {
        XCTAssertEqual(PhoneTab.allCases.map(\.identifier), ["tab.recent", "tab.chapters", "tab.moments"])
        for tab in PhoneTab.allCases {
            XCTAssertFalse(tab.title.isEmpty)
        }
    }
}
