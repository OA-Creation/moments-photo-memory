import MomentsCore
import SwiftUI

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
    var onToggleStack: ((String) -> Void)? = nil
    var onEditDayMemory: ((ChapterReadCollectionMemory) -> Void)? = nil
    var onSetAsCover: ((String) -> Void)? = nil
    var onUseAutomaticCover: (() -> Void)? = nil
    let onPositionChange: (Double) -> Void

    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(PhoneActions.self) private var actions
    @Environment(PhoneStatus.self) private var status
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activeReplyTarget: InlineReplyTarget?
    @State private var replyDraft = ""
    @FocusState private var isReplyFocused: Bool

    private struct InlineReplyTarget: Equatable {
        let memoryID: String
        let parentCommentID: String?
    }

    var body: some View {
        let space: String = scrollSpaceName
        return VStack(alignment: .leading, spacing: 14) {
            dayHeader
                .padding(.horizontal, PhoneMetrics.textInset - PhoneMetrics.screenInset)

            if !dayMemories.isEmpty {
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
                                suffix: nil
                            )
                        }
                    }
                }
                .padding(.horizontal, PhoneMetrics.textInset - PhoneMetrics.screenInset)
            }

            VStack(alignment: .leading, spacing: 16) {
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
        let writers: PhoneWriters? = phoneWriters(of: written)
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

            if placeName != nil || photo.date != nil || !written.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if placeName != nil || photo.date != nil {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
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
                    }

                    ForEach(written) { (memory: TimelineMemorySnippet) in
                        memoryEntry(memory, on: photo)
                    }
                }
                .padding(.horizontal, PhoneMetrics.textInset - PhoneMetrics.screenInset)
            }
        }
    }

    private func memoryEntry(_ memory: TimelineMemorySnippet, on photo: TimelineItemSnapshot) -> some View {
        let author: String = AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName)
        let threads: [PhoneCommentThread] = memory.memoryID.isEmpty ? [] : actions.commentThreads(for: memory.memoryID)
        let isUnsent: Bool = !memory.memoryID.isEmpty && status.unsentMemoryIDs.contains(memory.memoryID)
        let rootTarget = InlineReplyTarget(memoryID: memory.memoryID, parentCommentID: nil)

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
            }

            Text(verbatim: memory.text)
                .font(PaperType.memory)
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("chapter.memory")

            if !threads.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(threads) { (thread: PhoneCommentThread) in
                        commentThreadView(thread, photoID: photo.id, memoryID: memory.memoryID)
                    }
                }
                .padding(.top, 4)
            } else if !memory.memoryID.isEmpty {
                if activeReplyTarget == rootTarget {
                    inlineReplyComposer(for: rootTarget)
                        .padding(.top, 4)
                } else {
                    Button {
                        openInlineReply(to: rootTarget)
                    } label: {
                        Text("Write back…")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Paper.accent)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                    .accessibilityIdentifier("chapter.memory.inlineReply")
                }
            }
        }
        .padding(.top, 2)
    }

    private func commentThreadView(_ thread: PhoneCommentThread, photoID: String, memoryID: String) -> some View {
        let items: [PhoneComment] = [thread.root] + thread.replies
        let threadTarget = InlineReplyTarget(memoryID: memoryID, parentCommentID: thread.root.id)
        return HStack(alignment: .top, spacing: 10) {
            Capsule()
                .fill(Paper.rule)
                .frame(width: 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(items) { (comment: PhoneComment) in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: AuthorNames.label(isOwn: comment.isOwn, myName: myName, partnerName: partnerName))
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(comment.isOwn ? Paper.accent : Paper.partner)
                            Text(comment.createdAt, format: .dateTime.month().day().locale(locale))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Paper.muted)
                        }
                        Text(verbatim: comment.text)
                            .font(PaperType.comment)
                            .foregroundStyle(Paper.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("chapter.comment")
                }

                if activeReplyTarget == threadTarget {
                    inlineReplyComposer(for: threadTarget)
                } else {
                    HStack(spacing: 12) {
                        Button {
                            openInlineReply(to: threadTarget)
                        } label: {
                            Text("Write back…")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Paper.accent)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("chapter.comment.inlineReply")

                        NavigationLink(value: PhoneRoute.photo(photoID, memoryID: memoryID)) {
                            Text("Open photo")
                                .font(.footnote)
                                .foregroundStyle(Paper.muted)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("chapter.comment.reply")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 4)
    }

    private func openInlineReply(to target: InlineReplyTarget) {
        replyDraft = actions.commentDraft(for: target.memoryID, parentCommentID: target.parentCommentID)
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            activeReplyTarget = target
        }
        isReplyFocused = true
    }

    private func inlineReplyComposer(for target: InlineReplyTarget) -> some View {
        let trimmed: String = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let fieldShape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        return HStack(alignment: .bottom, spacing: 8) {
            TextField("Write back…", text: $replyDraft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(PaperType.comment)
                .foregroundStyle(Paper.ink)
                .lineLimit(1...4)
                .focused($isReplyFocused)
                .onChange(of: replyDraft) { (_: String, updated: String) in
                    actions.setCommentDraft(updated, for: target.memoryID, parentCommentID: target.parentCommentID)
                }
                .accessibilityIdentifier("chapter.inlineReply.field")

            Button {
                isReplyFocused = false
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    activeReplyTarget = nil
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Paper.muted)
                    .frame(minWidth: 28, minHeight: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("chapter.inlineReply.cancel")

            Button {
                guard !trimmed.isEmpty else { return }
                if actions.addComment(trimmed, to: target.memoryID, replyingTo: target.parentCommentID) != nil {
                    replyDraft = ""
                    isReplyFocused = false
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        activeReplyTarget = nil
                    }
                }
            } label: {
                Text("Send")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(trimmed.isEmpty ? Paper.muted : Paper.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            .disabled(trimmed.isEmpty)
            .accessibilityIdentifier("chapter.inlineReply.send")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Paper.well, in: fieldShape)
        .accessibilityIdentifier("chapter.inlineReply.composer")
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
                Label(String(localized: "Stack of \(slot.count) photos"), systemImage: "square.on.square")
            }
        } else if let collapseStackID, let onToggleStack {
            Button {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    onToggleStack(collapseStackID)
                }
            } label: {
                Label("Close", systemImage: "rectangle.compress.vertical")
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
        var parts: [String] = []
        if let placeName, !placeName.isEmpty {
            parts.append(placeName)
        } else if !photo.title.isEmpty {
            parts.append(photo.title)
        }
        if let date = photo.date {
            parts.append(date.formatted(.dateTime.month().day().hour().minute().locale(locale)))
        }
        return parts.isEmpty ? photo.id : parts.joined(separator: ", ")
    }
}

/// A whole-chapter or whole-day memory line, formatted as
/// `<memory text> — <author>` (plus ` · Whole trip` on chapter-level lines).
struct ChapterReadCollectionMemoryRow: View {
    let memory: ChapterReadCollectionMemory
    let authorName: String
    let suffix: String?

    var body: some View {
        let attribution: String = suffix.map { "— \(authorName) · \($0)" } ?? "— \(authorName)"
        let color: Color = memory.isOwn ? Paper.accent : Paper.partner
        let bodyPart: Text = Text(verbatim: memory.text + "  ")
            .font(PaperType.memory)
            .foregroundStyle(Paper.ink)
        let authorPart: Text = Text(verbatim: attribution)
            .font(.footnote.weight(.medium))
            .foregroundStyle(color)
        Text("\(bodyPart)\(authorPart)")
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(memory.scope == .trip ? "chapter.tripMemory" : "chapter.dayMemory")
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
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(PhoneGlass.onPhoto.glass(interactive: true), in: Capsule())
                .padding(8)
                .accessibilityLabel(String(localized: "Stack of \(slot.count) photos"))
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
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(PhoneGlass.onPhoto.glass(interactive: true), in: Capsule())
                .padding(8)
                .accessibilityLabel("Close")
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
