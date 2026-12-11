import MomentsCore
import SwiftUI

/// One chapter (or daily-life) section in the Moments tab: a Paper serif
/// section header (tapping a chapter header pushes `ChapterReadPage`) above a
/// compact 3-column square photo grid with asynchronous thumbnail loading,
/// memory writer dots, and favorite/video indicators.
struct MomentsGridSectionView: View {
    let section: MomentsGridSection

    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar

    private let columns: [GridItem] = Array(
        repeating: GridItem(.flexible(), spacing: 4),
        count: 3
    )

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader
                .padding(.horizontal, PhoneMetrics.textInset)

            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(section.photos) { (photo: MomentsPhotoEntry) in
                    NavigationLink(value: PhoneRoute.photo(photo.id, memoryID: nil)) {
                        MomentsPhotoTile(photo: photo)
                    }
                    .buttonStyle(MomentsTileButtonStyle())
                    .accessibilityLabel(photoAccessibilityLabel(photo))
                    .accessibilityIdentifier("moments.photo")
                }
            }
            .padding(.horizontal, PhoneMetrics.screenInset)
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

/// Square asynchronous thumbnail tile for the Moments 3-column grid: draws a
/// cached image on frame one when available, decodes off the main thread
/// otherwise, fades in with `Motion.fadeIn`, and carries lightweight writer and
/// favorite indicators matching the `ChapterRead` photo style.
private struct MomentsPhotoTile: View {
    let photo: MomentsPhotoEntry

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(PhoneActions.self) private var actions: PhoneActions?
    @State private var image: ThumbnailImage?

    private static let targetSide: CGFloat = 160

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous)
        let target = CGSize(width: Self.targetSide, height: Self.targetSide)
        let cached: ThumbnailImage? = thumbnails.cachedImage(for: photo.id, size: target, scale: displayScale)
            ?? thumbnails.bestCachedImage(for: photo.id)
        let picture: ThumbnailImage? = image ?? cached
        let loadKey: String = "\(photo.id)|\(thumbnails.edition(of: photo.id))|\(Int(displayScale))"

        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                ZStack {
                    Paper.well
                    if let picture {
                        Image(uiImage: picture)
                            .resizable()
                            .scaledToFill()
                            .transition(.opacity)
                    }
                }
            }
            .clipShape(shape)
            .writerDot(photo.writers)
            .overlay(alignment: .topTrailing) {
                if photo.isFavorite {
                    Image(systemName: "heart.fill")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .shadow(color: Paper.shadow.opacity(0.45), radius: 2, y: 1)
                        .padding(6)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                PhoneMediaTileBadge(
                    isVideo: photo.isVideo,
                    duration: actions?.mediaDuration(for: photo.id),
                    isLivePhoto: actions?.isLivePhoto(for: photo.id) ?? false
                )
            }
            .contentShape(shape)
            .simultaneousGesture(
                TapGesture().onEnded {
                    if let picture {
                        thumbnails.registerHotTexture(for: photo.id, image: picture)
                    }
                }
            )
            .task(id: loadKey) {
                if let immediate = thumbnails.cachedImage(for: photo.id, size: target, scale: displayScale) {
                    image = immediate
                    return
                }
                let loaded: ThumbnailImage? = await thumbnails.image(for: photo.id, size: target, scale: displayScale)
                guard !Task.isCancelled, let loaded else { return }
                withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                    image = loaded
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
