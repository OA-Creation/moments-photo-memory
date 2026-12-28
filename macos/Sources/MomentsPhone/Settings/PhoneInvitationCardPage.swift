// high-risk: sharing: where the invitation is sent from on the iPhone
import SwiftUI
import UIKit

/// Shows the card before it goes out, and the others to choose from. It stays
/// open after sending, so the plain link can follow in an app that took only
/// the picture.
struct PhoneInvitationCardPage: View {
    enum Outgoing: String, Identifiable {
        case card, link
        var id: String { rawValue }
    }

    let link: URL
    /// The first card, ready when the page opens.
    let card: CGImage
    @Environment(\.dismiss) private var dismiss
    @State private var outgoing: Outgoing?
    @State private var style: InvitationCardStyle = .first
    /// Drawn when another card than the first is chosen.
    @State private var chosenCard: CGImage?

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(spacing: 16) {
                    Image(decorative: shownCard, scale: InvitationCard.scale)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
                        .shadow(color: Paper.shadow.opacity(0.14), radius: 14, y: 6)
                        .frame(maxWidth: 255)
                        .frame(maxWidth: .infinity)
                    choices
                    VStack(alignment: .leading, spacing: 6) {
                        Text("The card shows none of your photos, no chapter name and not your name. Send it to your partner only: the first person to open it joins.", tableName: "Settings")
                            .accessibilityIdentifier("sharing.card")
                        Text("If your partner opens it on a Mac, send the link as well.", tableName: "Settings")
                    }
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
            PhoneCloudShareSheet(link: link, card: what == .card ? shownCard : nil) { _ in outgoing = nil }
        }
    }

    /// One row, scrolling to the edges of the screen.
    private var choices: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 2) {
                ForEach(InvitationCardStyle.allCases) { (other: InvitationCardStyle) in
                    InvitationCardChoice(style: other, isChosen: other == style, width: 66) { choose(other) }
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, PhoneMetrics.screenInset - 6, for: .scrollContent)
        .padding(.horizontal, -PhoneMetrics.screenInset)
    }

    private var shownCard: CGImage { chosenCard ?? card }

    /// The link stays the same. A card that cannot be drawn is not chosen.
    private func choose(_ other: InvitationCardStyle) {
        guard other != style, let made = InvitationCard.picture(for: link, style: other) else { return }
        chosenCard = made
        style = other
    }
}
