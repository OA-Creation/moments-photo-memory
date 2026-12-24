import AppKit
import MomentsCore
import SwiftData
import SwiftUI

// "About a chapter" in a time capsule letter on the Mac: the row with its
// drop-down on the writing sheet.

extension CapsuleChapterPicker {
    /// The chapters with photos on this Mac, under the names this person sees.
    @MainActor
    init(store: LibraryStore, sharing: SharingController?, in context: ModelContext) {
        let stats = MacDailyPromoteViewModel.tripStats(from: store.regularItems)
        let trips: [Trip] = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        let shared: Set<String> = switch sharing?.phase {
        case .invited, .shared(isOwner: true): sharing?.sharedTripIDs ?? []
        default: sharing?.effectiveSharedTripIDs ?? []
        }
        let chapters: [CapsuleChapterOption] = trips.compactMap { trip in
            guard let stat = stats[trip.id] else { return nil }
            return CapsuleChapterOption(
                id: trip.id, name: PrivateChapterNamePolicy.displayTitle(for: trip, sharing: sharing),
                startDate: trip.startDate ?? stat.minDate, endDate: trip.endDate ?? stat.maxDate,
                coverPhotoID: stat.coverPhotoID, isShared: shared.contains(trip.id)
            )
        }
        self.init(chapters: chapters, sharing: Self.sharing(sharing?.phase))
    }

    /// Signed out says nothing about sharing: the library stays open on this
    /// Mac, and a private chapter chosen now would go out after signing in again.
    static func sharing(_ phase: SharingController.Phase?) -> Sharing {
        switch phase {
        case .invited, .shared: .on
        case .unavailable, .notShared: .off
        case .checking, .signedOut, nil: .checking
        }
    }
}

struct MacCapsuleChapterRow: View {
    let picker: CapsuleChapterPicker
    @Binding var tripID: String?
    /// Held by the sheet, whose Cancel must not take Esc while the drop-down is open.
    @Binding var isChoosing: Bool

    var body: some View {
        let chosen = picker.chapter(tripID)
        if picker.showsRow(selectedID: tripID) {
            HStack(spacing: 12) {
                Text("About a chapter", tableName: "Recent").font(.headline).foregroundStyle(Paper.ink)
                Spacer(minLength: 12)
                Button { isChoosing = true } label: {
                    HStack(spacing: 8) {
                        if let chosen {
                            MacCapsuleChapterCover(photoID: chosen.coverPhotoID, side: 18)
                            Text(chosen.name).lineLimit(1)
                        } else {
                            Text("None", tableName: "Recent")
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(Paper.muted).accessibilityHidden(true)
                    }
                    .foregroundStyle(Paper.ink).padding(.horizontal, 10).frame(width: 200, height: 28)
                    .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("About a chapter", tableName: "Recent"))
                .accessibilityValue(chosen.map { Text($0.name) } ?? Text("None", tableName: "Recent"))
                .accessibilityIdentifier("capsule.seal.chapter")
                .popover(isPresented: $isChoosing, arrowEdge: .bottom) {
                    MacCapsuleChapterMenu(picker: picker, tripID: $tripID, isPresented: $isChoosing)
                }
            }
        }
    }
}

/// None, the newest chapters, and "Other Chapters…", which turns the same
/// drop-down into the whole list with a search field.
private struct MacCapsuleChapterMenu: View {
    let picker: CapsuleChapterPicker
    @Binding var tripID: String?
    @Binding var isPresented: Bool
    @State private var showsAll = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsAll {
                let found = picker.options(matching: query)
                TextField(String(localized: "Search chapters", table: "Recent"), text: $query).textFieldStyle(.paper)
                    .focused($searchFocused).accessibilityIdentifier("capsule.chapter.search")
                    .background(KeyWindowOnAppear { searchFocused = true })
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(found) { row($0) }
                        if found.isEmpty { Text("No matching chapters").foregroundStyle(Paper.muted).padding(12) }
                    }
                }.frame(height: 220)
            } else {
                choice(selected: picker.chapter(tripID) == nil, id: "capsule.chapter.none") { choose(nil) } label: {
                    Text("None", tableName: "Recent")
                }
                Divider().overlay(Paper.line)
                ForEach(picker.options.prefix(CapsuleChapterPicker.menuLimit)) { row($0) }
                if CapsuleChapterPicker.menuLimit < picker.options.count {
                    Divider().overlay(Paper.line)
                    choice(selected: false, id: "capsule.chapter.others") { showsAll = true } label: { Text("Other Chapters…", tableName: "Recent") }
                }
            }
        }
        .padding(8).frame(width: 300).background(Paper.raised)
        .onExitCommand { isPresented = false }
        .accessibilityElement(children: .contain).accessibilityIdentifier("capsule.chapter.menu")
    }

    private func choose(_ id: String?) { tripID = id; isPresented = false }

    private func row(_ option: CapsuleChapterOption) -> some View {
        choice(selected: option.id == tripID, id: "capsule.chapter.option.\(option.id)") { choose(option.id) } label: {
            MacCapsuleChapterCover(photoID: option.coverPhotoID, side: 20)
            Text(option.name).lineLimit(1)
            Spacer(minLength: 8)
            if let start = option.startDate ?? option.endDate {
                Text(ChapterDateRange.text(from: start, to: start, locale: locale, calendar: calendar))
                    .font(.caption).foregroundStyle(Paper.muted).lineLimit(1).layoutPriority(1)
            }
        }
    }

    private func choice(selected: Bool, id: String, action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(Paper.accent).opacity(selected ? 1 : 0).accessibilityHidden(true)
                label()
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected ? Paper.accent : Paper.ink).padding(.horizontal, 8).frame(minHeight: 28)
            .background(selected ? Paper.accent.opacity(0.09) : Color.clear, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).accessibilityIdentifier(id)
    }
}

/// The drop-down's own window has to take the keyboard before its search field
/// can: opened from a list of buttons it leaves the keyboard with the letter,
/// and typing would replace the letter's title.
private struct KeyWindowOnAppear: NSViewRepresentable {
    let onKey: @MainActor () -> Void

    func makeNSView(context: Context) -> KeyWindowProbe {
        let view = KeyWindowProbe()
        view.onKey = onKey
        return view
    }

    func updateNSView(_ nsView: KeyWindowProbe, context: Context) {}
}

private final class KeyWindowProbe: NSView {
    var onKey: (@MainActor () -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // After this layout pass, when the search field is in the window too.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, let onKey = self.onKey else { return }
            self.onKey = nil
            window.makeKey()
            onKey()
        }
    }
}

private struct MacCapsuleChapterCover: View {
    let photoID: String?
    let side: CGFloat
    @Environment(LibraryStore.self) private var store

    var body: some View {
        if let item = photoID.flatMap({ store.itemsByID[$0] }) {
            ThumbnailView(item: item, width: 80, height: 80).frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous)).accessibilityHidden(true)
        }
    }
}
