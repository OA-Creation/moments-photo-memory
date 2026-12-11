import MomentsCore
import SwiftUI

/// Full-bleed chapter cover reaching the top edge of the screen, matching the
/// approved iPhone (A4, N3) and Mac (`chapter-open.md`) mock-ups: the photo is
/// never dimmed in dark mode, carries warm `Paper.shadow` scrims at top and
/// bottom for legibility, moves slightly slower than the page while scrolling,
/// and shows the chapter title, dates/days/photos line and the "Shared" glass
/// chip with overlapping avatars.
struct ChapterReadCover: View {
    let coverPhotoID: String?
    let title: String
    let subtitle: String
    let isShared: Bool
    let height: CGFloat
    var topClearance: CGFloat = 0
    let scrollSpaceName: String
    let onBottomEdgeChange: (Double) -> Void

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sharpImage: ThumbnailImage?
    @State private var titleShown = false

    var body: some View {
        let space: String = scrollSpaceName
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 12) {
                titleBlock
                Spacer(minLength: 8)
                if isShared {
                    sharedChip
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                titleBlock
                if isShared {
                    sharedChip
                }
            }
        }
        .padding(.horizontal, PhoneMetrics.textInset)
        .padding(.top, topClearance)
        .padding(.bottom, 20)
        .opacity(titleShown ? 1 : 0)
        .offset(y: titleShown || reduceMotion ? 0 : CGFloat(MotionTiming.chapterTitleRise))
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
        .onAppear {
            guard !titleShown else { return }
            if reduceMotion {
                withAnimation(Motion.fadeIn) { titleShown = true }
            } else {
                withAnimation(Motion.move.delay(MotionTiming.chapterTitleDelay)) { titleShown = true }
            }
        }
        .task(id: coverTaskID) {
            guard let coverPhotoID else {
                sharpImage = nil
                return
            }
            let target = CGSize(width: 440, height: height)
            if let cached: ThumbnailImage = thumbnails.cachedImage(for: coverPhotoID, size: target, scale: displayScale) {
                sharpImage = cached
                return
            }
            let started: Date = .now
            let loaded: ThumbnailImage? = await thumbnails.image(for: coverPhotoID, size: target, scale: displayScale)
            guard !Task.isCancelled, let loaded else { return }
            let remaining: Double = MotionTiming.chapterSharpNotBefore - Date.now.timeIntervalSince(started)
            if remaining > 0, !reduceMotion {
                try? await Task.sleep(for: .seconds(remaining))
            }
            guard !Task.isCancelled else { return }
            withAnimation(Motion.fadeIn) {
                sharpImage = loaded
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chapter.cover")
    }

    private var coverTaskID: String {
        let edition: Int = coverPhotoID.map { thumbnails.edition(of: $0) } ?? 0
        return "\(coverPhotoID ?? "none")-\(Int(height.rounded()))-\(edition)"
    }

    private var coverPhoto: some View {
        let reduce: Bool = reduceMotion
        let target = CGSize(width: 440, height: height)
        let cachedBase: ThumbnailImage? = coverPhotoID.flatMap { (id: String) in
            thumbnails.cachedImage(for: id, size: target, scale: displayScale)
                ?? thumbnails.cachedImage(for: id, size: ChapterPrintStack.frontPrintSize, scale: displayScale)
        }
        return ZStack {
            Paper.well
            if let cachedBase {
                Image(uiImage: cachedBase)
                    .resizable()
                    .scaledToFill()
            }
            if let sharpImage {
                Image(uiImage: sharpImage)
                    .resizable()
                    .scaledToFill()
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
            Text(verbatim: title)
                .font(PaperType.hero)
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("chapter.cover.title")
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

    private var sharedChip: some View {
        PhoneGlassChip("Shared", glass: .onPhoto) {
            HStack(spacing: -6) {
                sharedAvatar(tint: Paper.accent)
                sharedAvatar(tint: Paper.partner)
            }
        }
        .accessibilityIdentifier("chapter.cover.shared")
    }

    private func sharedAvatar(tint: Color) -> some View {
        PhoneAvatar(face: nil, size: .inline)
            .overlay {
                Image(systemName: "person.fill")
                    .font(.caption2)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
            }
            .accessibilityHidden(true)
    }
}

/// Floating top bar over the chapter reading page:
/// - Over the cover photo (A4): `.onPhoto` round Back button on the left and
///   `.onPhoto` Filter capsule on the right, no title text.
/// - Once scrolled past the cover (A4b): warm paper fade backdrop, centered
///   serif chapter title, `.regular` glass buttons (Filter collapses to a round
///   icon button when no filters are active).
struct ChapterReadTopBar: View {
    let title: String
    let isCollapsed: Bool
    let activeFilterCount: Int
    let onBack: () -> Void
    let onFilter: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            PhoneGlassButton(
                "Back",
                symbol: "chevron.backward",
                glass: isCollapsed ? .regular : .onPhoto,
                iconOnly: true,
                action: onBack
            )
            .fixedSize()
            .layoutPriority(1)
            .accessibilityIdentifier("chapter.back")

            if isCollapsed {
                Text(verbatim: title)
                    .font(PaperType.heading)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: activeFilterCount > 0 ? .leading : .center)
                    .layoutPriority(0)
                    .transition(.opacity)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("chapter.bar.title")
            } else {
                Spacer(minLength: 8)
            }

            filterButton
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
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
}
