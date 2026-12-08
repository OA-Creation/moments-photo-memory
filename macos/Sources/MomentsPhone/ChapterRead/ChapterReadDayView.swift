import MomentsCore
import SwiftUI

/// One day inside the chapter reading page (mock-ups A4 and A4b):
/// - Date heading (`11月29日 周日`) + muted place & photo count (`岚山 · 18 张`)
/// - Optional whole-day memories (`— 我`) when provided by the shared layer
/// - Featured full-width photos with place/time, both people's memories and
///   indented replies underneath, and 2-up rows for consecutive photos without
///   inline memories.
struct ChapterReadDaySection: View {
    let day: TimelineDay
    let blocks: [ChapterReadDayBlock]
    let photosByID: [String: TimelineItemSnapshot]
    let placeNameByPhotoID: [String: String]
    let dayMemories: [ChapterReadCollectionMemory]
    let myName: String
    let partnerName: String
    let scrollSpaceName: String
    let onPositionChange: (Double) -> Void

    @Environment(PhoneActions.self) private var actions
    @Environment(PhoneStatus.self) private var status
    @Environment(\.locale) private var locale

    var body: some View {
        let space: String = scrollSpaceName
        return VStack(alignment: .leading, spacing: 14) {
            dayHeader
                .padding(.horizontal, PhoneMetrics.textInset - PhoneMetrics.screenInset)

            if !dayMemories.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(dayMemories) { (memory: ChapterReadCollectionMemory) in
                        ChapterReadCollectionMemoryRow(
                            memory: memory,
                            authorName: AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName),
                            suffix: nil
                        )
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

        return VStack(alignment: .leading, spacing: 10) {
            NavigationLink(value: PhoneRoute.photo(photo.id, memoryID: nil)) {
                ChapterReadPhotoTile(photoID: photo.id, aspectRatio: 4.0 / 3.0, targetWidth: 400, writers: writers)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(photoAccessibilityLabel(photo, placeName: placeName))
            .accessibilityIdentifier("chapter.photo")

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
            }
        }
        .padding(.top, 2)
    }

    private func commentThreadView(_ thread: PhoneCommentThread, photoID: String, memoryID: String) -> some View {
        let items: [PhoneComment] = [thread.root] + thread.replies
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

                NavigationLink(value: PhoneRoute.photo(photoID, memoryID: memoryID)) {
                    Text("Reply")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Paper.accent)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chapter.comment.reply")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 4)
    }

    private func photoPairRow(firstID: String, secondID: String?) -> some View {
        HStack(spacing: 8) {
            if let first = photosByID[firstID] {
                pairPhotoButton(first)
            }
            if let secondID, let second = photosByID[secondID] {
                pairPhotoButton(second)
            } else {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .accessibilityHidden(true)
            }
        }
    }

    private func pairPhotoButton(_ photo: TimelineItemSnapshot) -> some View {
        let writers: PhoneWriters? = phoneWriters(of: writtenMemories(of: photo))
        let placeName: String? = placeNameByPhotoID[photo.id] ?? photo.placeHint
        return NavigationLink(value: PhoneRoute.photo(photo.id, memoryID: nil)) {
            ChapterReadPhotoTile(photoID: photo.id, aspectRatio: 1, targetWidth: 200, writers: writers)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(photoAccessibilityLabel(photo, placeName: placeName))
        .accessibilityIdentifier("chapter.photo")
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

/// Async photo tile backed by `PhoneThumbnails`: draws a cached image on frame
/// one when available, decodes off the main thread otherwise, and clips to
/// `PhoneRadius.photo` with continuous corners.
struct ChapterReadPhotoTile: View {
    let photoID: String
    let aspectRatio: CGFloat
    let targetWidth: CGFloat
    let writers: PhoneWriters?

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: ThumbnailImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous)
        Color.clear
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                ZStack {
                    Paper.well
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .transition(.opacity)
                    }
                }
            }
            .clipShape(shape)
            .writerDot(writers)
            .contentShape(shape)
            .task(id: "\(photoID)-\(thumbnails.edition(of: photoID))") {
                let target = CGSize(width: targetWidth, height: targetWidth / max(aspectRatio, 0.25))
                if let cached: ThumbnailImage = thumbnails.cachedImage(for: photoID, size: target, scale: displayScale) {
                    image = cached
                    return
                }
                let loaded: ThumbnailImage? = await thumbnails.image(for: photoID, size: target, scale: displayScale)
                guard !Task.isCancelled, let loaded else { return }
                withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                    image = loaded
                }
            }
    }
}
