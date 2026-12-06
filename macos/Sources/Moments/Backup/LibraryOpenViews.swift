// high-risk: backups: the window when the library can't be opened, which leads to restoring a backup
import AppKit
import SwiftUI

// What the app shows when the library can't be opened: the window that says
// why (in place of the library), and the one-time notice after a library
// that could not be read was set aside for a new, empty one. Both lead to a
// backup. The look is the approved after-image of review item 12
// (`docs/design/approved/library-open.md`).

/// Why the library could not be opened.
enum StoreOpenProblem {
    /// A store from before the app's own identity holds real data.
    case protectedLegacyStore
    /// A newer version of Moments made or upgraded it (see
    /// `BackupPolicy.openProblem`); it is left as it is for that version.
    case madeByNewerVersion
    /// Anything else, such as a store that is busy or can't be read.
    case other
}

/// The window when the library can't be opened: why, as far as it is
/// known, and two ways on (a backup, or the library's folder). Nothing in
/// the library was changed.
struct StoreUnavailableView: View {
    let problem: StoreOpenProblem
    let backups: BackupController
    @State private var showingRestore = false

    var body: some View {
        PaperEmptyState(symbol: "externaldrive", title: title, message: message) {
            if problem != .protectedLegacyStore {
                HStack(spacing: 8) {
                    Button(String(localized: "Restore from Backup…")) { showingRestore = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(backups.location == nil)
                        .accessibilityIdentifier("store-unavailable.restore")
                    Button(String(localized: "Show in Finder")) { showInFinder() }
                        .disabled(backups.location == nil)
                        .accessibilityIdentifier("store-unavailable.show-in-finder")
                }
            }
        }
        .frame(minWidth: 520, minHeight: 280)
        .padding(32)
        .background(Paper.canvas)
        .accessibilityIdentifier("store-unavailable")
        .sheet(isPresented: $showingRestore) {
            RestoreBackupSheet()
                .environment(backups)
        }
    }

    private var title: String {
        switch problem {
        case .madeByNewerVersion: return String(localized: "These memories were made with a newer version of Moments")
        case .protectedLegacyStore, .other: return String(localized: "Moments store unavailable")
        }
    }

    private var message: String {
        switch problem {
        case .madeByNewerVersion:
            return String(localized: "Install the newer version again to open them. Your photos and memories are all there, unchanged.")
        case .protectedLegacyStore:
            return String(localized: "A legacy store contains non-demo data. It was left untouched; back it up before migrating.")
        case .other:
            return String(localized: "Moments could not open its local store. Your existing data was left untouched.")
        }
    }

    /// The library's folder, selected in Finder.
    private func showInFinder() {
        guard let location = backups.location else { return }
        NSWorkspace.shared.activateFileViewerSelecting([location.folder])
    }
}

/// One-time notice after an unreadable store was moved to a backup folder.
struct StoreRecoveryAlert: ViewModifier {
    let backups: BackupController
    @AppStorage(StoreRecoveryNotice.defaultsKey) private var backupPath = ""
    @State private var showingRestore = false

    func body(content: Content) -> some View {
        content.alert(
            String(localized: "Your library couldn't be opened"),
            isPresented: Binding(get: { !backupPath.isEmpty }, set: { if !$0 { backupPath = "" } })
        ) {
            // The new library is empty: a backup brings back what it had.
            Button(String(localized: "Restore from Backup…")) {
                backupPath = ""
                showingRestore = true
            }
            Button(String(localized: "Show in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting(backupPaths.map { URL(fileURLWithPath: $0) })
                backupPath = ""
            }
            Button(String(localized: "OK"), role: .cancel) { backupPath = "" }
        } message: {
            Text(String(format: String(localized: "Moments couldn't open its data, so it saved a copy to %@ and started a new, empty library. Your original photos are not affected."), displayedPaths))
        }
        .sheet(isPresented: $showingRestore) {
            RestoreBackupSheet()
                .environment(backups)
        }
    }

    private var backupPaths: [String] {
        backupPath.split(separator: "\n").map(String.init)
    }

    private var displayedPaths: String {
        backupPaths.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n")
    }
}
