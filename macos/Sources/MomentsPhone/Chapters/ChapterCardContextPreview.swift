import MomentsCore
import SwiftUI

extension View {
    /// The long-press menu on a chapter card (maple 2026-12-12): the system
    /// context menu with the chapter lifted above it, its cover large over
    /// its date, name, cities and photo count.
    ///
    /// The preview is hosted by the system outside the page, so it does not
    /// inherit the page's environment: `PhoneThumbnails` and `ChapterShelf`
    /// are handed to it here, or reading them would crash.
    func chapterCardContextMenu<MenuItems: View>(
        card: ChapterCard,
        @ViewBuilder menuItems: @escaping () -> MenuItems
    ) -> some View {
        modifier(ChapterCardContextMenu(card: card, menuItems: menuItems))
    }
}

private struct ChapterCardContextMenu<MenuItems: View>: ViewModifier {
    let card: ChapterCard
    @ViewBuilder let menuItems: () -> MenuItems

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?

    func body(content: Content) -> some View {
        content.contextMenu {
            menuItems()
        } preview: {
            ChapterCardContextPreview(card: card)
                .environment(thumbnails)
                .environment(shelf)
        }
    }
}

/// The chapter lifted above its card's long-press menu: the lead cover photo
/// framed on its focus, then the date, the serif name, the cities and the
/// photo count on raised paper.
struct ChapterCardContextPreview: View {
    let card: ChapterCard

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @State private var coverImage: ThumbnailImage?

    private let previewWidth: CGFloat = 330
    private let photoHeight: CGFloat = 220

    var body: some View {
        let leadID: String? = card.coverPhotoIDs.first
        let size = CGSize(width: previewWidth, height: photoHeight)
        let picture: ThumbnailImage? = coverImage
            ?? leadID.flatMap { (id: String) -> ThumbnailImage? in
                thumbnails.cachedImage(for: id, size: size, scale: displayScale) ?? thumbnails.bestCachedImage(for: id)
            }
        let focus: CoverFocus? = leadID.flatMap { (id: String) -> CoverFocus? in
            shelf?.coverFocus(for: card.id, photoID: id) ?? shelf?.photoFocus(for: id)
        }

        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Paper.well
                if let picture {
                    PhoneFocusedFill(image: picture, focus: focus)
                } else {
                    Image(systemName: "book.pages")
                        .font(.headline)
                        .imageScale(.large)
                        .foregroundStyle(Paper.muted)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: previewWidth, height: photoHeight)
            .clipped()

            VStack(alignment: .leading, spacing: 4) {
                if let start = card.startDate {
                    Text(ChapterDateRange.text(from: start, to: card.endDate ?? start, locale: locale, calendar: calendar))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                }
                Text(card.name)
                    .font(PaperType.title)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(2)
                HStack(spacing: 8) {
                    if let cities = ChapterCardPresentation.citiesLine(card.cityNames) {
                        Text(cities)
                            .font(.subheadline)
                            .foregroundStyle(Paper.ink)
                            .lineLimit(1)
                    }
                    Text(String(localized: "\(card.photoCount) photos"))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(width: previewWidth, alignment: .leading)
            .background(Paper.raised)
        }
        .frame(width: previewWidth)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chapters.card.preview")
        .task(id: leadID) {
            guard let leadID else { return }
            let loaded: ThumbnailImage? = await thumbnails.image(for: leadID, size: size, scale: displayScale)
            guard !Task.isCancelled, let loaded else { return }
            coverImage = loaded
        }
    }
}
