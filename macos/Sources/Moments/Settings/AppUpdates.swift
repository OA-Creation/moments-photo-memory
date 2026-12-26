import Combine
import Foundation
import Security
import Sparkle
import SwiftUI

/// What the menu command and the Settings switch need from the updater:
/// Sparkle's own updater in the app, a stand-in in tests.
@MainActor
protocol UpdateChecking: AnyObject {
    /// Stored by Sparkle in the app's defaults; on unless the person turned
    /// it off (`SUEnableAutomaticChecks` in the Info.plist).
    var automaticallyChecksForUpdates: Bool { get set }
    /// False while a check or an install is already under way.
    var canCheckForUpdatesPublisher: AnyPublisher<Bool, Never> { get }
    /// Opens Sparkle's standard update window and checks now.
    func checkForUpdates()
}

/// Moments' built-in updates on the Mac (Sparkle 2, its standard windows).
/// Sparkle checks the feed named in the Info.plist (`SUFeedURL`) once a day
/// at most, when the app starts and while it runs, verifies each download
/// against `SUPublicEDKey`, and remembers a version the person chose to
/// skip. The iPhone app has none of this: it updates through TestFlight.
@MainActor
@Observable
final class AppUpdates {
    /// Whether "Check for Updates…" can be chosen now.
    private(set) var canCheckForUpdates = false

    /// The Settings switch, written through to Sparkle.
    var automaticallyChecksForUpdates: Bool {
        didSet {
            guard automaticallyChecksForUpdates != oldValue else { return }
            updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        }
    }

    private let updater: UpdateChecking
    @ObservationIgnored private var canCheckSubscription: AnyCancellable?

    init(updater: UpdateChecking) {
        self.updater = updater
        self.automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        canCheckSubscription = updater.canCheckForUpdatesPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] canCheck in
                MainActor.assumeIsolated { self?.canCheckForUpdates = canCheck }
            }
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        updater.checkForUpdates()
    }

    /// The app's updater. Only a release build starts it: tests, UI tests and
    /// builds from Xcode never check, so nothing reaches the network or opens
    /// an update window over a test, and no development build is offered the
    /// last release as an "update" (which would replace it).
    static func makeForApp(arguments: [String] = ProcessInfo.processInfo.arguments,
                           environment: [String: String] = ProcessInfo.processInfo.environment,
                           bundle: Bundle = .main) -> AppUpdates {
        let starts = startsUpdater(
            arguments: arguments,
            environment: environment,
            buildNumber: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            signedWithDeveloperID: isSignedWithDeveloperID()
        )
        return AppUpdates(updater: SparkleUpdater(starting: starts))
    }

    /// False in a test host (unit tests), in the app under a UI test or a page
    /// probe (they pass `-MomentsUITest…` launch arguments), and in any build
    /// that is not a release: the committed build number is 1 (a release's is
    /// its commit count) and only a release is signed with Developer ID.
    nonisolated static func startsUpdater(arguments: [String],
                                          environment: [String: String],
                                          buildNumber: String?,
                                          signedWithDeveloperID: @autoclosure () -> Bool) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil { return false }
        if arguments.contains(where: { $0.hasPrefix("-MomentsUITest") }) { return false }
        guard let buildNumber, !buildNumber.isEmpty, buildNumber != "1" else { return false }
        return signedWithDeveloperID()
    }

    /// Whether the running app carries a Developer ID Application signature
    /// (Apple's anchor, the Developer ID intermediate and leaf). Checks the
    /// running process, so it does not read the whole bundle at launch.
    nonisolated static func isSignedWithDeveloperID() -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code else { return false }
        var requirement: SecRequirement?
        let developerID = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists "
            + "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        guard SecRequirementCreateWithString(developerID as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, SecCSFlags(), requirement) == errSecSuccess
    }
}

/// Sparkle's standard controller: its own update windows, in the system's
/// look and the person's language.
@MainActor
private final class SparkleUpdater: UpdateChecking {
    private let controller: SPUStandardUpdaterController

    init(starting: Bool) {
        controller = SPUStandardUpdaterController(
            startingUpdater: starting,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    var automaticallyChecksForUpdates: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var canCheckForUpdatesPublisher: AnyPublisher<Bool, Never> {
        controller.updater.publisher(for: \.canCheckForUpdates).eraseToAnyPublisher()
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }
}

/// Moments › Check for Updates…, right under About Moments as on every Mac.
struct CheckForUpdatesCommand: Commands {
    let updates: AppUpdates

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            CheckForUpdatesButton(updates: updates)
        }
    }
}

/// In the app menu, and in Settings › About beside the version.
struct CheckForUpdatesButton: View {
    let updates: AppUpdates

    var body: some View {
        Button(String(localized: "Check for Updates…")) { updates.checkForUpdates() }
            .disabled(!updates.canCheckForUpdates)
    }
}

/// The Settings switch, in About under the version.
struct AutomaticUpdatesToggle: View {
    @Bindable var updates: AppUpdates

    var body: some View {
        Toggle(String(localized: "Automatically check for updates"), isOn: $updates.automaticallyChecksForUpdates)
            .accessibilityIdentifier("settings.about-automatic-updates")
    }
}
