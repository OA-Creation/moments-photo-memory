import MomentsCore
import SwiftUI

/// The right column while a page is selected: its layouts, swapping a photo,
/// leaving out the words, and going back to the automatic page.
struct AlbumPageEditor: View {
    let book: AlbumBook
    let index: Int
    let page: AlbumPageInfo
    /// Photos of the page's section that are not in the book.
    let spares: [String]
    /// The photos on it with words the book may print.
    let written: Set<String>
    @Binding var edits: AnnualAlbumEdits
    let close: () -> Void

    @State private var swapping: String?

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // The photo can leave the page by other ways than this one.
                if let shown = swapping, page.photoIDs.contains(shown) { candidates(for: shown) } else { actions }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(3)
        }
        .scrollIndicators(.automatic)
        .onChange(of: page.key) { swapping = nil }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recapPDF.pageEditor")
    }

    @ViewBuilder
    private var actions: some View {
        header(String(localized: "Page \(index + 1)", table: "Review"), button: String(localized: "Done", table: "Review"), id: "recapPDF.pageDone", action: close)
        if page.layouts.count > 1 {
            section(String(localized: "Change Layout", table: "Review")) {
                LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 10) {
                    ForEach(page.layouts.indices, id: \.self) { layout in
                        choice(isSelected: layout == page.layout, label: String(localized: "Layout \(layout + 1)", table: "Review"), id: "recapPDF.layout.\(layout)") {
                            edits.setLayout(layout, on: page)
                        } content: {
                            AlbumPageView(book: book, page: page.layouts[layout], isCover: false, width: 62)
                        }
                    }
                }
            }
        }
        if !photos.isEmpty {
            section(String(localized: "Click a photo to swap it", table: "Review")) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), alignment: .leading, spacing: 8) {
                    ForEach(photos, id: \.self) { id in
                        photo(id, id: "recapPDF.swap") { swapping = id }
                    }
                }
            }
        }
        if !written.isEmpty {
            HStack(spacing: 10) {
                Text(String(localized: "No words on this page", table: "Review")).font(.callout).foregroundStyle(Paper.ink)
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { page.photoIDs.allSatisfy(edits.wordless.contains) },
                    set: { edits.setWordless($0, on: page) }
                ))
                .labelsHidden().toggleStyle(.switch)
                .accessibilityLabel(String(localized: "No words on this page", table: "Review"))
                .accessibilityIdentifier("recapPDF.wordless")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
        }
        Button(String(localized: "Restore Automatic Layout", table: "Review")) { edits.restore(page) }
            .disabled(!edits.changes(page)).accessibilityIdentifier("recapPDF.restorePage")
    }

    /// The photos of this page that another one can stand in for.
    private var photos: [String] { page.photoIDs.filter { !page.choices(for: $0, spares: spares).isEmpty } }

    @ViewBuilder
    private func candidates(for shown: String) -> some View {
        header(String(localized: "Swap with…", table: "Review"), button: String(localized: "Back", table: "Review"), id: "recapPDF.swapBack") { swapping = nil }
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Photos from \(book.headings[page.sectionID] ?? "") that are not in the book. Only this one changes.", table: "Review"))
            if edits.swapTakesWords(of: shown, written: written) {
                Text(String(localized: "The old photo’s words leave this page too. They stay in Moments.", table: "Review"))
                    .accessibilityIdentifier("recapPDF.swapWords")
            }
        }
        .font(.callout).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
        LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 10) {
            ForEach(page.choices(for: shown, spares: spares), id: \.self) { id in
                photo(id, id: "recapPDF.candidate") {
                    edits.swap(shown, for: id, on: page)
                    swapping = nil
                }
            }
        }
    }

    // MARK: Parts

    private func header(_ title: String, button: String, id: String, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.headline).foregroundStyle(Paper.ink)
            Spacer(minLength: 8)
            Button(button, action: action).buttonStyle(.plain).foregroundStyle(Paper.accent).accessibilityIdentifier(id)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.callout).foregroundStyle(Paper.muted)
            content()
        }
    }

    private func choice<Content: View>(isSelected: Bool, label: String, id: String, action: @escaping () -> Void, @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            content().padding(3).overlay {
                if isSelected { RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous).strokeBorder(Paper.accent, lineWidth: 2) }
            }
        }
        .buttonStyle(.plain).accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : []).accessibilityIdentifier(id)
    }

    private func photo(_ photoID: String, id: String, action: @escaping () -> Void) -> some View {
        let caption = book.caption(photoID)
        return Button(action: action) {
            Paper.well.aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let source = book.sources[photoID]?.thumbnail { ThumbnailView(source: source, width: 224, height: 224) }
                }
                .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(caption.isEmpty ? String(localized: "Photo", table: "Review") : caption)
        .accessibilityIdentifier(id)
    }
}
