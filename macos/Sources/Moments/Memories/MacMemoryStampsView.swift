import MomentsCore
import Observation
import SwiftData
import SwiftUI

/// Centralized policy, show conditions, and static localized copy for Mac couple
/// rituals on memories (`#20`: 5 heart stamps + "Reveal together" blind-box veil).
enum MacCoupleRitualPolicy {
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

    static func blindBoxMaskText(for reason: RitualMaskReason) -> String {
        switch reason {
        case .blindBoxWaitingForViewer, .timeCapsuleSealed, .timeCapsuleReadyToOpen:
            String(localized: "Already written — yours and theirs open together", table: "MainWindow")
        }
    }

    /// Evaluates blind-box state strictly from saved SwiftData `Memory.text` (never a live draft).
    static func blindBoxState(own: Memory?, partner: Memory) -> BlindBoxState {
        BlindBoxRules.evaluate(BlindBoxInput(
            ownText: own?.text, partnerText: partner.text,
            ownSealed: own?.isSealedUntilBothWritten ?? false, partnerSealed: partner.isSealedUntilBothWritten
        ))
    }

    static func shouldMaskPartner(_ partner: Memory, own: Memory?, surface: MemoryDisplaySurface, enabled: Bool = isEnabled) -> Bool {
        guard enabled, !partner.isOwn else { return false }
        return BlindBoxRules.shouldMaskPartnerText(state: blindBoxState(own: own, partner: partner), surface: surface, policy: ritualPolicy)
    }

    static func isAnsweringBlindBox(own: Memory?, others: [Memory], enabled: Bool = isEnabled) -> Bool {
        enabled && others.contains { shouldMaskPartner($0, own: own, surface: .detail, enabled: true) }
    }

    static func showsOpenedTogetherBadge(own: Memory?, others: [Memory], enabled: Bool = isEnabled) -> Bool {
        enabled && others.contains { !$0.isOwn && BlindBoxRules.showsOpenedTogetherBadge(for: blindBoxState(own: own, partner: $0)) }
    }

    static func showsRevealTogetherToggle(own: Memory?, others: [Memory], enabled: Bool = isEnabled) -> Bool {
        enabled && !others.contains { !$0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

/// Pending "Reveal together" toggle for photos whose own `Memory` row has not been inserted yet.
@MainActor @Observable
final class CoupleRitualDraftState {
    static let shared = CoupleRitualDraftState()
    var pendingSealedItemIDs: Set<String> = []

    func isSealed(itemID: String, ownMemory: Memory?) -> Bool {
        ownMemory?.isSealedUntilBothWritten ?? pendingSealedItemIDs.contains(itemID)
    }

    func setSealed(_ sealed: Bool, itemID: String, ownMemory: Memory?, context: ModelContext) {
        if let ownMemory {
            ownMemory.sealedUntilBothWritten = sealed ? true : nil
            ownMemory.updatedAt = .edited(after: ownMemory.updatedAt)
            ownMemory.updatedBy = MomentsAccount.localID
            pendingSealedItemIDs.remove(itemID)
            context.saveOrReport()
        } else if sealed {
            pendingSealedItemIDs.insert(itemID)
        } else {
            pendingSealedItemIDs.remove(itemID)
        }
    }

    func consumePendingSeal(for itemID: String) -> Bool { pendingSealedItemIDs.remove(itemID) != nil }
    func clearPendingSeal(for itemID: String) { pendingSealedItemIDs.remove(itemID) }
}

/// SwiftData read/write bridge for `MemoryStamp` backed by `MomentsCore.MemoryStampRules`.
@MainActor
enum MemoryStampStore {
    static func normalizedEntries(from rows: [MemoryStamp]) -> [MemoryStampEntry] {
        let entries = rows.compactMap { row -> MemoryStampEntry? in
            guard let kind = row.stampKind else { return nil }
            return MemoryStampEntry(author: AuthorNames.isLocal(row.accountID) ? .me : .partner, kind: kind, stampedAt: row.changedAt)
        }
        return MemoryStampRules.normalize(entries, policy: MacCoupleRitualPolicy.ritualPolicy)
    }

    static func myStamp(in rows: [MemoryStamp]) -> MemoryStampKind? { normalizedEntries(from: rows).first { $0.author == .me }?.kind }
    static func partnerStamp(in rows: [MemoryStamp]) -> MemoryStampKind? { normalizedEntries(from: rows).first { $0.author == .partner }?.kind }

    /// Toggles the local user's stamp on `memoryID` (soft-clears `stampKindRaw = nil` on repeat tap,
    /// leaves partner stamps intact, never sends a notification).
    @discardableResult
    static func toggleMyStamp(_ kind: MemoryStampKind, on memoryID: String, in context: ModelContext, now: Date = .now) -> MemoryStampKind? {
        let target = memoryID
        let rows = (try? context.fetch(FetchDescriptor<MemoryStamp>(predicate: #Predicate { $0.memoryID == target }))) ?? []
        let nextKind = MemoryStampRules.toggle(
            kind, by: .me, in: normalizedEntries(from: rows), at: now, policy: MacCoupleRitualPolicy.ritualPolicy
        ).first { $0.author == .me }?.kind
        if let existing = try? MemoryStamp.lookup(memoryID: memoryID, accountID: MomentsAccount.localID, in: context) {
            existing.stampKind = nextKind
            existing.changedAt = .edited(after: existing.changedAt, now: now)
        } else if let nextKind {
            context.insert(MemoryStamp(memoryID: memoryID, accountID: MomentsAccount.localID, stampKindRaw: nextKind.rawValue, changedAt: now))
        }
        context.saveOrReport()
        return nextKind
    }
}

/// Dashed warm-paper stamp pill shared by applied stamps and partner badges.
struct MacMemoryStampPill: View {
    let kind: MemoryStampKind
    let tone: Color
    var authorPrefix: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let authorPrefix, !authorPrefix.isEmpty { Text(verbatim: "\(authorPrefix) ·") }
            Image(systemName: kind.defaultSymbolName).font(.caption2).accessibilityHidden(true)
            Text(MacCoupleRitualPolicy.stampLabel(kind))
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(tone)
        .lineLimit(1)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tone.opacity(0.09), in: Capsule())
        .overlay(Capsule().strokeBorder(tone.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
    }
}

/// Interactive five-stamp row shown under a visible partner memory in `PhotoInfoPanel`.
struct MacPartnerMemoryStampsView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let memoryID: String
    @Query private var stamps: [MemoryStamp]
    @State private var isTrayOpen = false

    init(memoryID: String) {
        self.memoryID = memoryID
        let target = memoryID
        _stamps = Query(filter: #Predicate<MemoryStamp> { $0.memoryID == target }, sort: \MemoryStamp.changedAt)
    }

    var body: some View {
        let myStamp = MemoryStampStore.myStamp(in: stamps)
        VStack(alignment: .leading, spacing: 6) {
            FlowLayout(spacing: 6) {
                if let myStamp {
                    Button { toggleTray() } label: { MacMemoryStampPill(kind: myStamp, tone: Paper.accent) }
                        .buttonStyle(.plain)
                        .help(String(localized: "Leave a stamp", table: "MainWindow"))
                        .accessibilityLabel(MacCoupleRitualPolicy.stampLabel(myStamp))
                        .accessibilityValue(String(localized: "Stamped", table: "MainWindow"))
                        .accessibilityIdentifier("memory.stamps.applied.me.\(memoryID)")
                }
                Button { toggleTray() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                        Text(myStamp == nil ? String(localized: "Leave a stamp", table: "MainWindow") : String(localized: "Stamp", table: "MainWindow"))
                    }
                    .font(.caption).foregroundStyle(Paper.muted)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Paper.well, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Leave a stamp", table: "MainWindow"))
                .accessibilityIdentifier("memory.stamps.trigger.\(memoryID)")
            }
            if isTrayOpen {
                FlowLayout(spacing: 6) {
                    ForEach(MemoryStampRules.availableKinds(policy: MacCoupleRitualPolicy.ritualPolicy)) { kind in
                        let selected = myStamp == kind
                        Button { toggleStamp(kind) } label: {
                            HStack(spacing: 4) {
                                Image(systemName: kind.defaultSymbolName).font(.caption2).accessibilityHidden(true)
                                Text(MacCoupleRitualPolicy.stampLabel(kind))
                            }
                            .font(.caption.weight(selected ? .medium : .regular))
                            .foregroundStyle(selected ? Paper.accent : Paper.ink)
                            .lineLimit(1)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(selected ? Paper.accent.opacity(0.10) : Paper.raised, in: Capsule())
                            .overlay(Capsule().strokeBorder(
                                selected ? Paper.accent.opacity(0.45) : Paper.muted.opacity(0.18),
                                style: StrokeStyle(lineWidth: 1, dash: selected ? [3, 2] : [])
                            ))
                        }
                        .buttonStyle(.plain)
                        .help(selected ? String(localized: "Remove stamp", table: "MainWindow") : MacCoupleRitualPolicy.stampLabel(kind))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("memory.stamps.option.\(memoryID).\(kind.rawValue)")
                    }
                }
                .padding(8)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("memory.stamps.tray.\(memoryID)")
                .transition(.opacity)
            }
        }
        .padding(.top, 4)
    }

    private func toggleTray() {
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { isTrayOpen.toggle() }
    }

    private func toggleStamp(_ kind: MemoryStampKind) {
        let next = MemoryStampStore.toggleMyStamp(kind, on: memoryID, in: modelContext)
        PaperAnnouncement.post(next.map(MacCoupleRitualPolicy.stampLabel) ?? String(localized: "Remove stamp", table: "MainWindow"))
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { isTrayOpen = false }
    }
}

/// Partner's quiet plum stamp pill beside the user's own memory byline.
struct MacOwnMemoryPartnerStampBadge: View {
    @AppStorage(AuthorNames.partnerNameKey) private var storedPartnerName = ""
    let memoryID: String
    var partnerNameOverride: String? = nil
    @Query private var stamps: [MemoryStamp]

    init(memoryID: String, partnerName: String? = nil) {
        self.memoryID = memoryID
        self.partnerNameOverride = partnerName
        let target = memoryID
        _stamps = Query(filter: #Predicate<MemoryStamp> { $0.memoryID == target }, sort: \MemoryStamp.changedAt)
    }

    var body: some View {
        if let kind = MemoryStampStore.partnerStamp(in: stamps) {
            let label = partnerNameOverride ?? AuthorNames.label(isOwn: false, myName: "", partnerName: storedPartnerName)
            MacMemoryStampPill(kind: kind, tone: Paper.partner, authorPrefix: label)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("memory.stamps.applied.partner.\(memoryID)")
        }
    }
}

/// Shared own-memory byline row with trailing partner stamp badge in `PhotoInfoPanel`.
/// Keeps the exact flag-off view hierarchy and avoids inserting a stray `Spacer` row
/// when there is no visible byline or partner stamp.
struct MacOwnMemoryBylineRow: View {
    let own: Memory?
    let showsNames: Bool
    let ownName: String
    var partnerName: String? = nil

    static func shouldRenderRow(
        showsNames: Bool,
        hasRevisions: Bool,
        hasPartnerStamp: Bool
    ) -> Bool {
        showsNames || hasRevisions || hasPartnerStamp
    }

    @ViewBuilder
    var body: some View {
        if let own {
            if MacCoupleRitualPolicy.isEnabled {
                MacOwnMemoryBylineWithStampRow(
                    own: own,
                    showsNames: showsNames,
                    ownName: ownName,
                    partnerName: partnerName
                )
            } else {
                MemoryByline(memory: own, showsName: showsNames, name: ownName)
            }
        } else if showsNames {
            Text(ownName).font(.caption).foregroundStyle(Paper.accent).lineLimit(1)
        }
    }
}

private struct MacOwnMemoryBylineWithStampRow: View {
    @AppStorage(AuthorNames.partnerNameKey) private var storedPartnerName = ""
    let own: Memory
    let showsNames: Bool
    let ownName: String
    let partnerName: String?
    @Query private var stamps: [MemoryStamp]

    init(own: Memory, showsNames: Bool, ownName: String, partnerName: String?) {
        self.own = own
        self.showsNames = showsNames
        self.ownName = ownName
        self.partnerName = partnerName
        let target = own.id
        _stamps = Query(filter: #Predicate<MemoryStamp> { $0.memoryID == target }, sort: \MemoryStamp.changedAt)
    }

    @ViewBuilder
    var body: some View {
        let partnerStamp = MemoryStampStore.partnerStamp(in: stamps)
        if MacOwnMemoryBylineRow.shouldRenderRow(
            showsNames: showsNames,
            hasRevisions: !own.revisions.isEmpty,
            hasPartnerStamp: partnerStamp != nil
        ) {
            HStack(alignment: .center, spacing: 8) {
                MemoryByline(memory: own, showsName: showsNames, name: ownName)
                if let kind = partnerStamp {
                    Spacer(minLength: 4)
                    let label = partnerName ?? AuthorNames.label(isOwn: false, myName: "", partnerName: storedPartnerName)
                    MacMemoryStampPill(kind: kind, tone: Paper.partner, authorPrefix: label)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("memory.stamps.applied.partner.\(own.id)")
                }
            }
        }
    }
}

/// Warm-paper frosted veil in `PhotoInfoPanel` for a sealed partner memory (zero text leak).
struct MacBlindBoxVeilCard: View {
    let memoryID: String
    let partnerName: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous)
        ZStack {
            VStack(alignment: .leading, spacing: 6) {
                Capsule().fill(Paper.muted.opacity(0.22)).frame(height: 8)
                Capsule().fill(Paper.muted.opacity(0.18)).frame(maxWidth: .infinity).frame(height: 8).padding(.trailing, 24)
                Capsule().fill(Paper.muted.opacity(0.14)).frame(width: 110, height: 8)
            }
            .blur(radius: 3).padding(12).accessibilityHidden(true)

            VStack(spacing: 4) {
                Text(String(localized: "\(partnerName) has written this moment", table: "MainWindow"))
                    .font(.callout.weight(.medium)).foregroundStyle(Paper.ink).multilineTextAlignment(.center)
                Text(String(localized: "Write your own memory so both open together.", table: "MainWindow"))
                    .font(.caption).foregroundStyle(Paper.muted).multilineTextAlignment(.center)
            }
            .padding(12).frame(maxWidth: .infinity).background(Paper.raised.opacity(0.86), in: shape)
        }
        .background(Paper.well, in: shape)
        .overlay(shape.strokeBorder(Paper.muted.opacity(0.28), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("library.memory.blindbox.\(memoryID)")
    }
}

/// Compact spoiler-free preview shown in the Moments grid cell for a sealed partner memory.
struct MacGridBlindBoxPreview: View {
    let memoryID: String

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "envelope").font(.caption).foregroundStyle(Paper.partner).inlineIcon().accessibilityHidden(true)
            Text(MacCoupleRitualPolicy.blindBoxMaskText(for: .blindBoxWaitingForViewer))
                .font(.caption).foregroundStyle(Paper.muted).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("library.memory.gridBlindbox.\(memoryID)")
    }
}

/// Quiet sage badge shown once both people have written and opened a sealed moment together.
struct MacOpenedTogetherBadge: View {
    let itemID: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "sparkles").font(.caption2).accessibilityHidden(true)
            Text(String(localized: "Opened together", table: "MainWindow"))
        }
        .font(.caption.weight(.medium)).foregroundStyle(Paper.positive)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("memory.blindbox.opened.\(itemID)")
    }
}

/// Controls under `MemoryEditor`: "Save & Open Together" when answering a blind-box,
/// or the opt-in "Reveal together" capsule toggle before the partner writes.
struct MacRevealTogetherControls: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: MediaItem
    let ownMemory: Memory?
    let others: [Memory]
    let draftText: String
    var onSaveAndOpenTogether: (() -> Void)? = nil
    private let draftState = CoupleRitualDraftState.shared

    var body: some View {
        let answering = MacCoupleRitualPolicy.isAnsweringBlindBox(own: ownMemory, others: others)
        let hasDraft = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if answering {
            if hasDraft, let onSaveAndOpenTogether {
                Button(action: onSaveAndOpenTogether) {
                    Label(String(localized: "Save & Open Together", table: "MainWindow"), systemImage: "sparkles").font(.caption.weight(.medium))
                }
                .buttonStyle(.borderedProminent).controlSize(.small).padding(.top, 4)
                .accessibilityIdentifier("memory.blindbox.openButton.\(item.id)")
            }
        } else if MacCoupleRitualPolicy.showsRevealTogetherToggle(own: ownMemory, others: others) {
            let isOn = draftState.isSealed(itemID: item.id, ownMemory: ownMemory)
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        draftState.setSealed(!isOn, itemID: item.id, ownMemory: ownMemory, context: modelContext)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isOn ? "envelope.fill" : "envelope").font(.caption2).accessibilityHidden(true)
                        Text(isOn ? String(localized: "Reveal together · On", table: "MainWindow") : String(localized: "Reveal together", table: "MainWindow"))
                    }
                    .font(.caption.weight(isOn ? .medium : .regular))
                    .foregroundStyle(isOn ? Paper.accent : Paper.muted)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(isOn ? Paper.accent.opacity(0.10) : Paper.well, in: Capsule())
                    .overlay(Capsule().strokeBorder(isOn ? Paper.accent.opacity(0.42) : Paper.muted.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .accessibilityValue(isOn ? String(localized: "Reveal together · On", table: "MainWindow") : String(localized: "Reveal together", table: "MainWindow"))
                .accessibilityIdentifier("memory.blindbox.toggle.\(item.id)")

                if isOn {
                    Text(ownMemory != nil
                        ? String(localized: "Waiting for partner", table: "MainWindow")
                        : String(localized: "Softly veiled until your partner writes too, then both open together.", table: "MainWindow"))
                        .font(.caption).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("memory.blindbox.hint.\(item.id)")
                }
            }
            .padding(.top, 4)
        }
    }
}

#if DEBUG
/// Deterministic synthetic data seeder for `MomentsMemoryStampsUITests`
/// (`-MomentsUITesting -MomentsCoupleRituals YES -MomentsUITestCoupleStamps`).
@MainActor
enum MacCoupleRitualsUITestSeeder {
    private static var hasSeeded = false

    static func seedIfRequested(context: ModelContext) {
        guard !hasSeeded else { return }
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-MomentsUITesting"), args.contains("-MomentsUITestCoupleStamps") else { return }
        hasSeeded = true
        guard let allItems = try? context.fetch(FetchDescriptor<MediaItem>()), !allItems.isEmpty else { return }
        let byID = Dictionary(allItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let newest = allItems.filter { $0.deletedAt == nil && $0.isScreenshot != true }
            .sorted { ($0.effectiveCaptureDate ?? .distantPast, $0.id) > ($1.effectiveCaptureDate ?? .distantPast, $1.id) }
        let baseDate = Date(timeIntervalSince1970: 1_763_112_000)

        if let photo = byID["D0021"] ?? newest.first {
            for memory in photo.memories { context.delete(memory) }
            let partnerMemory = Memory(
                id: "ca1a-seed-partner-stamps", text: "Synthetic partner memory: sunset tea at the top of the hill.",
                author: .partner, authorAccountID: "demo-partner", createdAt: baseDate, updatedAt: baseDate, mediaItem: photo
            )
            let ownMemory = Memory(
                id: "ca1a-seed-own-stamps", text: "Synthetic own memory: watching the street lamps come on together.",
                author: .me, authorAccountID: MomentsAccount.localID, createdAt: baseDate.addingTimeInterval(120), updatedAt: baseDate.addingTimeInterval(120), mediaItem: photo
            )
            context.insert(partnerMemory)
            context.insert(ownMemory)
            context.insert(MemoryStamp(memoryID: ownMemory.id, accountID: "demo-partner", stampKindRaw: MemoryStampKind.love.rawValue, changedAt: baseDate.addingTimeInterval(240)))
        }
        if let photo = byID["D0020"] ?? (newest.count > 1 ? newest[1] : nil) {
            for memory in photo.memories { context.delete(memory) }
            context.insert(Memory(
                id: "ca1a-seed-partner-sealed", text: "Synthetic secret note: kept hidden behind the blind-box veil until both write.",
                author: .partner, authorAccountID: "demo-partner", createdAt: baseDate.addingTimeInterval(360), updatedAt: baseDate.addingTimeInterval(360),
                mediaItem: photo, sealedUntilBothWritten: true
            ))
        }
        if let photo = byID["D0019"] ?? (newest.count > 2 ? newest[2] : nil) {
            for memory in photo.memories { context.delete(memory) }
        }
        context.saveOrReport()
    }
}
#endif
