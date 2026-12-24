import MomentsCore
import SwiftUI

/// Determines whether a chapter contains the owner's own photos, by the
/// `ShareableChapterRule` the Mac's Settings list uses too, so partner-only chapters are never offered
/// for onward sharing in Settings or the Chapters card menu.
@MainActor
enum PhoneShareChapterOwnership {
    static func isOwnChapter(_ card: ChapterCard, shelf: ChapterShelf, actions: PhoneActions?) -> Bool {
        guard let actions else { return false }
        guard let chapter = shelf.chapter(id: card.id) else { return false }
        return ShareableChapterRule.isShareable(
            photoIsOwn: chapter.orderedItems.lazy.map { actions.mediaPlaybackInfo(for: $0.id)?.isOwnPhoto == true }
        )
    }
}

extension View {
    /// Shared single-chapter unshare confirmation dialog (Q6 A wording) with optional re-entrancy guard.
    func chapterUnshareConfirmationDialog(
        chapter: Binding<ChapterCard?>,
        isDisabled: @escaping (ChapterCard) -> Bool = { _ in false },
        onConfirm: @escaping (ChapterCard) -> Void
    ) -> some View {
        confirmationDialog(
            String(localized: "Stop sharing “\(chapter.wrappedValue?.name ?? "")” with your partner?"),
            isPresented: Binding(get: { chapter.wrappedValue != nil }, set: { if !$0 { chapter.wrappedValue = nil } }),
            titleVisibility: .visible
        ) {
            Button(String(localized: "Stop sharing this chapter"), role: .destructive) {
                guard let c = chapter.wrappedValue, !isDisabled(c) else { return }
                chapter.wrappedValue = nil
                onConfirm(c)
            }
            .disabled(chapter.wrappedValue.map(isDisabled) ?? false)
            Button(String(localized: "Cancel"), role: .cancel) { chapter.wrappedValue = nil }
        } message: {
            Text("Your partner will no longer see this chapter’s photos and memories. What your partner wrote stays on this iPhone, and nothing of yours is deleted. You can share it again later.", tableName: "Settings")
        }
    }
}

struct PhoneShareChapterThumb: View {
    let card: ChapterCard
    @Environment(PhoneThumbnails.self) private var thumbnails: PhoneThumbnails?
    var body: some View {
        Group {
            if thumbnails != nil, let photoID = card.coverPhotoIDs.first {
                RecentThumbnailView(photoID: photoID, size: CGSize(width: 36, height: 36), cornerRadius: PaperRadius.photo)
            } else {
                RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous).fill(Paper.well).frame(width: 36, height: 36)
                    .overlay { Image(systemName: "book.pages").font(.caption).foregroundStyle(Paper.muted) }
            }
        }
        .padding(2).background(Paper.printPaper, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
        .shadow(color: Paper.shadow.opacity(0.10), radius: 2, y: 1).accessibilityHidden(true)
    }
}

struct PhoneShareSelectionHeader: View {
    let title: String
    let titleID: String?
    let canSelectAll, canClear: Bool
    let selectAllID, clearID: String
    let onSelectAll, onClear: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let label = Text(title).font(.footnote.weight(.medium)).foregroundStyle(Paper.muted).monospacedDigit().fixedSize(horizontal: false, vertical: true).accessibilityIdentifier(titleID ?? "")
        let controls = HStack(spacing: 12) {
            Button(String(localized: "Select All"), action: onSelectAll).font(.subheadline.weight(.medium)).foregroundStyle(Paper.accent).fixedSize(horizontal: false, vertical: true).padding(.vertical, 4).disabled(!canSelectAll).accessibilityIdentifier(selectAllID)
            Button(String(localized: "Clear"), action: onClear).font(.subheadline.weight(.medium)).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true).padding(.vertical, 4).disabled(!canClear).accessibilityIdentifier(clearID)
        }
        Group {
            if dynamicTypeSize.isAccessibilitySize { VStack(alignment: .leading, spacing: 6) { label; controls } }
            else { ViewThatFits(in: .horizontal) { HStack(spacing: 8) { label; Spacer(minLength: 8); controls }; VStack(alignment: .leading, spacing: 6) { label; controls } } }
        }.textCase(nil)
    }
}

struct PhoneShareSelectableChapterRow: View {
    let card: ChapterCard
    let subtitle: String
    let isSelected: Bool
    let pill: (text: String, positive: Bool)?
    let identifier: String
    let onToggle: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let check = Image(systemName: isSelected ? "checkmark.circle.fill" : "circle").font(.headline).imageScale(.large).foregroundStyle(isSelected ? Paper.accent : Paper.muted.opacity(0.45)).accessibilityHidden(true)
        let meta = VStack(alignment: .leading, spacing: 2) {
            Text(card.name).font(.body.weight(.medium)).foregroundStyle(Paper.ink).fixedSize(horizontal: false, vertical: true)
            Text(subtitle).font(.footnote).foregroundStyle(Paper.muted).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        }
        let badge = pill.map { p in
            Text(p.text).font(.caption.weight(.medium)).foregroundStyle(p.positive ? Paper.positive : Paper.muted)
                .padding(.horizontal, 8).padding(.vertical, 3).background((p.positive ? Paper.positive : Paper.muted).opacity(0.13), in: Capsule()).fixedSize()
        }
        Button(action: onToggle) {
            Group {
                if dynamicTypeSize.isAccessibilitySize, let badge { VStack(alignment: .leading, spacing: 6) { HStack(spacing: 10) { check; PhoneShareChapterThumb(card: card); meta }; badge } }
                else { HStack(spacing: 10) { check; PhoneShareChapterThumb(card: card); meta; Spacer(minLength: 8); if let badge { badge } } }
            }.padding(.vertical, 2).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityElement(children: .combine)
        .accessibilityValue(Text(verbatim: isSelected ? "selected" : "unselected")).accessibilityIdentifier(identifier)
    }
}

/// Multi-select sheet for choosing which of the owner's own chapters to share
/// (P-PhoneShare PS-5, mockup 3B / tour stop 08-09). Additions are saved when Done
/// is tapped; unchecking any already-shared chapter asks for confirmation first.
struct PhoneShareChaptersPickerView: View {
    let ownChapters: [ChapterCard]
    /// Shared just now; can change while the picker is open.
    let sharedIDs: Set<String>
    let onCommit: (_ toShare: Set<String>, _ toUnshare: Set<String>) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @State private var pick = PhoneSharingManageModel.ChapterPick()
    /// What the open confirmation names. Only this is saved, whatever has
    /// been synced since Done was tapped.
    @State private var asked: PhoneSharingManageModel.SelectionDelta?

    static let sheetAccessibilityIdentifier = "sharing.picker.sheet"

    init(ownChapters: [ChapterCard], sharedIDs: Set<String>, onCommit: @escaping (_ toShare: Set<String>, _ toUnshare: Set<String>) -> Void) {
        self.ownChapters = ownChapters; self.sharedIDs = sharedIDs; self.onCommit = onCommit
    }

    private var ownIDs: Set<String> { Set(ownChapters.map(\.id)) }
    private var delta: PhoneSharingManageModel.SelectionDelta { pick.delta(shared: sharedIDs, ownChapterIDs: ownIDs) }
    private var chosen: Set<String> { pick.chosen(shared: sharedIDs, ownChapterIDs: ownIDs) }
    /// The name, when the confirmation is about a single chapter.
    private var askedName: String? {
        guard let ids = asked?.toUnshare, ids.count == 1 else { return nil }
        return ownChapters.first { ids.contains($0.id) }?.name
    }

    var body: some View {
        PhoneNavigationSheet {
            List {
                Section {
                    if ownChapters.isEmpty {
                        Text("No chapters to share yet.", tableName: "Settings").font(.subheadline).foregroundStyle(Paper.muted)
                            .fixedSize(horizontal: false, vertical: true).listRowBackground(Paper.well).listRowSeparatorTint(Paper.line)
                    } else {
                        ForEach(ownChapters) { card in
                            let shared = sharedIDs.contains(card.id)
                            PhoneShareSelectableChapterRow(
                                card: card, subtitle: chapterSubtitle(card), isSelected: chosen.contains(card.id),
                                pill: Self.pill(isShared: shared),
                                identifier: "sharing.picker.row.\(card.id)"
                            ) { pick.set([card.id], chosen: !chosen.contains(card.id), shared: sharedIDs) }
                                .listRowBackground(Paper.well).listRowSeparatorTint(Paper.line)
                        }
                    }
                } header: {
                    PhoneShareSelectionHeader(
                        title: String(localized: "\(chosen.count) chosen (\(ownChapters.count) own chapters)", table: "Settings"),
                        titleID: "sharing.picker.count",
                        canSelectAll: chosen.count < ownChapters.count && !ownChapters.isEmpty, canClear: !chosen.isEmpty,
                        selectAllID: "sharing.picker.selectAll", clearID: "sharing.picker.clear",
                        onSelectAll: { pick.set(ownIDs, chosen: true, shared: sharedIDs) }, onClear: { pick.set(ownIDs, chosen: false, shared: sharedIDs) }
                    )
                } footer: {
                    Text("Only your own chapters are listed here.", tableName: "Settings").font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true).textCase(nil)
                }
                if delta.requiresUnshareConfirmation {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Label { Text("Unchecking a shared chapter asks to confirm", tableName: "Settings").font(.subheadline.weight(.semibold)).foregroundStyle(Paper.accent).fixedSize(horizontal: false, vertical: true) }
                                icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Paper.accent).accessibilityHidden(true) }
                            Text("After tapping Done, Moments will ask to confirm before removing any unchecked shared chapters.", tableName: "Settings").font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 4).accessibilityElement(children: .combine).accessibilityIdentifier("sharing.picker.unshare-hint")
                        .listRowBackground(Paper.accent.opacity(0.09)).listRowSeparatorTint(Paper.line)
                    }
                }
            }
            .listStyle(.insetGrouped).scrollContentBackground(.hidden).background(Paper.raised.ignoresSafeArea())
            .navigationTitle(Text("Choose chapters to share", tableName: "Settings")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button(role: .close) { dismiss() }.accessibilityIdentifier("sharing.picker.close") }
                ToolbarItem(placement: .topBarTrailing) { Button(String(localized: "Done")) { handleDone() }.fontWeight(.semibold).accessibilityIdentifier("sharing.picker.done") }
            }
            .accessibilityIdentifier(Self.sheetAccessibilityIdentifier)
            .confirmationDialog(
                askedName.map { String(localized: "Stop sharing “\($0)” with your partner?") } ?? String(localized: "Stop sharing \(asked?.toUnshare.count ?? 0) chapters with your partner?", table: "Settings"),
                isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }), titleVisibility: .visible, presenting: asked
            ) { confirmed in
                Button(confirmed.toUnshare.count == 1 ? String(localized: "Stop sharing this chapter") : String(localized: "Stop sharing these chapters", table: "Settings"), role: .destructive) { onCommit(confirmed.toShare, confirmed.toUnshare); asked = nil; dismiss() }
                Button(String(localized: "Cancel"), role: .cancel) { asked = nil }
            } message: { confirmed in
                if confirmed.toUnshare.count == 1 {
                    Text("Your partner will no longer see this chapter’s photos and memories. What your partner wrote stays on this iPhone, and nothing of yours is deleted. You can share it again later.", tableName: "Settings")
                } else {
                    Text("Your partner will no longer see these chapters’ photos and memories. What your partner wrote stays on this iPhone, and nothing of yours is deleted. You can share them again later.", tableName: "Settings")
                }
            }
        }
        .phoneSheetFillsScreen()
    }

    /// Only a chapter this device knows is shared is marked. The others get no
    /// word about who sees them: another device can have shared one a moment ago.
    static func pill(isShared: Bool) -> (text: String, positive: Bool)? {
        isShared ? (String(localized: "Shared"), true) : nil
    }

    private func handleDone() {
        if delta.isEmpty { dismiss(); return }
        if delta.toUnshare.isEmpty { onCommit(delta.toShare, []); dismiss(); return }
        asked = delta
    }
    private func chapterSubtitle(_ card: ChapterCard) -> String {
        let countText = String(localized: "\(card.photoCount) photos")
        return card.startDate.map { "\(ChapterDateRange.text(from: $0, to: card.endDate ?? $0, locale: locale, calendar: calendar)) · \(countText)" } ?? countText
    }
}
