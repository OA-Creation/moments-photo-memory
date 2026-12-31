// high-risk: sharing: what both apps show while a person brings words and photos from a chapter of their own
import MomentsCore
import SwiftData
import SwiftUI

extension FriendWords {
    static var bring: String { String(localized: "Bring from my chapter…", table: "Friends") }
    /// The button's words without their ellipsis, as the approved page.
    static var bringTitle: String { bring.trimmingCharacters(in: CharacterSet(charactersIn: " …\u{a0}")) }
    static var whichPhoto: String { String(localized: "Which photo is this about?", table: "Friends") }
    static var onlyMine: String { String(localized: "Photos only you have", table: "Friends") }
    static var notEverything: String { String(localized: "Not everything loaded. Some may be missing.", table: "Friends") }
    static var anotherChapter: String { String(localized: "Another chapter", table: "Friends") }
    static var notKnown: String { String(localized: "Not known if it was added", table: "Friends") }

    @MainActor
    static func title(_ flow: FriendBringFlow) -> String {
        switch flow.page {
        case .asking, .chapters, .reading, .unread, .nothing: bringTitle
        case .choose, .sending: flow.chapter?.title ?? bringTitle
        case .preparing: String(localized: "Getting photos ready", table: "Friends")
        case .confirm: add
        case .notAdded where flow.wasNever: String(localized: "Not added", table: "Friends")
        case .notAdded, .notKnown: notKnown
        }
    }

    /// "9 photos look the same", or when it was and how much it holds.
    @MainActor
    static func about(_ chapter: FriendBringTools.Chapter, in flow: FriendBringFlow) -> String {
        if let same = flow.same[chapter.id], same > 0 { return String(localized: "\(same) photos look the same", table: "Friends") }
        return [chapter.days.map { days($0) }, FriendCounts.photos(chapter.items.count)].compactMap { $0 }.joined(separator: " · ")
    }

    /// "Nov 29, 18:22"
    static func moment(_ time: FriendPhotoTime?) -> String {
        guard let date = time.flatMap(FriendChapterPage.date) else { return String(localized: "Without a date") }
        return date.formatted(inGMT(.dateTime.month(.abbreviated).day().hour().minute()))
    }

    /// "Add to chapter · 2 photos · 3 texts"
    static func add(_ choice: FriendBringChoice?) -> String {
        guard let choice, !choice.isEmpty else { return add }
        return add + " · " + counts(choice)
    }

    static func counts(_ choice: FriendBringChoice) -> String {
        FriendCounts.counts(photos: choice.chosenPhotos.count, texts: choice.chosenWords.count)
    }
}

extension View {
    /// Whose words these are, asked once (m16; 29-m1 after a backup), before
    /// anything of the library shows.
    func friendWhoseWords(isAsked: Bool, doubt: LibraryAccounts.Doubt?, answer: @escaping (Bool) -> Void) -> some View {
        alert(
            doubt == .backup
                ? String(localized: "Did you write all these words?", table: "Friends")
                : String(localized: "Did you write all the words here?", table: "Friends"),
            isPresented: Binding<Bool>(get: { isAsked }, set: { (_: Bool) in })
        ) {
            // The careful answer is the one that Return and Escape give.
            Button(String(localized: "All mine", table: "Friends")) { answer(true) }
            Button(String(localized: "Not all", table: "Friends"), role: .cancel) { answer(false) }
                .keyboardShortcut(.defaultAction)
        } message: {
            doubt == .backup
                ? Text("These photos and words came from a backup, and a backup can’t tell who wrote what. We ask so that nobody’s words are shared by mistake. If you choose “Not all”, you can still add photos, just without earlier words.", tableName: "Friends")
                : Text("Someone else may have used Moments on this device with their own iCloud account. We ask so that nobody’s words are shared by mistake. If you choose “Not all”, you can still add photos, just without earlier words.", tableName: "Friends")
        }
    }
}

#if os(iOS)
extension EnvironmentValues {
    /// Where "Bring from my chapter…" finds this person's chapters.
    @Entry var friendLibrary: ModelContainer?
}
#endif

/// "Bring from my chapter…" on the page of a chapter: the question whose words
/// these are, and then the pages.
struct FriendBringing<Page: View>: ViewModifier {
    let model: FriendReadingModel
    /// The button was pressed.
    @Binding var isAsked: Bool
    @ViewBuilder let page: (FriendBringFlow) -> Page
    @State private var opened: FriendBringFlow?
    #if os(iOS)
    @Environment(\.friendLibrary) private var library: ModelContainer?
    #else
    @Environment(\.modelContext) private var context
    private var library: ModelContainer? { context.container }
    #endif

    func body(content: Content) -> some View {
        let isAsking: Bool = shown?.page == .asking
        content
            .sheet(item: Binding<FriendBringFlow?>(
                get: { () -> FriendBringFlow? in isAsking ? nil : shown },
                set: { (flow: FriendBringFlow?) in
                    if flow == nil, let shown, shown.page != .asking { model.closeBringing(shown) }
                }
            )) { (flow: FriendBringFlow) in page(flow) }
            .friendWhoseWords(isAsked: isAsking, doubt: shown?.doubt) { (allMine: Bool) in shown?.answer(allMine: allMine) }
            .onChange(of: isAsked) { (_: Bool, asked: Bool) in
                guard asked else { return }
                isAsked = false
                guard model.bringing == nil, let library, let tools = FriendChaptersHost.shared.bringTools(for: model, container: library) else { return }
                model.startBringing(tools)
                opened = model.bringing
            }
    }

    /// Another window shows the same chapter, but this isn't its page.
    private var shown: FriendBringFlow? { opened.flatMap { model.bringing === $0 ? $0 : nil } }
}

// MARK: Parts

enum FriendBringSize {
    #if os(iOS)
    static let picture: CGFloat = 56
    static let radius: CGFloat = PhoneRadius.thumbnail
    static let target: CGFloat = PhoneMetrics.control
    static let columns = 3
    static let gap: CGFloat = 3
    static let detail: Font = .footnote
    static let title: Font = .subheadline
    #else
    static let picture: CGFloat = 58
    static let radius: CGFloat = PaperRadius.control
    static let target: CGFloat = 28
    static let columns = 4
    static let gap: CGFloat = 6
    static let detail: Font = .callout
    static let title: Font = .body
    #endif
}

extension View {
    /// How each app draws a group of rows.
    func friendGroup() -> some View {
        #if os(iOS)
        modifier(FriendPhoneGroup())
        #else
        modifier(FriendMacGroup())
        #endif
    }
}

struct FriendTick: View {
    let isOn: Bool
    let isOnPicture: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
            .font(isOnPicture ? .title3 : .body)
            .symbolRenderingMode(.palette)
            .foregroundStyle(isOn || isOnPicture ? Paper.raised : Paper.muted, isOn ? Paper.accent : Paper.shadow.opacity(0.45))
            .shadow(color: Paper.shadow.opacity(isOnPicture ? 0.35 : 0), radius: 2)
            .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: isOn)
            .accessibilityHidden(true)
    }
}

struct FriendTicked: ViewModifier {
    let isOn: Bool

    func body(content: Content) -> some View {
        content
            .accessibilityAddTraits(isOn ? .isSelected : [])
            .accessibilityValue(isOn ? String(localized: "Selected") : String(localized: "Not selected"))
    }
}

/// A photo of this person's library.
struct FriendOwnPicture: View {
    let id: String
    let side: CGFloat
    #if os(macOS)
    @Environment(\.modelContext) private var context
    @State private var item: MediaItem?
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            PhoneRecapThumbnail(photoID: id, targetSize: CGSize(width: side, height: side))
            #else
            Paper.well
                .overlay {
                    if let item { ThumbnailView(item: item, width: 240, height: 240) }
                }
                .task(id: id) {
                    item = try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })).first
                }
            #endif
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: FriendBringSize.radius, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// Something to know, on a base of its own.
struct FriendBringNote: View {
    let fact: FriendAddFact

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: fact.symbol)
                .foregroundStyle(Paper.muted)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: fact.title)
                    .font(FriendBringSize.title)
                    .foregroundStyle(Paper.ink)
                if let detail = fact.detail {
                    Text(verbatim: detail)
                        .font(FriendBringSize.detail)
                        .foregroundStyle(Paper.muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .friendGroup()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("friends.bring.fact.\(fact.id)")
    }
}

// MARK: From which chapter

/// The chapters of this person (p15).
struct FriendBringChapters: View {
    let flow: FriendBringFlow

    var body: some View {
        if !flow.hasListed {
            WaitingIndicator()
                .frame(maxWidth: .infinity, minHeight: 160)
        } else if flow.chapters.isEmpty {
            PaperEmptyState(symbol: "book.closed", title: String(localized: "No chapters yet")) {}
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("friends.bring.noChapters")
        } else {
            VStack(alignment: .leading, spacing: 10) {
                LazyVStack(spacing: 0) {
                    ForEach(flow.chapters) { (chapter: FriendBringTools.Chapter) in
                        if chapter.id != flow.chapters.first?.id { Rectangle().fill(Paper.rule).frame(height: 1) }
                        row(chapter)
                    }
                }
                .padding(.horizontal, 16)
                .friendGroup()
                Text("Photos are compared on this device only. Nobody is told.", tableName: "Friends")
                    .font(FriendBringSize.detail)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
            }
        }
    }

    private func row(_ chapter: FriendBringTools.Chapter) -> some View {
        Button { Task { await flow.pick(chapter.id) } } label: {
            HStack(spacing: 12) {
                if let cover = chapter.cover { FriendOwnPicture(id: cover, side: FriendBringSize.picture) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: chapter.title)
                        .foregroundStyle(Paper.ink)
                    Text(verbatim: FriendWords.about(chapter, in: flow))
                        .font(FriendBringSize.detail.monospacedDigit())
                        .foregroundStyle(Paper.muted)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .font(.callout)
                    .foregroundStyle(Paper.accent)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("friends.bring.chapter")
    }
}
