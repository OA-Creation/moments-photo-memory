import MomentsCore
import SwiftUI

/// Centralized policy, show conditions, and static localized copy for iPhone
/// couple rituals on memories (`P-Couple-A` CA3, `#20`: 5 heart stamps +
/// "Reveal together" toggle and warm-paper frosted blind-box veil).
enum PhoneCoupleRitualPolicy {
    static let ritualPolicy = CoupleRitualPolicy.default
    static var isEnabled: Bool { CoupleRitualsFlag.isEnabled }

    static func stampLabel(_ kind: MemoryStampKind) -> String {
        switch kind {
        case .love: String(localized: "Loved", table: "MainWindow")
        case .laughed: String(localized: "Made me smile", table: "MainWindow")
        case .hug: String(localized: "Warm hug", table: "MainWindow")
        case .iRememberToo: String(localized: "I remember too", table: "MainWindow")
        case .wantToGoAgain: String(localized: "Let’s go back", table: "MainWindow")
        }
    }

    static var answerBlindBoxPrompt: String { String(localized: "Write your memory, then open together…", table: "MainWindow") }

    static func isPartnerSharingPhoto(sharing: SyncStatusFacts.Sharing, photoTripID: String?, sharedChapterIDs: Set<String>?) -> Bool {
        guard sharing == .joined || sharing == .invited else { return false }
        if let sharedChapterIDs { return photoTripID.map(sharedChapterIDs.contains) ?? false }
        return true
    }

    /// Opt-in "Reveal together" toggle appears ONLY when the flag is on, writing a
    /// brand-new own memory (never for partner or existing own memories), a partner
    /// is sharing, and the partner has not written yet on this photo.
    static func showsRevealTogetherToggle(
        isWritingOwnMemory: Bool, hasExistingOwnMemory: Bool, hasPartnerMemory: Bool,
        isPartnerSharing: Bool, enabled: Bool = isEnabled
    ) -> Bool {
        enabled && isWritingOwnMemory && isPartnerSharing && !hasExistingOwnMemory && !hasPartnerMemory
    }

    static func isAnsweringBlindBox(for photo: TimelineItemSnapshot, savedOwnMemoryText: String?, enabled: Bool = isEnabled) -> Bool {
        guard enabled else { return false }
        let own = normalizedText(savedOwnMemoryText) ?? savedOwnSnippet(in: photo)?.text
        return photo.memories.contains { !$0.isOwn && BlindBoxVisibility.shouldMaskPartner(
            partnerText: $0.text, partnerSealed: $0.isSealedUntilBothWritten, ownText: own, surface: .detail, enabled: true, policy: ritualPolicy
        ) }
    }

    static func showsOpenedTogetherBadge(for photo: TimelineItemSnapshot, savedOwnMemoryText: String? = nil, ownMemoryIsSealed: Bool = false, enabled: Bool = isEnabled) -> Bool {
        guard enabled else { return false }
        let ownSnippet = savedOwnSnippet(in: photo)
        let ownText = normalizedText(savedOwnMemoryText) ?? ownSnippet?.text
        let ownSealed = ownMemoryIsSealed || (ownSnippet?.isSealedUntilBothWritten ?? false)
        return photo.memories.contains { !$0.isOwn && BlindBoxRules.showsOpenedTogetherBadge(for: BlindBoxRules.evaluate(
            BlindBoxInput(ownText: ownText, partnerText: $0.text, ownSealed: ownSealed, partnerSealed: $0.isSealedUntilBothWritten)
        )) }
    }

    static func isWaitingForPartner(for photo: TimelineItemSnapshot, savedOwnMemoryText: String? = nil, ownMemoryIsSealed: Bool = false, enabled: Bool = isEnabled) -> Bool {
        guard enabled else { return false }
        let ownSnippet = savedOwnSnippet(in: photo)
        let ownText = normalizedText(savedOwnMemoryText) ?? ownSnippet?.text
        let ownSealed = ownMemoryIsSealed || (ownSnippet?.isSealedUntilBothWritten ?? false)
        let partnerText = photo.memories.first { !$0.isOwn && normalizedText($0.text) != nil }?.text
        return BlindBoxRules.evaluate(BlindBoxInput(ownText: ownText, partnerText: partnerText, ownSealed: ownSealed, partnerSealed: false)) == .waitingForPartner
    }

    static func hasPartnerWrittenMemory(in photo: TimelineItemSnapshot) -> Bool { photo.memories.contains { !$0.isOwn && normalizedText($0.text) != nil } }
    private static func savedOwnSnippet(in photo: TimelineItemSnapshot) -> TimelineMemorySnippet? { photo.memories.last { $0.isOwn && normalizedText($0.text) != nil } }
    private static func normalizedText(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// Resolved per-photo couple-ritual display flags for `WritingPage`.
struct PhoneWritingRitualState: Equatable, Sendable {
    var isAnsweringBlindBox = false; var showsRevealTogetherToggle = false; var showsOpenedTogether = false; var isWaitingForPartner = false
    static let disabled = PhoneWritingRitualState()

    @MainActor
    static func resolve(
        photo: TimelineItemSnapshot, writingTargetID: String, actions: PhoneActions,
        sharing: SyncStatusFacts.Sharing, sharedChapterIDs: Set<String>?, enabled: Bool = PhoneCoupleRitualPolicy.isEnabled
    ) -> PhoneWritingRitualState {
        guard enabled else { return .disabled }
        let savedOwn = actions.savedOwnMemoryText(for: writingTargetID), ownSealed = actions.isOwnMemorySealed(for: writingTargetID)
        let partnerSharing = PhoneCoupleRitualPolicy.isPartnerSharingPhoto(sharing: sharing, photoTripID: photo.tripID, sharedChapterIDs: sharedChapterIDs)
        return PhoneWritingRitualState(
            isAnsweringBlindBox: PhoneCoupleRitualPolicy.isAnsweringBlindBox(for: photo, savedOwnMemoryText: savedOwn, enabled: true),
            showsRevealTogetherToggle: PhoneCoupleRitualPolicy.showsRevealTogetherToggle(
                isWritingOwnMemory: true, hasExistingOwnMemory: !actions.isNewMemorySitting(for: writingTargetID),
                hasPartnerMemory: PhoneCoupleRitualPolicy.hasPartnerWrittenMemory(in: photo), isPartnerSharing: partnerSharing, enabled: true
            ),
            showsOpenedTogether: PhoneCoupleRitualPolicy.showsOpenedTogetherBadge(for: photo, savedOwnMemoryText: savedOwn, ownMemoryIsSealed: ownSealed, enabled: true),
            isWaitingForPartner: PhoneCoupleRitualPolicy.isWaitingForPartner(for: photo, savedOwnMemoryText: savedOwn, ownMemoryIsSealed: ownSealed, enabled: true)
        )
    }
}

private struct PhoneStampFlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW: CGFloat = {
            guard let w = proposal.width, w.isFinite, w > 0 else { return .infinity }
            return w
        }()
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, usedW: CGFloat = 0
        for view in subviews {
            let s = view.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxW { x = 0; y += rowH + spacing; rowH = 0 }
            usedW = max(usedW, x + s.width)
            x += s.width + spacing; rowH = max(rowH, s.height)
        }
        return CGSize(width: maxW.isFinite ? maxW : usedW, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let limit = bounds.width > 0 ? bounds.maxX : .infinity
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for view in subviews {
            let s = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > limit { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; rowH = max(rowH, s.height)
        }
    }
}

/// Dashed warm-paper stamp capsule shared by applied stamps and partner badges.
struct PhoneMemoryStampPill: View {
    let kind: MemoryStampKind; let tone: Color; var authorPrefix: String? = nil
    var body: some View {
        HStack(spacing: 4) {
            if let authorPrefix, !authorPrefix.isEmpty { Text(verbatim: "\(authorPrefix) ·") }
            Image(systemName: kind.defaultSymbolName).font(.caption2).accessibilityHidden(true)
            Text(PhoneCoupleRitualPolicy.stampLabel(kind))
        }
        .font(.caption.weight(.medium)).foregroundStyle(tone).lineLimit(1)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(tone.opacity(0.09), in: Capsule())
        .overlay(Capsule().strokeBorder(tone.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
    }
}

/// Interactive five-stamp row & collapsible tray shown under an unmasked partner memory.
struct PhonePartnerMemoryStampsView: View {
    @Environment(PhoneActions.self) private var actions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let memoryID: String
    @State private var isTrayOpen = false

    var body: some View {
        let myStamp = actions.myStamp(for: memoryID)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                if let myStamp {
                    CompactInlineHitArea(visualMinHeight: PhoneMetrics.smallChip, alignment: .leading) {
                        PhoneMemoryStampPill(kind: myStamp, tone: Paper.accent)
                    } control: {
                        Button { toggleTray() } label: { PhoneMemoryStampPill(kind: myStamp, tone: Paper.accent).frame(minHeight: PhoneMetrics.control).contentShape(Rectangle()) }
                            .buttonStyle(.plain).accessibilityLabel(PhoneCoupleRitualPolicy.stampLabel(myStamp))
                            .accessibilityValue(String(localized: "Stamped", table: "MainWindow"))
                            .accessibilityIdentifier("memory.stamps.applied.me.\(memoryID)")
                    }
                }
                Spacer(minLength: 4)
                CompactInlineHitArea(visualMinHeight: PhoneMetrics.smallChip, alignment: .trailing) { triggerLabel(hasStamp: myStamp != nil) } control: {
                    Button { toggleTray() } label: { triggerLabel(hasStamp: myStamp != nil).frame(minHeight: PhoneMetrics.control).contentShape(Rectangle()) }
                        .buttonStyle(.plain).accessibilityLabel(String(localized: "Leave a stamp", table: "MainWindow"))
                        .accessibilityIdentifier("memory.stamps.trigger.\(memoryID)")
                }
            }
            if isTrayOpen {
                PhoneStampFlowLayout(spacing: 6) {
                    ForEach(MemoryStampRules.availableKinds(policy: PhoneCoupleRitualPolicy.ritualPolicy)) { kind in
                        let selected = myStamp == kind
                        Button { toggleStamp(kind) } label: {
                            HStack(spacing: 4) { Image(systemName: kind.defaultSymbolName).font(.caption2).accessibilityHidden(true); Text(PhoneCoupleRitualPolicy.stampLabel(kind)) }
                                .font(.caption.weight(selected ? .medium : .regular)).foregroundStyle(selected ? Paper.accent : Paper.ink).lineLimit(1)
                                .padding(.horizontal, 10).padding(.vertical, 6).frame(minHeight: PhoneMetrics.chip)
                                .background(selected ? Paper.accent.opacity(0.10) : Paper.raised, in: Capsule())
                                .overlay(Capsule().strokeBorder(selected ? Paper.accent.opacity(0.45) : Paper.muted.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: selected ? [3, 2] : [])))
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("memory.stamps.option.\(memoryID).\(kind.rawValue)")
                    }
                }
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
                .accessibilityElement(children: .contain).accessibilityIdentifier("memory.stamps.tray.\(memoryID)").transition(.opacity)
            }
        }.padding(.top, 2)
    }

    private func triggerLabel(hasStamp: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "plus").font(.caption2.weight(.semibold)).accessibilityHidden(true)
            Text(hasStamp ? String(localized: "Stamp", table: "MainWindow") : String(localized: "Leave a stamp", table: "MainWindow"))
        }
        .font(.caption).foregroundStyle(Paper.muted).lineLimit(1)
        .padding(.horizontal, 10).padding(.vertical, 4).background(Paper.well, in: Capsule())
    }

    private func toggleTray() { withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { isTrayOpen.toggle() } }

    private func toggleStamp(_ kind: MemoryStampKind) {
        let next = actions.toggleMyStamp(kind, on: memoryID)
        PaperAnnouncement.post(next.map(PhoneCoupleRitualPolicy.stampLabel) ?? String(localized: "Remove stamp", table: "MainWindow"))
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { isTrayOpen = false }
    }
}

/// Partner's quiet muted-plum dashed stamp badge beside this person's own memory byline.
struct PhoneOwnMemoryPartnerStampBadge: View {
    @Environment(PhoneActions.self) private var actions
    let memoryID: String; let partnerName: String
    var body: some View {
        if let kind = actions.partnerStamp(for: memoryID) {
            PhoneMemoryStampPill(kind: kind, tone: Paper.partner, authorPrefix: partnerName)
                .accessibilityElement(children: .combine).accessibilityIdentifier("memory.stamps.applied.partner.\(memoryID)")
        }
    }
}

/// Warm-paper frosted blind-box veil for a sealed partner memory (zero partner text passed in).
struct PhoneBlindBoxVeilCard: View {
    let partnerName: String; let placeholderText: String; let accessibilityID: String
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        let title = String(localized: "\(partnerName) has written this moment", table: "MainWindow")
        ZStack {
            VStack(alignment: .leading, spacing: 6) {
                Capsule().fill(Paper.muted.opacity(0.22)).frame(height: 8)
                Capsule().fill(Paper.muted.opacity(0.18)).frame(maxWidth: .infinity).frame(height: 8).padding(.trailing, 24)
                Capsule().fill(Paper.muted.opacity(0.14)).frame(width: 120, height: 8)
            }.blur(radius: 3).padding(14).accessibilityHidden(true)
            VStack(spacing: 4) {
                Text(verbatim: title).font(.subheadline.weight(.medium)).foregroundStyle(Paper.ink).multilineTextAlignment(.center)
                Text(String(localized: "Write your own memory so both open together.", table: "MainWindow")).font(.caption).foregroundStyle(Paper.muted).multilineTextAlignment(.center)
            }.padding(.horizontal, 14).padding(.vertical, 12).frame(maxWidth: .infinity).background(Paper.raised.opacity(0.86), in: shape)
        }
        .background(Paper.well, in: shape)
        .overlay(shape.strokeBorder(Paper.muted.opacity(0.28), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .accessibilityElement(children: .ignore).accessibilityLabel("\(title). \(placeholderText)").accessibilityIdentifier(accessibilityID)
    }
}

struct PhoneOpenedTogetherBadge: View {
    let itemID: String
    var body: some View {
        HStack(spacing: 4) { Image(systemName: "sparkles").font(.caption2).accessibilityHidden(true); Text(String(localized: "Opened together", table: "MainWindow")) }
            .font(.caption.weight(.medium)).foregroundStyle(Paper.positive).fixedSize()
            .accessibilityElement(children: .combine).accessibilityIdentifier("memory.blindbox.opened.\(itemID)")
    }
}

struct PhoneWaitingForPartnerLabel: View {
    let itemID: String
    var body: some View {
        HStack(spacing: 4) { Image(systemName: "envelope").font(.caption2).accessibilityHidden(true); Text(String(localized: "Waiting for partner", table: "MainWindow")) }
            .font(.caption).foregroundStyle(Paper.muted)
            .accessibilityElement(children: .combine).accessibilityIdentifier("memory.blindbox.waiting.\(itemID)")
    }
}

/// Opt-in "Reveal together" capsule toggle for brand-new own memories when sharing with a partner.
struct PhoneRevealTogetherToggleRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let photoID: String; let isOn: Bool; let onToggle: () -> Void
    var body: some View {
        let labelText = isOn ? String(localized: "Reveal together · On", table: "MainWindow") : String(localized: "Reveal together", table: "MainWindow")
        VStack(alignment: .leading, spacing: 4) {
            CompactInlineHitArea(visualMinHeight: PhoneMetrics.chip, alignment: .leading) { toggleCapsule(labelText) } control: {
                Button { withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { onToggle() } } label: {
                    toggleCapsule(labelText).frame(minHeight: PhoneMetrics.control).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityAddTraits(isOn ? .isSelected : []).accessibilityValue(labelText)
                .accessibilityIdentifier("memory.blindbox.toggle.\(photoID)")
            }
            if isOn {
                Text(String(localized: "Softly veiled until your partner writes too, then both open together.", table: "MainWindow"))
                    .font(.caption).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("memory.blindbox.hint.\(photoID)")
            }
        }
    }

    private func toggleCapsule(_ labelText: String) -> some View {
        HStack(spacing: 5) { Image(systemName: isOn ? "envelope.fill" : "envelope").font(.caption2).accessibilityHidden(true); Text(verbatim: labelText) }
            .font(.caption.weight(isOn ? .medium : .regular)).foregroundStyle(isOn ? Paper.accent : Paper.muted)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(isOn ? Paper.accent.opacity(0.10) : Paper.well, in: Capsule())
            .overlay(Capsule().strokeBorder(isOn ? Paper.accent.opacity(0.42) : Paper.muted.opacity(0.18), lineWidth: 1))
    }
}

struct PhoneRevealTogetherOpenButton: View {
    let photoID: String; let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label(String(localized: "Save & Open Together", table: "MainWindow"), systemImage: "sparkles")
                .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).tint(Paper.accent).controlSize(.regular)
        .accessibilityIdentifier("memory.blindbox.openButton.\(photoID)")
    }
}
