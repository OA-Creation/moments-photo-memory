import AppKit
import SwiftData
import SwiftUI

/// Recently Deleted, as in Photos: what was deleted from Moments in the last
/// 30 days, newest first, each with the days it has left. Recover puts photos
/// back where they were; Delete removes them from Moments for good.
///
/// Below them, while there are any, the photos Moments hid on its own because
/// they look like screenshots (`ScreenImageSweep`). "Not a Screenshot" shows
/// one again where it was, and it is never hidden again. Screenshots Apple
/// Photos marked are not listed: they were never Moments' guess.
struct RecentlyDeletedScreen: View {
    @Environment(SelectionModel.self) private var shared
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(LibraryStore.self) private var store
    private var items: [MediaItem] { store.deletedItems }
    @State private var selected: Set<String> = []
    @State private var anchor: String?
    /// The photos waiting for "Delete for good?".
    @State private var pendingPurge: [String]?
    @State private var screenImages = ScreenImageRecordStore.record()
    /// Selected among the hidden screenshots, apart from the deleted photos,
    /// so Recover and Delete never act on them.
    @State private var screenSelected: Set<String> = []
    @State private var screenAnchor: String?

    private var own: [MediaItem] { items.filter { RecentlyDeleted.canDelete($0) } }

    /// The selection, or everything when nothing is selected.
    private var targets: [MediaItem] {
        selected.isEmpty ? own : own.filter { selected.contains($0.id) }
    }

    /// Photos Moments hid on its own that are still hidden, newest first.
    /// Filtered and sorted by the keys the store keeps beside each photo,
    /// so no model is read for it.
    private var autoHidden: [MediaItem] {
        store.liveScreenImages(among: screenImages.hidden)
    }

    var body: some View {
        let hiddenScreens: [MediaItem] = autoHidden
        VStack(alignment: .leading, spacing: 0) {
            // With only hidden screenshots here, Recover and Delete have
            // nothing to act on, and the 30 days don't apply.
            if !items.isEmpty || hiddenScreens.isEmpty {
                actionBar
                    .padding(.horizontal, PaperMetrics.screenInset)
                    .padding(.top, PaperMetrics.screenTopInset)
                    .padding(.bottom, 14)
            }
            if items.isEmpty && hiddenScreens.isEmpty {
                PaperEmptyState(
                    symbol: "trash",
                    title: String(localized: "Nothing in Recently Deleted"),
                    message: String(localized: "Photos you delete wait here for 30 days.")
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 32) {
                        if !items.isEmpty {
                            LazyVGrid(columns: Self.columns, spacing: 16) {
                                ForEach(items, id: \.id) { item in
                                    cell(item)
                                }
                            }
                        }
                        if !hiddenScreens.isEmpty {
                            screenImagesSection(hiddenScreens)
                                .padding(.top, items.isEmpty ? PaperMetrics.screenTopInset : 0)
                        }
                    }
                    .padding(.horizontal, PaperMetrics.screenInset)
                    .padding(.bottom, 24)
                    .background {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selected = []
                                screenSelected = []
                            }
                    }
                }
                .scrollIndicators(.visible)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Paper.canvas)
        .navigationTitle(String(localized: "Recently Deleted"))
        .navigationSubtitle(items.isEmpty ? "" : String(localized: "\(items.count) items"))
        .onAppear {
            RecentlyDeleted.purgeExpired(context: modelContext)
            screenImages = ScreenImageRecordStore.record()
        }
        .onChange(of: items.map(\.id)) { _, ids in
            selected.formIntersection(ids)
        }
        .onChange(of: hiddenScreens.map(\.id)) { _, ids in
            screenSelected.formIntersection(ids)
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDecisionChanged)) { note in
            guard note.object as? String == ScreenImageRecordStore.key else { return }
            screenImages = ScreenImageRecordStore.record()
        }
        .alert(
            Self.purgeTitle(pendingPurge?.count ?? 0),
            isPresented: Binding(get: { pendingPurge != nil }, set: { if !$0 { pendingPurge = nil } }),
            presenting: pendingPurge
        ) { ids in
            Button(String(localized: "Delete"), role: .destructive) {
                pendingPurge = nil
                RecentlyDeleted.deletePermanently(PhotoDeletion.fetch(ids, context: modelContext), context: modelContext)
                selected.subtract(ids)
            }
            .accessibilityIdentifier("recently-deleted.purge.confirm")
            Button(String(localized: "Cancel"), role: .cancel) { pendingPurge = nil }
        } message: { _ in
            Text(String(localized: "Their notes and memories go with them, and this can't be undone. Your original files on this Mac and in Apple Photos are not touched."))
        }
    }

    /// What happens here, and Recover / Delete for the selection or for all.
    /// Icons and words while there is room, icons only when the window is narrow.
    private var actionBar: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(String(localized: "Photos here are removed from Moments after 30 days. Your original files stay where they are."))
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(-1)
            Spacer(minLength: 8)
            ViewThatFits(in: .horizontal) {
                actions(showsTitles: true)
                actions(showsTitles: false)
            }
        }
    }

    private func actions(showsTitles: Bool) -> some View {
        HStack(spacing: 8) {
            actionButton(
                selected.isEmpty ? String(localized: "Recover All") : String(localized: "Recover"),
                icon: "arrow.uturn.backward",
                identifier: "recently-deleted.recover",
                showsTitle: showsTitles
            ) {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    RecentlyDeleted.recover(targets, context: modelContext)
                    selected = []
                }
            }
            .buttonStyle(.borderedProminent)
            actionButton(
                selected.isEmpty ? String(localized: "Delete All") : String(localized: "Delete"),
                icon: "trash",
                role: .destructive,
                identifier: "recently-deleted.delete",
                showsTitle: showsTitles
            ) {
                pendingPurge = targets.map(\.id)
            }
        }
        .fixedSize()
        .disabled(targets.isEmpty)
    }

    private func actionButton(
        _ title: String,
        icon: String,
        role: ButtonRole? = nil,
        identifier: String,
        showsTitle: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            if showsTitle {
                Label(title, systemImage: icon)
            } else {
                Label(title, systemImage: icon).labelStyle(.iconOnly)
            }
        }
        .controlSize(.regular)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }

    private func cell(_ item: MediaItem) -> some View {
        let isSelected = selected.contains(item.id)
        return VStack(alignment: .leading, spacing: 6) {
            ThumbnailView(item: item, width: 280, height: 280)
                .aspectRatio(1, contentMode: .fit)
                // Waiting to go: a little faded, like Photos.
                .opacity(0.86)
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
                            .strokeBorder(Paper.accent, lineWidth: 3)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if item.kind == .video {
                        videoBadge(for: item)
                            .padding(7)
                    }
                }
            Text(Self.daysLeftText(RecentlyDeleted.daysLeft(item)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(Paper.muted)
        }
        .contentShape(Rectangle())
        // One gesture, so a single click doesn't wait out the double-click time.
        .onTapGesture {
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                shared.openViewer(item.id, in: items.map(\.id))
            } else {
                click(item.id)
            }
        }
        .contextMenu {
            Button(String(localized: "Recover")) {
                RecentlyDeleted.recover(menuTargets(item), context: modelContext)
                selected = []
            }
            Button(String(localized: "Delete Now"), role: .destructive) {
                pendingPurge = menuTargets(item).map(\.id)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title.isEmpty ? (item.kind == .video ? String(localized: "Video", table: "MainWindow") : String(localized: "Photo")) : item.title)
        .accessibilityValue(Self.selectionAccessibilityValue(isSelected: isSelected))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { click(item.id) }
        .accessibilityIdentifier("recently-deleted.photo.\(item.id)")
    }

    @ViewBuilder
    private func videoBadge(for item: MediaItem) -> some View {
        if let durationText = LibraryMediaDurationFormat.text(for: item.duration) {
            HStack(spacing: 3) {
                Image(systemName: "play.fill")
                    .font(.caption2)
                Text(verbatim: durationText)
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Paper.shadow.opacity(0.45), in: Capsule())
        } else {
            Image(systemName: "video.fill")
                .font(.caption)
                .foregroundStyle(.white)
                .shadow(color: Paper.shadow.opacity(0.4), radius: 2)
        }
    }

    static func selectionAccessibilityValue(isSelected: Bool, locale: Locale = .current) -> String {
        let resource: LocalizedStringResource = isSelected
            ? LocalizedStringResource("Selected", locale: locale)
            : LocalizedStringResource("Not selected", locale: locale)
        return String(localized: resource)
    }

    private func menuTargets(_ item: MediaItem) -> [MediaItem] {
        selected.contains(item.id) ? own.filter { selected.contains($0.id) } : own.filter { $0.id == item.id }
    }

    /// The grid's own click rules: a click selects, ⌘ adds or removes, ⇧ extends.
    private func click(_ id: String) {
        screenSelected = []
        Self.click(id, order: items.map(\.id), selected: &selected, anchor: &anchor)
    }

    private func screenClick(_ id: String, order: [String]) {
        selected = []
        Self.click(id, order: order, selected: &screenSelected, anchor: &screenAnchor)
    }

    private static func click(_ id: String, order: [String], selected: inout Set<String>, anchor: inout String?) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.shift), let start = anchor, let from = order.firstIndex(of: start), let to = order.firstIndex(of: id) {
            selected.formUnion(order[min(from, to)...max(from, to)])
        } else if flags.contains(.command) {
            if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
            anchor = id
        } else {
            selected = selected == [id] ? [] : [id]
            anchor = id
        }
    }

    private static let columns: [GridItem] = [GridItem(.adaptive(minimum: 132, maximum: 200), spacing: 14)]

    // MARK: Hidden as screenshots

    /// A heading, what happened, and the photos, each with "Not a Screenshot".
    /// With several selected, the heading's button brings them all back.
    private func screenImagesSection(_ photos: [MediaItem]) -> some View {
        let order: [String] = photos.map(\.id)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Hidden as Screenshots"))
                        .font(.headline)
                        .foregroundStyle(Paper.ink)
                    Text(String(localized: "Moments hid these on its own because they look like screenshots, order pages or documents. If one is a real photo, choose Not a Screenshot to put it back where it was."))
                        .font(.callout)
                        .foregroundStyle(Paper.muted)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .layoutPriority(-1)
                Spacer(minLength: 8)
                if screenSelected.count > 1 {
                    ViewThatFits(in: .horizontal) {
                        notScreenshotsButton(showsTitle: true)
                        notScreenshotsButton(showsTitle: false)
                    }
                    .fixedSize()
                }
            }
            LazyVGrid(columns: Self.columns, spacing: 16) {
                ForEach(photos, id: \.id) { item in
                    screenCell(item, order: order)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recently-deleted.screen-images")
    }

    private func notScreenshotsButton(showsTitle: Bool) -> some View {
        actionButton(
            String(localized: "Not Screenshots (\(screenSelected.count))"),
            icon: "arrow.uturn.backward",
            identifier: "recently-deleted.not-screenshot",
            showsTitle: showsTitle
        ) {
            bringBack(Array(screenSelected))
        }
    }

    private func screenCell(_ item: MediaItem, order: [String]) -> some View {
        let isSelected = screenSelected.contains(item.id)
        return VStack(alignment: .leading, spacing: 6) {
            ThumbnailView(item: item, width: 280, height: 280)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
                            .strokeBorder(Paper.accent, lineWidth: 3)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                        shared.openViewer(item.id, in: order)
                    } else {
                        screenClick(item.id, order: order)
                    }
                }
                .contextMenu {
                    Button(String(localized: "Not a Screenshot")) {
                        bringBack(screenSelected.contains(item.id) ? Array(screenSelected) : [item.id])
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.title.isEmpty ? String(localized: "Photo") : item.title)
                .accessibilityValue(Self.selectionAccessibilityValue(isSelected: isSelected))
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { screenClick(item.id, order: order) }
                .accessibilityIdentifier("recently-deleted.screen-image.\(item.id)")
            Button {
                bringBack([item.id])
            } label: {
                Label(String(localized: "Not a Screenshot"), systemImage: "arrow.uturn.backward")
                    .font(.caption)
                    .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Paper.accent)
            .help(String(localized: "Show this photo again where it was. Moments won't hide it again."))
            .accessibilityIdentifier("recently-deleted.not-screenshot.\(item.id)")
        }
    }

    private func bringBack(_ ids: [String]) {
        let targets: [MediaItem] = ids.compactMap { (id: String) -> MediaItem? in store.itemsByID[id] }
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            ScreenImageRecordStore.bringBack(targets, context: modelContext)
            screenSelected.subtract(ids)
            // At once, not after the decision's write a moment later.
            screenImages = ScreenImageRecordStore.record()
        }
    }

    static func daysLeftText(_ days: Int) -> String {
        days <= 1 ? String(localized: "Last day") : String(localized: "\(days) days left")
    }

    static func purgeTitle(_ count: Int) -> String {
        count == 1
            ? String(localized: "Delete this photo for good?")
            : String(localized: "Delete \(count) photos for good?")
    }
}
