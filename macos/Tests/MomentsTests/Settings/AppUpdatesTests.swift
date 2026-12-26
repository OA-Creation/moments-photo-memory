import AppKit
import Combine
import Foundation
import SwiftUI
import XCTest
@testable import Moments

/// Stands in for Sparkle's updater: no network, no window.
@MainActor
final class StandInUpdater: UpdateChecking {
    var automaticallyChecksForUpdates: Bool
    let canCheck: CurrentValueSubject<Bool, Never>
    private(set) var checks = 0

    init(automaticallyChecks: Bool = true, canCheck: Bool = false) {
        automaticallyChecksForUpdates = automaticallyChecks
        self.canCheck = CurrentValueSubject(canCheck)
    }

    var canCheckForUpdatesPublisher: AnyPublisher<Bool, Never> { canCheck.eraseToAnyPublisher() }

    func checkForUpdates() { checks += 1 }
}

@MainActor
final class AppUpdatesTests: XCTestCase {
    // MARK: - Defaults the app ships with

    func testInfoPlistTurnsAutomaticChecksOnByDefaultAtSparklesDailyInterval() {
        let info = Bundle.main
        XCTAssertEqual(info.object(forInfoDictionaryKey: "SUEnableAutomaticChecks") as? Bool, true,
                       "Settings › Automatically check for updates is on until the person turns it off")
        XCTAssertNil(info.object(forInfoDictionaryKey: "SUScheduledCheckInterval"),
                     "Sparkle's own interval (one day) applies")
        XCTAssertNil(info.object(forInfoDictionaryKey: "SUEnableSystemProfiling"),
                     "No system profile goes out with an update check")
        XCTAssertNil(info.object(forInfoDictionaryKey: "SUAutomaticallyUpdate"),
                     "Sparkle asks before installing; it never installs on its own by default")
    }

    func testInfoPlistNamesTheLatestReleaseFeedAndAnEdDSAKey() throws {
        let info = Bundle.main
        XCTAssertEqual(
            info.object(forInfoDictionaryKey: "SUFeedURL") as? String,
            "https://github.com/OA-Creation/moments-photo-memory/releases/latest/download/appcast.xml"
        )
        let key = try XCTUnwrap(info.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)
        XCTAssertEqual(Data(base64Encoded: key)?.count, 32, "SUPublicEDKey must be a base64 Ed25519 public key")
    }

    // MARK: - The Settings switch

    func testSwitchStartsFromTheUpdaterAndWritesThrough() {
        let updater = StandInUpdater(automaticallyChecks: true)
        let updates = AppUpdates(updater: updater)
        XCTAssertTrue(updates.automaticallyChecksForUpdates)

        updates.automaticallyChecksForUpdates = false
        XCTAssertFalse(updater.automaticallyChecksForUpdates)
        updates.automaticallyChecksForUpdates = true
        XCTAssertTrue(updater.automaticallyChecksForUpdates)

        let off = AppUpdates(updater: StandInUpdater(automaticallyChecks: false))
        XCTAssertFalse(off.automaticallyChecksForUpdates, "A switch turned off stays off on the next launch")
    }

    // MARK: - Moments › Check for Updates…

    func testCheckForUpdatesFollowsWhetherSparkleCanCheck() async {
        let updater = StandInUpdater(canCheck: false)
        let updates = AppUpdates(updater: updater)
        await drainMainQueue()
        XCTAssertFalse(updates.canCheckForUpdates)
        updates.checkForUpdates()
        XCTAssertEqual(updater.checks, 0, "No second check while one is under way")

        updater.canCheck.send(true)
        await drainMainQueue()
        XCTAssertTrue(updates.canCheckForUpdates)
        updates.checkForUpdates()
        XCTAssertEqual(updater.checks, 1)

        updater.canCheck.send(false)
        await drainMainQueue()
        XCTAssertFalse(updates.canCheckForUpdates)
    }

    func testCheckForUpdatesSitsRightUnderAboutInTheAppMenu() throws {
        let appMenu = try XCTUnwrap(NSApp.mainMenu?.items.first?.submenu, "The app has its menu")
        let titles = appMenu.items.map(\.title)
        let check = try XCTUnwrap(titles.firstIndex(of: String(localized: "Check for Updates…")),
                                  "Moments › Check for Updates… is missing: \(titles)")
        let about = try XCTUnwrap(appMenu.items.firstIndex { $0.action == #selector(NSApplication.orderFrontStandardAboutPanel(_:)) },
                                  "Moments › About Moments is missing: \(titles)")
        XCTAssertLessThan(about, check)
        XCTAssertTrue(appMenu.items[about + 1 ..< check].allSatisfy(\.isSeparatorItem),
                      "Only a separator may sit between About and Check for Updates…: \(titles)")
    }

    // MARK: - Settings › About

    /// The button is the only thing in About that follows whether a check can
    /// start, so the drawn section changes with it only when it is there.
    func testAboutInSettingsShowsCheckForUpdates() async throws {
        let unavailable: Data = try await drawnAbout(canCheck: false)
        let unavailableAgain: Data = try await drawnAbout(canCheck: false)
        let available: Data = try await drawnAbout(canCheck: true)
        XCTAssertEqual(unavailable, unavailableAgain, "The same state draws the same picture")
        XCTAssertNotEqual(unavailable, available, "Settings › About has no Check for Updates… button")
    }

    // MARK: - Only a release build starts it

    func testTestsAndProbesNeverStartTheUpdater() {
        let release = (build: "812", signed: true)
        XCTAssertTrue(AppUpdates.startsUpdater(arguments: ["Moments"], environment: [:],
                                               buildNumber: release.build, signedWithDeveloperID: release.signed))
        for (arguments, environment) in [
            (["Moments"], ["XCTestConfigurationFilePath": "/tmp/x"]),
            (["Moments", "-MomentsUITesting"], [:]),
            (["Moments", "-MomentsUITestStoreDirectory", "/tmp/s"], [:]),
            (["Moments", "-MomentsUITestPageProbe", "/tmp/p"], [:]),
        ] as [([String], [String: String])] {
            XCTAssertFalse(AppUpdates.startsUpdater(arguments: arguments, environment: environment,
                                                    buildNumber: release.build, signedWithDeveloperID: release.signed),
                           "\(arguments) \(environment)")
        }
    }

    func testDevelopmentAndPreviewBuildsNeverStartTheUpdater() {
        // Built from Xcode or by CI: the committed build number, 1.
        XCTAssertFalse(AppUpdates.startsUpdater(arguments: ["Moments"], environment: [:],
                                                buildNumber: "1", signedWithDeveloperID: true))
        XCTAssertFalse(AppUpdates.startsUpdater(arguments: ["Moments"], environment: [:],
                                                buildNumber: nil, signedWithDeveloperID: true))
        XCTAssertFalse(AppUpdates.startsUpdater(arguments: ["Moments"], environment: [:],
                                                buildNumber: "", signedWithDeveloperID: true))
        // A real build number but not signed with Developer ID (ad hoc, a development certificate).
        XCTAssertFalse(AppUpdates.startsUpdater(arguments: ["Moments"], environment: [:],
                                                buildNumber: "812", signedWithDeveloperID: false))
        // The signature is not even looked at for a development build number.
        XCTAssertFalse(AppUpdates.startsUpdater(arguments: ["Moments"], environment: [:], buildNumber: "1",
                                                signedWithDeveloperID: { XCTFail("signature checked"); return true }()))
    }

    /// The commit count goes into the name and a key of its own: with it in
    /// CFBundleVersion only the signature would hold the updater back.
    func testATestBuildSaysSoInItsNameAndKeepsBuildNumberOne() throws {
        let info: [String: Any] = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["CFBundleVersion"] as? String, "1")
        let version: String = try XCTUnwrap(info["CFBundleShortVersionString"] as? String)
        let shown: String = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
        XCTAssertTrue(shown.hasPrefix("Moments 测试版 \(version) ("), shown)
    }

    func testThisTestBuildIsNotSignedWithDeveloperID() {
        // The test host is built without signing (or ad hoc), like every
        // build that is not a release; the real check must say so.
        XCTAssertFalse(AppUpdates.isSignedWithDeveloperID())
        XCTAssertFalse(AppUpdates.startsUpdater(
            arguments: ["Moments"], environment: [:],
            buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            signedWithDeveloperID: AppUpdates.isSignedWithDeveloperID()
        ))
    }

    /// Settings › About drawn off screen: no window, no focus.
    private func drawnAbout(canCheck: Bool) async throws -> Data {
        let updates = AppUpdates(updater: StandInUpdater(canCheck: canCheck))
        await drainMainQueue()
        XCTAssertEqual(updates.canCheckForUpdates, canCheck)
        let form = Form { AboutSettingsSection(hasStore: false) }
            .formStyle(.grouped)
            .environment(BackupController())
            .environment(updates)
        let view = NSHostingView(rootView: form)
        view.appearance = NSAppearance(named: .aqua)
        view.frame = NSRect(x: 0, y: 0, width: SettingsLayout.width, height: 400)
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
