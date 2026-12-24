import MomentsCore
import SwiftUI

enum PhoneAlbumRoute: Hashable {
    /// The page being changed, then the photos one on it can be swapped for.
    case page, swap(photoID: String)
}

/// Where someone is in the book on a memory book sheet.
struct PhoneAlbumBrowsing: Equatable {
    var spread = 0
    var path: [PhoneAlbumRoute] = []
    private(set) var page: AlbumPageInfo?

    mutating func open(_ page: AlbumPageInfo) {
        self.page = page
        path = [.page]
    }

    /// The page being changed stays in view when the pages move. A swap or
    /// hidden words can take it away.
    mutating func follow(in pages: [MemoryBookPage]) {
        guard !path.isEmpty, let open = page else { return }
        guard let index = open.index(in: pages) else {
            path = []
            return
        }
        page = pages[index].album
        spread = (index + 1) / 2
    }
}

/// The whole book to look through: one spread large, all of them in a strip.
struct PhoneAlbumBookView: View {
    /// Nil until the first layout is there.
    let book: AlbumBook?
    let isWaiting: Bool
    let notes: [String]
    @Binding var browsing: PhoneAlbumBrowsing
    @State private var shownSpread: Int?
    @State private var stripPosition: Int?

    var body: some View {
        VStack(spacing: 10) {
            if let book, !book.pages.isEmpty {
                let spreads = AlbumSpread.all(pageCount: book.pages.count)
                let current = min(max(0, browsing.spread), spreads.count - 1)
                stage(book, spreads)
                Text(verbatim: book.name(of: spreads[current]) + " · " + AlbumBook.numbers(of: spreads[current]))
                    .font(.subheadline).foregroundStyle(Paper.muted).lineLimit(1).accessibilityIdentifier("phone.album.spreadName")
                strip(book, spreads, current: current)
                ForEach(notes, id: \.self) { note in
                    Text(note).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted).multilineTextAlignment(.center)
                }
            } else {
                Color.clear.frame(height: 240)
            }
        }
        .padding(10).frame(maxWidth: .infinity)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
        .overlay {
            if isWaiting { WaitingIndicator(explanation: String(localized: "Laying out pages…", table: "Review")) }
        }
    }

    private func stage(_ book: AlbumBook, _ spreads: [AlbumSpread]) -> some View {
        let ratio = CGFloat(book.metrics.pageWidth / book.metrics.pageHeight)
        return Color.clear.aspectRatio(ratio * 2, contentMode: .fit).overlay {
            GeometryReader { geometry in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(spreads) { spread in
                            // Room for the shadow around the paper.
                            pages(book, spread, width: max(1, geometry.size.width / 2 - 10), opens: true)
                                .shadow(color: Paper.shadow.opacity(0.12), radius: 6, y: 2)
                                .frame(width: geometry.size.width, height: geometry.size.height)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $shownSpread)
                .scrollIndicators(.hidden)
            }
        }
        // The book can have got shorter.
        .onAppear { shownSpread = min(browsing.spread, spreads.count - 1) }
        .onChange(of: spreads.count) { _, count in if browsing.spread >= count { browsing.spread = count - 1 } }
        .onChange(of: shownSpread) { _, now in if let now { browsing.spread = now } }
        .onChange(of: browsing.spread) { _, now in if shownSpread != now { shownSpread = now } }
        .accessibilityElement(children: .contain).accessibilityIdentifier("phone.album.stage")
    }

    private func pages(_ book: AlbumBook, _ spread: AlbumSpread, width: CGFloat, opens: Bool = false) -> some View {
        HStack(spacing: 0) {
            ForEach(spread.pages, id: \.self) { index in
                let page = AlbumPageView(book: book, page: book.pages[index], isCover: index == 0, width: width)
                    .overlay(alignment: index.isMultiple(of: 2) ? .leading : .trailing) {
                        if spread.pages.count == 2 { AlbumFold(towardsRight: !index.isMultiple(of: 2)).frame(width: width * 0.07) }
                    }
                // The cover and the map pages only show.
                if opens, let info = book.pages[index].album {
                    Button { browsing.open(info) } label: { page.contentShape(Rectangle()) }
                        .buttonStyle(.plain).accessibilityLabel(book.spokenPage(index)).accessibilityIdentifier("phone.album.page")
                } else {
                    page.accessibilityElement().accessibilityLabel(book.spokenPage(index))
                }
            }
        }
        .environment(\.colorScheme, .light)
    }

    private func strip(_ book: AlbumBook, _ spreads: [AlbumSpread], current: Int) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 12) {
                ForEach(spreads) { spread in
                    let isCurrent = spread.id == current
                    Button { browsing.spread = spread.id } label: {
                        VStack(spacing: 4) {
                            pages(book, spread, width: 34).padding(3).overlay {
                                if isCurrent { RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous).strokeBorder(Paper.accent, lineWidth: 2) }
                            }
                            Text(book.name(of: spread)).font(.caption).lineLimit(1)
                                .foregroundStyle(isCurrent ? Paper.accent : Paper.muted).frame(maxWidth: 92)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(book.name(of: spread) + " · " + AlbumBook.numbers(of: spread))
                    .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
                    .accessibilityIdentifier("phone.album.spread.\(spread.id)")
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition(id: $stripPosition, anchor: .center)
        .scrollIndicators(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { stripPosition = current }
        .onChange(of: current) { _, now in stripPosition = now }
    }
}

/// The page being changed and what can be done with it.
struct PhoneAlbumPageContext {
    let book: AlbumBook
    let index: Int
    let page: AlbumPageInfo
    /// Photos of the page's section that are not in the book.
    let spares: [String]
    /// The photos on it with words the book may print.
    let written: Set<String>
    let edits: Binding<AnnualAlbumEdits>
}

/// The pages a memory book sheet pushes: one page to change, and the photos
/// one on it can be swapped for.
struct PhoneAlbumPageEditor: View {
    let route: PhoneAlbumRoute
    /// Asked with the page in `browsing`, which this view reads itself: the
    /// sheet is not drawn again when a page is opened, so a value it handed
    /// over would still be the one from before the tap.
    let context: @MainActor (AlbumPageInfo?) -> PhoneAlbumPageContext?
    @Binding var browsing: PhoneAlbumBrowsing
    @Environment(PhoneThumbnails.self) private var thumbnails

    var body: some View {
        let context = self.context(browsing.page)
        PhoneSheetPage {
            if let context {
                VStack(alignment: .leading, spacing: 16) {
                    switch route {
                    case .page: actions(context)
                    case let .swap(shown): candidates(for: shown, context)
                    }
                }
            }
        }
        .navigationTitle(title(context))
    }

    private func title(_ context: PhoneAlbumPageContext?) -> String {
        if case .swap = route { return String(localized: "Swap with…", table: "Review") }
        return context.map { AlbumBook.pageName($0.index) } ?? ""
    }

    @ViewBuilder
    private func actions(_ context: PhoneAlbumPageContext) -> some View {
        let page = context.page, edits = context.edits
        AlbumPageView(book: context.book, page: context.book.pages[context.index], isCover: false, width: 228)
            .shadow(color: Paper.shadow.opacity(0.12), radius: 6, y: 2)
            .padding(14).frame(maxWidth: .infinity)
            .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
            .accessibilityElement().accessibilityLabel(context.book.spokenPage(context.index)).accessibilityIdentifier("phone.album.editedPage")
        if page.layouts.count > 1 {
            section(String(localized: "Change Layout", table: "Review")) {
                HStack(spacing: 10) {
                    ForEach(page.layouts.indices, id: \.self) { layout in
                        let isSelected = layout == page.layout
                        Button { edits.wrappedValue.setLayout(layout, on: page) } label: {
                            AlbumPageView(book: context.book, page: page.layouts[layout], isCover: false, width: 66).padding(3).overlay {
                                if isSelected { RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous).strokeBorder(Paper.accent, lineWidth: 2) }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "Layout \(layout + 1)", table: "Review"))
                        .accessibilityAddTraits(isSelected ? .isSelected : []).accessibilityIdentifier("phone.album.layout.\(layout)")
                    }
                }
            }
        }
        let photos = page.photoIDs.filter { !page.choices(for: $0, spares: context.spares).isEmpty }
        if !photos.isEmpty {
            section(String(localized: "Tap a photo to swap it", table: "Review")) {
                grid(photos, columns: 4, in: context.book, id: "phone.album.swap") { browsing.path.append(.swap(photoID: $0)) }
            }
        }
        if !context.written.isEmpty {
            PhoneExportRow(label: String(localized: "No words on this page", table: "Review")) {
                Toggle("", isOn: Binding(
                    get: { page.photoIDs.allSatisfy(edits.wrappedValue.wordless.contains) },
                    set: { edits.wrappedValue.setWordless($0, on: page) }
                ))
                .labelsHidden().accessibilityLabel(Text("No words on this page", tableName: "Review")).accessibilityIdentifier("phone.album.wordless")
            }.phoneGroup()
        }
        PhoneActionButton(String(localized: "Restore Automatic Layout", table: "Review"), kind: .plain, size: .small) { edits.wrappedValue.restore(page) }
            .disabled(!edits.wrappedValue.changes(page)).frame(maxWidth: .infinity).accessibilityIdentifier("phone.album.restore")
    }

    @ViewBuilder
    private func candidates(for shown: String, _ context: PhoneAlbumPageContext) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Photos from \(context.book.headings[context.page.sectionID] ?? "") that are not in the book. Only this one changes.", table: "Review"))
            if context.edits.wrappedValue.swapTakesWords(of: shown, written: context.written) {
                Text(String(localized: "The old photo’s words leave this page too. They stay in Moments.", table: "Review"))
                    .accessibilityIdentifier("phone.album.swapWords")
            }
        }
        .font(.subheadline).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
        grid(context.page.choices(for: shown, spares: context.spares), columns: 3, in: context.book, id: "phone.album.candidate") { id in
            // The page can have moved on while this list was open.
            if context.page.photoIDs.contains(shown) { context.edits.wrappedValue.swap(shown, for: id, on: context.page) }
            browsing.path = [.page]
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.footnote).foregroundStyle(Paper.muted)
            content()
        }
    }

    private func grid(_ photos: [String], columns: Int, in book: AlbumBook, id: String, action: @escaping (String) -> Void) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
            ForEach(photos, id: \.self) { photo in
                let caption = book.caption(photo)
                Button { action(photo) } label: {
                    Color.clear.aspectRatio(1, contentMode: .fit)
                        .overlay { PhoneAlbumThumb(photoID: photo, thumbnails: thumbnails) }
                        .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(caption.isEmpty ? String(localized: "Photo", table: "Review") : caption).accessibilityIdentifier(id)
            }
        }
    }
}

extension PhoneThumbnails {
    /// The photos of the pages on screen, in two sizes only so the cache is
    /// not filled with others.
    var albumPageLoader: AlbumPagePainter.Loader {
        { [self] source, pixels in
            if let image = await image(for: source.id, longEdgePixels: pixels > 320 ? 1_024 : 320)?.cgImage { return image }
            return await MainActor.run { bestCachedImage(for: source.id)?.cgImage }
        }
    }
}

enum PhoneAlbumWords {
    /// "18 pages. Tap a page to change it. · 1 page changed"
    static func summary(_ pages: [MemoryBookPage], edits: AnnualAlbumEdits) -> String {
        let hint = String(localized: "\(pages.count) pages. Tap a page to change it.", table: "Review")
        let changed = pages.compactMap(\.album).filter { edits.changes($0) }.count
        return changed == 0 ? hint : hint + " · " + String(localized: "\(changed) pages changed", table: "Review")
    }
}
