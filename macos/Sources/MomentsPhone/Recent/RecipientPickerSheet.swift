import MomentsCore
import SwiftUI

/// Bottom recipient multi-select sheet: horizontal 60 pt avatar strip (couple,
/// circles, "+ New Circle"), quick rows (create circle, external share card,
/// save without sending), and dynamic terracotta CTA. The two ways to a new
/// circle show only while `NewCircleFlag` is on.
struct RecipientPickerSheet: View {
    @Binding var state: DailyQuickSendState
    /// Who will read the words saved on this photo without sending them.
    let audience: WordsAudience
    let avatarsByRecipient: [DailyRecipient: [Image]]
    let onCreateCircle: () -> Void; let onShareExternalCard: () -> Void
    let onConfirm: () -> Void; let onClose: () -> Void
    var offersNewCircle = NewCircleFlag.isEnabled

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 10) {
                    if offersNewCircle || !state.availableOptions.isEmpty {
                        stripHeader
                        avatarStrip
                    }
                    actionRows
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Divider().overlay(Paper.line)
                    PhoneActionButton(ctaLabel, kind: .prominent, size: .large, action: onConfirm)
                        .disabled(!(state.showsCheckmark || !state.selectedSharedOptions.isEmpty))
                        .accessibilityIdentifier("recipient.picker.confirm")
                        .padding(.horizontal, PhoneMetrics.screenInset)
                        .padding(.top, 8)
                        .padding(.bottom, 10)
                }
                .background(Paper.raised.opacity(0.94))
            }
            .navigationTitle(Text("Send to", tableName: "Recent"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close, action: onClose).accessibilityIdentifier("recipient.picker.close")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recipient.picker.sheet")
    }

    private var stripHeader: some View {
        HStack {
            Text("Recent circles · Multi-select", tableName: "Recent").font(.footnote).foregroundStyle(Paper.muted)
            Spacer(minLength: 8)
            if !state.showsCheckmark, !state.selectedSharedOptions.isEmpty {
                Text("\(state.selectedSharedOptions.count) selected", tableName: "Recent")
                    .font(.footnote.weight(.semibold)).foregroundStyle(Paper.accent).monospacedDigit()
                    .accessibilityIdentifier("recipient.picker.count")
            }
        }
    }

    private var avatarStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(state.availableOptions) { recipientTile($0) }
                if offersNewCircle { newCircleTile }
            }
            .padding(4)
        }
    }

    private func recipientTile(_ option: DailyRecipientOption) -> some View {
        let selected = state.isSelected(option.recipient), side = PhoneAvatar.Size.strip.side
        return Button { state.toggleRecipient(option.recipient) } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .bottomTrailing) {
                    ZStack {
                        Circle().fill(Paper.well)
                        DailyRecipientBadge(initials: option.avatarInitials, avatars: avatarsByRecipient[option.recipient] ?? [], side: option.memberCount > 1 ? 30 : side - 8, isCouple: option.kind == .couple)
                    }
                    .frame(width: side, height: side)
                    .overlay(Circle().strokeBorder(selected ? Paper.accent : Paper.ink.opacity(0.12), lineWidth: selected ? 2.5 : 0.5).padding(selected ? -2.5 : 0))
                    if selected {
                        Image(systemName: "checkmark.circle.fill").font(.subheadline.weight(.semibold)).foregroundStyle(Paper.accent).background(Circle().fill(Paper.raised)).accessibilityHidden(true)
                    }
                }
                Text(verbatim: option.name).font(.footnote.weight(selected ? .semibold : .regular)).foregroundStyle(selected ? Paper.accent : Paper.ink).lineLimit(1).frame(width: side + 8)
                Text(option.kind == .couple ? "Default" : (option.lastSentAt != nil ? "Last sent" : "Circle"), tableName: "Recent").font(.caption2).foregroundStyle(Paper.muted).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("recipient.picker.option.\(option.id)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var newCircleTile: some View {
        let side = PhoneAvatar.Size.strip.side
        return Button(action: onCreateCircle) {
            VStack(spacing: 6) {
                Circle().strokeBorder(Paper.muted.opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    .frame(width: side, height: side)
                    .overlay { Image(systemName: "plus").font(.headline).foregroundStyle(Paper.muted) }
                Text("New Circle", tableName: "Recent").font(.footnote).foregroundStyle(Paper.muted).lineLimit(1).frame(width: side + 8)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("recipient.picker.newCircle")
    }

    private var actionRows: some View {
        VStack(spacing: 0) {
            if offersNewCircle {
                actionRow(symbol: "person.badge.plus", title: String(localized: "New Circle or Invite Friends…", table: "Recent"), subtitle: String(localized: "Separate iCloud share; private chapters stay hidden", table: "Recent"), id: "recipient.picker.action.createCircle", action: onCreateCircle)
                Divider().overlay(Paper.line).padding(.leading, 48)
            }
            actionRow(symbol: "square.and.arrow.up", title: String(localized: "Share with Other Friends…", table: "Recent"), subtitle: String(localized: "Send to WeChat, Messages, or friends without Moments", table: "Recent"), id: "recipient.picker.action.systemShare", action: onShareExternalCard)
            Divider().overlay(Paper.line).padding(.leading, 48)
            actionRow(symbol: KeepWordsCopy.symbol(audience), title: KeepWordsCopy.action(audience), subtitle: KeepWordsCopy.explanation(audience), trailingCheck: state.showsCheckmark, id: "recipient.picker.action.onlyMe") {
                state.selectOnlyMe(); onConfirm()
            }
        }
        .phoneGroup()
    }

    private func actionRow(symbol: String, title: String, subtitle: String, trailingCheck: Bool = false, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.subheadline.weight(.medium)).foregroundStyle(Paper.ink).frame(width: 24).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title).font(.subheadline.weight(.medium)).foregroundStyle(Paper.ink)
                    Text(verbatim: subtitle).font(.caption).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: trailingCheck ? "checkmark" : "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(trailingCheck ? Paper.accent : Paper.muted).accessibilityHidden(true)
            }
            .padding(.horizontal, 14).padding(.vertical, 8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var ctaLabel: String {
        if state.showsCheckmark { return KeepWordsCopy.action(audience) }
        let names = state.selectedSharedOptions.map { String(format: String(localized: "“%@”", table: "Recent"), $0.name) }
        guard !names.isEmpty else { return String(localized: "Send to", table: "Recent") }
        return String(format: String(localized: "Send to %@", table: "Recent"), ListFormatter.localizedString(byJoining: names))
    }
}
