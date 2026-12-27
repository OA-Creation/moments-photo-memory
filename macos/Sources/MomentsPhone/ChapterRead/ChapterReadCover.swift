import MomentsCore
import SwiftUI
import UIKit

/// Aspect-fill photo view anchored around a `CoverFocus` using the shared
/// `CoverCrop.drawnRect` math so portraits never decapitate faces and custom
/// Mac/iPhone framing applies consistently across cards, covers, and day tiles.
struct PhoneFocusedFill: View {
    let image: UIImage
    let focus: CoverFocus?

    var body: some View {
        let resolvedFocus: CoverFocus = Self.effectiveFocus(for: image.size, explicit: focus)
        GeometryReader { (proxy: GeometryProxy) in
            let box: CGSize = proxy.size
            let drawn = CoverCrop.drawnRect(
                imageSize: CoverCrop.Size(width: Double(image.size.width), height: Double(image.size.height)),
                boxSize: CoverCrop.Size(width: Double(box.width), height: Double(box.height)),
                focus: resolvedFocus
            )
            Image(uiImage: image)
                .resizable()
                .frame(width: CGFloat(drawn.width), height: CGFloat(drawn.height))
                .offset(x: CGFloat(drawn.x), y: CGFloat(drawn.y))
        }
        .clipped()
    }

    /// Uses `explicit` when available; otherwise applies a gentle upper-third
    /// vertical anchor (`y = 0.30`) for portrait photos so heads stay inside
    /// horizontal or square frames even before async saliency completes.
    static func effectiveFocus(for imageSize: CGSize, explicit: CoverFocus?) -> CoverFocus {
        if let explicit { return explicit }
        if imageSize.width > 0, imageSize.height > imageSize.width * 1.05 {
            return CoverFocus(x: 0.5, y: 0.30)
        }
        return CoverFocus(x: 0.5, y: 0.5)
    }
}

/// Pure translation helpers for iPhone chapter titles (cover + collapsed top bar)
/// so title-translation lookups stay inside tiny leaf views instead of subscribing
/// `ChapterReadPage.body` to global translation state.
enum ChapterReadTranslationSupport {
    static func chapterTitleItemID(for chapterID: String, fallbackTitle: String) -> String {
        chapterID.isEmpty ? "trip.title.\(fallbackTitle)" : "trip.title.\(chapterID)"
    }

    /// Resolves the displayed chapter title for a leaf view: returns the cached
    /// translation when `isPartnerNamedTitle`, automatic translation is on, and
    /// a translation is available; otherwise returns `rawTitle` unchanged.
    @MainActor
    static func resolvedChapterTitle(
        rawTitle: String,
        chapterID: String,
        isPartnerNamedTitle: Bool,
        glossary: TranslationGlossary = .empty,
        coordinator: TranslationCoordinator?
    ) -> String {
        guard isPartnerNamedTitle,
              let coordinator,
              coordinator.isAutoTranslateEnabled,
              !rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return rawTitle
        }
        let input = TranslationItemInput(
            id: chapterTitleItemID(for: chapterID, fallbackTitle: rawTitle),
            text: rawTitle,
            author: .partner,
            glossary: glossary
        )
        if case .translated(let result) = coordinator.state(for: input),
           !result.translatedText.isEmpty
        {
            return result.translatedText
        }
        return rawTitle
    }

    /// Returns `"Original: <title>"` (localized via `Translation.xcstrings`) only
    /// when a partner-named chapter title has a distinct translated title and
    /// automatic translation is enabled.
    @MainActor
    static func originalTitleCaption(
        rawTitle: String,
        chapterID: String,
        isPartnerNamedTitle: Bool,
        glossary: TranslationGlossary = .empty,
        coordinator: TranslationCoordinator?
    ) -> String? {
        let resolved = resolvedChapterTitle(
            rawTitle: rawTitle,
            chapterID: chapterID,
            isPartnerNamedTitle: isPartnerNamedTitle,
            glossary: glossary,
            coordinator: coordinator
        )
        guard resolved != rawTitle else { return nil }
        return String(localized: "Original: \(rawTitle)", table: "Translation")
    }

    /// Collects all partner-authored text items in a chapter in visual reading
    /// order (whole-trip memories -> per-day memories -> featured photo memories
    /// -> indented replies) without touching `TranslationCoordinator`, so
    /// `ChapterReadPage.body` and `ChapterReadDaySection.body` never subscribe
    /// to global `statesByLookupKey`.
    static func partnerTranslationItems(
        tripMemories: [ChapterReadCollectionMemory],
        days: [TimelineDay],
        dayMemoriesByKey: [String: [ChapterReadCollectionMemory]],
        glossary: TranslationGlossary = .empty,
        commentsByMemoryID: (String) -> [PhoneComment],
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> [TranslationItemInput] {
        var items: [TranslationItemInput] = []
        for memory in tripMemories where !memory.isOwn {
            let trimmed = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                items.append(
                    TranslationItemInput(id: memory.id, text: memory.text, author: .partner, glossary: glossary)
                )
            }
        }
        for day in days {
            if let key = day.memoryKey, let dayMemories = dayMemoriesByKey[key] {
                for memory in dayMemories where !memory.isOwn {
                    let trimmed = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        items.append(
                            TranslationItemInput(id: memory.id, text: memory.text, author: .partner, glossary: glossary)
                        )
                    }
                }
            }
            for place in day.places {
                for photo in place.items {
                    for memory in photo.memories {
                        if photo.isMasked(memory, surface: .chapterRead, enabled: ritualsEnabled) {
                            continue
                        }
                        if !memory.isOwn,
                           !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let memoryItemID = memory.memoryID.isEmpty ? memory.id : memory.memoryID
                            items.append(
                                TranslationItemInput(id: memoryItemID, text: memory.text, author: .partner, glossary: glossary)
                            )
                        }
                        guard !memory.memoryID.isEmpty else { continue }
                        let threads = PhoneCommentThread.threads(commentsByMemoryID(memory.memoryID))
                        for thread in threads {
                            for comment in [thread.root] + thread.replies where !comment.isOwn {
                                if !comment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    items.append(
                                        TranslationItemInput(id: comment.id, text: comment.text, author: .partner, glossary: glossary)
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        return items
    }

    /// Deduplicates missing offline language-pack prompts across a chapter page
    /// (`T4-iOS/notes.md` Q2-A): called strictly inside per-item leaf views so
    /// only the first missing-pack item for a `(source, target)` pair displays
    /// "Tap to download language", while `ChapterReadPage.body` never reads
    /// `statesByLookupKey`.
    @MainActor
    static func showsLanguagePackPrompt(
        for itemID: String,
        in chapterPartnerItems: [TranslationItemInput],
        coordinator: TranslationCoordinator?
    ) -> Bool {
        guard let coordinator,
              coordinator.isAutoTranslateEnabled,
              let targetIndex = chapterPartnerItems.firstIndex(where: { $0.id == itemID }),
              case .needsLanguagePack(let source, let target) = coordinator.state(for: chapterPartnerItems[targetIndex])
        else {
            return true
        }
        for earlier in chapterPartnerItems[..<targetIndex] {
            if coordinator.state(for: earlier) == .needsLanguagePack(source: source, target: target) {
                return false
            }
        }
        return true
    }
}

/// Leaf view rendering a partner-named chapter cover title through shared
/// `TranslatedTextBlock` plus a quiet `"Original: …"` line when translated,
/// isolating translation observation strictly to this leaf.
private struct ChapterReadCoverTitleLeaf: View {
    let chapterID: String
    let title: String
    let isPartnerNamedTitle: Bool
    let glossary: TranslationGlossary

    @Environment(\.translationCoordinator) private var translationCoordinator

    var body: some View {
        if isPartnerNamedTitle {
            let itemID: String = ChapterReadTranslationSupport.chapterTitleItemID(
                for: chapterID,
                fallbackTitle: title
            )
            let originalCaption: String? = ChapterReadTranslationSupport.originalTitleCaption(
                rawTitle: title,
                chapterID: chapterID,
                isPartnerNamedTitle: true,
                glossary: glossary,
                coordinator: translationCoordinator
            )
            VStack(alignment: .leading, spacing: 2) {
                TranslatedTextBlock(
                    itemID: itemID,
                    text: title,
                    author: .partner,
                    glossary: glossary,
                    presentation: .compact(lineLimit: 2),
                    font: PaperType.hero,
                    foregroundStyle: .white,
                    lineSpacing: 0,
                    translationContext: {
                        TranslationContext(
                            authorRoleDescription: "partner chapter title",
                            coarsePlaceName: title
                        )
                    },
                    accessibilityIDPrefix: "chapter.cover.title"
                )
                .minimumScaleFactor(0.75)
                .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
                .accessibilityAddTraits(.isHeader)

                if let originalCaption {
                    Text(verbatim: originalCaption)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.84))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
                        .accessibilityIdentifier("chapter.cover.originalTitle")
                }
            }
        } else {
            Text(verbatim: title)
                .font(PaperType.hero)
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("chapter.cover.title")
        }
    }
}

/// Full-bleed chapter cover reaching the top edge of the screen, matching the
/// approved iPhone (A4, N3) and Mac (`chapter-open.md`) mock-ups: the photo is
/// never dimmed in dark mode, carries warm `Paper.shadow` scrims at top and
/// bottom for legibility, moves slightly slower than the page while scrolling,
/// and shows the chapter title, dates/days/photos line, optional on-demand
/// Chapter Film trigger, and the "Shared" glass chip with overlapping avatars.
struct ChapterReadCover: View {
    var chapterID: String = ""
    let coverPhotoID: String?
    var coverFocus: CoverFocus? = nil
    let title: String
    var isPartnerNamedTitle: Bool = false
    var translationGlossary: TranslationGlossary = .empty
    let subtitle: String
    let isShared: Bool
    var hasFilm: Bool = false
    var isLoadingFilm: Bool = false
    var onWatchFilm: (() -> Void)? = nil
    /// The way into films drawn with the person's own AI; it takes the old
    /// film button's place, which moves into the ••• menu.
    var drawnFilm: PhoneDrawnFilmButton? = nil
    let height: CGFloat
    var topClearance: CGFloat = 0
    let scrollSpaceName: String
    let onBottomEdgeChange: (Double) -> Void

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sharpImage: ThumbnailImage?
    @State private var fallbackFocus: CoverFocus?

    var body: some View {
        let space: String = scrollSpaceName
        let showsFilm: Bool = drawnFilm != nil || (hasFilm && onWatchFilm != nil)
        let showBadges: Bool = isShared || showsFilm
        let stackVertically: Bool = showBadges && (dynamicTypeSize.isAccessibilitySize || subtitle.count > 16 || showsFilm)
        let headerLayout: AnyLayout = stackVertically
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .bottom, spacing: 12))
        return headerLayout {
            titleBlock
            if !stackVertically {
                Spacer(minLength: 8)
            }
            if showBadges {
                trailingBadges
            }
        }
        .padding(.horizontal, PhoneMetrics.textInset)
        .padding(.top, topClearance)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, minHeight: height, alignment: .bottomLeading)
        .background {
            ZStack {
                coverPhoto
                LinearGradient(
                    stops: [
                        .init(color: Paper.shadow.opacity(0.28), location: 0),
                        .init(color: .clear, location: 0.28),
                        .init(color: .clear, location: 0.48),
                        .init(color: Paper.shadow.opacity(0.56), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
            .accessibilityHidden(true)
        }
        .clipped()
        .onGeometryChange(for: Double.self) { (proxy: GeometryProxy) -> Double in
            Double(proxy.frame(in: .named(space)).maxY)
        } action: { (maxY: Double) in
            onBottomEdgeChange(maxY)
        }
        .task(id: coverTaskID) {
            fallbackFocus = nil
            guard let coverPhotoID else {
                sharpImage = nil
                return
            }
            let coverPixels = TextureSizeBucket.phoneChapterCoverPixels
            if let cached: ThumbnailImage = thumbnails.cachedImage(
                for: coverPhotoID,
                width: coverPixels.width,
                height: coverPixels.height
            ) {
                sharpImage = cached
                await TransitionFreezeGate.shared.waitUntilSettled()
                guard !Task.isCancelled else { return }
                await computeFallbackFocusIfNeeded(photoID: coverPhotoID, image: cached)
                return
            }
            let started: Date = .now
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled else { return }
            let loaded: ThumbnailImage? = await thumbnails.image(
                for: coverPhotoID,
                width: coverPixels.width,
                height: coverPixels.height
            )
            guard !Task.isCancelled, let loaded else { return }
            let remaining: Double = MotionTiming.chapterSharpNotBefore - Date.now.timeIntervalSince(started)
            if remaining > 0, !reduceMotion {
                try? await Task.sleep(for: .seconds(remaining))
            }
            guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                sharpImage = loaded
            }
            await computeFallbackFocusIfNeeded(photoID: coverPhotoID, image: loaded)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chapter.cover")
    }

    private func computeFallbackFocusIfNeeded(photoID: String, image: ThumbnailImage) async {
        guard coverFocus == nil, let cgImage = image.cgImage, let shelf else { return }
        let computed = await shelf.ensureFocus(for: photoID, image: cgImage)
        guard !Task.isCancelled else { return }
        withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) {
            fallbackFocus = computed
        }
    }

    private var coverTaskID: String {
        let edition: Int = coverPhotoID.map { thumbnails.edition(of: $0) } ?? 0
        return "\(coverPhotoID ?? "none")-\(edition)"
    }

    private var coverPhoto: some View {
        let reduce: Bool = reduceMotion
        let resolvedFocus: CoverFocus? = coverFocus ?? fallbackFocus
        let coverPixels = TextureSizeBucket.phoneChapterCoverPixels
        let cachedBase: ThumbnailImage? = coverPhotoID.flatMap { (id: String) in
            thumbnails.cachedImage(for: id, width: coverPixels.width, height: coverPixels.height)
                ?? thumbnails.bestCachedImage(for: id)
        }
        return ZStack {
            Paper.well
            if let cachedBase {
                PhoneFocusedFill(image: cachedBase, focus: resolvedFocus)
            }
            if let sharpImage {
                PhoneFocusedFill(image: sharpImage, focus: resolvedFocus)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .visualEffect { content, proxy in
            let top: Double = Double(proxy.frame(in: .scrollView).minY)
            let offset: CGFloat = CGFloat(ChapterReadCoverMetrics.parallaxOffset(minY: top, reduceMotion: reduce))
            return content.offset(y: offset)
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            ChapterReadCoverTitleLeaf(
                chapterID: chapterID,
                title: title,
                isPartnerNamedTitle: isPartnerNamedTitle,
                glossary: translationGlossary
            )
            if !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .font(.footnote.weight(.medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
                    .accessibilityIdentifier("chapter.cover.subtitle")
            }
        }
    }

    @ViewBuilder
    private var trailingBadges: some View {
        HStack(spacing: 8) {
            if let drawnFilm {
                drawnFilm
            } else if hasFilm, let onWatchFilm {
                if isLoadingFilm {
                    Button(action: onWatchFilm) {
                        HStack(spacing: 6) {
                            WaitingLine()
                                .tint(PhoneGlass.onPhoto.foreground)
                                .accessibilityHidden(true)
                            Text("Film")
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(PhoneGlass.onPhoto.foreground)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 4)
                        .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(true)
                    .glassEffect(PhoneGlass.onPhoto.glass(interactive: false), in: Capsule())
                    .accessibilityLabel("Film")
                    .accessibilityValue(String(localized: "Loading"))
                    .accessibilityIdentifier("chapter.film.play")
                } else {
                    PhoneGlassButton(
                        "Film",
                        symbol: "play.fill",
                        glass: .onPhoto,
                        iconOnly: false,
                        action: onWatchFilm
                    )
                    .accessibilityIdentifier("chapter.film.play")
                }
            }
            if isShared {
                sharedChip
            }
        }
    }

    private var sharedChip: some View {
        let ownFace: Image? = people?.people
            .first(where: { $0.relation?.role == .me })
            .flatMap { people?.avatarSwiftUIImage(for: $0.id) }
        let partnerFace: Image? = people?.partnerAvatarImage()
        return PhoneGlassChip("Shared", glass: .onPhoto) {
            HStack(spacing: -6) {
                sharedAvatar(face: ownFace, tint: Paper.accent)
                sharedAvatar(face: partnerFace, tint: Paper.partner)
            }
        }
        .accessibilityIdentifier("chapter.cover.shared")
    }

    private func sharedAvatar(face: Image?, tint: Color) -> some View {
        PhoneAvatar(face: face, size: .inline)
            .overlay {
                if face == nil {
                    Image(systemName: "person.fill")
                        .font(.caption2)
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Computes horizontal clearance for the collapsed chapter title so it stays
/// centered on screen even when the trailing glass group (Filter + More) is
/// wider than the single leading Back button.
enum ChapterReadTopBarLayout {
    struct TitlePlacement: Equatable, Sendable {
        let leadingPadding: CGFloat
        let trailingPadding: CGFloat
        let isCentered: Bool
    }

    static let controlSpacing: CGFloat = 8
    static let minimumCenteredTitleWidth: CGFloat = 100

    static func collapsedTitlePlacement(
        containerWidth: CGFloat,
        leadingWidth: CGFloat,
        trailingWidth: CGFloat,
        activeFilterCount: Int
    ) -> TitlePlacement {
        let safeLeading: CGFloat = max(0, leadingWidth) + controlSpacing
        let safeTrailing: CGFloat = max(0, trailingWidth) + controlSpacing
        let symmetric: CGFloat = max(safeLeading, safeTrailing)
        let centeredWidth: CGFloat = containerWidth - symmetric * 2
        if activeFilterCount == 0 && (containerWidth <= 0 || centeredWidth >= minimumCenteredTitleWidth) {
            return TitlePlacement(
                leadingPadding: symmetric,
                trailingPadding: symmetric,
                isCentered: true
            )
        }
        return TitlePlacement(
            leadingPadding: safeLeading,
            trailingPadding: safeTrailing,
            isCentered: false
        )
    }
}

/// Floating top bar over the chapter reading page:
/// - Over the cover photo (A4): `.onPhoto` round Back button on the left and
///   `.onPhoto` Filter capsule (+ optional overflow `•••` menu) on the right, no title text.
/// - Once scrolled past the cover (A4b): warm paper fade backdrop, centered
///   serif chapter title, `.regular` glass buttons (Filter collapses to a round
///   icon button when no filters are active).
struct ChapterReadTopBar: View {
    var chapterID: String = ""
    let title: String
    var isPartnerNamedTitle: Bool = false
    var translationGlossary: TranslationGlossary = .empty
    let isCollapsed: Bool
    let activeFilterCount: Int
    let onBack: () -> Void
    let onFilter: () -> Void
    var onSlideshow: (() -> Void)? = nil
    var onRename: (() -> Void)? = nil
    var onRenameForMe: (() -> Void)? = nil
    var onWriteTripMemory: (() -> Void)? = nil
    var hasManualCover: Bool = false
    var onUseAutomaticCover: (() -> Void)? = nil
    var onMakeStoryCard: (() -> Void)? = nil
    var onMakeMemoryBook: (() -> Void)? = nil
    var onWatchEarlierFilm: (() -> Void)? = nil
    var onShareWithFriends: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var barWidth: CGFloat = 0
    @State private var leadingWidth: CGFloat = PhoneMetrics.control
    @State private var trailingWidth: CGFloat = PhoneMetrics.control

    var body: some View {
        let hasMoreMenu: Bool = onRename != nil || onRenameForMe != nil || onWriteTripMemory != nil || (hasManualCover && onUseAutomaticCover != nil) || onMakeStoryCard != nil || onMakeMemoryBook != nil || onWatchEarlierFilm != nil || onShareWithFriends != nil
        let titlePlacement: ChapterReadTopBarLayout.TitlePlacement = ChapterReadTopBarLayout.collapsedTitlePlacement(
            containerWidth: barWidth,
            leadingWidth: leadingWidth,
            trailingWidth: trailingWidth,
            activeFilterCount: activeFilterCount
        )
        HStack(spacing: ChapterReadTopBarLayout.controlSpacing) {
            PhoneGlassButton(
                "Back",
                symbol: "chevron.backward",
                glass: isCollapsed ? .regular : .onPhoto,
                iconOnly: true,
                action: onBack
            )
            .fixedSize()
            .layoutPriority(1)
            .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
                proxy.size.width
            } action: { (width: CGFloat) in
                if abs(width - leadingWidth) > 0.5 {
                    leadingWidth = width
                }
            }
            .accessibilitySortPriority(3)
            .accessibilityIdentifier("chapter.back")

            Spacer(minLength: ChapterReadTopBarLayout.controlSpacing)

            GlassEffectContainer(spacing: ChapterReadTopBarLayout.controlSpacing) {
                // Large text would make the bar, and the page with it, wider
                // than the screen: Slideshow gives up its word first, then
                // Filter stops growing.
                ViewThatFits(in: .horizontal) {
                    trailingButtons(hasMoreMenu: hasMoreMenu)
                    trailingButtons(hasMoreMenu: hasMoreMenu, slideshowIconOnly: true)
                    trailingButtons(hasMoreMenu: hasMoreMenu, slideshowIconOnly: true)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                }
            }
            .layoutPriority(1)
            .accessibilitySortPriority(1)
            .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
                proxy.size.width
            } action: { (width: CGFloat) in
                if abs(width - trailingWidth) > 0.5 {
                    trailingWidth = width
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
            proxy.size.width
        } action: { (width: CGFloat) in
            if abs(width - barWidth) > 0.5 {
                barWidth = width
            }
        }
        .overlay(alignment: .center) {
            if isCollapsed {
                Group {
                    if isPartnerNamedTitle {
                        TranslatedTextBlock(
                            itemID: ChapterReadTranslationSupport.chapterTitleItemID(
                                for: chapterID,
                                fallbackTitle: title
                            ),
                            text: title,
                            author: .partner,
                            glossary: translationGlossary,
                            presentation: .compact(lineLimit: 1),
                            font: PaperType.heading,
                            foregroundStyle: Paper.ink,
                            lineSpacing: 0,
                            translationContext: {
                                TranslationContext(
                                    authorRoleDescription: "partner chapter title",
                                    coarsePlaceName: title
                                )
                            }
                        )
                        .multilineTextAlignment(titlePlacement.isCentered ? .center : .leading)
                        .truncationMode(.tail)
                    } else {
                        Text(verbatim: title)
                            .font(PaperType.heading)
                            .foregroundStyle(Paper.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(
                    maxWidth: .infinity,
                    alignment: titlePlacement.isCentered ? .center : .leading
                )
                .padding(.leading, titlePlacement.leadingPadding)
                .padding(.trailing, titlePlacement.trailingPadding)
                .allowsHitTesting(false)
                .transition(.opacity)
                .accessibilityAddTraits(.isHeader)
                .accessibilitySortPriority(2)
                .accessibilityIdentifier("chapter.bar.title")
            }
        }
        .padding(.horizontal, PhoneMetrics.screenInset)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background {
            if isCollapsed {
                LinearGradient(
                    stops: [
                        .init(color: Paper.canvas, location: 0),
                        .init(color: Paper.canvas.opacity(0.94), location: 0.72),
                        .init(color: Paper.canvas.opacity(0), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea(edges: .top)
                .transition(.opacity)
            }
        }
        .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: isCollapsed)
    }

    private func trailingButtons(hasMoreMenu: Bool, slideshowIconOnly: Bool = false) -> some View {
        HStack(spacing: ChapterReadTopBarLayout.controlSpacing) {
            if let onSlideshow {
                PhoneChapterSlideshowButton(isCollapsed: isCollapsed, iconOnly: slideshowIconOnly, action: onSlideshow)
                    .fixedSize(horizontal: true, vertical: false)
            }

            filterButton
                .fixedSize(horizontal: true, vertical: false)

            if hasMoreMenu {
                moreMenuButton
                    .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var filterButton: some View {
        let glass: PhoneGlass = isCollapsed ? .regular : .onPhoto
        if activeFilterCount > 0 {
            PhoneGlassButton(
                String(localized: "Filter (\(activeFilterCount))"),
                symbol: "line.3.horizontal.decrease",
                glass: glass,
                iconOnly: false,
                action: onFilter
            )
            .accessibilityIdentifier("chapter.filter")
        } else {
            PhoneGlassButton(
                "Filter",
                symbol: "line.3.horizontal.decrease",
                glass: glass,
                iconOnly: isCollapsed,
                action: onFilter
            )
            .accessibilityIdentifier("chapter.filter")
        }
    }

    private var moreMenuButton: some View {
        let glass: PhoneGlass = isCollapsed ? .regular : .onPhoto
        return Menu {
            if let onRenameForMe {
                Button {
                    onRenameForMe()
                } label: {
                    Label { Text("Rename for me…", tableName: "MainWindow") } icon: { Image(systemName: "pencil") }
                }
                .accessibilityIdentifier("chapter.more.renameForMe")
            }
            if let onRename {
                Button {
                    onRename()
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
            }
            if let onWriteTripMemory {
                Button {
                    onWriteTripMemory()
                } label: {
                    Label("Write about these days…", systemImage: "square.and.pencil")
                }
            }
            if hasManualCover, let onUseAutomaticCover {
                Button {
                    onUseAutomaticCover()
                } label: {
                    Label("Use automatic cover", systemImage: "sparkles")
                }
            }
            if let onWatchEarlierFilm {
                Button(action: onWatchEarlierFilm) {
                    Label { Text("Earlier Film", tableName: "Review") } icon: { Image(systemName: "play.rectangle") }
                }
                .accessibilityIdentifier("chapter.more.earlierFilm")
            }
            if let onShareWithFriends {
                Button(action: onShareWithFriends) {
                    Label { Text("Share with friends…", tableName: "ChapterFriends") } icon: { Image(systemName: "person.3") }
                }
                .accessibilityIdentifier("chapter.more.friends")
            }
            if onMakeStoryCard != nil || onMakeMemoryBook != nil {
                Divider()
                if let onMakeStoryCard {
                    Button(action: onMakeStoryCard) {
                        Label {
                            Text("Make Story Card…", tableName: "Review")
                        } icon: {
                            Image(systemName: "rectangle.stack")
                        }
                    }
                    .accessibilityIdentifier("chapter.more.storyCard")
                }
                if let onMakeMemoryBook {
                    Button(action: onMakeMemoryBook) {
                        Label {
                            Text("Make Memory Book PDF…", tableName: "Review")
                        } icon: {
                            Image(systemName: "book.closed")
                        }
                    }
                    .accessibilityIdentifier("chapter.more.memoryBook")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .imageScale(.large)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(glass.foreground)
                .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
                .contentShape(Capsule())
        }
        .glassEffect(glass.glass(interactive: true), in: Capsule())
        .accessibilityLabel("More")
        .accessibilityIdentifier("chapter.more")
    }
}
