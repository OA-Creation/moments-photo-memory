// high-risk: sharing: where the invitation is sent from on the iPhone
import SwiftUI
import UIKit

/// Shows the card before it goes out. It stays open after sending, so the
/// plain link can follow in an app that took only the picture.
struct PhoneInvitationCardPage: View {
    enum Outgoing: String, Identifiable {
        case card, link
        var id: String { rawValue }
    }

    let link: URL
    let card: CGImage
    @Environment(\.dismiss) private var dismiss
    @State private var outgoing: Outgoing?

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(spacing: 16) {
                    Image(decorative: card, scale: InvitationCard.scale)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
                        .shadow(color: Paper.shadow.opacity(0.14), radius: 14, y: 6)
                        .frame(maxWidth: 270)
                        .frame(maxWidth: .infinity)
                    Text("The card shows no photo, no chapter name and not your name. Send it to your partner only: the first person to open it joins.", tableName: "Settings")
                        .font(.footnote)
                        .foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("sharing.card")
                    PhoneActionButton(String(localized: "Send card…", table: "Settings")) { outgoing = .card }
                        .accessibilityIdentifier("sharing.card.send")
                    PhoneActionButton(String(localized: "Send link…", table: "Settings"), kind: .plain) { outgoing = .link }
                        .accessibilityIdentifier("sharing.card.link")
                }
            }
            .navigationTitle(Text("Invite your partner", tableName: "Settings"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                        .accessibilityIdentifier("sharing.card.close")
                }
            }
        }
        .phoneSheetFillsScreen()
        .sheet(item: $outgoing) { (what: Outgoing) in
            PhoneCloudShareSheet(link: link, card: what == .card ? card : nil) { _ in outgoing = nil }
        }
    }
}
