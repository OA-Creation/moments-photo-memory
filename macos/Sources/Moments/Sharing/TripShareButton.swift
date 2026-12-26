// high-risk: sharing: the trip's Share button, which starts sharing a trip
import CloudKit
import SwiftUI

/// The visible "Share" button in a trip's toolbar. Before anything is shared
/// it opens Settings > Sharing with this trip already chosen; once sharing is
/// set up it adds the trip, or offers to stop sharing it.
struct TripShareButton: View {
    let tripID: String
    let tripName: String
    @Environment(SharingController.self) private var sharing
    @Environment(\.openSettings) private var openSettings
    @State private var confirmStop = false

    var body: some View {
        Group {
            if sharing.isShared(tripID: tripID) {
                TrailingMenuButton(
                    identifier: "trips.share",
                    help: String(localized: "Shared with your partner"),
                    style: .toolbar
                ) {
                    TrailingMenuItem.action(
                        title: String(localized: "Stop sharing…"),
                        isDestructive: true,
                        systemImage: "person.2.slash",
                        identifier: "trips.share.stop"
                    ) {
                        confirmStop = true
                    }
                } label: {
                    Label(String(localized: "Shared"), systemImage: "person.2.fill")
                }
            } else {
                Button {
                    share()
                } label: {
                    Label(String(localized: "Share"), systemImage: "person.2")
                }
                .help(String(localized: "Share this chapter with your partner"))
            }
        }
        .accessibilityIdentifier("trips.share")
        .confirmationDialog(String(localized: "Stop sharing “\(tripName)” with your partner?"), isPresented: $confirmStop) {
            Button(String(localized: "Stop sharing this chapter"), role: .destructive) {
                sharing.setTrip(tripID, shared: false)
            }
        } message: {
            Text(String(localized: "Your partner will no longer see this chapter's photos and memories. What your partner wrote stays on this Mac, and nothing of yours is deleted. You can share it again later."))
        }
    }

    private func share() {
        switch sharing.phase {
        case .invited, .shared(isOwner: true):
            sharing.setTrip(tripID, shared: true)
        default:
            sharing.preselect(tripID: tripID)
            SettingsJump.request(SettingsJump.sharing)
            openSettings()
        }
    }
}

/// The small "Shared" mark on a shared trip's cover.
struct SharedTripBadge: View {
    var body: some View {
        Label(String(localized: "Shared"), systemImage: "person.2.fill")
            .font(.caption2.weight(.medium))
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(Paper.raised.opacity(0.92)))
            .foregroundStyle(Paper.ink)
            .accessibilityIdentifier("trips.shared-badge")
    }
}

/// The app delegate in every build. macOS hands it the invitation when the
/// partner opens a share link; the debug unit-test host subclasses it.
class MomentsAppDelegate: NSObject, NSApplicationDelegate {
    /// Words still being typed are saved first. Changes that could not be
    /// saved are tried once more; if they still cannot be, quitting asks
    /// first instead of losing them.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            QuitSaves.shared.saveBeforeQuitting()
            return SaveProblems.shared.confirmQuit()
        }
    }

    func application(_ application: NSApplication, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        Task { @MainActor in
            if let sharing = SharingController.current {
                _ = await sharing.accept(metadata)
            } else {
                // Opened from the link before the main window was ready.
                SharingController.pendingInvitation = metadata
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for url in urls {
                if MacNotificationRouter.shared.handleDeepLinkURL(url) { break }
            }
        }
    }
}
