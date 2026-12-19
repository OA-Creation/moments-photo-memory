import MomentsCore
import SwiftUI

/// One chapter card on the Chapters page (approved mock-ups A3 and N2):
/// three staggered white-bordered prints on the left, date (and optional kind),
/// serif title with a dashed paper rule, cities, photo count, both people's
/// memory counts, and the small glass "Shared" mark in the top trailing corner.
struct ChapterCardRow: View {
    let card: ChapterCard
    /// When a filter is active, how many photos in this chapter match it.
    let matchingPhotoCount: Int?
    /// Non-trip chapter kind label (e.g. Celebration / Daily life), if any.
    var kindLabel: String? = nil

    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    var body: some View {
        let stackedVertically: Bool = dynamicTypeSize >= .xxLarge
        Group {
            if stackedVertically {
                VStack(alignment: .leading, spacing: 14) {
                    headerBadgeRow
                    ChapterPrintStack(photoIDs: card.coverPhotoIDs, chapterID: card.id)
                    details(includeTopRow: false)
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    ChapterPrintStack(photoIDs: card.coverPhotoIDs, chapterID: card.id)
                    details(includeTopRow: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .phoneCard(padding: 16)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    @ViewBuilder
    private func details(includeTopRow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if includeTopRow {
                headerBadgeRow
            }
            Text(card.name)
                .font(PaperType.title)
                .foregroundStyle(Paper.ink)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if let greyLine = ownerGreyLine {
                Text(verbatim: greyLine)
                    .font(.caption2)
                    .foregroundStyle(Paper.muted)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                    .accessibilityIdentifier("chapters.card.ownerName")
            }

            ChapterDashedRule()
                .padding(.vertical, 2)

            if let cities = ChapterCardPresentation.citiesLine(card.cityNames) {
                Text(cities)
                    .font(.subheadline)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
            }

            Text(countText)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(Paper.muted)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)

            if card.ownMemoryCount > 0 || card.partnerMemoryCount > 0 {
                memoryCountsRow
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var headerBadgeRow: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                if let dateLine = formattedDateLine {
                    Text(dateLine)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(kindLabel != nil ? Paper.accent : Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let kindLabel {
                    Text(kindLabel)
                        .font(.caption)
                        .foregroundStyle(Paper.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if card.isShared {
                    PhoneGlassChip("Shared", symbol: "person.2", size: .small)
                }
            }
        } else {
            HStack(alignment: .top, spacing: 6) {
                if let dateLine = formattedDateLine {
                    Text(dateLine)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(kindLabel != nil ? Paper.accent : Paper.muted)
                        .lineLimit(2)
                        .minimumScaleFactor(0.82)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: PhoneMetrics.smallChip, alignment: .leading)
                } else if let kindLabel {
                    Text(kindLabel)
                        .font(.caption)
                        .foregroundStyle(Paper.accent)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: PhoneMetrics.smallChip, alignment: .leading)
                } else {
                    Spacer(minLength: 0)
                }

                if card.isShared {
                    PhoneGlassChip("Shared", symbol: "person.2", size: .small)
                        .fixedSize()
                }
            }
        }
    }

    private var memoryCountsRow: some View {
        HStack(spacing: 6) {
            if card.ownMemoryCount > 0 {
                HStack(spacing: 4) {
                    ChapterWriterAvatar(isOwn: true)
                    Text(verbatim: "\(card.ownMemoryCount)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                }
            }
            if card.partnerMemoryCount > 0 {
                HStack(spacing: 4) {
                    ChapterWriterAvatar(isOwn: false)
                    Text(verbatim: "\(card.partnerMemoryCount)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                }
            }
            Text("memories")
                .font(.caption)
                .foregroundStyle(Paper.muted)
                .lineLimit(1)
        }
    }

    private var formattedDateLine: String? {
        guard let start = card.startDate else { return nil }
        let end: Date = card.endDate ?? start
        let range: String = ChapterDateRange.text(from: start, to: end, locale: locale, calendar: calendar)
        if let kindLabel {
            return "\(kindLabel) · \(range)"
        }
        return range
    }

    private var displayedPhotoCount: Int {
        matchingPhotoCount ?? card.photoCount
    }

    private var countText: String {
        if matchingPhotoCount != nil {
            return String(localized: "\(displayedPhotoCount) photos")
        }
        var parts: [String] = []
        if card.photoCount > 0 || card.videoCount == 0 {
            parts.append(String(localized: "\(card.photoCount) photos"))
        }
        if card.videoCount > 0 {
            parts.append(String(localized: "\(card.videoCount) videos"))
        }
        return parts.joined(separator: " · ")
    }

    private var ownerGreyLine: String? {
        guard card.isAliased else { return nil }
        let ownerName = PhoneChapterAliasOwnerName.resolve(partnerName: partnerName, people: people?.people)
        return ChapterDisplayTitleResolver.localizedOwnerGreyLine(real: card.realName, ownerDisplayName: ownerName)
    }

    private var accessibilitySummary: String {
        var parts: [String] = [card.name]
        if let greyLine = ownerGreyLine {
            parts.append(greyLine)
        }
        if let dateLine = formattedDateLine {
            parts.append(dateLine)
        }
        if let cities = ChapterCardPresentation.citiesLine(card.cityNames) {
            parts.append(cities)
        }
        parts.append(countText)
        if card.ownMemoryCount > 0 || card.partnerMemoryCount > 0 {
            parts.append(String(localized: "you \(card.ownMemoryCount) memories, your partner \(card.partnerMemoryCount)"))
        }
        if card.isShared {
            parts.append(String(localized: "Shared"))
        }
        return parts.joined(separator: ", ")
    }
}

/// Subtle dashed notebook rule beneath the chapter title, matching mock-up A3.
private struct ChapterDashedRule: View {
    var body: some View {
        GeometryReader { (proxy: GeometryProxy) in
            Path { (path: inout Path) in
                path.move(to: CGPoint(x: 0, y: 0.5))
                path.addLine(to: CGPoint(x: proxy.size.width, y: 0.5))
            }
            .stroke(Paper.rule.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
        .frame(height: 1)
        .accessibilityHidden(true)
    }
}

/// Small inline writer avatar on the card's memory count line: shows the
/// person's synced face thumbnail when available via `PhonePeople`, falling
/// back to a subtle person glyph tinted in `Paper.accent` (me) or
/// `Paper.partner` (partner).
private struct ChapterWriterAvatar: View {
    let isOwn: Bool
    @Environment(PhonePeople.self) private var people: PhonePeople?

    var body: some View {
        let face: Image? = resolvedFace
        PhoneAvatar(face: face, size: .inline)
            .overlay {
                if face == nil {
                    Image(systemName: "person.fill")
                        .font(.caption2)
                        .foregroundStyle(isOwn ? Paper.accent : Paper.partner)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityHidden(true)
    }

    private var resolvedFace: Image? {
        guard let people else { return nil }
        if isOwn {
            return people.people
                .first(where: { $0.relation?.role == .me })
                .flatMap { people.avatarSwiftUIImage(for: $0.id) }
        }
        return people.partnerAvatarImage()
    }
}

/// Up to three stacked paper prints for a chapter's cover (`ChapterCard.coverPhotoIDs`),
/// framed in `Paper.printPaper` with warm/night shadows and staggered angles.
struct ChapterPrintStack: View {
    let photoIDs: [String]
    var chapterID: String? = nil

    @Environment(\.chapterZoomNamespace) private var zoomNamespace

    private static let stackSize = CGSize(width: 110, height: 92)
    static let frontPrintSize = CGSize(width: 90, height: 70)
    private static let paperBorder: CGFloat = 3.5

    var body: some View {
        let covers: [String] = Array(photoIDs.prefix(3))
        let placements: [ChapterCardPresentation.PrintPlacement] = ChapterCardPresentation.printPlacements(count: covers.count)

        ZStack {
            if placements.isEmpty {
                placeholderPrint
            } else {
                ForEach(Array(placements.enumerated()), id: \.offset) { (_: Int, placement: ChapterCardPresentation.PrintPlacement) in
                    let photoID: String = covers[placement.coverIndex]
                    let isFrontCover: Bool = placement.coverIndex == 0
                    let size = CGSize(
                        width: Self.frontPrintSize.width * placement.widthScale,
                        height: Self.frontPrintSize.height * placement.heightScale
                    )
                    ChapterPrintThumbnail(photoID: photoID, chapterID: isFrontCover ? chapterID : nil, size: size)
                        .chapterZoomSource(id: isFrontCover ? chapterID : nil, in: zoomNamespace)
                        .padding(Self.paperBorder)
                        .background(Paper.printPaper)
                        .shadow(color: Paper.shadow.opacity(0.10), radius: 1, y: 1)
                        .shadow(color: Paper.shadow.opacity(0.18), radius: 6, y: 3)
                        .rotationEffect(.degrees(placement.rotationDegrees))
                        .offset(x: placement.offsetX, y: placement.offsetY)
                }
            }
        }
        .frame(width: Self.stackSize.width, height: Self.stackSize.height)
        .accessibilityHidden(true)
    }

    private var placeholderPrint: some View {
        Paper.well
            .overlay {
                Image(systemName: "book.pages")
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
            }
            .frame(width: Self.frontPrintSize.width, height: Self.frontPrintSize.height)
            .chapterZoomSource(id: chapterID, in: zoomNamespace)
            .padding(Self.paperBorder)
            .background(Paper.printPaper)
            .shadow(color: Paper.shadow.opacity(0.10), radius: 1, y: 1)
            .shadow(color: Paper.shadow.opacity(0.16), radius: 5, y: 3)
            .rotationEffect(.degrees(-1.5))
    }
}

/// Decodes one cover thumbnail through the shared `PhoneThumbnails` loader:
/// shows the in-memory cached image on the first frame (any size of the same
/// photo stands in until the sharp one fades in, `ThumbnailSlot`), otherwise
/// fades in on arrival (motion spec section 6.4), framed with `PhoneFocusedFill`.
private struct ChapterPrintThumbnail: View {
    let photoID: String
    var chapterID: String? = nil
    let size: CGSize

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var slot = ThumbnailSlot<ThumbnailImage>()
    @State private var loadPhase: PhoneTileLoadPhase?

    var body: some View {
        let picture: ThumbnailImage? = slot.shown(
            for: photoID,
            exact: thumbnails.cachedImage(for: photoID, size: size, scale: displayScale),
            best: thumbnails.bestCachedImage(for: photoID)
        )
        let loadKey: String = "\(photoID)|\(thumbnails.edition(of: photoID))|\(Int(displayScale))"
        let focus: CoverFocus? = chapterID.flatMap { shelf?.coverFocus(for: $0, photoID: photoID) }
            ?? shelf?.photoFocus(for: photoID)
        let resolvedPhase: PhoneTileLoadPhase = loadPhase ?? .loading(isFromCloud: thumbnails.mayLoadFromCloud(for: photoID))

        ZStack {
            if let picture {
                Paper.well
                PhoneFocusedFill(image: picture, focus: focus)
                    .transition(.opacity)
            } else {
                PhoneTileLoadingView(
                    phase: resolvedPhase,
                    showsRetryButton: false
                )
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .task(id: loadKey) {
            let id: String = photoID
            slot.begin(id)
            if let immediate = thumbnails.cachedImage(for: id, size: size, scale: displayScale) {
                slot.finish(id, loaded: immediate)
                setPhase(nil)
                return
            }
            setPhase(.loading(isFromCloud: thumbnails.mayLoadFromCloud(for: id)))
            let fetched: ThumbnailImage? = await thumbnails.image(for: id, size: size, scale: displayScale)
            guard !Task.isCancelled else { return }
            guard let fetched else {
                setPhase(.failed)
                return
            }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                slot.finish(id, loaded: fetched)
                setPhase(nil)
            }
        }
    }

    private func setPhase(_ next: PhoneTileLoadPhase?) {
        guard loadPhase != next else { return }
        loadPhase = next
    }
}

/// Gently scales a chapter card to 0.975 on touch-down with `Motion.press`
/// (motion spec section 6.2; static under Reduce Motion).
struct ChapterCardButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed: Bool = configuration.isPressed && !reduceMotion
        configuration.label
            .scaleEffect(pressed ? 0.975 : 1)
            .animation(Motion.animation(Motion.press, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}
