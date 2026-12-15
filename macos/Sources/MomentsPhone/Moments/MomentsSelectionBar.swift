import MomentsCore
import SwiftUI
import UIKit

/// Floating Liquid Glass batch action bar shown at the bottom of the Moments
/// grid while selecting (1:1 Apple Photos iOS 26/27 layout: round Share button
/// on the left, central "Show Selected (N)" capsule, round Favorite button on
/// the right).
struct MomentsSelectionBar: View {
    let selectedCount: Int
    let showSelectedOnly: Bool
    let targetFavorite: Bool
    let isPreparingShare: Bool
    let onShare: () -> Void
    let onToggleShowSelected: () -> Void
    let onToggleFavorite: () -> Void

    /// Space reserved below the grid so the last row clears the floating bar.
    static let reservedHeight: CGFloat = 76

    var body: some View {
        let hasSelection: Bool = selectedCount > 0
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                PhoneGlassButton(
                    "Share",
                    symbol: "square.and.arrow.up",
                    glass: .regular,
                    iconOnly: true,
                    action: onShare
                )
                .disabled(!hasSelection || isPreparingShare)
                .opacity(hasSelection && !isPreparingShare ? 1 : 0.4)
                .accessibilityIdentifier("moments.select.share")

                centralPill(hasSelection: hasSelection)

                PhoneGlassButton(
                    targetFavorite ? "Favorite" : "Unfavorite",
                    symbol: targetFavorite ? "heart" : "heart.fill",
                    glass: hasSelection && !targetFavorite ? .prominent : .regular,
                    iconOnly: true,
                    action: onToggleFavorite
                )
                .disabled(!hasSelection)
                .opacity(hasSelection ? 1 : 0.4)
                .accessibilityIdentifier("moments.select.favorite")
            }
        }
        .padding(.horizontal, PhoneMetrics.screenInset)
        .padding(.bottom, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("moments.select.bar")
    }

    @ViewBuilder
    private func centralPill(hasSelection: Bool) -> some View {
        let title: String = hasSelection
            ? (showSelectedOnly
                ? String(localized: "Show All (\(selectedCount))")
                : String(localized: "Show Selected (\(selectedCount))"))
            : String(localized: "Select photos")
        let glass: PhoneGlass = (hasSelection && showSelectedOnly) ? .prominent : .regular

        Button(action: onToggleShowSelected) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(glass.foreground)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(glass.glass(interactive: hasSelection), in: Capsule())
        .disabled(!hasSelection)
        .opacity(hasSelection ? 1 : 0.55)
        .accessibilityLabel(title)
        .accessibilityAddTraits(showSelectedOnly ? .isSelected : [])
        .accessibilityIdentifier("moments.select.showSelected")
    }
}

/// Payload for presenting the native iOS share sheet for selected photos.
struct MomentsSharePayload: Identifiable {
    let id = UUID()
    let images: [UIImage]
}

/// System `UIActivityViewController` bridge for sharing selected photos.
struct MomentsShareActivityBridge: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
