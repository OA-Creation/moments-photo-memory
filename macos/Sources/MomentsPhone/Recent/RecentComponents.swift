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
/// late-arriving ones in gently (`Motion.fadeIn`).
struct RecentThumbnailView: View {
    let photoID: String
    let size: CGSize
    let cornerRadius: CGFloat

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedImage: ThumbnailImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let displayed: ThumbnailImage? = loadedImage ?? thumbnails.cachedImage(for: photoID, size: size, scale: displayScale)
        ZStack {
            Paper.well
            if let displayed {
                Image(uiImage: displayed)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(shape)
        .accessibilityHidden(true)
        .task(id: "\(photoID)|\(thumbnails.edition(of: photoID))|\(Int(size.width))x\(Int(size.height))") {
            if let cached = thumbnails.cachedImage(for: photoID, size: size, scale: displayScale) {
                loadedImage = cached
                return
            }
            loadedImage = nil
            let fetched: ThumbnailImage? = await thumbnails.image(for: photoID, size: size, scale: displayScale)
            guard !Task.isCancelled, let fetched else { return }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                loadedImage = fetched
            }
        }
    }
}

/// One row inside the "What's new" card (mock-up A2): 52pt thumbnail on the
/// left, optional unread terracotta dot + headline + timestamp on top, and
/// first line of the memory/comment (or chapter name for a folded summary)
/// below.
struct RecentUpdateRowView: View {
    let row: RecentUpdateRow
    let partnerName: String
    let action: () -> Void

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
        .buttonStyle(.plain)
        .accessibilityIdentifier("recent.update")
    }

    @ViewBuilder
    private var headerLine: some View {
        let timeText: String? = row.date.map { (date: Date) -> String in
            RecentDateFormat.string(for: date)
        }
        if let timeText {
            // Side by side at ordinary sizes; stacks cleanly at the largest
            // non-accessibility text sizes so neither headline nor date clips.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    headlineWithDot(lineLimit: 1)
                    Spacer(minLength: 8)
                    timestamp(timeText)
                }
                VStack(alignment: .leading, spacing: 2) {
                    headlineWithDot(lineLimit: 2)
                    timestamp(timeText)
                }
            }
        } else {
            headlineWithDot(lineLimit: 2)
        }
    }

    private func headlineWithDot(lineLimit: Int) -> some View {
        HStack(alignment: .center, spacing: 6) {
            if row.isUnread {
                Circle()
                    .fill(Paper.accent)
                    .frame(width: 7, height: 7)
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
            Text(item.preview)
                .font(PaperType.comment)
                .foregroundStyle(Paper.muted)
                .lineLimit(1)
                .truncationMode(.tail)
        case .chapterSummary(let summary):
            Text(summary.chapterName)
                .font(.subheadline)
                .foregroundStyle(Paper.muted)
                .lineLimit(1)
                .truncationMode(.tail)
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
struct RecentUnwrittenCardView: View {
    let chapter: RecentUnwrittenChapter
    let action: () -> Void

    private static let cardSize = CGSize(width: 268, height: 208)

    var body: some View {
        let chipText: String = String(localized: "\(chapter.chapterName) · \(chapter.unwrittenCount) not written yet")
        Button(action: action) {
            RecentThumbnailView(
                photoID: chapter.photoID,
                size: Self.cardSize,
                cornerRadius: PhoneRadius.photo
            )
            .overlay(alignment: .bottomLeading) {
                PhoneGlassChip(chipText)
                    .padding(12)
                    .accessibilityHidden(true)
            }
            .contentShape(RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous))
        }
        .buttonStyle(RecentCardPressStyle())
        .accessibilityLabel(chipText)
        .accessibilityIdentifier("recent.unwritten.card")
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
    let action: () -> Void

    var body: some View {
        let message: String = arrival.count == 1
            ? String(localized: "\(partnerName) wrote a new memory")
            : String(localized: "\(partnerName) wrote \(arrival.count) new memories")
        Button(action: action) {
            HStack(spacing: 10) {
                PhoneAvatar(face: nil, size: .chip)
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Paper.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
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
}
