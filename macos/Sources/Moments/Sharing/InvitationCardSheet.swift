// high-risk: sharing: where the invitation is sent from on the Mac
import AppKit
import SwiftUI

/// A made invitation, held only while its sheet is open.
struct InvitationToSend: Identifiable {
    let id = UUID()
    let link: URL
    let card: CGImage

    /// Only while the invitation waits for someone: withdrawn, taken or ended
    /// on another device, its link is dead and the card goes away.
    @MainActor
    static func isOffered(in phase: SharingController.Phase) -> Bool {
        phase == .invited || uiTestShowsCard
    }

    /// Opens the card with a made-up link in the release tour.
    @MainActor
    static var uiTestSample: InvitationToSend? {
        guard uiTestShowsCard, let link = URL(string: "https://example.invalid/share/synthetic"),
              let card = InvitationCard.picture(for: link) else { return nil }
        return InvitationToSend(link: link, card: card)
    }

    private static var uiTestShowsCard: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-MomentsUITestInvitationCard")
        #else
        false
        #endif
    }
}

/// Shows the card before it goes out. It stays open after sending, so the
/// plain link can follow in an app that took only the picture.
struct InvitationCardSheet: View {
    let invitation: InvitationToSend
    @Environment(\.dismiss) private var dismiss
    @State private var linkAnchor = SharingPickerAnchor.Holder()
    @State private var cardAnchor = SharingPickerAnchor.Holder()
    /// The picker holds its delegate weakly.
    @State private var withoutPhotos = SharingWithoutPhotos()

    var body: some View {
        PaperSheet(String(localized: "Invite your partner", table: "Settings")) {
            HStack(spacing: 24) {
                Image(decorative: invitation.card, scale: InvitationCard.scale)
                    .resizable()
                    .frame(width: 210, height: 280)
                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
                VStack(alignment: .leading, spacing: 10) {
                    Text("The card shows no photo, no chapter name and not your name. Send it to your partner only: the first person to open it joins.", tableName: "Settings")
                        .accessibilityIdentifier("sharing.card")
                    Text("If your partner opens it on a Mac, send the link as well.", tableName: "Settings")
                }
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
            }
        } footer: {
            Button(String(localized: "Close")) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(String(localized: "Send link…", table: "Settings")) { send(invitation.link, from: linkAnchor) }
                .background(SharingPickerAnchor(holder: linkAnchor))
                .accessibilityIdentifier("sharing.card.link")
            Button(String(localized: "Send card…", table: "Settings")) {
                send(NSImage(cgImage: invitation.card, size: InvitationCard.size), from: cardAnchor)
            }
            .buttonStyle(.borderedProminent)
            .background(SharingPickerAnchor(holder: cardAnchor))
            .accessibilityIdentifier("sharing.card.send")
        }
        .frame(width: 520, height: 440)
    }

    private func send(_ item: Any, from anchor: SharingPickerAnchor.Holder) {
        guard let view = anchor.view else { return }
        let picker = NSSharingServicePicker(items: [item])
        picker.delegate = withoutPhotos
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
}

/// Leaves out "Add to Photos": the sender's Photos must not keep a picture of
/// the link. A service has no public name, so it is known by its title.
final class SharingWithoutPhotos: NSObject, NSSharingServicePickerDelegate {
    func sharingServicePicker(_ picker: NSSharingServicePicker, sharingServicesForItems items: [Any],
                              proposedSharingServices proposed: [NSSharingService]) -> [NSSharingService] {
        let photos: String? = NSSharingService(named: .addToIPhoto)?.title
        return proposed.filter { (service: NSSharingService) in service.title != photos }
    }
}
