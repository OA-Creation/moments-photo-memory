import Foundation
import MomentsCore
import XCTest
@testable import MomentsPhone

@MainActor
final class PhoneSettingsLanguageP12aTests: XCTestCase {
    func testAppLanguageDisplayNameResolvesAutonymsAndFallbacks() {
        XCTAssertEqual(
            PhoneSettingsRule.appLanguageDisplayName(preferredLocalizations: ["zh-Hans"]),
            "简体中文"
        )
        XCTAssertEqual(
            PhoneSettingsRule.appLanguageDisplayName(preferredLocalizations: ["zh-Hans-CN"]),
            "简体中文"
        )
        XCTAssertEqual(
            PhoneSettingsRule.appLanguageDisplayName(preferredLocalizations: ["zh_Hans"]),
            "简体中文"
        )
        XCTAssertEqual(
            PhoneSettingsRule.appLanguageDisplayName(preferredLocalizations: ["en"]),
            "English"
        )
        XCTAssertEqual(
            PhoneSettingsRule.appLanguageDisplayName(preferredLocalizations: ["en-US"]),
            "English"
        )
        XCTAssertEqual(
            PhoneSettingsRule.appLanguageDisplayName(preferredLocalizations: ["de"]),
            "Deutsch"
        )
        XCTAssertEqual(
            PhoneSettingsRule.appLanguageDisplayName(preferredLocalizations: ["de-DE"]),
            "Deutsch"
        )
        XCTAssertEqual(
            PhoneSettingsRule.appLanguageDisplayName(preferredLocalizations: ["Base", "de"]),
            "Deutsch"
        )
        XCTAssertEqual(
            PhoneSettingsRule.appLanguageDisplayName(preferredLocalizations: [], fallbackIdentifier: "zh-Hans"),
            "简体中文"
        )
        XCTAssertEqual(
            PhoneSettingsRule.appLanguageDisplayName(preferredLocalizations: [], fallbackIdentifier: nil),
            "English"
        )
    }

    func testSettingsLanguageEntryMetadataTouchTargetAndAction() {
        XCTAssertEqual(SettingsPage.languageAccessibilityIdentifier, "settings.language")
        XCTAssertEqual(SettingsPage.cloudFootprintAccessibilityIdentifier, "settings.cloud-footprint")
        XCTAssertEqual(SettingsPage.languageRowMinHeight, PhoneMetrics.control)
        XCTAssertGreaterThanOrEqual(SettingsPage.languageRowMinHeight, 44)
        XCTAssertNotNil(SettingsPage.appSettingsURL)

        var openedSettings = false
        let page = SettingsPage(onOpenAppSettings: {
            openedSettings = true
        })
        page.openAppLanguageSettings()
        XCTAssertTrue(openedSettings)
    }

    func testPhoneCloudFootprintMeasurementAndCaption() async throws {
        let root: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhoneSettingsFootprint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let emptyBytes: Int64 = await SettingsPage.measureLocalFootprintBytes(storeFolder: root)
        XCTAssertEqual(emptyBytes, 0)

        let previews: URL = root.appendingPathComponent("SharedPreviews", isDirectory: true)
        let syncNested: URL = root
            .appendingPathComponent("Sync", isDirectory: true)
            .appendingPathComponent("account-a", isDirectory: true)
        let thumbnails: URL = root.appendingPathComponent("Thumbnails", isDirectory: true)
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: syncNested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)

        try Data(repeating: 0x11, count: 4_096).write(to: previews.appendingPathComponent("p1.jpg"))
        try Data(repeating: 0x22, count: 1_536).write(to: syncNested.appendingPathComponent("state.bin"))
        // Sibling folders and store files must be excluded from sync cache footprint.
        try Data(repeating: 0x33, count: 9_000).write(to: root.appendingPathComponent("Moments.store"))
        try Data(repeating: 0x44, count: 8_000).write(to: thumbnails.appendingPathComponent("t1.jpg"))

        let measuredBytes: Int64 = await SettingsPage.measureLocalFootprintBytes(storeFolder: root)
        XCTAssertEqual(measuredBytes, 5_632)

        let testSafeBytes: Int64 = await SettingsPage.measureLocalFootprintBytes(storeFolder: nil, isTestProcess: true)
        XCTAssertEqual(testSafeBytes, 0)

        let caption: String = SettingsPage.cloudFootprintCaption(bytes: measuredBytes)
        let formatted: String = CloudSyncFootprint.formattedSize(bytes: measuredBytes)
        XCTAssertTrue(caption.contains(formatted), "caption missing formatted size \(formatted): \(caption)")
        XCTAssertTrue(caption.contains("iCloud"), "caption should clarify iCloud Photos ownership: \(caption)")
    }
}
