import MomentsCore
import SwiftUI

extension View {
    /// The long-press menu on a photo, as in Photos (maple 2026-12-12): the
    /// system context menu, with the photo lifted above it at its own shape.
    ///
    /// The preview is hosted by the system outside the page, so it does not
    /// inherit the page's environment: `PhoneThumbnails` and `ChapterShelf`
    /// are handed to it here, or reading them would crash.
    func phonePhotoContextMenu<MenuItems: View>(
        photoID: String,
        fallbackAspectRatio: CGFloat = 1,
        @ViewBuilder menuItems: @escaping () -> MenuItems
    ) -> some View {
        modifier(PhonePhotoContextMenu(
            photoID: photoID,
            fallbackAspectRatio: fallbackAspectRatio,
            menuItems: menuItems
        ))
    }
}

private struct PhonePhotoContextMenu<MenuItems: View>: ViewModifier {
    let photoID: String
    let fallbackAspectRatio: CGFloat
    @ViewBuilder let menuItems: () -> MenuItems

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?

    func body(content: Content) -> some View {
        content.contextMenu {
            menuItems()
        } preview: {
            PhonePhotoContextPreview(photoID: photoID, fallbackAspectRatio: fallbackAspectRatio)
                .environment(thumbnails)
                .environment(shelf)
        }
    }
}

/// The lifted photo above a photo's long-press menu: the whole photo at its
/// own aspect ratio (kept between a tall and a wide limit so the menu still
/// fits), drawn from the bitmap already in memory on the first frame and
/// sharpened when a larger one arrives.
struct PhonePhotoContextPreview: View {
    let photoID: String
    var fallbackAspectRatio: CGFloat = 1

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: ThumbnailImage?

    /// The preview's width in points.
    static let width: CGFloat = 330

    /// The aspect ratio (width / height) the preview is drawn at: the photo's
    /// own (`known`, from the library, else the bitmap in memory, else the
    /// tile's), clamped so a panorama or a tall screenshot still leaves room
    /// for the menu.
    static func aspectRatio(known: CGFloat?, imageSize: CGSize?, fallback: CGFloat) -> CGFloat {
        let raw: CGFloat
        if let known, known > 0, known.isFinite {
            raw = known
        } else if let imageSize, imageSize.width > 0, imageSize.height > 0 {
            raw = imageSize.width / imageSize.height
        } else {
            raw = fallback > 0 ? fallback : 1
        }
        return min(max(raw, 0.6), 1.8)
    }

    var body: some View {
        let cached: ThumbnailImage? = thumbnails.bestCachedImage(for: photoID)
        let picture: ThumbnailImage? = loaded ?? cached
        let ratio: CGFloat = Self.aspectRatio(
            known: shelf?.aspectRatio(for: photoID).map { CGFloat($0) },
            imageSize: cached?.size,
            fallback: fallbackAspectRatio
        )
        let longEdge: Int = Int((Self.width / min(ratio, 1) * displayScale).rounded(.up))

        ZStack {
            Paper.well
            if let picture {
                PhoneFocusedFill(image: picture, focus: shelf?.photoFocus(for: photoID))
            } else {
                Image(systemName: "photo")
                    .font(.largeTitle)
                    .foregroundStyle(Paper.muted)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: Self.width, height: Self.width / ratio)
        .clipped()
        .task(id: photoID) {
            let sharper: ThumbnailImage? = await thumbnails.image(for: photoID, longEdgePixels: longEdge)
            guard !Task.isCancelled, let sharper else { return }
            loaded = sharper
        }
    }
}
