import AppKit
import Combine
import Foundation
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

    // MARK: - Tests never start it

    func testTestsAndProbesNeverStartTheUpdater() {
        XCTAssertTrue(AppUpdates.startsUpdater(arguments: ["Moments"], environment: [:]))
        XCTAssertFalse(AppUpdates.startsUpdater(arguments: ["Moments"], environment: ["XCTestConfigurationFilePath": "/tmp/x"]))
        XCTAssertFalse(AppUpdates.startsUpdater(arguments: ["Moments", "-MomentsUITesting"], environment: [:]))
        XCTAssertFalse(AppUpdates.startsUpdater(arguments: ["Moments", "-MomentsUITestStoreDirectory", "/tmp/s"], environment: [:]))
        XCTAssertFalse(AppUpdates.startsUpdater(arguments: ["Moments", "-MomentsUITestPageProbe", "/tmp/p"], environment: [:]))
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
