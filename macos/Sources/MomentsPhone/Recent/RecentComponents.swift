import MomentsCore
import SwiftUI

/// Formats a "What's new" row's timestamp using system locale formatters so
/// relative times ("2 hours ago", "Yesterday") and calendar dates ("Nov 30")
/// never enter the String Catalog.
enum RecentDateFormat {
    static func string(for date: Date, relativeTo now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> String {
        let style: RecentTimestampStyle = RecentFeed.timestampStyle(for: date, relativeTo: now, calendar: calendar)
        switch style {
        case .relative:
            let clamped: Date = now < date ? now : date
            let formatter = RelativeDateTimeFormatter()
            formatter.dateTimeStyle = .named
            formatter.unitsStyle = .short
            return formatter.localizedString(for: clamped, relativeTo: now)
        case .yesterday:
            let formatter = RelativeDateTimeFormatter()
            formatter.dateTimeStyle = .named
            formatter.unitsStyle = .full
            return formatter.localizedString(for: date, relativeTo: now)
        case .monthDay:
            return date.formatted(.dateTime.month(.abbreviated).day())
        case .yearMonthDay:
            return date.formatted(.dateTime.year().month(.abbreviated).day())
        }
    }
}

/// Loads one photo thumbnail through `PhoneThumbnails` (backed by the shared
/// `ThumbnailCache`), drawing cached thumbnails on the first frame and fading
/// late-arriving ones in gently (`Motion.fadeIn`). After a size change or an
/// edit, the same photo's picture at any size stays until the sharp one
/// arrives (`ThumbnailSlot`), so the cell never drops to the bare well.
struct RecentThumbnailView: View {
    let photoID: String
    let size: CGSize
    let cornerRadius: CGFloat
    var onPhaseChange: ((PhoneTileLoadPhase?) -> Void)? = nil

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var slot = ThumbnailSlot<ThumbnailImage>()
    @State private var loadPhase: PhoneTileLoadPhase?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let displayed: ThumbnailImage? = slot.shown(
            for: photoID,
            exact: thumbnails.cachedImage(for: photoID, size: size, scale: displayScale),
            best: thumbnails.bestCachedImage(for: photoID)
        )
        let resolvedPhase: PhoneTileLoadPhase = loadPhase ?? .loading(isFromCloud: thumbnails.mayLoadFromCloud(for: photoID))
        ZStack {
            if let displayed {
                Paper.well
                Image(uiImage: displayed)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
            } else {
                PhoneTileLoadingView(
                    phase: resolvedPhase,
                    showsRetryButton: false
                )
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(shape)
        .accessibilityHidden(true)
        .task(id: "\(photoID)|\(thumbnails.edition(of: photoID))|\(Int(size.width))x\(Int(size.height))") {
            let id: String = photoID
            slot.begin(id)
            if let cached = thumbnails.cachedImage(for: id, size: size, scale: displayScale) {
                slot.finish(id, loaded: cached)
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
        onPhaseChange?(next)
    }
}

/// One row inside the "What's new" card (mock-up A2): 52pt thumbnail on the
/// left, optional unread terracotta dot + headline + timestamp on top, and
/// first line of the memory/comment (or chapter name for a folded summary)
/// below.
/// Pure compact-presentation helpers for partner updates on the Recent tab:
/// renders 1–2 lines of translated preview only with zero footnotes, buttons,
/// or context menus (mock-up 03-recent-feed-clean-translation).
enum RecentUpdateTranslationSupport {
    static func lineLimit(isAccessibilitySize: Bool) -> Int {
        isAccessibilitySize ? 3 : 2
    }

    static func presentation(isAccessibilitySize: Bool) -> TranslatedTextPresentation {
        .compact(lineLimit: lineLimit(isAccessibilitySize: isAccessibilitySize))
    }

    static func context(for item: RecentUpdateRow.Single) -> TranslationContext {
        TranslationContext(
            authorRoleDescription: item.kind == .memory ? "partner memory" : (item.kind == .voiceMemory ? "partner voice memory" : "partner reply"),
            coarsePlaceName: item.chapterName.isEmpty ? nil : item.chapterName
        )
    }
}

struct RecentUpdateRowView: View {
    let row: RecentUpdateRow
    let partnerName: String
    var glossary: TranslationGlossary = .empty
    var isPartnerNamedChapter: Bool = false
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private static let thumbnailSize = CGSize(width: 52, height: 52)

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                RecentThumbnailView(
                    photoID: row.photoID,
                    size: Self.thumbnailSize,
                    cornerRadius: PhoneRadius.thumbnail
                )
                VStack(alignment: .leading, spacing: 4) {
                    headerLine
                    subtitleLine
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(RecentRowPressStyle())
        .accessibilityIdentifier("recent.update")
    }

    @ViewBuilder
    private var headerLine: some View {
        let timeText: String? = row.date.map { (date: Date) -> String in
            RecentDateFormat.string(for: date)
        }
        let fallbackLineLimit: Int? = dynamicTypeSize.isAccessibilitySize ? nil : 2
        if let timeText {
            // Side by side at ordinary sizes; stacks cleanly at the largest
            // text sizes so neither headline nor date clips.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    headlineWithDot(lineLimit: 1)
                    Spacer(minLength: 8)
                    timestamp(timeText)
                }
                VStack(alignment: .leading, spacing: 2) {
                    headlineWithDot(lineLimit: fallbackLineLimit)
                    timestamp(timeText)
                }
            }
        } else {
            headlineWithDot(lineLimit: fallbackLineLimit)
        }
    }

    private func headlineWithDot(lineLimit: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if row.isUnread {
                Circle()
                    .fill(Paper.accent)
                    .frame(width: 7, height: 7)
                    .alignmentGuide(.firstTextBaseline) { (dimensions: ViewDimensions) -> CGFloat in
                        dimensions[VerticalAlignment.center] + 3.5
                    }
                    .accessibilityHidden(true)
            }
            Text(headlineText)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Paper.ink)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func timestamp(_ value: String) -> some View {
        Text(value)
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(Paper.muted)
            .lineLimit(1)
    }

    @ViewBuilder
    private var subtitleLine: some View {
        switch row {
        case .single(let item):
            if item.isMasked {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "envelope")
                        .font(.caption)
                        .foregroundStyle(Paper.partner)
                        .inlineIcon()
                        .accessibilityHidden(true)
                    Text(verbatim: item.preview)
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .lineLimit(RecentUpdateTranslationSupport.lineLimit(
                            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
                        ))
                        .multilineTextAlignment(.leading)
                        .truncationMode(.tail)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("recent.update.preview.masked")
            } else if item.kind == .voiceMemory {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: "waveform").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                            Text(verbatim: VoiceMemoryRules.formatDuration(item.voiceDurationSeconds ?? 0))
                                .font(.caption.weight(.semibold).monospacedDigit())
                        }
                        .foregroundStyle(Paper.partner)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Paper.partner.opacity(0.12), in: Capsule())
                        .accessibilityIdentifier("recent.update.voiceChip")
                        if !item.chapterName.isEmpty {
                            Text(verbatim: item.chapterName).font(.caption).foregroundStyle(Paper.muted).lineLimit(1)
                        }
                    }
                    if !item.preview.isEmpty {
                        TranslatedTextBlock(
                            itemID: item.id, text: item.preview, author: .partner, glossary: glossary,
                            presentation: RecentUpdateTranslationSupport.presentation(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize),
                            font: PaperType.comment, foregroundStyle: Paper.muted, lineSpacing: 0,
                            translationContext: { RecentUpdateTranslationSupport.context(for: item) },
                            accessibilityIDPrefix: "recent.update.preview"
                        )
                        .multilineTextAlignment(.leading).truncationMode(.tail)
                    } else {
                        Text("Ambient sound · Tap to listen", tableName: "Voice")
                            .font(.caption).foregroundStyle(Paper.muted).lineLimit(1)
                            .accessibilityIdentifier("recent.update.voiceAmbient")
                    }
                }
            } else {
                TranslatedTextBlock(
                    itemID: item.id,
                    text: item.preview,
                    author: .partner,
                    glossary: glossary,
                    presentation: RecentUpdateTranslationSupport.presentation(
                        isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
                    ),
                    font: PaperType.comment,
                    foregroundStyle: Paper.muted,
                    lineSpacing: 0,
                    translationContext: {
                        RecentUpdateTranslationSupport.context(for: item)
                    },
                    accessibilityIDPrefix: "recent.update.preview"
                )
                .multilineTextAlignment(.leading)
                .truncationMode(.tail)
            }
        case .chapterSummary(let summary):
            if isPartnerNamedChapter {
                TranslatedTextBlock(
                    itemID: ChapterReadTranslationSupport.chapterTitleItemID(
                        for: summary.chapterID,
                        fallbackTitle: summary.chapterName
                    ),
                    text: summary.chapterName,
                    author: .partner,
                    glossary: glossary,
                    presentation: .compact(lineLimit: dynamicTypeSize.isAccessibilitySize ? 2 : 1),
                    font: .subheadline,
                    foregroundStyle: Paper.muted,
                    lineSpacing: 0,
                    translationContext: {
                        TranslationContext(
                            authorRoleDescription: "partner chapter title",
                            coarsePlaceName: summary.chapterName.isEmpty ? nil : summary.chapterName
                        )
                    }
                )
                .multilineTextAlignment(.leading)
                .truncationMode(.tail)
            } else {
                Text(summary.chapterName)
                    .font(.subheadline)
                    .foregroundStyle(Paper.muted)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .truncationMode(.tail)
            }
        }
    }

    private var headlineText: String {
        switch row {
        case .single(let item):
            switch item.kind {
            case .memory:
                return String(localized: "\(partnerName) wrote a memory")
            case .comment:
                return String(localized: "\(partnerName) replied to your memory")
            case .reply:
                return String(localized: "\(partnerName) replied to you")
            case .voiceMemory:
                return String(localized: "\(partnerName) left a voice memory", table: "Voice")
            }
        case .chapterSummary(let summary):
            let count: Int = summary.count
            return String(localized: "\(partnerName) wrote \(count) memories and replies")
        }
    }
}

/// One large horizontal card in the "Not written yet" strip (mock-up A2):
/// rounded 22 photo with a bottom-leading glass chip ("Chapter · N not written
/// yet"). Tapping opens the first unwritten photo in that chapter to write.
/// Pure task-key helper for `RecentUnwrittenCardChip` so the leaf re-evaluates
/// whenever the target language, auto-translate switch, default engine,
/// glossary, or downloaded language-pack revision changes.
enum RecentUnwrittenCardTranslationRule {
    static func taskKey(
        chapterID: String,
        chapterName: String,
        isPartnerNamedChapter: Bool,
        targetLanguageCode: String,
        isAutoTranslateEnabled: Bool,
        defaultEngine: TranslationDefaultEngine,
        glossaryFingerprint: String,
        languagePackRevision: Int
    ) -> String {
        "\(chapterID)|\(chapterName)|\(isPartnerNamedChapter)|\(targetLanguageCode)|\(isAutoTranslateEnabled)|\(defaultEngine.rawValue)|\(glossaryFingerprint)|\(languagePackRevision)"
    }
}

/// Isolated leaf view for the glass title chip on `RecentUnwrittenCardView` so
/// `RecentUnwrittenCardView.body` and `RecentThumbnailView` never subscribe to
/// `TranslationCoordinator.statesByLookupKey`. Honors `TransitionFreezeGate`
/// and the 180 ms cloud AI dwell debounce on fast horizontal scrolls.
private struct RecentUnwrittenCardChip: View {
    let chapter: RecentUnwrittenChapter
    let glossary: TranslationGlossary
    let isPartnerNamedChapter: Bool

    @Environment(\.translationCoordinator) private var translationCoordinator

    private var translationTaskKey: String {
        RecentUnwrittenCardTranslationRule.taskKey(
            chapterID: chapter.chapterID,
            chapterName: chapter.chapterName,
            isPartnerNamedChapter: isPartnerNamedChapter,
            targetLanguageCode: translationCoordinator?.targetLanguage.canonicalCode ?? "",
            isAutoTranslateEnabled: translationCoordinator?.isAutoTranslateEnabled ?? false,
            defaultEngine: translationCoordinator?.defaultEngine ?? .apple,
            glossaryFingerprint: glossary.fingerprint,
            languagePackRevision: translationCoordinator?.languagePackRevision ?? 0
        )
    }

    var body: some View {
        let displayedChapterName: String = ChapterReadTranslationSupport.resolvedChapterTitle(
            rawTitle: chapter.chapterName,
            chapterID: chapter.chapterID,
            isPartnerNamedTitle: isPartnerNamedChapter,
            glossary: glossary,
            coordinator: translationCoordinator
        )
        let chipText: String = String(localized: "\(displayedChapterName) · \(chapter.unwrittenCount) not written yet")
        PhoneGlassChip(chipText)
            .task(id: translationTaskKey) {
                guard isPartnerNamedChapter,
                      let coordinator = translationCoordinator,
                      coordinator.isAutoTranslateEnabled,
                      !chapter.chapterName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else {
                    return
                }
                let input = TranslationItemInput(
                    id: ChapterReadTranslationSupport.chapterTitleItemID(
                        for: chapter.chapterID,
                        fallbackTitle: chapter.chapterName
                    ),
                    text: chapter.chapterName,
                    author: .partner,
                    glossary: glossary
                )
                let state = coordinator.state(for: input)
                guard state == .idle || state == .translating else { return }
                if state == .idle && coordinator.defaultEngine == .cloudAI {
                    await TransitionFreezeGate.shared.waitUntilSettled()
                    guard !Task.isCancelled else { return }
                    try? await Task.sleep(for: TranslatedTextBlock.cloudAutoTranslateDebounce)
                    guard !Task.isCancelled else { return }
                }
                _ = await coordinator.translate(input)
            }
    }
}

struct RecentUnwrittenCardView: View {
    let chapter: RecentUnwrittenChapter
    var glossary: TranslationGlossary = .empty
    var isPartnerNamedChapter: Bool = false
    let action: () -> Void

    @Environment(PhoneThumbnails.self) private var thumbnails
    @State private var tilePhase: PhoneTileLoadPhase?
    private static let cardSize = CGSize(width: 268, height: 208)

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Button(action: action) {
                RecentThumbnailView(
                    photoID: chapter.photoID,
                    size: Self.cardSize,
                    cornerRadius: PhoneRadius.photo,
                    onPhaseChange: { tilePhase = $0 }
                )
                .overlay(alignment: .bottomLeading) {
                    RecentUnwrittenCardChip(
                        chapter: chapter,
                        glossary: glossary,
                        isPartnerNamedChapter: isPartnerNamedChapter
                    )
                    .padding(12)
                }
                .contentShape(RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous))
            }
            .buttonStyle(RecentCardPressStyle())
            .accessibilityIdentifier("recent.unwritten.card")

            if tilePhase == .failed {
                PhoneTileRetryButton {
                    thumbnails.retry(photoID: chapter.photoID)
                }
                .padding(8)
            }
        }
    }
}

/// Subtle warm-paper row highlight on press (`Paper.wellHover`, `Motion.press`;
/// instant under Reduce Motion) for list rows inside cards on Recent.
struct RecentRowPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Paper.wellHover : Color.clear)
            .animation(Motion.animation(Motion.press, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

/// Gentle press scale on photo cards, matching `docs/design/motion.md` (`press`
/// tempo; skipped under Reduce Motion).
private struct RecentCardPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
            .animation(Motion.animation(Motion.press, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

/// Floating glass bar above the tab bar when the other person writes new
/// memories while the app is open (mock-up A1/N1, motion spec 6.6).
struct RecentPartnerToastView: View {
    let arrival: RecentPartnerArrival
    let partnerName: String
    var partnerFace: Image? = nil
    var activityKind: RecentActivityKind = .memory
    let action: () -> Void

    var body: some View {
        let message: String = toastMessage
        Button(action: action) {
            HStack(spacing: 10) {
                PhoneAvatar(face: partnerFace, size: .chip)
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Paper.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Paper.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: PhoneMetrics.control)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .accessibilityLabel(message)
        .accessibilityIdentifier("recent.partnerToast")
    }

    private var toastMessage: String {
        if arrival.count == 1 {
            switch activityKind {
            case .memory:
                return String(localized: "\(partnerName) wrote a new memory")
            case .comment:
                return String(localized: "\(partnerName) replied to your memory")
            case .reply:
                return String(localized: "\(partnerName) replied to you")
            case .voiceMemory:
                return String(localized: "\(partnerName) left a new voice memory", table: "Voice")
            }
        }
        return String(localized: "\(partnerName) wrote \(arrival.count) new memories")
    }
}

// MARK: - Stage 2: Day headings, photo tiles, people strip, permission states, day collage

/// Formats a stage-2 day group's date title ("Today, Dec 3 Thu" / "今天 12月3日 周四")
/// and photo count ("6 photos" / "6 张") using system locale formatters.
enum RecentDayDateFormat {
    static func title(
        for date: Date,
        relativeTo now: Date = .now,
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        let kind: RecentDayHeadingKind = RecentStage2Feed.headingKind(for: date, relativeTo: now, calendar: calendar)
        let monthDayWeekday: String = date.formatted(
            .dateTime.month(.abbreviated).day().weekday(.abbreviated).locale(locale)
        )
        switch kind {
        case .today, .yesterday:
            let relative = RelativeDateTimeFormatter()
            relative.locale = locale
            relative.dateTimeStyle = .named
            relative.unitsStyle = .full
            let offset = DateComponents(day: kind == .today ? 0 : -1)
            let dayWord: String = relative.localizedString(from: offset).localizedCapitalized
            return "\(dayWord) \(monthDayWeekday)"
        case .sameYear:
            return monthDayWeekday
        case .otherYear:
            return date.formatted(.dateTime.year().month(.abbreviated).day().weekday(.abbreviated).locale(locale))
        }
    }

    static func photoCount(_ count: Int) -> String {
        String(localized: "count.photos", defaultValue: "\(count) photos")
    }

    static func mediaCount(photos: Int, videos: Int) -> String {
        var parts: [String] = []
        if photos > 0 || videos == 0 {
            parts.append(String(localized: "count.photos", defaultValue: "\(photos) photos"))
        }
        if videos > 0 {
            parts.append(String(localized: "\(videos) videos"))
        }
        return parts.joined(separator: " · ")
    }
}

/// Renders one photo in a stage-2 day collage or write-day preview: loads from
/// `PhoneThumbnails` when the photo belongs to `ChapterShelf`, or directly from
/// `RecentPhotosController` (`PhotoKitAssetSource`) for local iPhone assets.
/// After a size change or an edit, the same photo's picture at any size stays
/// until the sharp one arrives (`ThumbnailSlot`); a failed load keeps it.
struct RecentPhotoTileView: View {
    let photo: RecentLocalPhoto
    let size: CGSize
    let cornerRadius: CGFloat
    let photosController: RecentPhotosController
    var overflowCount: Int = 0
    var isVideo: Bool = false
    var videoDuration: Double? = nil
    var isLivePhoto: Bool = false
    var retryToken: Int = 0
    var onPhaseChange: ((PhoneTileLoadPhase?) -> Void)? = nil

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var slot = ThumbnailSlot<ThumbnailImage>()
    @State private var loadPhase: PhoneTileLoadPhase?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let displayed: ThumbnailImage? = slot.shown(
            for: photo.id,
            exact: cachedImage(),
            best: photo.libraryPhotoID.flatMap { thumbnails.bestCachedImage(for: $0) }
        )
        let isFromCloud: Bool = photo.libraryPhotoID.map { thumbnails.mayLoadFromCloud(for: $0) } ?? (photo.localAssetID != nil)
        let resolvedPhase: PhoneTileLoadPhase = loadPhase ?? .loading(isFromCloud: isFromCloud)
        ZStack {
            if let displayed {
                Paper.well
                Image(uiImage: displayed)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
            } else {
                PhoneTileLoadingView(
                    phase: resolvedPhase,
                    showsRetryButton: false
                )
            }
            if overflowCount > 0 {
                Paper.shadow.opacity(0.45)
                Text(verbatim: "+\(overflowCount)")
                    .font(.headline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("recent.day.overflow")
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(shape)
        .writerDot(overflowCount > 0 ? nil : photo.writers.phoneWriters)
        .overlay(alignment: .bottomTrailing) {
            if overflowCount == 0 {
                PhoneMediaTileBadge(
                    isVideo: isVideo,
                    duration: videoDuration,
                    isLivePhoto: isLivePhoto
                )
            }
        }
        .task(id: taskKey) {
            let id: String = photo.id
            slot.begin(id)
            if let cached = cachedImage() {
                slot.finish(id, loaded: cached)
                setPhase(nil)
                return
            }
            setPhase(.loading(isFromCloud: isFromCloud))
            let fetched: ThumbnailImage? = await fetchImage()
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
        onPhaseChange?(next)
    }

    private var taskKey: String {
        let edition: Int = photo.libraryPhotoID.map { thumbnails.edition(of: $0) } ?? 0
        return "\(photo.id)|\(edition)|\(retryToken)|\(Int(size.width))x\(Int(size.height))"
    }

    private func cachedImage() -> ThumbnailImage? {
        if let localAssetID = photo.localAssetID,
           let cached = photosController.cachedThumbnail(forLocalIdentifier: localAssetID, size: size, scale: displayScale) {
            return cached
        }
        if let libraryPhotoID = photo.libraryPhotoID {
            return thumbnails.cachedImage(for: libraryPhotoID, size: size, scale: displayScale)
        }
        return nil
    }

    private func fetchImage() async -> ThumbnailImage? {
        if let localAssetID = photo.localAssetID,
           let image = await photosController.thumbnail(forLocalIdentifier: localAssetID, size: size, scale: displayScale) {
            return image
        }
        if let libraryPhotoID = photo.libraryPhotoID {
            return await thumbnails.image(for: libraryPhotoID, size: size, scale: displayScale)
        }
        return nil
    }
}

/// Actions and state backing the long-press bind menu on Recent people avatars (S6-iOS).
struct RecentPersonBindingMenuState {
    let targets: [PersonBindingTargetOption]
    let currentBinding: (String) -> PersonRecipientBinding?
    let canBind: (String) -> Bool
    let canToggleAutoSend: (String) -> Bool
    let targetDisplayName: (PersonRecipientTarget) -> String
    let onBind: (String, PersonRecipientTarget) -> Void
    let onToggleAutoSend: (String, Bool) -> Void
    let onUnbind: (String) -> Void
    let onManageBindings: () -> Void
}

/// Horizontal row of person avatars directly under the "Recent" heading
/// (mock-up A1), ending with the "N people / All" circle. Hidden completely
/// when there are no people.
struct RecentPeopleStripView: View {
    let model: RecentPeopleStripModel
    let selectedPersonID: String?
    let photosController: RecentPhotosController
    var bindingMenu: RecentPersonBindingMenuState? = nil
    var horizontalInset: CGFloat = PhoneMetrics.screenInset
    let onSelectPerson: (RecentPersonItem) -> Void
    let onShowAll: () -> Void

    @ScaledMetric(relativeTo: .caption) private var avatarColumnWidth: CGFloat = 64

    var body: some View {
        if model.isVisible {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(model.visiblePeople) { (person: RecentPersonItem) in
                        RecentPersonAvatarButton(
                            person: person,
                            isSelected: selectedPersonID == person.id,
                            photosController: photosController,
                            bindingMenu: bindingMenu
                        ) {
                            onSelectPerson(person)
                        }
                    }
                    if model.showsAllTile {
                        allPeopleTile
                    }
                }
                .padding(.horizontal, horizontalInset)
                .padding(.vertical, 4)
            }
            .accessibilityIdentifier("recent.people.strip")
        }
    }

    private var allPeopleTile: some View {
        let countLabel: String = String(localized: "\(model.totalCount) people")
        return Button(action: onShowAll) {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(Paper.well)
                        .frame(width: PhoneAvatar.Size.strip.side, height: PhoneAvatar.Size.strip.side)
                    Text(countLabel)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Paper.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 6)
                }
                .overlay {
                    Circle()
                        .strokeBorder(Paper.ink.opacity(0.12), lineWidth: 0.5)
                        .padding(-0.5)
                }
                Text("All")
                    .font(.caption)
                    .foregroundStyle(selectedPersonID == nil ? Paper.accent : Paper.muted)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(width: min(avatarColumnWidth, 128))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "All people"))
        .accessibilityValue(countLabel)
        .accessibilityIdentifier("recent.people.all")
    }
}

// design-allow: thumb-fallback the face file comes first; a whole-photo stand-in would flash a different crop
private struct RecentPersonAvatarButton: View {
    let person: RecentPersonItem
    let isSelected: Bool
    let photosController: RecentPhotosController
    let bindingMenu: RecentPersonBindingMenuState?
    let action: () -> Void

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .caption) private var avatarColumnWidth: CGFloat = 64
    @State private var loadedFace: Image?

    private var boundAccessibilityValue: String {
        guard let bindingMenu,
              bindingMenu.canBind(person.id),
              let binding = bindingMenu.currentBinding(person.id) else {
            return ""
        }
        let targetName = bindingMenu.targetDisplayName(binding.target)
        return String(localized: "Bound to \(targetName)", table: "Recent")
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                PhoneAvatar(face: loadedFace, size: .strip, selected: isSelected)
                Text(person.name)
                    .font(.caption)
                    .foregroundStyle(isSelected ? Paper.accent : Paper.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .truncationMode(.tail)
            }
            .frame(width: min(avatarColumnWidth, 128))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(RecentPersonBindContextMenuModifier(personID: person.id, state: bindingMenu))
        .accessibilityLabel(person.name)
        .accessibilityValue(boundAccessibilityValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("recent.people.avatar.\(person.id)")
        .task(id: "\(person.id)|\(person.avatarFileURL?.path ?? "")|\(person.avatarPhotoID ?? "")|\(person.avatarLocalAssetID ?? "")") {
            if let fileURL = person.avatarFileURL {
                let cgImage: CGImage? = await Task.detached(priority: .userInitiated) {
                    ImageDecoding.thumbnail(at: fileURL, maxPixelSize: PersonAvatarFiles.maxPixelSize)
                }.value
                if !Task.isCancelled, let cgImage {
                    loadedFace = Image(uiImage: UIImage(cgImage: cgImage))
                    return
                }
            }
            let side: CGFloat = PhoneAvatar.Size.strip.side
            let size = CGSize(width: side, height: side)
            if let photoID = person.avatarPhotoID,
               let uiImage = await thumbnails.image(for: photoID, size: size, scale: displayScale) {
                loadedFace = Image(uiImage: uiImage)
                return
            }
            if let assetID = person.avatarLocalAssetID,
               let uiImage = await photosController.thumbnail(forLocalIdentifier: assetID, size: size, scale: displayScale) {
                loadedFace = Image(uiImage: uiImage)
            }
        }
    }
}

private struct RecentPersonBindContextMenuModifier: ViewModifier {
    let personID: String
    let state: RecentPersonBindingMenuState?

    func body(content: Content) -> some View {
        if let state, state.canBind(personID), !state.targets.isEmpty {
            content.contextMenu {
                let current = state.currentBinding(personID)
                Section {
                    ForEach(state.targets) { option in
                        Button { state.onBind(personID, option.target) } label: {
                            if current?.target == option.target {
                                Label(state.targetDisplayName(option.target), systemImage: "checkmark")
                            } else {
                                Text(verbatim: state.targetDisplayName(option.target))
                            }
                        }
                        .accessibilityIdentifier("recent.people.bind.\(option.id)")
                    }
                } header: { Text("Bind to send to", tableName: "Recent") }

                if let current {
                    if state.canToggleAutoSend(personID) {
                        Button { state.onToggleAutoSend(personID, !current.autoSend) } label: {
                            Label(
                                current.autoSend
                                    ? String(localized: "Turn off auto-send", table: "Recent")
                                    : String(localized: "Turn on auto-send", table: "Recent"),
                                systemImage: current.autoSend ? "paperplane" : "paperplane.fill"
                            )
                        }
                        .accessibilityIdentifier("recent.people.bind.autoSend")
                    }
                    Button(role: .destructive) { state.onUnbind(personID) } label: {
                        Label(String(localized: "Unbind", table: "Recent"), systemImage: "person.badge.minus")
                    }
                    .accessibilityIdentifier("recent.people.bind.unbind")
                }

                Divider()
                Button { state.onManageBindings() } label: {
                    Label(String(localized: "Manage people bindings…", table: "Recent"), systemImage: "slider.horizontal.3")
                }
                .accessibilityIdentifier("recent.people.bind.manage")
            }
        } else {
            content
        }
    }
}

/// Top notice when Apple Photos permission is `.limited` (mock-up C4):
/// "Only the N photos you chose", a one-line explanation, "Allow All Photos"
/// (prominent), and "Choose More" (plain). Never shown when `.authorized`.
struct RecentPhotosLimitedBanner: View {
    let photoCount: Int
    let onAllowAll: () -> Void
    let onChooseMore: () -> Void

    var body: some View {
        PhoneNotice(
            String(localized: "Only the \(photoCount) photos you chose"),
            symbol: "photo.on.rectangle.angled",
            message: Text("Photos you haven't chosen won't appear here or join your chapters.")
        ) {
            PhoneActionButton("Allow All Photos", kind: .prominent, size: .small, action: onAllowAll)
                .accessibilityIdentifier("recent.photos.limited.allowAll")
            PhoneActionButton("Choose More", kind: .plain, size: .small, action: onChooseMore)
                .accessibilityIdentifier("recent.photos.limited.chooseMore")
        }
        .accessibilityIdentifier("recent.photos.limited")
    }
}

/// Gentle explanation card shown on Recent while Photos authorization is
/// `.notDetermined`, so Moments never interrupts cold launch with a surprise
/// system permission alert. Tapping the button requests access.
struct RecentPhotosSoftPromptView: View {
    var isRequesting: Bool = false
    let onAllow: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            photoIcon
                .accessibilityHidden(true)

            Text("See your recent photos by day", tableName: "Recent")
                .font(PaperType.title)
                .foregroundStyle(Paper.ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Text(
                "Write a few lines of memories anytime, and save photos from your partner to your albums. Your originals stay in Apple Photos.",
                tableName: "Recent"
            )
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            PhoneActionButton(
                String(localized: "View My Recent Photos", table: "Recent"),
                kind: .prominent,
                size: .large,
                action: onAllow
            )
            .disabled(isRequesting)
            .opacity(isRequesting ? 0.6 : 1)
            .padding(.top, 8)
            .accessibilityIdentifier("recent.photos.softPrompt.allow")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity)
        .phoneCard(padding: 0)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.photos.softPrompt")
    }

    private var photoIcon: some View {
        Image(systemName: "photo.on.rectangle.angled")
            .font(PaperType.title)
            .foregroundStyle(Paper.accent)
            .frame(width: 52, height: 52)
            .background(
                Paper.accent.opacity(0.12),
                in: RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous)
            )
    }
}

/// Local photos empty/blocked view when Photos permission is `.denied` or
/// `.restricted` (mock-up C5): crossed-out photo icon, "Moments can't see your
/// photos", two sentences, and "Allow in Settings". Keeps shared updates above
/// readable rather than locking the whole app.
struct RecentPhotosDeniedView: View {
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            crossedPhotoIcon
                .accessibilityHidden(true)

            Text("Moments can't see your photos")
                .font(PaperType.title)
                .foregroundStyle(Paper.ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Text("Moments shows your recent photos by day so you can write memories right away. Your photos stay on your iPhone and are never uploaded without your choice.")
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            PhoneActionButton("Allow in Settings", kind: .prominent, size: .large, action: onOpenSettings)
                .padding(.top, 8)
                .accessibilityIdentifier("recent.photos.denied.openSettings")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity)
        .phoneCard(padding: 0)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.photos.denied")
    }

    private var crossedPhotoIcon: some View {
        ZStack {
            Image(systemName: "photo")
                .font(PaperType.numeral)
                .foregroundStyle(Paper.muted)
            Capsule()
                .fill(Paper.raised)
                .frame(width: 56, height: 7)
                .rotationEffect(.degrees(-45))
            Capsule()
                .fill(Paper.muted)
                .frame(width: 52, height: 3)
                .rotationEffect(.degrees(-45))
        }
        .frame(width: 56, height: 48)
    }
}

/// One calendar day card in stage-2 Recent (mock-up A1):
/// - Date heading + photo count ("Today, Dec 3 Thu · 6 photos")
/// - 1-big + 2-small collage with `+N` overflow badge on the 3rd tile
/// - Top-leading chapter glass chip when the day belongs to a chapter
/// - Writer dots on photos (terracotta = me, plum = partner, half = both)
/// - Saved day memory (if any) and "Write about this day…" entry below.
struct RecentDayCardView: View {
    let group: RecentDayGroup
    let dayTitle: String
    let photosController: RecentPhotosController
    var videoPhotoIDs: Set<String> = []
    var videoDurationsByPhotoID: [String: Double] = [:]
    var livePhotoIDs: Set<String> = []
    let onOpenPhoto: (RecentLocalPhoto) -> Void
    let onOpenChapter: (String) -> Void
    let onWriteDay: (RecentDayGroup) -> Void
    var onOpenDayGrid: ((RecentDayGroup) -> Void)? = nil

    private static let collageHeight: CGFloat = 228
    private static let tileGap: CGFloat = 6

    private var mediaCountText: String {
        let videos: Int = group.photos.reduce(0) { (count: Int, photo: RecentLocalPhoto) -> Int in
            count + (videoPhotoIDs.contains(photo.id) ? 1 : 0)
        }
        let photos: Int = max(0, group.totalCount - videos)
        return videos > 0
            ? RecentDayDateFormat.mediaCount(photos: photos, videos: videos)
            : RecentDayDateFormat.photoCount(group.totalCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            dayHeader
            collageView
            dayMemoryFooter
        }
        .phoneCard(padding: 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.day.\(group.dayKey)")
    }

    private var dayHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(dayTitle)
                    .font(PaperType.heading)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                Text(mediaCountText)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Paper.muted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(dayTitle)
                    .font(PaperType.heading)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(mediaCountText)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("recent.day.heading")
    }

    private var collageView: some View {
        GeometryReader { (proxy: GeometryProxy) in
            let totalWidth: CGFloat = max(120, proxy.size.width)
            let height: CGFloat = Self.collageHeight
            let gap: CGFloat = Self.tileGap

            Group {
                if let topRight = group.collage.secondaryTop, let bottomRight = group.collage.secondaryBottom {
                    let leadWidth: CGFloat = ((totalWidth - gap) * 0.62).rounded(.down)
                    let smallWidth: CGFloat = max(40, totalWidth - gap - leadWidth)
                    let smallHeight: CGFloat = ((height - gap) * 0.5).rounded(.down)
                    HStack(spacing: gap) {
                        photoButton(
                            group.collage.lead,
                            size: CGSize(width: leadWidth, height: height),
                            identifier: "recent.day.photo.lead"
                        )
                        VStack(spacing: gap) {
                            photoButton(
                                topRight,
                                size: CGSize(width: smallWidth, height: smallHeight),
                                identifier: "recent.day.photo.topRight"
                            )
                            photoButton(
                                bottomRight,
                                size: CGSize(width: smallWidth, height: height - gap - smallHeight),
                                overflowCount: group.collage.overflowCount,
                                identifier: "recent.day.photo.bottomRight"
                            )
                        }
                    }
                } else if let second = group.collage.secondaryTop {
                    let halfWidth: CGFloat = ((totalWidth - gap) * 0.5).rounded(.down)
                    HStack(spacing: gap) {
                        photoButton(
                            group.collage.lead,
                            size: CGSize(width: halfWidth, height: height),
                            identifier: "recent.day.photo.lead"
                        )
                        photoButton(
                            second,
                            size: CGSize(width: totalWidth - gap - halfWidth, height: height),
                            identifier: "recent.day.photo.topRight"
                        )
                    }
                } else {
                    photoButton(
                        group.collage.lead,
                        size: CGSize(width: totalWidth, height: height),
                        identifier: "recent.day.photo.lead"
                    )
                }
            }
            .overlay(alignment: .topLeading) {
                if let chapterID = group.chapterID, let chapterName = group.chapterName {
                    let leadSpan: CGFloat = {
                        if group.collage.secondaryTop != nil && group.collage.secondaryBottom != nil {
                            return ((totalWidth - gap) * 0.62).rounded(.down)
                        } else if group.collage.secondaryTop != nil {
                            return ((totalWidth - gap) * 0.5).rounded(.down)
                        } else {
                            return totalWidth
                        }
                    }()
                    Button {
                        onOpenChapter(chapterID)
                    } label: {
                        PhoneGlassChip(chapterName, glass: .onPhoto, isInteractive: true)
                            .frame(maxWidth: max(100, leadSpan - 20), minHeight: PhoneMetrics.control, alignment: .topLeading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(RecentCardPressStyle())
                    .padding(.leading, 10)
                    .padding(.top, 10)
                    .accessibilityLabel(chapterName)
                    .accessibilityIdentifier("recent.day.chapterChip")
                }
            }
        }
        .frame(height: Self.collageHeight)
    }

    @Environment(PhoneThumbnails.self) private var thumbnails
    @State private var tilePhasesByID: [String: PhoneTileLoadPhase] = [:]
    @State private var retryTokensByID: [String: Int] = [:]

    private func photoButton(
        _ photo: RecentLocalPhoto,
        size: CGSize,
        overflowCount: Int = 0,
        identifier: String
    ) -> some View {
        let showRetry: Bool = overflowCount == 0
            && tilePhasesByID[photo.id] == .failed
            && size.width >= 96
        return ZStack(alignment: .bottomTrailing) {
            Button {
                if overflowCount > 0, let onOpenDayGrid {
                    onOpenDayGrid(group)
                } else {
                    onOpenPhoto(photo)
                }
            } label: {
                RecentPhotoTileView(
                    photo: photo,
                    size: size,
                    cornerRadius: PhoneRadius.thumbnail,
                    photosController: photosController,
                    overflowCount: overflowCount,
                    isVideo: videoPhotoIDs.contains(photo.id),
                    videoDuration: videoDurationsByPhotoID[photo.id],
                    isLivePhoto: livePhotoIDs.contains(photo.id),
                    retryToken: retryTokensByID[photo.id] ?? 0,
                    onPhaseChange: { phase in
                        if let phase {
                            tilePhasesByID[photo.id] = phase
                        } else {
                            tilePhasesByID.removeValue(forKey: photo.id)
                        }
                    }
                )
                .contentShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
            }
            .buttonStyle(RecentCardPressStyle())
            .accessibilityLabel(
                overflowCount > 0
                    ? String(localized: "All photos (\(group.totalCount))")
                    : dayTitle
            )
            .accessibilityIdentifier(identifier)

            if showRetry {
                PhoneTileRetryButton {
                    retryTokensByID[photo.id, default: 0] += 1
                    if let libraryID = photo.libraryPhotoID {
                        thumbnails.retry(photoID: libraryID)
                    }
                }
                .padding(4)
            }
        }
    }

    private var dayMemoryFooter: some View {
        Button {
            onWriteDay(group)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                if let saved = group.dayMemory {
                    Text(saved)
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.ink)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("recent.day.savedMemory")
                }
                HStack(spacing: 6) {
                    Image(systemName: "pencil")
                        .font(.footnote)
                        .foregroundStyle(Paper.accent)
                        .accessibilityHidden(true)
                    Text("Write about this day…")
                        .font(.subheadline)
                        .foregroundStyle(Paper.muted)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: PhoneMetrics.control)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("recent.day.writeButton")
    }
}

/// Full-day 3-column photo & video grid sheet opened by tapping the `+N`
/// overflow tile on a `RecentDayCardView` (`A-14`), so every photo taken on
/// that day is directly browsable and writable.
struct RecentDayAllPhotosSheet: View {
    let dayGroup: RecentDayGroup
    let dayTitle: String
    let photosController: RecentPhotosController
    var videoPhotoIDs: Set<String> = []
    var videoDurationsByPhotoID: [String: Double] = [:]
    var livePhotoIDs: Set<String> = []
    let onSelectPhoto: (RecentLocalPhoto) -> Void

    @Environment(\.dismiss) private var dismiss

    private let columns: [GridItem] = Array(
        repeating: GridItem(.flexible(), spacing: 4),
        count: 3
    )

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                LazyVGrid(columns: columns, spacing: 4) {
                    ForEach(dayGroup.photos) { (photo: RecentLocalPhoto) in
                        Button {
                            dismiss()
                            onSelectPhoto(photo)
                        } label: {
                            Color.clear
                                .aspectRatio(1, contentMode: .fit)
                                .overlay {
                                    GeometryReader { (proxy: GeometryProxy) in
                                        RecentPhotoTileView(
                                            photo: photo,
                                            size: proxy.size,
                                            cornerRadius: PhoneRadius.thumbnail,
                                            photosController: photosController,
                                            isVideo: videoPhotoIDs.contains(photo.id),
                                            videoDuration: videoDurationsByPhotoID[photo.id],
                                            isLivePhoto: livePhotoIDs.contains(photo.id)
                                        )
                                    }
                                }
                                .contentShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
                        }
                        .buttonStyle(RecentCardPressStyle())
                        .accessibilityIdentifier("recent.dayGrid.photo")
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("recent.dayGrid.grid")
            }
            .navigationTitle(dayTitle)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) {
                        dismiss()
                    }
                    .accessibilityIdentifier("recent.dayGrid.close")
                }
            }
        }
        .accessibilityIdentifier("recent.dayGrid.sheet")
    }
}

// MARK: - Single-slot "On This Day" Today card (Product #1)

/// Stores the local calendar day (`yyyy-MM-dd`) on which the user dismissed
/// the "On This Day" card (`×` hides for today only); in-memory in UI tests.
@MainActor
@Observable
final class RecentTodayCardDismissStore {
    private(set) var dismissedDayKey: String?
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let storageKey: String

    init(persistsIn defaults: UserDefaults? = nil, storageKey: String = OnThisDayPicker.dismissedStorageKey) {
        self.defaults = defaults; self.storageKey = storageKey
        self.dismissedDayKey = defaults?.string(forKey: storageKey)
    }

    static func liveOrInMemory(
        mode: RecentPhotosLaunchMode = .current,
        defaults: UserDefaults = .standard
    ) -> RecentTodayCardDismissStore {
        RecentTodayCardDismissStore(persistsIn: mode == .live ? defaults : nil)
    }

    func dismissToday(now: Date = .now, calendar: Calendar = .autoupdatingCurrent) {
        let key = TodayCardPolicy.dayKey(for: now, calendar: calendar)
        dismissedDayKey = key
        defaults?.set(key, forKey: storageKey)
    }

    func isDismissed(on now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> Bool {
        OnThisDayPicker.isDismissedToday(dismissedDayKey: dismissedDayKey, now: now, calendar: calendar)
    }
}

/// Quiet single-slot "On This Day" card for Recent (Product #1, mock-ups 03 & 06).
struct RecentOnThisDayCardView: View {
    let selection: OnThisDayPicker.Selection
    let myName: String
    let partnerName: String
    let onOpenHighlight: (OnThisDayPicker.YearHighlight) -> Void
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activeIndex = 0
    private static let thumbnailSize = CGSize(width: 84, height: 84)

    var body: some View {
        let highlights = selection.highlights
        let clamped = highlights.isEmpty ? 0 : min(activeIndex, highlights.count - 1)
        if highlights.indices.contains(clamped) {
            let highlight = highlights[clamped]
            VStack(alignment: .leading, spacing: 8) {
                headerRow(highlight: highlight, index: clamped, total: highlights.count)
                contentRow(highlight: highlight)
            }
            .phoneCard(padding: 14)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("recent.onThisDay.card")
            .onChange(of: selection.dayKey) { activeIndex = 0 }
        }
    }

    private func headerRow(highlight: OnThisDayPicker.YearHighlight, index: Int, total: Int) -> some View {
        let badgeTitle = highlight.yearsAgo == 1
            ? String(localized: "On This Day · 1 year ago", table: "Recent")
            : String(localized: "On This Day · \(highlight.yearsAgo) years ago", table: "Recent")
        return HStack(spacing: 8) {
            Circle().fill(Paper.accent).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(badgeTitle).font(.caption.weight(.semibold)).monospacedDigit()
                .foregroundStyle(Paper.accent).lineLimit(1)
            Spacer(minLength: 4)
            if total > 1 {
                Button {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { activeIndex = (index + 1) % total }
                } label: {
                    Text(verbatim: "\(index + 1) / \(total)")
                        .font(.caption).monospacedDigit().foregroundStyle(Paper.muted)
                        .padding(.horizontal, 8).padding(.vertical, 4).background(Paper.well, in: Capsule())
                        .frame(minHeight: PhoneMetrics.control).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Show another year", table: "Recent"))
                .accessibilityValue(Text(verbatim: "\(index + 1) / \(total)"))
                .accessibilityIdentifier("recent.onThisDay.pager")
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(Paper.muted)
                    .frame(width: 28, height: 28).background(Paper.well, in: Circle())
                    .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Dismiss for today", table: "Recent"))
            .accessibilityIdentifier("recent.onThisDay.dismiss")
        }
    }

    private func contentRow(highlight: OnThisDayPicker.YearHighlight) -> some View {
        Button { onOpenHighlight(highlight) } label: {
            HStack(alignment: .top, spacing: 12) {
                RecentThumbnailView(photoID: highlight.photoID, size: Self.thumbnailSize, cornerRadius: PhoneRadius.thumbnail)
                    .overlay(alignment: .bottomLeading) {
                        if highlight.photoCount > 1 {
                            Text(RecentDayDateFormat.photoCount(highlight.photoCount))
                                .font(.caption2.weight(.medium)).monospacedDigit().foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Paper.shadow.opacity(0.65), in: Capsule()).padding(6).accessibilityHidden(true)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if highlight.isFavorite && highlight.memoryLines.isEmpty {
                            Image(systemName: "heart.fill").font(.caption2).foregroundStyle(.white)
                                .shadow(color: Paper.shadow.opacity(0.35), radius: 2).padding(6).accessibilityHidden(true)
                        }
                    }

                VStack(alignment: .leading, spacing: 4) {
                    if !highlight.title.isEmpty {
                        Text(highlight.title).font(PaperType.heading).foregroundStyle(Paper.ink).lineLimit(1).truncationMode(.tail)
                    }
                    ForEach(Array(highlight.memoryLines.enumerated()), id: \.offset) { (_, line) in
                        let author = line.isOwn ? myName : partnerName
                        let prefix = Text(verbatim: "\(author): ").fontWeight(.medium).foregroundStyle(line.isOwn ? Paper.accent : Paper.partner)
                        let snippet = Text(verbatim: line.text).foregroundStyle(Paper.muted)
                        if line.isMasked {
                            HStack(alignment: .top, spacing: 5) {
                                Image(systemName: "envelope")
                                    .font(.caption)
                                    .foregroundStyle(Paper.partner)
                                    .inlineIcon()
                                    .accessibilityHidden(true)
                                Text("\(prefix)\(snippet)")
                                    .font(.caption).lineLimit(highlight.memoryLines.count > 1 ? 1 : 2)
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).truncationMode(.tail)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("recent.onThisDay.memory.masked")
                        } else {
                            Text("\(prefix)\(snippet)")
                                .font(PaperType.comment).lineLimit(highlight.memoryLines.count > 1 ? 1 : 2)
                                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).truncationMode(.tail)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RecentCardPressStyle())
        .accessibilityIdentifier("recent.onThisDay.open")
    }
}

/// Top daily shares preview card on the Recent tab (mock-up 01-recents-to-send-flow):
/// header ("Daily shares" + optional unread count + "All ›") and up to 2 photo+text rows.
struct RecentDailyPreviewSectionView: View {
    let preview: DailyFeedPreview, moments: [PhoneDailyMoment]
    let myName: String, partnerName: String
    var glossary: TranslationGlossary = .empty
    let onOpenAll: () -> Void
    let onOpenMoment: (PhoneDailyMoment) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let headerTitle = preview.unreadCount > 0
            ? String(localized: "Daily shares · \(preview.unreadCount) unread", table: "Recent")
            : String(localized: "Daily shares", table: "Recent")
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(headerTitle)
                    .font(.footnote.weight(.medium)).foregroundStyle(Paper.muted)
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier("recent.daily.heading")
                Spacer(minLength: 8)
                Button(action: onOpenAll) {
                    HStack(spacing: 3) {
                        Text("All")
                        Image(systemName: "chevron.forward").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                    }
                    .font(.footnote.weight(.medium)).foregroundStyle(Paper.accent).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("recent.daily.all")
            }
            .padding(.horizontal, PhoneMetrics.textInset)

            VStack(spacing: 0) {
                ForEach(Array(moments.enumerated()), id: \.element.id) { index, moment in
                    if index > 0 {
                        Rectangle().fill(Paper.line).frame(height: 0.5).padding(.horizontal, 14).accessibilityHidden(true)
                    }
                    RecentDailyPreviewRowView(
                        moment: moment, myName: myName, partnerName: partnerName,
                        glossary: glossary, isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
                    ) { onOpenMoment(moment) }
                }
            }
            .phoneCard(padding: 0).padding(.horizontal, PhoneMetrics.screenInset)
            .accessibilityElement(children: .contain).accessibilityIdentifier("recent.daily.card")
        }
    }
}

private struct RecentDailyPreviewRowView: View {
    let moment: PhoneDailyMoment, myName: String, partnerName: String
    let glossary: TranslationGlossary, isAccessibilitySize: Bool
    let action: () -> Void

    var body: some View {
        let headline = "\(DailyFeedDisplay.authorName(for: moment, myName: myName, partnerName: partnerName)) · \(DailyFeedDisplay.circleLabel(for: moment))"
        let timeText = RecentDateFormat.string(for: moment.createdAt)
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                DailyMomentPreviewImage(momentID: moment.id, maxPixelSize: 220, cornerRadius: PhoneRadius.thumbnail)
                    .frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            headlineView(headline, lineLimit: 1); Spacer(minLength: 8); timestampView(timeText)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            headlineView(headline, lineLimit: isAccessibilitySize ? nil : 2); timestampView(timeText)
                        }
                    }
                    if !moment.remarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        TranslatedTextBlock(
                            itemID: "daily-\(moment.id)", text: moment.remarkText,
                            author: moment.isOwn ? .own : .partner, glossary: glossary,
                            presentation: .compact(lineLimit: isAccessibilitySize ? 2 : 1),
                            font: PaperType.comment, foregroundStyle: Paper.muted, lineSpacing: 0,
                            accessibilityIDPrefix: "recent.daily.preview.\(moment.id)"
                        )
                        .multilineTextAlignment(.leading).truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14).padding(.vertical, 12).contentShape(Rectangle())
        }
        .buttonStyle(RecentRowPressStyle()).accessibilityIdentifier("recent.daily.row.\(moment.id)")
    }

    private func headlineView(_ text: String, lineLimit: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if moment.isUnread {
                Circle().fill(Paper.accent).frame(width: 7, height: 7)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 3.5 }
                    .accessibilityHidden(true).accessibilityIdentifier("recent.daily.unreadDot.\(moment.id)")
            }
            Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(Paper.ink)
                .lineLimit(lineLimit).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func timestampView(_ value: String) -> some View {
        Text(value).font(.caption).monospacedDigit().foregroundStyle(Paper.muted).lineLimit(1)
    }
}
