// not-high-risk: lays out the film pages; keeps nothing
import MomentsCore
import SwiftUI

/// The picture, 16 to 9. Until the first part is on show there is what the two
/// people wrote, which is what the AI is reading.
struct DrawnFilmWindow: View {
    let page: DrawnFilmPage
    let quotes: [String]
    let corner: CGFloat

    var body: some View {
        ZStack {
            Paper.well
            if page.canPlay {
                page.picture
                    .accessibilityElement()
                    .accessibilityLabel(String(localized: "Film"))
                    .accessibilityIdentifier("drawnFilm.picture")
                if page.isWaiting { WaitingIndicator() }
                if page.cannotShow {
                    Text("The film could not be loaded.")
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.ink)
                        .multilineTextAlignment(.center)
                        .padding(16)
                        .accessibilityIdentifier("drawnFilm.cannotShow")
                }
            }
            if !page.canPlay || page.isOpening {
                Paper.well
                // A film that was finished before opens too quickly to read them.
                if !page.status.isWhole { DrawnFilmQuotes(quotes: quotes) }
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { page.togglePlaying() }
    }
}

/// The people's own words, one after another.
private struct DrawnFilmQuotes: View {
    let quotes: [String]
    @State private var shown = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 10) {
            ForEach(Array(quotes.enumerated()), id: \.offset) { (index: Int, words: String) in
                Text(verbatim: words)
                    .font(PaperType.memory)
                    .foregroundStyle(Paper.ink)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .opacity(reduceMotion || index < shown ? 1 : 0)
            }
        }
        .padding(16)
        .accessibilityIdentifier("drawnFilm.quotes")
        .task {
            guard !reduceMotion else { return }
            for count in quotes.indices {
                withAnimation(Motion.breath) { shown = count + 1 }
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
            }
        }
    }
}

/// Play or pause, the progress bar and the time.
struct DrawnFilmControls: View {
    let page: DrawnFilmPage

    var body: some View {
        let timeline: DrawnFilmTimeline = page.timeline
        HStack(spacing: 10) {
            Button {
                page.togglePlaying()
            } label: {
                Image(systemName: page.isPlaying ? "pause.fill" : "play.fill")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Paper.accent)
            .accessibilityLabel(page.isPlaying ? String(localized: "Pause") : String(localized: "Play"))
            .accessibilityIdentifier("drawnFilm.play")

            Slider(
                value: Binding(get: { min(page.time, max(timeline.seconds, 0.1)) }, set: { page.seek(to: $0) }),
                in: 0...max(timeline.seconds, 0.1)
            )
            .tint(Paper.accent)
            .accessibilityLabel(String(localized: "Position in the film", table: "Review"))
            .accessibilityValue(DrawnFilmWords.clock(page.time))
            .accessibilityIdentifier("drawnFilm.position")

            // While it is drawn nobody knows how long it will be.
            Text(verbatim: DrawnFilmWords.clock(page.time) + (timeline.isGrowing ? "" : " / " + DrawnFilmWords.clock(timeline.seconds)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(Paper.muted)
                .fixedSize()
                .accessibilityHidden(true)
        }
        .disabled(!page.canPlay || page.isStarting)
    }
}

/// One small picture for each part: tap to go there, or to draw a broken
/// one again.
struct DrawnFilmStrip: View {
    let page: DrawnFilmPage
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let status: DrawnFilmStatus = page.status
        let screen: DrawnFilmScreen? = page.screen
        let playing: String? = page.canPlay ? page.timeline.span(at: page.time)?.segment.id : nil
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(status.parts, id: \.id) { (part: DrawnFilm.Segment) in
                    let broken: Bool = screen?.broken.contains(part.id) == true
                    let redrawing: Bool = screen?.redrawing.contains(part.id) == true
                    Button {
                        if broken { page.redraw(part.id) } else { page.show(part.id) }
                    } label: {
                        VStack(spacing: 4) {
                            DrawnFilmThumb(page: page, part: part.state == .ready ? part : nil, style: status.style)
                                .overlay {
                                    if broken { Image(systemName: "arrow.clockwise").foregroundStyle(Paper.accent) }
                                }
                            Text(verbatim: part.title)
                                .foregroundStyle(part.id == playing ? Paper.ink : Paper.muted)
                                .lineLimit(1)
                            if broken {
                                Text("Not drawn well. Redraw", tableName: "Review")
                                    .foregroundStyle(Paper.accent)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .font(.caption)
                        .drawnFilmStripWidth(large: dynamicTypeSize.isAccessibilitySize)
                        .drawnFilmChoice(part.id == playing)
                    }
                    .buttonStyle(.plain)
                    .disabled(part.state == .planned || redrawing)
                    .opacity(part.state == .planned || redrawing ? 0.45 : 1)
                    .accessibilityLabel(part.title)
                    .accessibilityHint(broken ? String(localized: "Not drawn well. Redraw", table: "Review") : "")
                    .accessibilityAddTraits(part.id == playing ? .isSelected : [])
                    .accessibilityIdentifier("drawnFilm.part.\(part.id)")
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
    }
}

/// The looks, each shown on a part of this very film. Changing one is done
/// on this device, at once.
struct DrawnFilmStyles: View {
    let page: DrawnFilmPage
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let status: DrawnFilmStatus = page.status
        let ready: [DrawnFilm.Segment] = status.parts.filter { $0.state == .ready }
        let sample: DrawnFilm.Segment? = ready.dropFirst().first ?? ready.first
        let columns: Int = dynamicTypeSize.isAccessibilitySize ? 2 : 4
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
            ForEach(DrawnFilmWords.styles) { (style: DrawnFilmWords.Style) in
                Button {
                    page.setStyle(style.id)
                } label: {
                    VStack(spacing: 4) {
                        DrawnFilmThumb(page: page, part: sample, style: style.id)
                        Text(verbatim: style.name)
                            .font(.caption)
                            .foregroundStyle(Paper.ink)
                            .lineLimit(1)
                    }
                    .drawnFilmChoice(style.id == status.style)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(style.name)
                .accessibilityAddTraits(style.id == status.style ? .isSelected : [])
                .accessibilityIdentifier("drawnFilm.style.\(style.id)")
            }
        }
        .disabled(!page.canPlay)
        .opacity(page.canPlay ? 1 : 0.45)
    }
}

/// One still of a part in a look; the well tone until there is one.
private struct DrawnFilmThumb: View {
    let page: DrawnFilmPage
    let part: DrawnFilm.Segment?
    let style: String
    @State private var still: CGImage?

    private struct Key: Equatable {
        let part: DrawnFilm.Segment?
        let style: String
    }

    var body: some View {
        ZStack {
            Paper.wellHover
            if let still, part != nil {
                Image(decorative: still, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
        .task(id: Key(part: part, style: style)) {
            guard let part else { return }
            let image: CGImage? = await page.picture(of: part.id, style: style, width: 240)
            guard !Task.isCancelled else { return }
            still = image
        }
    }
}

private extension View {
    /// The iPhone shows four parts across, two in the largest text sizes;
    /// the Mac has room for more and keeps one size.
    @ViewBuilder
    func drawnFilmStripWidth(large: Bool) -> some View {
        #if os(iOS)
        // `drawnFilmChoice` adds 4 points on each side.
        containerRelativeFrame(.horizontal) { (length: CGFloat, _: Axis) -> CGFloat in
            let count: CGFloat = large ? 2 : 4
            return max(0, (length - 8 * (count - 1)) / count - 8)
        }
        #else
        frame(width: 92)
        #endif
    }

    /// The base of a small picture with a name, ringed when it is the one.
    func drawnFilmChoice(_ chosen: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
        return padding(4)
            .background(Paper.well, in: shape)
            .overlay { shape.strokeBorder(chosen ? Paper.accent : Color.clear, lineWidth: 2) }
            .contentShape(shape)
    }
}

/// What goes out, what never does, how long it takes and who pays.
struct DrawnFilmAskRows: View {
    let offer: DrawnFilmOffer
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout: AnyLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        VStack(alignment: .leading, spacing: 0) {
            ForEach(DrawnFilmWords.askRows(offer)) { (row: DrawnFilmWords.Row) in
                Divider()
                layout {
                    Text(verbatim: row.label)
                        .foregroundStyle(Paper.muted)
                        .frame(minWidth: 88, alignment: .leading)
                    Text(verbatim: row.text)
                        .foregroundStyle(Paper.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 10)
                .accessibilityElement(children: .combine)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drawnFilm.ask")
    }
}

/// "Say what to change": one sentence, and only those parts are redrawn.
struct DrawnFilmWish: View {
    @Bindable var page: DrawnFilmPage

    #if os(iOS)
    /// As large as "Look" below it.
    private static let heading = Font.subheadline.weight(.semibold)
    private static let fieldHeight: CGFloat? = 44
    #else
    private static let heading = Font.headline
    private static let fieldHeight: CGFloat? = nil
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Say what to change", tableName: "Review")
                .font(Self.heading)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                TextField(String(localized: "For example: make the cat a bit rounder", table: "Review"), text: $page.wish)
                    .textFieldStyle(.paper(minHeight: Self.fieldHeight))
                    .submitLabel(.send)
                    .onSubmit { page.sendWish() }
                    .accessibilityIdentifier("drawnFilm.wish")
                Button {
                    page.sendWish()
                } label: {
                    // The button adds its own space above and below the words.
                    Text("Change", tableName: "Review").frame(minHeight: Self.fieldHeight.map { $0 - 14 })
                }
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .disabled(!page.canSendWish)
                .accessibilityIdentifier("drawnFilm.wish.send")
            }
            if page.screen?.canUndo == true {
                HStack(spacing: 8) {
                    Text("Changed.", tableName: "Review")
                        .foregroundStyle(Paper.muted)
                    Button(String(localized: "Change It Back", table: "Review")) { page.undo() }
                        .buttonStyle(.plain)
                        .foregroundStyle(Paper.accent)
                        .accessibilityIdentifier("drawnFilm.undo")
                }
                .font(.callout)
            } else if page.screen?.canStop == true, !page.wish.isEmpty {
                Text("Let this drawing finish first.", tableName: "Review")
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
            }
        }
    }
}

/// The line at the foot: how far the film is, or why it stopped.
struct DrawnFilmLine: View {
    let page: DrawnFilmPage

    var body: some View {
        if let screen = page.screen {
            let words: String = page.saving == .failed && screen.canSave
                ? String(localized: "The video could not be saved. Try again.", table: "Review")
                : DrawnFilmWords.line(screen.line)
            Text(verbatim: words)
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("drawnFilm.line")
        }
    }
}

/// How far the video is, and a way out: a film of a minute takes about as long.
struct DrawnFilmSaving<Stop: View>: View {
    let page: DrawnFilmPage
    @ViewBuilder let stop: Stop

    var body: some View {
        if let share = page.savedShare {
            ProgressView(value: share)
                .tint(Paper.accent)
                .frame(maxWidth: 120)
                .accessibilityLabel(DrawnFilmWords.save(page.saving))
                .accessibilityIdentifier("drawnFilm.saveProgress")
            stop
        }
    }
}
