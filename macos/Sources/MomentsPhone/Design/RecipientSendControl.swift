import MomentsCore
import SwiftUI

/// Compact avatar badge used inside `RecipientSendControl` and `UndoSendBanner`:
/// draws real person faces when available or warm-paper palette initials.
struct DailyRecipientBadge: View {
    let initials: [String]; let avatars: [Image]; var side: CGFloat = 22; var isCouple: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let slots = min(2, max(1, max(avatars.count, initials.count)))
        let ring = colorScheme == .dark ? Paper.canvas.opacity(0.9) : Color.white.opacity(0.92)
        HStack(spacing: -side * 0.28) {
            ForEach(0..<slots, id: \.self) { index in
                Group {
                    if index < avatars.count {
                        avatars[index].resizable().scaledToFill()
                    } else {
                        let tone = isCouple ? (index == 0 ? Paper.accent : Paper.partner) : (index == 0 ? Paper.positive : Paper.partner)
                        ZStack {
                            tone
                            Text(verbatim: index < initials.count ? initials[index] : "")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                        }
                    }
                }
                .frame(width: side, height: side)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(ring, lineWidth: 1.5))
                .zIndex(Double(slots - index))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Ensures a completed long-press on `RecipientSendControl`'s terracotta send button
/// opens the recipient picker only and suppresses the trailing button tap on finger lift.
struct RecipientSendTapGate: Equatable, Sendable {
    private(set) var suppressNextTap = false

    mutating func noteLongPressTriggered() {
        suppressNextTap = true
    }

    mutating func shouldFireSendOnTap() -> Bool {
        if suppressNextTap {
            suppressNextTap = false
            return false
        }
        return true
    }
}

/// What saving without sending to Daily is called, which depends on who will
/// read the words. "Only me" is not said for now, for the reason given at
/// ``PhotoAudience/saysOnlyMe``: another device can have shared the chapter a
/// moment ago, and the words saved here then reach the other person.
enum KeepWordsCopy {
    static func pill(_ audience: WordsAudience, saysOnlyMe: Bool = PhotoAudience.saysOnlyMe) -> String {
        promisesPrivacy(audience, saysOnlyMe) ? String(localized: "Only me", table: "Recent") : String(localized: "Not in Daily", table: "Recent")
    }

    /// The picker's row and button, and the checkmark's VoiceOver label.
    static func action(_ audience: WordsAudience, saysOnlyMe: Bool = PhotoAudience.saysOnlyMe) -> String {
        promisesPrivacy(audience, saysOnlyMe)
            ? String(localized: "Save for Only Me", table: "Recent") : String(localized: "Keep with the photo", table: "Recent")
    }

    static func explanation(_ audience: WordsAudience, saysOnlyMe: Bool = PhotoAudience.saysOnlyMe) -> String {
        if promisesPrivacy(audience, saysOnlyMe) {
            return String(localized: "Keep in your own memories without sending", table: "Recent")
        }
        return audience == .bothOfUs
            ? String(localized: "You can both see it. Not sent to Daily.", table: "Recent") : String(localized: "Not sent to Daily", table: "Recent")
    }

    static func symbol(_ audience: WordsAudience, saysOnlyMe: Bool = PhotoAudience.saysOnlyMe) -> String {
        promisesPrivacy(audience, saysOnlyMe) ? "lock" : "photo"
    }

    /// Also decides whether the pill has a lock.
    static func promisesPrivacy(_ audience: WordsAudience, _ saysOnlyMe: Bool = PhotoAudience.saysOnlyMe) -> Bool {
        saysOnlyMe && audience == .onlyMe
    }
}

/// Top-right iOS 26 Liquid Glass quick-send control on `WritingPage`:
/// left recipient avatar pill (or up to 2 removable auto-preselect chips / `Only me` or `Not in Daily`)
/// paired with a 44×44 pt `.prominent` terracotta circle (`paperplane.fill` → `checkmark`).
struct RecipientSendControl: View {
    let mode: RecipientSendControlMode
    /// Who will read the words saved on this photo.
    let audience: WordsAudience
    var avatarsByRecipient: [DailyRecipient: [Image]] = [:]; var isSendEnabled: Bool = true
    let onOpenPicker: () -> Void; var onRemoveAutoChip: (DailyRecipient) -> Void = { _ in }; let onSend: () -> Void
    @State private var tapGate = RecipientSendTapGate()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsCheckmark: Bool { if case .onlyMe = mode { return true }; return false }

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                leftPills
                sendCircle
            }
        }
        .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: mode)
    }

    @ViewBuilder
    private var leftPills: some View {
        switch mode {
        case .onlyMe:
            pillButton(accessibilityID: "writing.recipient.pill", action: onOpenPicker) {
                HStack(spacing: 5) {
                    if KeepWordsCopy.promisesPrivacy(audience) {
                        Image(systemName: "lock.fill").font(.caption.weight(.semibold)).accessibilityHidden(true)
                    }
                    // Cut off, "Not in …" would say something else: the words shrink a little instead.
                    Text(verbatim: KeepWordsCopy.pill(audience)).lineLimit(1).minimumScaleFactor(0.6)
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            .accessibilityLabel(Text(verbatim: KeepWordsCopy.pill(audience)))
            .accessibilityHint(Text("Choose recipients", tableName: "Recent"))

        case .chooseRecipient:
            pillButton(accessibilityID: "writing.recipient.pill", action: onOpenPicker) {
                HStack(spacing: 5) {
                    Image(systemName: "person.2").font(.caption.weight(.semibold)).accessibilityHidden(true)
                    Text("Choose…", tableName: "Recent").lineLimit(1)
                    chevronIcon
                }
            }
            .accessibilityLabel(Text("Choose recipients", tableName: "Recent"))

        case .single(let option):
            pillButton(accessibilityID: "writing.recipient.pill", action: onOpenPicker) {
                HStack(spacing: 6) {
                    DailyRecipientBadge(initials: option.avatarInitials, avatars: avatarsByRecipient[option.recipient] ?? [], side: 22, isCouple: option.kind == .couple)
                    Text(verbatim: option.name).lineLimit(1).minimumScaleFactor(0.85)
                    chevronIcon
                }
            }
            .accessibilityLabel(Text(verbatim: option.name))
            .accessibilityHint(Text("Choose recipients", tableName: "Recent"))

        case .multiple(let options):
            let faces = options.prefix(2).compactMap { avatarsByRecipient[$0.recipient]?.first }
            let letters = options.prefix(2).compactMap { $0.avatarInitials.first ?? String($0.name.prefix(1)) }
            pillButton(accessibilityID: "writing.recipient.pill", action: onOpenPicker) {
                HStack(spacing: 6) {
                    DailyRecipientBadge(initials: letters, avatars: faces, side: 22)
                    Text("\(options.count) circles", tableName: "Recent").lineLimit(1).monospacedDigit()
                    chevronIcon
                }
            }
            .accessibilityLabel(Text("\(options.count) circles", tableName: "Recent"))
            .accessibilityHint(Text("Choose recipients", tableName: "Recent"))

        case .autoPreselectChips(let options):
            ForEach(options) { option in autoChip(for: option) }
        }
    }

    private func autoChip(for option: DailyRecipientOption) -> some View {
        HStack(spacing: 5) {
            Button(action: onOpenPicker) {
                HStack(spacing: 5) {
                    DailyRecipientBadge(initials: Array(option.avatarInitials.prefix(1)), avatars: Array((avatarsByRecipient[option.recipient] ?? []).prefix(1)), side: 20, isCouple: option.kind == .couple)
                    Text(verbatim: option.name).lineLimit(1).minimumScaleFactor(0.85)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("writing.recipient.chip.\(option.id)")

            Button { onRemoveAutoChip(option.recipient) } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .frame(minWidth: 28, minHeight: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Remove \(option.name)", tableName: "Recent"))
            .accessibilityIdentifier("writing.recipient.chip.remove.\(option.id)")
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(Color.white)
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .frame(minHeight: PhoneMetrics.chip + 4)
        .glassEffect(PhoneGlass.onPhoto.glass(interactive: true), in: Capsule())
    }

    private func pillButton<Label: View>(accessibilityID: String, action: @escaping () -> Void, @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            label()
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 10)
                .frame(minHeight: PhoneMetrics.chip + 4)
        }
        .buttonStyle(.glass(PhoneGlass.onPhoto.glass(interactive: true)))
        .buttonBorderShape(.capsule)
        .accessibilityIdentifier(accessibilityID)
    }

    private var sendCircle: some View {
        Button {
            if tapGate.shouldFireSendOnTap() {
                onSend()
            }
        } label: {
            Image(systemName: showsCheckmark ? "checkmark" : "paperplane.fill")
                .imageScale(.large)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.white)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .frame(minWidth: 28, minHeight: 28)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .accessibilityHidden(true)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.circle)
        .tint(PhoneGlass.accentFill)
        .disabled(!isSendEnabled)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                tapGate.noteLongPressTriggered()
                onOpenPicker()
            }
        )
        .accessibilityLabel(showsCheckmark ? Text(verbatim: KeepWordsCopy.action(audience)) : Text("Send daily photo", tableName: "Recent"))
        .accessibilityIdentifier("writing.recipient.send")
    }

    private var chevronIcon: some View {
        Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).opacity(0.8).accessibilityHidden(true)
    }
}
