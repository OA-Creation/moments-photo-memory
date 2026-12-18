import MomentsCore
import SwiftUI

/// Floating warm-paper glass 5-second undo bar shown above the tab bar after
/// sending a daily photo. Zero bytes leave the device while this bar counts down.
struct UndoSendBanner: View {
    enum SubtitleKind: Equatable, Sendable {
        case countdown(Int)
        case rejected
        case none
    }

    static func subtitleKind(for state: UndoSendBannerState) -> SubtitleKind {
        if state.undoRejected { return .rejected }
        if state.canUndo, state.displayCountdownSeconds > 0 { return .countdown(state.displayCountdownSeconds) }
        return .none
    }

    let state: UndoSendBannerState
    var avatars: [Image] = []
    let onUndo: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous)
        let subtitle = Self.subtitleKind(for: state)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                DailyRecipientBadge(initials: state.avatarInitials, avatars: avatars, side: 28, isCouple: state.recipientNames.count == 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Sent to \(formattedRecipientList)", tableName: "Recent")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Paper.ink)
                        .lineLimit(1)
                    switch subtitle {
                    case .rejected:
                        Text("Already sending — could not undo", tableName: "Recent")
                            .font(.footnote)
                            .foregroundStyle(Paper.accent)
                            .lineLimit(2)
                    case .countdown(let seconds):
                        Text("Undo within \(seconds) s to stop notifications", tableName: "Recent")
                            .font(.footnote)
                            .foregroundStyle(Paper.muted)
                            .monospacedDigit()
                            .lineLimit(2)
                    case .none:
                        EmptyView()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if state.canUndo, case .countdown = subtitle {
                    Button(action: onUndo) {
                        Text("Undo Send", tableName: "Recent")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Paper.accent)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 34)
                            .background(Paper.well, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("daily.undo.button")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if state.canUndo {
                GeometryReader { proxy in
                    Rectangle()
                        .fill(Paper.accent)
                        .frame(width: max(0, proxy.size.width * state.progress), height: 2.5)
                        .animation(reduceMotion ? nil : .linear(duration: 0.12), value: state.progress)
                }
                .frame(height: 2.5)
                .accessibilityHidden(true)
            }
        }
        .clipShape(shape)
        .glassEffect(.regular.tint(Paper.raised.opacity(0.86)), in: shape)
        .shadow(color: Paper.shadow.opacity(0.14), radius: 12, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("daily.undo.banner")
    }

    private var formattedRecipientList: String {
        let quoted = state.recipientNames.map { String(format: String(localized: "“%@”", table: "Recent"), $0) }
        guard !quoted.isEmpty else {
            return String(format: String(localized: "“%@”", table: "Recent"), String(localized: "Us", table: "Recent"))
        }
        return ListFormatter.localizedString(byJoining: quoted)
    }
}
