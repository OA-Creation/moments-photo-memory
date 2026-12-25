// high-risk: sharing: where the invitation is sent from on the Mac
import AppKit
import SwiftUI

/// A made invitation, held only while its sheet is open.
struct InvitationToSend: Identifiable {
    let id = UUID()
    let link: URL
    let card: CGImage
}

/// Shows the card before it goes out. It stays open after sending, so the
/// plain link can follow in an app that took only the picture.
struct InvitationCardSheet: View {
    let invitation: InvitationToSend
    @Environment(\.dismiss) private var dismiss
    @State private var linkAnchor = SharingPickerAnchor.Holder()
    @State private var cardAnchor = SharingPickerAnchor.Holder()

    var body: some View {
        PaperSheet(String(localized: "Invite your partner", table: "Settings")) {
            HStack(spacing: 24) {
                Image(decorative: invitation.card, scale: InvitationCard.scale)
                    .resizable()
                    .frame(width: 210, height: 280)
                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
                Text("The card shows no photo, no chapter name and not your name. Send it to your partner only: the first person to open it joins.", tableName: "Settings")
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sharing.card")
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
        NSSharingServicePicker(items: [item]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
}
