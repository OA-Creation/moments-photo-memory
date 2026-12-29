import AppKit
import MomentsCore
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The last section of Settings: which Moments this is, where its library
/// is, and diagnostics to save or send when something goes wrong.
struct AboutSettingsSection: View {
    var hasStore: Bool
    @Environment(BackupController.self) private var backups
    @Environment(AppUpdates.self) private var updates

    var body: some View {
        Section {
            LabeledContent("Moments") {
                HStack(spacing: 8) {
                    Text(String(format: String(localized: "Version %@ (%@)"), AppVersion.marketing, AppVersion.build))
                        .foregroundStyle(Paper.muted)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("settings.about-version")
                    CheckForUpdatesButton(updates: updates)
                        .accessibilityIdentifier("settings.about-check-for-updates")
                }
            }
            AutomaticUpdatesToggle(updates: updates)
            LabeledContent(String(localized: "Library location")) {
                Button(String(localized: "Show in Finder")) {
                    if let url = backups.location?.storeURL {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
                .disabled(backups.location == nil)
                .accessibilityIdentifier("settings.about-show-library")
            }
            LabeledContent(String(localized: "Privacy", table: "Settings")) {
                PrivacyPolicyButton()
            }
            LabeledContent(String(localized: "Diagnostics")) {
                SendDiagnosticsButton(hasStore: hasStore)
            }
        } header: {
            Text(String(localized: "About"))
        } footer: {
            Text(String(localized: "Diagnostics hold the version, how syncing stands, how many photos and memories there are, and recent error codes. No photos, memories, names, places or file paths."))
                .font(.caption)
                .foregroundStyle(Paper.muted)
        }
    }
}

enum AppVersion {
    static var marketing: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
    }

    static var build: String {
        ShownBuildNumber.from(Bundle.main.infoDictionary)
    }
}

/// Builds the diagnostics file and asks where to put it.
enum DiagnosticsExport {
    /// Only numbers from the library: how many of each kind of record.
    @MainActor
    static func report(context: ModelContext?, sync: SyncDiagnostics? = nil, journal: DiagnosticsJournal = MomentsLog.journal, now: Date = .now) -> DiagnosticsReport {
        var counts: [(name: StaticString, value: Int)] = []
        if let context {
            counts = [
                ("photos", count(MediaItem.self, in: context)),
                ("memories", count(Memory.self, in: context)),
                ("comments", count(Comment.self, in: context)),
                ("chapters", count(Trip.self, in: context)),
                ("places", count(Place.self, in: context)),
                ("people", count(Person.self, in: context)),
            ]
        }
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        return DiagnosticsReport(
            appVersion: AppVersion.marketing,
            buildNumber: AppVersion.build,
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            systemName: "macOS",
            architecture: architecture,
            language: Bundle.main.preferredLocalizations.first,
            createdAt: now,
            sync: sync,
            counts: counts,
            events: journal.recent
        )
    }

    /// Asks for a place and writes the file there. False only when writing
    /// failed; cancelling the panel is not a problem.
    @MainActor
    static func save(_ report: DiagnosticsReport) -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = String(localized: "Moments Diagnostics") + ".txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return true }
        do {
            try Data(report.text.utf8).write(to: url, options: .atomic)
            MomentsLog.notice(.app, "diagnostics-exported", count: report.events.count)
            return true
        } catch {
            MomentsLog.error(.app, "diagnostics-export-failed", error: error)
            return false
        }
    }

    @MainActor
    private static func count<Model: PersistentModel>(_ type: Model.Type, in context: ModelContext) -> Int {
        (try? context.fetchCount(FetchDescriptor<Model>())) ?? 0
    }
}
