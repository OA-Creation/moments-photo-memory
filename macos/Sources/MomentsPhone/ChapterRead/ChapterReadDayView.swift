import MomentsCore
import SwiftUI
import UIKit

/// One day inside the chapter reading page (mock-ups A4 and A4b):
/// - Date heading (`11月29日 周日`) + muted place & photo count (`岚山 · 18 张`)
/// - Optional whole-day memories (`— 我`), tappable when own to edit directly
/// - Featured full-width photos with place/time, both people's memories,
///   inline reply composer and indented replies underneath; 2-up rows for
///   consecutive plain photos with full-width framing for a trailing odd single
///   photo; burst stack badges with inline expand/collapse; and the photo's
///   long-press menu (favorite, set as cover, stack) with the photo lifted
///   above it (maple 2026-12-12).
struct ChapterReadDaySection: View {
    let day: TimelineDay
    let blocks: [ChapterReadDayBlock]
    let photosByID: [String: TimelineItemSnapshot]
    let placeNameByPhotoID: [String: String]
    let dayMemories: [ChapterReadCollectionMemory]
    let myName: String
    let partnerName: String
    let scrollSpaceName: String
    var slotsByPhotoID: [String: ChapterDaySlot] = [:]
    var collapseStackIDByLeaderPhotoID: [String: String] = [:]
    var currentCoverPhotoID: String? = nil
    var hasManualCover: Bool = false
    var translationGlossary: TranslationGlossary = .empty
    var chapterPlaceName: String? = nil
    var chapterPartnerItems: [TranslationItemInput] = []
    var onOpenAISettings: (@MainActor () -> Void)? = nil
    var onToggleStack: ((String) -> Void)? = nil
    var onEditDayMemory: ((ChapterReadCollectionMemory) -> Void)? = nil
    var onSetAsCover: ((String) -> Void)? = nil
    var onUseAutomaticCover: (() -> Void)? = nil
    var ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    let onPositionChange: (Double) -> Void

    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(PhoneActions.self) private var actions
    @Environment(PhoneStatus.self) private var status
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activeCommentTarget: CommentsComposerTarget?
    @FocusState private var focusedCommentTarget: CommentsComposerTarget?

    var body: some View {
        let space: String = scrollSpaceName
        return VStack(alignment: .leading, spacing: 14) {
            dayHeader
                .padding(.horizontal, PhoneMetrics.textInset - PhoneMetrics.screenInset)

            if !dayMemories.isEmpty {
                let dayPlaceSummary: String? = ChapterReadFormatting.dayPlaceSummary(from: day.places.map(\.name)) ?? chapterPlaceName
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(dayMemories) { (memory: ChapterReadCollectionMemory) in
                        if memory.isOwn, let onEditDayMemory {
                            Button {
                                onEditDayMemory(memory)
                            } label: {
                                ChapterReadCollectionMemoryRow(
                                    memory: memory,
                                    authorName: AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName),
                                    suffix: nil
                                )
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else {
                            ChapterReadCollectionMemoryRow(
                                memory: memory,
                                authorName: AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName),
                                suffix: nil,
                                glossary: translationGlossary,
                                coarsePlaceName: dayPlaceSummary,
                                chapterPartnerItems: chapterPartnerItems,
                                onOpenAISettings: onOpenAISettings
                            )
                        }
                    }
                }
                .padding(.horizontal, PhoneMetrics.textInset - PhoneMetrics.screenInset)
            }

            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(blocks) { (block: ChapterReadDayBlock) in
                    switch block {
                    case .featured(let photoID):
                        if let photo = photosByID[photoID] {
                            featuredPhotoBlock(photo)
                        }
                    case .pair(let firstID, let secondID):
                        photoPairRow(firstID: firstID, secondID: secondID)
                    }
                }
            }
        }
        .onGeometryChange(for: Double.self) { (proxy: GeometryProxy) -> Double in
            Double(proxy.frame(in: .named(space)).minY)
        } action: { (minY: Double) in
            onPositionChange(minY)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chapter.day")
    }

    private var dayHeader: some View {
        let subtitle: String = daySubtitle
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                dayTitleText
                if !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Paper.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 2) {
                dayTitleText
                if !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var dayTitleText: some View {
        if let date = day.date {
            Text(date, format: .dateTime.month().day().weekday(.abbreviated).locale(locale))
                .font(PaperType.title)
                .foregroundStyle(Paper.ink)
        } else {
            Text("Date to add")
                .font(PaperType.title)
                .foregroundStyle(Paper.muted)
        }
    }

    private var daySubtitle: String {
        let places: String? = ChapterReadFormatting.dayPlaceSummary(from: day.places.map(\.name))
        let media: MediaCounts = day.media
        var parts: [String] = []
        if let places { parts.append(places) }
        if media.photos > 0 || media.videos == 0 {
            parts.append(String(localized: "count.photos", defaultValue: "\(media.photos) photos"))
        }
        if media.videos > 0 {
            parts.append(String(localized: "\(media.videos) videos"))
        }
        return ChapterReadFormatting.dotJoin(parts)
    }

    private func featuredPhotoBlock(_ photo: TimelineItemSnapshot) -> some View {
        let written: [TimelineMemorySnippet] = writtenMemories(of: photo)
        let visibleVoices: [VoiceStripItem] = visibleVoiceMemories(for: photo)
        let writers: PhoneWriters? = phoneWriters(of: written, voices: visibleVoices)
        let placeName: String? = placeNameByPhotoID[photo.id] ?? photo.placeHint
        let aspect: CGFloat = singleTileAspectRatio(for: photo.id, defaultRatio: 4.0 / 3.0)

        return VStack(alignment: .leading, spacing: 10) {
            interactivePhotoTile(
                photo: photo,
                aspectRatio: aspect,
                targetWidth: 400,
                writers: writers,
                placeName: placeName
            )

            if placeName != nil || photo.date != nil || !written.isEmpty || !visibleVoices.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    let showsOpened = PhoneCoupleRitualPolicy.showsOpenedTogetherBadge(for: photo, enabled: ritualsEnabled)
                    if placeName != nil || photo.date != nil || showsOpened {
                        let metaRow = HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if let placeName, !placeName.isEmpty {
                                Text(verbatim: placeName)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Paper.ink)
                            }
                            if let date = photo.date {
                                Text(date, format: .dateTime.hour().minute().locale(locale))
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(Paper.muted)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        if showsOpened {
                            HStack(alignment: .firstTextBaseline, spacing: 6) { metaRow; Spacer(minLength: 4); PhoneOpenedTogetherBadge(itemID: photo.id) }
                        } else { metaRow }
                    }

                    ForEach(written) { (memory: TimelineMemorySnippet) in
                        memoryEntry(memory, on: photo)
                    }

                    if !visibleVoices.isEmpty {
                        PhoneVoiceStripsList(items: visibleVoices, compact: true, glossary: translationGlossary)
                            .accessibilityIdentifier("chapter.voice.list.\(photo.id)")
                    }
                }
                .padding(.horizontal, PhoneMetrics.textInset - PhoneMetrics.screenInset)
            }
        }
    }

    private func visibleVoiceMemories(for photo: TimelineItemSnapshot) -> [VoiceStripItem] {
        guard actions.isVoiceMemoriesEnabled else { return [] }
        let masksPartner = PhoneCoupleRitualPolicy.isAnsweringBlindBox(
            for: photo, savedOwnMemoryText: actions.savedOwnMemoryText(for: photo.id), enabled: ritualsEnabled
        )
        let split = PhoneVoiceGestureRule.visibleVoices(
            actions.voiceMemories(for: photo.id, myName: myName, partnerName: partnerName),
            masksPartner: masksPartner
        )
        return split.own + split.partner
    }

    private func phoneWriters(of memories: [TimelineMemorySnippet], voices: [VoiceStripItem]) -> PhoneWriters? {
        guard !voices.isEmpty else { return phoneWriters(of: memories) }
        let hasOwn = memories.contains(where: \.isOwn) || voices.contains(where: \.isOwn)
        let hasPartner = memories.contains { !$0.isOwn } || voices.contains { !$0.isOwn }
        if hasOwn && hasPartner { return .both }
        if hasOwn { return .me }
        return hasPartner ? .partner : nil
    }

    private func memoryEntry(_ memory: TimelineMemorySnippet, on photo: TimelineItemSnapshot) -> some View {
        let display = ChapterReadMemoryDisplay.resolve(memory, on: photo, ritualsEnabled: ritualsEnabled)
        let author: String = AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName)
        let isUnsent: Bool = !memory.memoryID.isEmpty && status.unsentMemoryIDs.contains(memory.memoryID)
        let placeName: String? = placeNameByPhotoID[photo.id] ?? photo.placeHint ?? chapterPlaceName

        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: author)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(memory.isOwn ? Paper.accent : Paper.partner)
                if isUnsent {
                    Label("Not synced yet", systemImage: "icloud.slash")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                }
                if ritualsEnabled, memory.isOwn, !memory.memoryID.isEmpty {
                    Spacer(minLength: 4)
                    PhoneOwnMemoryPartnerStampBadge(memoryID: memory.memoryID, partnerName: AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName))
                }
            }

            if display.isMasked {
                PhoneBlindBoxVeilCard(partnerName: author, placeholderText: display.text, accessibilityID: "chapter.memory.masked")
            } else if memory.isOwn {
                Text(verbatim: display.text)
                    .font(PaperType.memory)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chapter.memory")
                if PhoneCoupleRitualPolicy.isWaitingForPartner(for: photo, enabled: ritualsEnabled) { PhoneWaitingForPartnerLabel(itemID: photo.id) }
            } else {
                let memoryItemID: String = memory.memoryID.isEmpty ? memory.id : memory.memoryID
                ChapterReadTranslatedTextLeaf(
                    itemID: memoryItemID,
                    text: display.text,
                    glossary: translationGlossary,
                    chapterPartnerItems: chapterPartnerItems,
                    translationContext: {
                        let replies = memory.memoryID.isEmpty ? [] : actions.comments(for: memory.memoryID)
                        return PhoneWritingTranslationSupport.memoryContext(
                            memoryID: memoryItemID,
                            comments: replies,
                            coarsePlaceName: placeName
                        )
                    },
                    onOpenAISettings: onOpenAISettings,
                    accessibilityIDPrefix: "chapter.memory"
                )
                if ritualsEnabled, !memory.memoryID.isEmpty { PhonePartnerMemoryStampsView(memoryID: memory.memoryID) }
            }

            if display.showsComments, !memory.memoryID.isEmpty {
                ChapterReadCommentsLeaf(
                    memoryID: memory.memoryID,
                    openPhotoRoute: PhoneRoute.photo(photo.id, memoryID: memory.memoryID),
                    coarsePlaceName: placeName,
                    glossary: translationGlossary,
                    chapterPartnerItems: chapterPartnerItems,
                    onOpenAISettings: onOpenAISettings,
                    activeTarget: $activeCommentTarget,
                    focusedTarget: $focusedCommentTarget
                )
                .padding(.top, 4)
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private func photoPairRow(firstID: String, secondID: String?) -> some View {
        if let secondID, let first = photosByID[firstID], let second = photosByID[secondID] {
            HStack(spacing: 8) {
                pairPhotoButton(first)
                pairPhotoButton(second)
            }
        } else if let first = photosByID[firstID] {
            // Trailing odd single photo spans the full 2-column width using a
            // sensibly clamped natural aspect ratio so no awkward right-hand hole remains.
            let writers: PhoneWriters? = phoneWriters(of: writtenMemories(of: first))
            let placeName: String? = placeNameByPhotoID[first.id] ?? first.placeHint
            let aspect: CGFloat = singleTileAspectRatio(for: first.id, defaultRatio: 4.0 / 3.0)
            interactivePhotoTile(
                photo: first,
                aspectRatio: aspect,
                targetWidth: 400,
                writers: writers,
                placeName: placeName
            )
        }
    }

    private func pairPhotoButton(_ photo: TimelineItemSnapshot) -> some View {
        let writers: PhoneWriters? = phoneWriters(of: writtenMemories(of: photo))
        let placeName: String? = placeNameByPhotoID[photo.id] ?? photo.placeHint
        return interactivePhotoTile(
            photo: photo,
            aspectRatio: 1,
            targetWidth: 200,
            writers: writers,
            placeName: placeName
        )
    }

    private func interactivePhotoTile(
        photo: TimelineItemSnapshot,
        aspectRatio: CGFloat,
        targetWidth: CGFloat,
        writers: PhoneWriters?,
        placeName: String?
    ) -> some View {
        let slot: ChapterDaySlot? = slotsByPhotoID[photo.id]
        let collapseID: String? = collapseStackIDByLeaderPhotoID[photo.id]
        return ChapterReadInteractiveTile(
            photo: photo,
            aspectRatio: aspectRatio,
            targetWidth: targetWidth,
            writers: writers,
            accessibilityLabel: photoAccessibilityLabel(photo, placeName: placeName),
            slot: slot,
            collapseStackID: collapseID,
            onToggleStack: onToggleStack
        ) {
            photoContextMenu(photo: photo, slot: slot, collapseStackID: collapseID)
        }
    }

    @ViewBuilder
    private func photoContextMenu(
        photo: TimelineItemSnapshot,
        slot: ChapterDaySlot?,
        collapseStackID: String?
    ) -> some View {
        let foldedIDs: [String] = shelf?.foldedPhotoIDs(for: photo.id) ?? [photo.id]
        let isFavorite: Bool = actions.isFavorite(foldedIDs: foldedIDs)
        let favoriteKey: LocalizedStringKey = isFavorite ? "Unfavorite" : "Favorite"
        Button {
            actions.toggleFavorite(for: photo.id, foldedIDs: foldedIDs)
        } label: {
            Label(favoriteKey, systemImage: isFavorite ? "heart.slash" : "heart")
        }
        .accessibilityIdentifier("chapter.photo.favorite")

        if photo.id == currentCoverPhotoID {
            Button {} label: {
                Label("Current cover", systemImage: "checkmark")
            }
            .disabled(true)
            if hasManualCover, let onUseAutomaticCover {
                Button {
                    onUseAutomaticCover()
                } label: {
                    Label("Use automatic cover", systemImage: "sparkles")
                }
            }
        } else if let onSetAsCover {
            Button {
                onSetAsCover(photo.id)
            } label: {
                Label("Set as cover", systemImage: "photo")
            }
        }

        if let slot, slot.isCollapsedStack, let stackID = slot.stackID, let onToggleStack {
            Button {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    onToggleStack(stackID)
                }
            } label: {
                Label(String(localized: "Expand \(slot.count) burst photos"), systemImage: "square.on.square")
            }
        } else if let collapseStackID, let onToggleStack {
            Button {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    onToggleStack(collapseStackID)
                }
            } label: {
                Label("Collapse burst", systemImage: "rectangle.compress.vertical")
            }
        }
    }

    private func singleTileAspectRatio(for photoID: String, defaultRatio: CGFloat) -> CGFloat {
        guard let ratio = shelf?.aspectRatio(for: photoID), ratio > 0, ratio.isFinite else {
            return defaultRatio
        }
        return CGFloat(ChapterBurstGrouping.clampedSingleAspectRatio(width: ratio, height: 1.0))
    }

    private func writtenMemories(of photo: TimelineItemSnapshot) -> [TimelineMemorySnippet] {
        photo.memories.filter { (memory: TimelineMemorySnippet) -> Bool in
            !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func phoneWriters(of memories: [TimelineMemorySnippet]) -> PhoneWriters? {
        let hasOwn: Bool = memories.contains(where: \.isOwn)
        let hasPartner: Bool = memories.contains { (memory: TimelineMemorySnippet) -> Bool in !memory.isOwn }
        switch ChapterReadWriters.from(hasOwn: hasOwn, hasPartner: hasPartner) {
        case .me: return .me
        case .partner: return .partner
        case .both: return .both
        case nil: return nil
        }
    }

    private func photoAccessibilityLabel(_ photo: TimelineItemSnapshot, placeName: String?) -> String {
        ChapterReadAccessibility.photoLabel(
            placeName: placeName,
            title: photo.title,
            date: photo.date,
            isVideo: photo.kindRaw == MediaKind.video.rawValue,
            locale: locale
        )
    }
}

/// Resolved display state for one photo memory in `ChapterReadDaySection`,
/// backed by `BlindBoxVisibility` (`BlindBoxRules`) on `.chapterRead`.
struct ChapterReadMemoryDisplay: Equatable, Sendable {
    let isMasked: Bool
    let text: String
    let showsComments: Bool
    let allowsTranslation: Bool
    let allowsCopy: Bool

    static func resolve(
        _ memory: TimelineMemorySnippet,
        on photo: TimelineItemSnapshot,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> ChapterReadMemoryDisplay {
        if photo.isMasked(memory, surface: .chapterRead, enabled: ritualsEnabled) {
            return ChapterReadMemoryDisplay(
                isMasked: true,
                text: BlindBoxVisibility.sealedPartnerPlaceholder,
                showsComments: false,
                allowsTranslation: false,
                allowsCopy: false
            )
        }
        return ChapterReadMemoryDisplay(
            isMasked: false,
            text: memory.text,
            showsComments: true,
            allowsTranslation: !memory.isOwn,
            allowsCopy: true
        )
    }
}

/// Pure VoiceOver label formatter for photos and videos in `ChapterReadDayView`:
/// combines place (or title) and capture date when available, and falls back to
/// localized "Photo" / "Video" so VoiceOver never reads a raw UUID.
enum ChapterReadAccessibility {
    static func photoLabel(
        placeName: String?,
        title: String,
        date: Date?,
        isVideo: Bool,
        locale: Locale
    ) -> String {
        var parts: [String] = []
        let trimmedPlace: String? = placeName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle: String = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedPlace, !trimmedPlace.isEmpty {
            parts.append(trimmedPlace)
        } else if !trimmedTitle.isEmpty {
            parts.append(trimmedTitle)
        }
        if let date {
            parts.append(date.formatted(.dateTime.month().day().hour().minute().locale(locale)))
        }
        if parts.isEmpty {
            return isVideo ? String(localized: "Video") : String(localized: "Photo")
        }
        return parts.joined(separator: ", ")
    }
}

/// Layout rule for `ChapterReadCollectionMemoryRow` (whole-chapter vs day memories):
/// whole-chapter memories sit in a light `.phoneCard` with the signature on the
/// left and any translation footnote on the right of the same line (mock-up
/// `02-chapter-read-translation`), collapsing to the signature alone when there
/// is no translation footnote.
enum ChapterReadTripMemoryCardRule {
    static func usesLightCard(for scope: ChapterReadCollectionMemory.Scope) -> Bool {
        scope == .trip
    }

    static func showsTrailingFootnote(_ footnote: TranslatedTextDisplayModel.Footnote) -> Bool {
        footnote != .none
    }
}

/// A whole-chapter or whole-day memory line, formatted as
/// `<memory text> — <author>` (plus ` · Whole trip` on chapter-level lines).
/// Whole-chapter memories (`scope == .trip`) render inside a light card with
/// the attribution on the left and any translation footnote on the right of the
/// same line (mock-up `02-chapter-read-translation`).
struct ChapterReadCollectionMemoryRow: View {
    let memory: ChapterReadCollectionMemory
    let authorName: String
    let suffix: String?
    var glossary: TranslationGlossary = .empty
    var coarsePlaceName: String? = nil
    var chapterPartnerItems: [TranslationItemInput] = []
    var onOpenAISettings: (@MainActor () -> Void)? = nil

    var body: some View {
        let attribution: String = suffix.map { "— \(authorName) · \($0)" } ?? "— \(authorName)"
        let identifier: String = memory.scope == .trip ? "chapter.tripMemory" : "chapter.dayMemory"
        if ChapterReadTripMemoryCardRule.usesLightCard(for: memory.scope) {
            if memory.isOwn {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: memory.text)
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: attribution)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Paper.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .phoneCard(padding: 14)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(identifier)
            } else {
                ChapterReadPartnerTripMemoryCard(
                    memory: memory,
                    attribution: attribution,
                    glossary: glossary,
                    coarsePlaceName: coarsePlaceName,
                    chapterPartnerItems: chapterPartnerItems,
                    onOpenAISettings: onOpenAISettings,
                    accessibilityIDPrefix: identifier
                )
            }
        } else if memory.isOwn {
            let bodyPart: Text = Text(verbatim: memory.text + "  ")
                .font(PaperType.memory)
                .foregroundStyle(Paper.ink)
            let authorPart: Text = Text(verbatim: attribution)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.accent)
            Text("\(bodyPart)\(authorPart)")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(identifier)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ChapterReadTranslatedTextLeaf(
                    itemID: memory.id,
                    text: memory.text,
                    glossary: glossary,
                    chapterPartnerItems: chapterPartnerItems,
                    translationContext: {
                        TranslationContext(
                            authorRoleDescription: "partner day memory",
                            coarsePlaceName: coarsePlaceName
                        )
                    },
                    onOpenAISettings: onOpenAISettings,
                    accessibilityIDPrefix: identifier
                )
                Text(verbatim: attribution)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Paper.partner)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Per-item leaf wrapper for chapter day/photo partner memories so missing-pack
/// first-item deduplication (`T4-iOS/notes.md` Q2-A) observes
/// `TranslationCoordinator` only on this leaf instead of `ChapterReadPage.body`
/// or `ChapterReadDaySection.body`.
private struct ChapterReadTranslatedTextLeaf: View {
    let itemID: String
    let text: String
    let glossary: TranslationGlossary
    let chapterPartnerItems: [TranslationItemInput]
    let translationContext: () -> TranslationContext
    let onOpenAISettings: (@MainActor () -> Void)?
    let accessibilityIDPrefix: String

    @Environment(\.translationCoordinator) private var coordinator

    var body: some View {
        let showsPrompt: Bool = ChapterReadTranslationSupport.showsLanguagePackPrompt(
            for: itemID,
            in: chapterPartnerItems,
            coordinator: coordinator
        )
        TranslatedTextBlock(
            itemID: itemID,
            text: text,
            author: .partner,
            glossary: glossary,
            presentation: .expanded,
            font: PaperType.memory,
            foregroundStyle: Paper.ink,
            translationContext: translationContext,
            onDownloadLanguagePack: { source, target in
                guard let coordinator else { return }
                let retryItems = chapterPartnerItems.isEmpty
                    ? [TranslationItemInput(id: itemID, text: text, author: .partner, glossary: glossary, trigger: .manual)]
                    : chapterPartnerItems
                try await coordinator.requestLanguagePackDownload(
                    from: source,
                    to: target,
                    retryItems: retryItems
                )
            },
            onOpenAISettings: onOpenAISettings,
            accessibilityIDPrefix: accessibilityIDPrefix,
            showsLanguagePackPrompt: showsPrompt,
            aiNotConfiguredMessage: PhoneTranslationGuidance.aiNotConfiguredMessage,
            aiNotConfiguredActionTitle: PhoneTranslationGuidance.aiNotConfiguredActionTitle
        )
    }
}

/// Per-memory leaf wrapper for `MemoryCommentsBlock` inside `ChapterReadDaySection`
/// so comment missing-pack prompt deduplication never subscribes `ChapterReadDaySection.body`.
private struct ChapterReadCommentsLeaf: View {
    let memoryID: String
    let openPhotoRoute: PhoneRoute
    let coarsePlaceName: String?
    let glossary: TranslationGlossary
    let chapterPartnerItems: [TranslationItemInput]
    let onOpenAISettings: (@MainActor () -> Void)?
    @Binding var activeTarget: CommentsComposerTarget?
    @FocusState.Binding var focusedTarget: CommentsComposerTarget?

    @Environment(\.translationCoordinator) private var coordinator

    var body: some View {
        MemoryCommentsBlock(
            memoryID: memoryID,
            entryContainerIdentifier: "chapter.comment",
            openPhotoRoute: openPhotoRoute,
            coarsePlaceName: coarsePlaceName,
            glossary: glossary,
            showsLanguagePackPrompt: { (commentID: String) in
                ChapterReadTranslationSupport.showsLanguagePackPrompt(
                    for: commentID,
                    in: chapterPartnerItems,
                    coordinator: coordinator
                )
            },
            onDownloadLanguagePack: { source, target in
                guard let coordinator else { return }
                try await coordinator.requestLanguagePackDownload(
                    from: source,
                    to: target,
                    retryItems: chapterPartnerItems
                )
            },
            onOpenAISettings: onOpenAISettings,
            activeTarget: $activeTarget,
            focusedTarget: $focusedTarget
        )
    }
}

/// iOS-only whole-chapter partner memory card (mock-up `02-chapter-read-translation`):
/// renders inside `.phoneCard` with the attribution (`— Name · Whole trip`) on
/// the left and the quiet translation footnote on the right of the same line,
/// without modifying shared `TranslatedTextBlock` for Mac.
private struct ChapterReadPartnerTripMemoryCard: View {
    let memory: ChapterReadCollectionMemory
    let attribution: String
    let glossary: TranslationGlossary
    let coarsePlaceName: String?
    let chapterPartnerItems: [TranslationItemInput]
    let onOpenAISettings: (@MainActor () -> Void)?
    let accessibilityIDPrefix: String

    @Environment(\.translationCoordinator) private var coordinator
    @Environment(\.openTranslationAISettings) private var environmentOpenAISettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showingOriginal = false
    @State private var isRefiningWithAI = false
    @State private var inlineNotice: TranslatedTextDisplayModel.InlineNotice = .none
    @State private var manualRefinedResult: TranslationResult?
    @State private var actionTask: Task<Void, Never>?

    private var automaticInput: TranslationItemInput {
        TranslationItemInput(
            id: memory.id,
            text: memory.text,
            author: .partner,
            glossary: glossary,
            trigger: .automatic
        )
    }

    private var manualInput: TranslationItemInput {
        TranslationItemInput(
            id: memory.id,
            text: memory.text,
            author: .partner,
            glossary: glossary,
            trigger: .manual
        )
    }

    private var currentState: TranslationItemState {
        if let manualRefinedResult {
            return .translated(manualRefinedResult)
        }
        guard let coordinator else { return .original }
        return coordinator.state(for: automaticInput)
    }

    private var isAutoTranslateEnabled: Bool {
        coordinator?.isAutoTranslateEnabled ?? false
    }

    private var isDownloadingPack: Bool {
        guard let coordinator,
              case .needsLanguagePack(let source, let target) = currentState
        else {
            return false
        }
        return coordinator.downloadingPairs.contains(
            TranslationLanguagePair(source: source, target: target)
        )
    }

    private var displayModel: TranslatedTextDisplayModel {
        let showsPrompt: Bool = ChapterReadTranslationSupport.showsLanguagePackPrompt(
            for: memory.id,
            in: chapterPartnerItems,
            coordinator: coordinator
        )
        return TranslatedTextDisplayModel.make(
            originalText: memory.text,
            author: .partner,
            presentation: .expanded,
            state: currentState,
            isAutoTranslateEnabled: isAutoTranslateEnabled,
            showingOriginal: showingOriginal,
            isDownloadingPack: isDownloadingPack,
            isRefiningWithAI: isRefiningWithAI,
            notice: inlineNotice,
            showsLanguagePackPrompt: showsPrompt
        )
    }

    private var translationTaskKey: String {
        let target = coordinator?.targetLanguage.canonicalCode ?? ""
        let engine = coordinator?.defaultEngine.rawValue ?? ""
        let packRevision = coordinator?.languagePackRevision ?? 0
        return "\(memory.id)|\(memory.text)|\(target)|\(isAutoTranslateEnabled)|\(engine)|\(glossary.fingerprint)|\(packRevision)"
    }

    private var openAISettingsAction: (@MainActor () -> Void)? {
        onOpenAISettings ?? environmentOpenAISettings
    }

    var body: some View {
        let model = displayModel
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: model.renderedText)
                .font(PaperType.memory)
                .foregroundStyle(Paper.ink)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion), value: model.renderedText)
                .accessibilityIdentifier("\(accessibilityIDPrefix).text")

            if ChapterReadTripMemoryCardRule.showsTrailingFootnote(model.footnote) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        attributionLabel
                        Spacer(minLength: 8)
                        footnoteView(model.footnote)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        attributionLabel
                        footnoteView(model.footnote)
                    }
                }
            } else {
                attributionLabel
            }

            if model.notice != .none {
                noticeView(model.notice)
            }
        }
        .phoneCard(padding: 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityIDPrefix)
        .contextMenu {
            if model.showsContextMenu {
                contextMenuContent(model: model)
            }
        }
        .onChange(of: memory.text) { _, _ in
            showingOriginal = false
            inlineNotice = .none
            manualRefinedResult = nil
        }
        .onDisappear {
            actionTask?.cancel()
            actionTask = nil
        }
        .task(id: translationTaskKey) {
            guard let coordinator,
                  coordinator.isAutoTranslateEnabled
            else {
                return
            }
            let state = coordinator.state(for: automaticInput)
            guard state == .idle || state == .translating else {
                return
            }
            if state == .idle && coordinator.defaultEngine == .cloudAI {
                await TransitionFreezeGate.shared.waitUntilSettled()
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: TranslatedTextBlock.cloudAutoTranslateDebounce)
                guard !Task.isCancelled else { return }
            }
            _ = await coordinator.translate(automaticInput)
        }
    }

    private var attributionLabel: some View {
        Text(verbatim: attribution)
            .font(.caption.weight(.medium))
            .foregroundStyle(Paper.partner)
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func footnoteView(_ footnote: TranslatedTextDisplayModel.Footnote) -> some View {
        Group {
            switch footnote {
            case .none:
                EmptyView()

            case .showingTranslation(let provider, _):
                HStack(spacing: 4) {
                    Text(String(localized: "Translated by \(provider)", table: "Translation"))
                        .foregroundStyle(Paper.muted)
                        .accessibilityIdentifier("\(accessibilityIDPrefix).footnote")
                    Text("·")
                        .foregroundStyle(Paper.muted)
                        .accessibilityHidden(true)
                    Button {
                        toggleOriginal()
                    } label: {
                        Text("Show original", tableName: "Translation")
                            .foregroundStyle(Paper.accent)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("\(accessibilityIDPrefix).toggle")
                }

            case .showingOriginal(let sourceLanguage):
                let langName = TranslatedTextFormatting.localizedLanguageName(for: sourceLanguage)
                HStack(spacing: 4) {
                    Text(String(localized: "\(langName) original", table: "Translation"))
                        .foregroundStyle(Paper.muted)
                        .accessibilityIdentifier("\(accessibilityIDPrefix).footnote")
                    Text("·")
                        .foregroundStyle(Paper.muted)
                        .accessibilityHidden(true)
                    Button {
                        toggleOriginal()
                    } label: {
                        Text("Show translation", tableName: "Translation")
                            .foregroundStyle(Paper.accent)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("\(accessibilityIDPrefix).toggle")
                }

            case .needsLanguagePack(let source, let target, let isDownloading):
                if isDownloading {
                    WaitingLine(text: String(localized: "Downloading language…", table: "Translation"))
                } else {
                    Button {
                        triggerLanguagePackDownload(from: source, to: target)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.circle")
                                .inlineIcon()
                            Text("Tap to download language", tableName: "Translation")
                        }
                        .foregroundStyle(Paper.accent)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("\(accessibilityIDPrefix).download")
                }

            case .refiningWithAI:
                WaitingLine(text: String(localized: "Refining with AI…", table: "Translation"))
            }
        }
        .font(.caption)
        .fixedSize()
        .animation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion), value: footnote)
    }

    @ViewBuilder
    private func noticeView(_ notice: TranslatedTextDisplayModel.InlineNotice) -> some View {
        switch notice {
        case .none:
            EmptyView()
        case .aiNotConfigured:
            VStack(alignment: .leading, spacing: 4) {
                PaperStatus(.info, PhoneTranslationGuidance.aiNotConfiguredMessage)
                    .font(.caption)
                if let openAISettingsAction {
                    Button {
                        openAISettingsAction()
                    } label: {
                        Text(PhoneTranslationGuidance.aiNotConfiguredActionTitle)
                            .font(.caption)
                            .foregroundStyle(Paper.accent)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .accessibilityIdentifier("\(accessibilityIDPrefix).aiHint")
        case .aiRefinementFailed:
            PaperStatus(
                .problem,
                String(
                    localized: "Couldn’t refine this translation. Keeping the previous text.",
                    table: "Translation"
                )
            )
            .font(.caption)
        case .downloadFailed:
            PaperStatus(
                .problem,
                String(
                    localized: "Couldn’t download the language pack right now.",
                    table: "Translation"
                )
            )
            .font(.caption)
        }
    }

    @ViewBuilder
    private func contextMenuContent(model: TranslatedTextDisplayModel) -> some View {
        if model.canToggleOriginal {
            Button {
                toggleOriginal()
            } label: {
                if model.isShowingTranslation {
                    Label {
                        Text("Show original", tableName: "Translation")
                    } icon: {
                        Image(systemName: "globe")
                    }
                } else {
                    Label {
                        Text("Show translation", tableName: "Translation")
                    } icon: {
                        Image(systemName: "globe")
                    }
                }
            }
        }

        if model.showsRefineWithAIAction {
            Button {
                triggerRefineWithAI()
            } label: {
                Label {
                    Text("Refine with my AI", tableName: "Translation")
                } icon: {
                    Image(systemName: "sparkles")
                }
            }
            .disabled(isRefiningWithAI)
        }

        if let result = model.translationResult {
            Divider()
            Button {
                UIPasteboard.general.string = result.translatedText
            } label: {
                Label {
                    Text("Copy translation", tableName: "Translation")
                } icon: {
                    Image(systemName: "doc.on.doc")
                }
            }
            Button {
                UIPasteboard.general.string = memory.text
            } label: {
                Label {
                    Text("Copy original", tableName: "Translation")
                } icon: {
                    Image(systemName: "doc.on.doc")
                }
            }
        }
    }

    private func toggleOriginal() {
        withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
            showingOriginal.toggle()
        }
    }

    private func triggerLanguagePackDownload(
        from source: TranslationLanguage,
        to target: TranslationLanguage
    ) {
        guard let coordinator else { return }
        inlineNotice = .none
        actionTask?.cancel()
        actionTask = Task { @MainActor in
            do {
                let retryItems = chapterPartnerItems.isEmpty ? [manualInput] : chapterPartnerItems
                try await coordinator.requestLanguagePackDownload(
                    from: source,
                    to: target,
                    retryItems: retryItems
                )
            } catch TranslationEngineError.cancelled, is CancellationError {
                return
            } catch {
                inlineNotice = .downloadFailed
            }
        }
    }

    private func triggerRefineWithAI() {
        guard let coordinator else { return }
        inlineNotice = .none
        isRefiningWithAI = true
        let input = manualInput
        let context = TranslationContext(
            authorRoleDescription: "partner chapter memory",
            coarsePlaceName: coarsePlaceName
        )
        let existingSource = currentState.translatedResult?.sourceLanguage
        actionTask?.cancel()
        actionTask = Task { @MainActor in
            defer { isRefiningWithAI = false }
            do {
                let refined = try await coordinator.refineWithCloudAI(
                    input,
                    context: context,
                    sourceLanguage: existingSource
                )
                guard !Task.isCancelled else { return }
                manualRefinedResult = refined
                withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                    showingOriginal = false
                    inlineNotice = .none
                }
            } catch let failure as AIFailure where failure.kind == .notSetUp {
                inlineNotice = .aiNotConfigured
            } catch TranslationEngineError.cancelled, is CancellationError {
                return
            } catch {
                inlineNotice = .aiRefinementFailed
            }
        }
    }
}

/// Pure pre-warming plan for collapsed burst stacks in `ChapterReadDayView`,
/// matching the exact 2-up tile target size used once a stack expands.
enum ChapterReadBurstPrewarm {
    /// Point size of each square tile in an expanded 2-up row (`pairPhotoButton`).
    static let expandedPairTileSize = CGSize(width: 200, height: 200)

    /// Returns the hidden non-representative photo IDs inside a collapsed burst
    /// stack so `PhoneThumbnails.prefetch` can warm them before the reader taps
    /// the stack badge.
    static func hiddenMemberIDs(for slot: ChapterDaySlot?) -> [String] {
        guard let slot, slot.isCollapsedStack else { return [] }
        return slot.memberIDs.filter { $0 != slot.photoID }
    }
}

/// Leaf wrapper around `ChapterReadPhotoTile` keeping per-tile retry tokens,
/// load phase changes, burst-stack pre-warming, and overlay buttons isolated
/// from `ChapterReadDaySection.body` for 120Hz scrolling.
private struct ChapterReadInteractiveTile<ContextMenuContent: View>: View {
    let photo: TimelineItemSnapshot
    let aspectRatio: CGFloat
    let targetWidth: CGFloat
    let writers: PhoneWriters?
    let accessibilityLabel: String
    let slot: ChapterDaySlot?
    let collapseStackID: String?
    let onToggleStack: ((String) -> Void)?
    @ViewBuilder let contextMenuContent: () -> ContextMenuContent

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var retryToken = 0
    @State private var tilePhase: PhoneTileLoadPhase?

    var body: some View {
        let hiddenMembers: [String] = ChapterReadBurstPrewarm.hiddenMemberIDs(for: slot)
        let prewarmID: String = hiddenMembers.isEmpty ? "" : "\(slot?.stackID ?? photo.id):\(hiddenMembers.joined(separator: ","))"
        ZStack(alignment: .topTrailing) {
            NavigationLink(value: PhoneRoute.photo(photo.id, memoryID: nil)) {
                ChapterReadPhotoTile(
                    photoID: photo.id,
                    aspectRatio: aspectRatio,
                    targetWidth: targetWidth,
                    writers: writers,
                    retryToken: retryToken,
                    onPhaseChange: { updated in
                        if tilePhase != updated {
                            tilePhase = updated
                        }
                    }
                )
            }
            .buttonStyle(.plain)
            .phonePhotoContextMenu(photoID: photo.id, fallbackAspectRatio: aspectRatio) {
                contextMenuContent()
            }
            .accessibilityLabel(accessibilityLabel)
            .accessibilityIdentifier("chapter.photo")

            if let slot, slot.isCollapsedStack, let stackID = slot.stackID, let onToggleStack {
                Button {
                    if !hiddenMembers.isEmpty {
                        let scale = displayScale
                        Task { @MainActor in
                            await thumbnails.prefetch(
                                photoIDs: hiddenMembers,
                                size: ChapterReadBurstPrewarm.expandedPairTileSize,
                                scale: scale
                            )
                        }
                    }
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        onToggleStack(stackID)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.on.square")
                            .accessibilityHidden(true)
                        Text(verbatim: "\(slot.count)")
                            .monospacedDigit()
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .glassEffect(PhoneGlass.onPhoto.glass(interactive: true), in: Capsule())
                    .padding(8)
                    .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .topTrailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Expand \(slot.count) burst photos"))
                .accessibilityIdentifier("chapter.stack.badge")
            } else if let collapseStackID, let onToggleStack {
                Button {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        onToggleStack(collapseStackID)
                    }
                } label: {
                    Image(systemName: "rectangle.compress.vertical")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .glassEffect(PhoneGlass.onPhoto.glass(interactive: true), in: Capsule())
                        .padding(8)
                        .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .topTrailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Collapse burst")
                .accessibilityIdentifier("chapter.stack.collapse")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if tilePhase == .failed {
                PhoneTileRetryButton {
                    retryToken += 1
                    thumbnails.retry(photoID: photo.id)
                }
                .padding(8)
                .transition(.opacity)
            }
        }
        .task(id: prewarmID) {
            guard !hiddenMembers.isEmpty else { return }
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled else { return }
            await thumbnails.prefetch(
                photoIDs: hiddenMembers,
                size: ChapterReadBurstPrewarm.expandedPairTileSize,
                scale: displayScale
            )
        }
    }
}

/// Async photo tile backed by `PhoneThumbnails`: draws a cached image on frame
/// one when available, surfaces opportunistic local micro-previews while
/// pulling sharp pixels from iCloud, shows a 3-state `PhoneTileLoadingView`
/// (warm-paper shimmer + delayed iCloud pill -> retryable failed state) instead
/// of dead dark-gray slabs, frames around face/saliency focus
/// (`PhoneFocusedFill`), and clips to `PhoneRadius.photo` with continuous corners.
struct ChapterReadPhotoTile: View {
    let photoID: String
    let aspectRatio: CGFloat
    let targetWidth: CGFloat
    let writers: PhoneWriters?
    var retryToken: Int = 0
    var showsInlineRetryButton: Bool = false
    var onRetry: (() -> Void)? = nil
    var onPhaseChange: ((PhoneTileLoadPhase?) -> Void)? = nil

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: ThumbnailImage?
    @State private var loadedPhotoID: String?
    @State private var opportunisticPreview: ThumbnailImage?
    @State private var isUpgradingPreview = false
    @State private var loadPhase: PhoneTileLoadPhase?
    @State private var fallbackFocus: CoverFocus?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous)
        let resolvedFocus: CoverFocus? = shelf?.photoFocus(for: photoID) ?? fallbackFocus
        let target = CGSize(width: targetWidth, height: targetWidth / max(aspectRatio, 0.25))
        let currentImage: ThumbnailImage? = loadedPhotoID == photoID ? image : nil
        let currentPreview: ThumbnailImage? = loadedPhotoID == photoID ? opportunisticPreview : nil
        let picture: ThumbnailImage? = currentImage
            ?? currentPreview
            ?? thumbnails.cachedImage(for: photoID, size: target, scale: displayScale)
            ?? thumbnails.bestCachedImage(for: photoID)
        let resolvedPhase: PhoneTileLoadPhase = loadPhase ?? .loading(isFromCloud: thumbnails.mayLoadFromCloud(for: photoID))

        Color.clear
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                ZStack {
                    if let picture {
                        Paper.well
                        PhoneFocusedFill(image: picture, focus: resolvedFocus)
                            .transition(.opacity)
                    } else {
                        PhoneTileLoadingView(
                            phase: resolvedPhase,
                            showsRetryButton: showsInlineRetryButton,
                            onRetry: onRetry
                        )
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    PhoneTileUpgradingOverlay(isUpgrading: picture != nil && isUpgradingPreview)
                }
            }
            .clipShape(shape)
            .writerDot(writers)
            .contentShape(shape)
            .task(id: "\(photoID)-\(thumbnails.edition(of: photoID))-\(retryToken)") {
                fallbackFocus = nil
                if loadedPhotoID != photoID {
                    image = nil
                    opportunisticPreview = nil
                    loadedPhotoID = photoID
                }
                if let cached: ThumbnailImage = thumbnails.cachedImage(for: photoID, size: target, scale: displayScale) {
                    image = cached
                    opportunisticPreview = nil
                    isUpgradingPreview = false
                    setPhase(nil)
                    await TransitionFreezeGate.shared.waitUntilSettled()
                    guard !Task.isCancelled else { return }
                    await computeFocusIfNeeded(cached)
                    return
                }
                let isCloud: Bool = thumbnails.mayLoadFromCloud(for: photoID)
                let hasWarmPreview: Bool = image != nil
                    || opportunisticPreview != nil
                    || thumbnails.bestCachedImage(for: photoID) != nil
                isUpgradingPreview = hasWarmPreview && isCloud
                setPhase(hasWarmPreview ? nil : .loading(isFromCloud: isCloud))

                let activePhotoID = photoID
                let loaded: ThumbnailImage? = await thumbnails.image(
                    for: photoID,
                    size: target,
                    scale: displayScale,
                    onOpportunisticPreview: { preview in
                        guard loadedPhotoID == activePhotoID, image == nil else { return }
                        opportunisticPreview = preview
                        isUpgradingPreview = true
                        setPhase(nil)
                    }
                )
                guard !Task.isCancelled else { return }
                isUpgradingPreview = false
                if let loaded {
                    opportunisticPreview = nil
                    setPhase(nil)
                    withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                        image = loaded
                    }
                    await TransitionFreezeGate.shared.waitUntilSettled()
                    guard !Task.isCancelled else { return }
                    await computeFocusIfNeeded(loaded)
                } else if image == nil && opportunisticPreview == nil && thumbnails.bestCachedImage(for: photoID) == nil {
                    setPhase(.failed)
                } else {
                    setPhase(nil)
                }
            }
    }

    private func setPhase(_ next: PhoneTileLoadPhase?) {
        if loadPhase != next {
            loadPhase = next
            onPhaseChange?(next)
        }
    }

    private func computeFocusIfNeeded(_ picture: ThumbnailImage) async {
        guard shelf?.photoFocus(for: photoID) == nil,
              let cgImage = picture.cgImage,
              let shelf else { return }
        let computed = await shelf.ensureFocus(for: photoID, image: cgImage)
        guard !Task.isCancelled else { return }
        fallbackFocus = computed
    }
}
