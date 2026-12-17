// high-risk: backups: the settings that make and restore backups
import AppKit
import MomentsCore
import SwiftUI

/// Settings' "Backup" section, ready to drop into any `Form`: the automatic
/// backup's state and "Restore from Backup…". Also there when the library
/// could not be opened, so a backup can bring it back; saving memories as
/// text needs the library, so that row waits for it.
struct BackupSettingsSection: View {
    var hasStore = true

    var body: some View {
        Section {
            BackupSettingsRow(hasStore: hasStore)
            if hasStore {
                MemoryArchiveSettingsRow()
                MovingToNewMacGuideRow()
            }
        } header: {
            Text(String(localized: "Backup"))
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Moments backs up the library each day it changes and keeps the last 14 backups. Original photos are not in the backup."))
                if hasStore {
                    Text(String(localized: "“Save Memories as Text” keeps what you both wrote as one text file, without photos, that any text app can open."))
                }
            }
            .font(.caption)
            .foregroundStyle(Paper.muted)
        }
    }
}

/// "Automatic backup: last today 09:12" with Restore, Back Up Now, and Show in Finder.
/// Backups need no setting: they always run.
struct BackupSettingsRow: View {
    var hasStore = true
    @Environment(BackupController.self) private var backups
    @Environment(SharingController.self) private var sharing: SharingController?
    @State private var showingRestore = false
    @State private var manualBackupConfirmation = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent(String(localized: "Automatic backup")) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // Whole, on more lines when it must: a reason why a backup
                    // failed is no use cut in the middle.
                    status
                        .font(.callout)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.backup-status")
                    Button(String(localized: "Restore from Backup…")) { showingRestore = true }
                        .disabled(backups.location == nil)
                        .accessibilityIdentifier("settings.backup-restore")
                }
            }
            HStack(spacing: 8) {
                TransientCheckmark(
                    trigger: manualBackupConfirmation,
                    label: String(localized: "Backup saved", table: "Settings")
                )
                Spacer(minLength: 8)
                Button(String(localized: "Back Up Now", table: "Settings")) {
                    Task {
                        if await backups.backUpNow() {
                            manualBackupConfirmation &+= 1
                        }
                    }
                }
                .disabled(!hasStore || backups.location == nil || backups.isRunning)
                .accessibilityIdentifier("settings.backup-now")
                Button(String(localized: "Show in Finder")) {
                    BackupFolderReveal.reveal(location: backups.location)
                }
                .disabled(backups.location == nil)
                .accessibilityIdentifier("settings.backup-show-in-finder")
            }
        }
        .onAppear { backups.refresh() }
        .sheet(isPresented: $showingRestore) {
            RestoreBackupSheet()
                .environment(backups)
                .environment(sharing)
        }
    }

    @ViewBuilder
    private var status: some View {
        if backups.isRunning {
            WaitingLine(text: String(localized: "Backing up…"))
        } else if let failure = backups.failure {
            Text(String(format: String(localized: "Couldn't back up: %@"), failure))
                .foregroundStyle(Paper.accent)
                .help(lastText)
        } else {
            Text(lastText).foregroundStyle(Paper.muted)
        }
    }

    private var lastText: String {
        guard let newest = backups.newest else { return String(localized: "No backup yet") }
        return String(format: String(localized: "Last: %@"), BackupDateText.string(newest.manifest.createdAt))
    }
}

/// Collapsible two-path guide for moving Moments to a new Mac: iCloud sync
/// first, or copying a backup folder offline.
struct MovingToNewMacGuideRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text(String(localized: "Moving to a new Mac", table: "Settings"))
                        .foregroundStyle(Paper.ink)
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings.backup-new-mac-guide")

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    guideStep(
                        symbol: "icloud",
                        title: String(localized: "With iCloud", table: "Settings"),
                        detail: String(localized: "Sign in to the same Apple Account on your new Mac and open Moments. Your memories and shared chapters sync automatically.", table: "Settings"),
                        identifier: "settings.backup-new-mac-icloud"
                    )
                    guideStep(
                        symbol: "folder",
                        title: String(localized: "Offline with a backup", table: "Settings"),
                        detail: String(localized: "Click “Show in Finder” above to copy a backup folder to your new Mac, then choose Restore from Backup… › Restore from Another Location… there. Original photos stay in Apple Photos or their own folders.", table: "Settings"),
                        identifier: "settings.backup-new-mac-offline"
                    )
                }
                .padding(.top, 2)
            }
        }
    }

    private func guideStep(symbol: String, title: String, detail: String, identifier: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.callout)
                .foregroundStyle(Paper.accent)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Paper.ink)
                    .accessibilityIdentifier(identifier)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Shared Finder reveal logic for both the Backup settings row and the
/// Restore from Backup sheet.
enum BackupFolderReveal {
    enum Target: Equatable {
        case select(URL)
        case open(URL)
    }

    static func target(for location: LibraryLocation, fileManager: FileManager = .default) -> Target {
        let folder = location.backupsFolder
        if fileManager.fileExists(atPath: folder.path) {
            return .select(folder)
        }
        return .open(location.folder)
    }

    @MainActor
    static func reveal(location: LibraryLocation?) {
        guard let location else { return }
        switch target(for: location) {
        case .select(let folder):
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        case .open(let folder):
            NSWorkspace.shared.open(folder)
        }
    }
}

/// Dates as "Today 09:12", "Yesterday 08:47" or "24 Nov 2026 21:03".
enum BackupDateText {
    static func string(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }
}

/// The list of backups, newest first, each with Restore; plus restoring
/// from a backup copied from another Mac.
struct RestoreBackupSheet: View {
    @Environment(BackupController.self) private var backups
    @Environment(SharingController.self) private var sharing: SharingController?
    @Environment(\.dismiss) private var dismiss
    @State private var confirming: Candidate?
    @State private var problem: String?

    /// A backup about to be restored, from the list or from another folder.
    struct Candidate: Identifiable {
        var folder: URL
        var manifest: BackupManifest
        var id: String { folder.path }
    }

    var body: some View {
        PaperSheet(String(localized: "Restore from Backup")) {
            VStack(alignment: .leading, spacing: 12) {
                if backups.entries.isEmpty {
                    Text(String(localized: "No backups on this Mac yet. To move to a new Mac, choose a backup copied from the old one."))
                        .font(.callout)
                        .foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 80, alignment: .topLeading)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(backups.entries, id: \.folderName) { entry in
                                row(entry)
                                if entry.folderName != backups.entries.last?.folderName { Divider() }
                            }
                        }
                    }
                    .paperWell(padding: 0)
                    .frame(maxHeight: 260)
                }
                Text(String(localized: "Backups hold memories, trips, places, people and your choices, not the original photos. Before a restore, the current library is saved too."))
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } footer: {
            Button(String(localized: "Restore from Another Location…")) { chooseFolder() }
                .accessibilityIdentifier("backup.restore-other")
            Button(String(localized: "Show in Finder")) { showInFinder() }
                .disabled(backups.location == nil)
            Button(String(localized: "Done")) { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("backup.done")
        }
        .frame(width: 520)
        // A container, so the buttons inside keep their own identifiers
        // instead of all taking the sheet's.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("backup.restore-sheet")
        .alert(
            confirming.map { String(format: String(localized: "Restore the backup from %@?"), BackupDateText.string($0.manifest.createdAt)) } ?? "",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { candidate in
            Button(String(localized: "Restore and Reopen")) { restore(candidate) }
                .accessibilityIdentifier("backup.confirm-restore")
            Button(String(localized: "Cancel"), role: .cancel) { confirming = nil }
        } message: { _ in
            Text(Self.confirmationMessage(iCloudSyncActive: Self.isICloudSyncActive(sharing: sharing)))
        }
        .alert(
            String(localized: "The backup can't be restored"),
            isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })
        ) {
            Button(String(localized: "OK"), role: .cancel) { problem = nil }
        } message: {
            Text(problem ?? "")
        }
    }

    /// Whether iCloud sync (personal `moments-own` or partner sharing) is
    /// active, so changes already synced to iCloud will come back after
    /// restoring a backup and reopening.
    static func isICloudSyncActive(
        phase: SharingController.Phase,
        isOwnZoneActive: Bool,
        ownSync: CloudSyncEngine.Status
    ) -> Bool {
        switch phase {
        case .invited, .shared:
            return true
        case .notShared:
            return SharingSyncStatusCombiner.showsOwnSyncSection(
                isOwnZoneActive: isOwnZoneActive,
                own: ownSync
            )
        case .unavailable, .checking, .signedOut:
            return false
        }
    }

    static func isICloudSyncActive(sharing: SharingController?) -> Bool {
        guard let sharing else { return false }
        return isICloudSyncActive(
            phase: sharing.phase,
            isOwnZoneActive: sharing.isOwnZoneActive,
            ownSync: sharing.ownSync
        )
    }

    static func confirmationMessage(iCloudSyncActive: Bool) -> String {
        var text = String(localized: "Memories and changes made after it go back to how they were then. The current library is saved first, so you can restore it again. Moments will reopen.")
        if iCloudSyncActive {
            text += "\n\n" + String(localized: "Memories and changes in iCloud sync back after reopening; unsynced ones revert.")
        }
        return text
    }

    private func row(_ entry: BackupEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(BackupDateText.string(entry.manifest.createdAt))
            if let label = kindLabel(entry.manifest.kind) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous))
            }
            Spacer(minLength: 8)
            Text(counts(entry.manifest))
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .lineLimit(1)
            Button(String(localized: "Restore…")) {
                guard let location = backups.location else { return }
                let folder = location.backupsFolder.appending(path: entry.folderName, directoryHint: .isDirectory)
                confirming = Candidate(folder: folder, manifest: entry.manifest)
            }
            .accessibilityIdentifier("backup.restore-row")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("backup.row")
    }

    private func kindLabel(_ kind: BackupKind) -> String? {
        switch kind {
        case .daily: return nil
        case .beforeUpgrade: return String(localized: "Before update")
        case .beforeRestore: return String(localized: "Before restore")
        }
    }

    private func counts(_ manifest: BackupManifest) -> String {
        var parts: [String] = []
        if let photos = manifest.photoCount { parts.append(String(localized: "\(photos) photos")) }
        if let memories = manifest.memoryCount { parts.append(String(localized: "\(memories) memories")) }
        return parts.joined(separator: " · ")
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = String(localized: "Choose a Moments backup folder")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let manifest = try LibraryBackup.validate(url)
            confirming = Candidate(folder: url, manifest: manifest)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func restore(_ candidate: Candidate) {
        confirming = nil
        do {
            try backups.restore(candidate.folder)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func showInFinder() {
        BackupFolderReveal.reveal(location: backups.location)
    }
}

/// Shown once at the first launch after a restore: what was restored, or
/// why the library was left as it was.
struct BackupRestoreAlert: ViewModifier {
    @AppStorage(BackupRestoreNotice.defaultsKey) private var stored = Data()

    private var notice: BackupRestoreNotice? {
        stored.isEmpty ? nil : try? JSONDecoder().decode(BackupRestoreNotice.self, from: stored)
    }

    func body(content: Content) -> some View {
        content.alert(
            title,
            isPresented: Binding(get: { notice != nil }, set: { if !$0 { stored = Data() } })
        ) {
            Button(String(localized: "OK"), role: .cancel) { stored = Data() }
        } message: {
            Text(message)
        }
    }

    private var title: String {
        guard let notice else { return "" }
        if notice.failure != nil { return String(localized: "The backup couldn't be restored") }
        guard let date = notice.restoredBackupDate else { return String(localized: "Backup restored") }
        return String(format: String(localized: "Restored the backup from %@"), BackupDateText.string(date))
    }

    private var message: String {
        guard let notice else { return "" }
        if let failure = notice.failure {
            return String(format: String(localized: "Your library was left as it was. %@"), failure)
        }
        return String(localized: "The library from before the restore was saved too; it is marked “Before restore” under Restore from Backup. Your original photos were not changed.")
    }
}
