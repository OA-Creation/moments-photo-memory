import MomentsCore
import SwiftUI

/// One chapter (or daily-life) section in the Moments tab: a Paper serif
/// section header (tapping a chapter header pushes `ChapterReadPage`) above a
/// responsive square photo grid supporting Apple-Photos-native 4-tier density
/// (`1 ↔ 3 ↔ 5 ↔ 9` columns), asynchronous thumbnail loading, warm loading
/// pulse, memory writer dots, and favorite/video indicators.
struct MomentsGridSectionView: View {
    let section: MomentsGridSection
    var tier: MomentsGridZoomTier = .defaultTier
    var onPhotoTap: ((MomentsPhotoEntry, ThumbnailImage?) -> Void)? = nil
    var onPhotoVisibilityChange: ((String, Bool) -> Void)? = nil

    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar

    private var gridSpacing: CGFloat {
        CGFloat(tier.gridSpacing)
    }

    private var horizontalInset: CGFloat {
        CGFloat(tier.horizontalInset)
    }

    private var columns: [GridItem] {
        Array(
            repeating: GridItem(.flexible(), spacing: gridSpacing),
            count: tier.columnCount
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader
                .padding(.horizontal, PhoneMetrics.textInset)

            LazyVGrid(columns: columns, spacing: gridSpacing) {
                ForEach(section.photos) { (photo: MomentsPhotoEntry) in
                    MomentsPhotoTileCell(
                        photo: photo,
                        tier: tier,
                        accessibilityLabelText: photoAccessibilityLabel(photo),
                        onTap: onPhotoTap,
                        onVisibilityChange: onPhotoVisibilityChange
                    )
                    .id(photo.id)
                }
            }
            .padding(.horizontal, horizontalInset)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("moments.section")
    }

    @ViewBuilder
    private var sectionHeader: some View {
        if let chapterID = section.chapterID {
            NavigationLink(value: PhoneRoute.chapter(chapterID)) {
                headerRow(showsDisclosure: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(headerAccessibilityLabel)
            .accessibilityIdentifier("moments.section.header")
        } else {
            headerRow(showsDisclosure: false)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                .accessibilityLabel(headerAccessibilityLabel)
                .accessibilityIdentifier("moments.section.header")
        }
    }

    private func headerRow(showsDisclosure: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: section.title)
                    .font(PaperType.title)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                if !subtitleText.isEmpty {
                    Text(verbatim: subtitleText)
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsDisclosure {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Paper.muted)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }

    private var subtitleText: String {
        var parts: [String] = []
        if let start = section.startDate {
            let end: Date = section.endDate ?? start
            parts.append(ChapterDateRange.text(from: start, to: end, locale: locale, calendar: calendar))
        }
        if section.photoCount > 0 || section.videoCount == 0 {
            parts.append(String(localized: "count.photos", defaultValue: "\(section.photoCount) photos"))
        }
        if section.videoCount > 0 {
            parts.append(String(localized: "\(section.videoCount) videos"))
        }
        return ChapterReadFormatting.dotJoin(parts)
    }

    private var headerAccessibilityLabel: String {
        if subtitleText.isEmpty {
            return section.title
        }
        return "\(section.title), \(subtitleText)"
    }

    private func photoAccessibilityLabel(_ photo: MomentsPhotoEntry) -> String {
        var parts: [String] = []
        if let place = photo.primaryPlaceName, !place.isEmpty {
            parts.append(place)
        } else if !photo.title.isEmpty {
            parts.append(photo.title)
        } else if !photo.chapterName.isEmpty {
            parts.append(photo.chapterName)
        }
        if let date = photo.date {
            parts.append(date.formatted(.dateTime.month().day().hour().minute().locale(locale)))
        }
        if photo.isFavorite {
            parts.append(String(localized: "Favorite"))
        }
        if photo.hasWrittenMemory {
            parts.append(String(localized: "Written"))
        }
        return parts.isEmpty ? photo.id : parts.joined(separator: ", ")
    }
}

/// Interactive grid cell wrapping `MomentsPhotoTile` so `9 列` taps step down to
/// `5 列` anchored on `photo.id` while `5 / 3 / 1 列` taps open `WritingPage`
/// directly and register any loaded bitmap as a Frame-0 hot texture. A long
/// press opens the photo's menu (favorite) with the photo lifted above it, as
/// in Photos (maple 2026-12-12).
private struct MomentsPhotoTileCell: View {
    let photo: MomentsPhotoEntry
    let tier: MomentsGridZoomTier
    let accessibilityLabelText: String
    let onTap: ((MomentsPhotoEntry, ThumbnailImage?) -> Void)?
    let onVisibilityChange: ((String, Bool) -> Void)?

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(PhoneActions.self) private var actions: PhoneActions?
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @State private var image: ThumbnailImage?
    @State private var imageEdition: Int?
    /// Bumped when the tile grows past the picture it has, to load a
    /// sharper one (the tile's size is not part of its load key, so a
    /// pinch that lays the grid out again restarts no loads).
    @State private var reloadToken = 0

    private var targetSide: CGFloat {
        CGFloat(tier.thumbnailTargetSidePoints)
    }

    private var tileCornerRadius: CGFloat {
        switch tier {
        case .oneColumn: PhoneRadius.photo
        case .threeColumns: PhoneRadius.thumbnail
        case .fiveColumns: PaperRadius.mark
        case .nineColumns: .zero
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: tileCornerRadius, style: .continuous)
        let target = CGSize(width: targetSide, height: targetSide)
        let edition: Int = thumbnails.edition(of: photo.id)
        // A picture the tile has at least as sharp as its size comes first:
        // a smaller one the cache holds for this size never replaces it.
        let sharpEnough: ThumbnailImage? = imageEdition == edition && isSharpEnough(image, side: targetSide) ? image : nil
        let picture: ThumbnailImage? = sharpEnough
            ?? thumbnails.cachedImage(for: photo.id, size: target, scale: displayScale)
            ?? image
            ?? thumbnails.bestCachedImage(for: photo.id)
        let loadKey: String = "\(photo.id)|\(edition)|\(Int(displayScale))|\(reloadToken)"

        Group {
            if let onTap {
                Button {
                    onTap(photo, picture)
                } label: {
                    tileContent(shape: shape, picture: picture)
                }
            } else {
                NavigationLink(value: PhoneRoute.photo(photo.id, memoryID: nil)) {
                    tileContent(shape: shape, picture: picture)
                }
            }
        }
        .buttonStyle(MomentsTileButtonStyle())
        .phonePhotoContextMenu(photoID: photo.id) {
            if let actions {
                let favoriteKey: LocalizedStringKey = photo.isFavorite ? "Unfavorite" : "Favorite"
                Button {
                    actions.toggleFavorite(
                        for: photo.id,
                        foldedIDs: shelf?.foldedPhotoIDs(for: photo.id) ?? [photo.id]
                    )
                } label: {
                    Label(favoriteKey, systemImage: photo.isFavorite ? "heart.slash" : "heart")
                }
                .accessibilityIdentifier("moments.photo.favorite")
            }
        }
        .background {
            MomentsTileFrameProbe(photoID: photo.id)
                .accessibilityHidden(true)
        }
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityIdentifier("moments.photo")
        .onAppear {
            onVisibilityChange?(photo.id, true)
        }
        .onDisappear {
            onVisibilityChange?(photo.id, false)
        }
        .onChange(of: targetSide) { (_: CGFloat, newSide: CGFloat) in
            if !isSharpEnough(image, side: newSide) {
                reloadToken &+= 1
            }
        }
        .task(id: loadKey) {
            let edition: Int = thumbnails.edition(of: photo.id)
            // Smaller tiles (a pinch or a tap to more columns) keep the
            // sharper picture they have rather than take a smaller one.
            if imageEdition == edition, isSharpEnough(image, side: targetSide) {
                return
            }
            if let immediate = thumbnails.cachedImage(for: photo.id, size: target, scale: displayScale) {
                image = immediate
                imageEdition = edition
                return
            }
            // While iCloud sends the sharp copy (Optimize iPhone Storage), the
            // smaller copy already on this phone stands in on a gray tile, as
            // in Photos; it never replaces a picture already shown.
            let loaded: ThumbnailImage? = await thumbnails.tileImage(
                for: photo.id,
                size: target,
                scale: displayScale,
                onOpportunisticPreview: { (preview: ThumbnailImage) in
                    let best: ThumbnailImage? = thumbnails.bestCachedImage(for: photo.id)
                    guard image == nil, best == nil || best === preview else { return }
                    withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                        image = preview
                    }
                }
            )
            guard !Task.isCancelled, let loaded else { return }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                image = loaded
                imageEdition = edition
            }
        }
    }

    /// Whether `image` has at least the pixels a tile `side` points wide
    /// shows.
    private func isSharpEnough(_ image: ThumbnailImage?, side: CGFloat) -> Bool {
        guard let image else { return false }
        return image.size.width * image.scale >= side * displayScale * 0.98
    }

    @ViewBuilder
    private func tileContent(shape: RoundedRectangle, picture: ThumbnailImage?) -> some View {
        let badgeInset: CGFloat = tier == .fiveColumns ? 4 : 6
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                ZStack {
                    placeholderSurface(isLoaded: picture != nil)
                    if let picture {
                        Image(uiImage: picture)
                            .resizable()
                            .scaledToFill()
                            .transition(.opacity)
                    }
                }
            }
            .clipShape(shape)
            .overlay(alignment: .bottomLeading) {
                if tier.showsWriterDot, let writers = photo.writers {
                    PhoneWriterDot(writers: writers)
                        .scaleEffect(tier == .fiveColumns ? 0.8 : 1)
                        .padding(tier == .fiveColumns ? 5 : 8)
                }
            }
            .overlay(alignment: .topTrailing) {
                if tier.showsFavoriteHeart, photo.isFavorite {
                    Image(systemName: "heart.fill")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .shadow(color: Paper.shadow.opacity(0.45), radius: 2, y: 1)
                        .padding(badgeInset)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if tier.showsMediaBadge {
                    PhoneMediaTileBadge(
                        isVideo: photo.isVideo,
                        duration: tier.showsMediaDurationText ? actions?.mediaDuration(for: photo.id) : nil,
                        isLivePhoto: actions?.isLivePhoto(for: photo.id) ?? false
                    )
                }
            }
            .contentShape(shape)
    }

    @ViewBuilder
    private func placeholderSurface(isLoaded: Bool) -> some View {
        if isLoaded || reduceMotion {
            Paper.well
        } else {
            Paper.well
                .phaseAnimator([false, true]) { (surface: PlaceholderContentView<Color>, breathing: Bool) in
                    surface.opacity(breathing ? 0.58 : 1.0)
                } animation: { _ in
                    Motion.open
                }
        }
    }
}

/// Scales a Moments grid tile to 0.965 on touch-down with `Motion.press`
/// (motion spec section 6.1; static under Reduce Motion).
private struct MomentsTileButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed: Bool = configuration.isPressed && !reduceMotion
        configuration.label
            .scaleEffect(pressed ? 0.965 : 1)
            .animation(Motion.animation(Motion.press, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}
