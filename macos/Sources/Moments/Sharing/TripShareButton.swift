// high-risk: sharing: the trip's Share button, which starts sharing a trip
import CloudKit
import MomentsCore
import SwiftUI

/// The visible "Share" button in a trip's toolbar. Before anything is shared
/// it opens Settings > Sharing with this trip already chosen; once sharing is
/// set up it adds the trip, or offers to stop sharing it.
struct TripShareButton: View {
    let tripID: String
    let tripName: String
    /// Set while chapters can be shared with friends too: the button then
    /// always opens a menu, with the partner's part unchanged behind it.
    var friends: (any ChapterFriends)?
    /// The partner shared this chapter. Its name is theirs, or one only this
    /// person sees: neither goes to friends, so it is not offered to them.
    var isReceived = false
    @Environment(SharingController.self) private var sharing
    @Environment(\.openSettings) private var openSettings
    @State private var confirmStop = false
    @State private var isShowingFriends = false

    var body: some View {
        Group {
            if let friends {
                menu(friends)
            } else if sharing.isShared(tripID: tripID) {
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
        .sheet(isPresented: $isShowingFriends) { OwnerChapterSheet(chapterID: tripID) }
        .confirmationDialog(String(localized: "Stop sharing “\(tripName)” with your partner?"), isPresented: $confirmStop) {
            Button(String(localized: "Stop sharing this chapter"), role: .destructive) {
                sharing.setTrip(tripID, shared: false)
            }
        } message: {
            Text(String(localized: "Your partner will no longer see this chapter's photos and memories. What your partner wrote stays on this Mac, and nothing of yours is deleted. You can share it again later."))
        }
    }

    private func menu(_ friends: any ChapterFriends) -> some View {
        let isWithPartner: Bool = sharing.isShared(tripID: tripID)
        let isWithFriends: Bool = friends.sharedChapter(of: tripID) != nil
        let isShared: Bool = isWithPartner || isWithFriends
        return TrailingMenuButton(identifier: "trips.share", help: String(localized: "Share"), style: .toolbar) {
            if isWithPartner, sharing.canOfferSharing {
                TrailingMenuItem.action(
                    title: String(localized: "Stop sharing with your partner…", table: "ChapterFriends"),
                    isDestructive: true, systemImage: "person.2.slash", identifier: "trips.share.stop"
                ) { confirmStop = true }
            } else if sharing.canOfferSharing {
                TrailingMenuItem.action(
                    title: String(localized: "Share with your partner", table: "ChapterFriends"),
                    systemImage: "person.2", identifier: "trips.share.partner"
                ) { share() }
            }
            TrailingMenuItem.action(
                title: isReceived && !isWithFriends
                    ? String(localized: "\(AuthorNames.label(isOwn: false)) shared this chapter; only they can share it with friends", table: "ChapterFriends")
                    : isWithFriends
                    ? String(localized: "Shared with friends…", table: "ChapterFriends")
                    : String(localized: "Share with friends…", table: "ChapterFriends"),
                isEnabled: !isReceived || isWithFriends,
                systemImage: "person.3", identifier: "trips.share.friends"
            ) { isShowingFriends = true }
        } label: {
            Label(
                isShared ? String(localized: "Shared") : String(localized: "Share"),
                systemImage: isShared ? "person.2.fill" : "person.2"
            )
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
