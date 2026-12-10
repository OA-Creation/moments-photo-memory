import MomentsCore
import SwiftUI

/// A long stay on the Chapters shelf: like a trip's card, marked "Long
/// stay", with its weeks drawn small at the side and the trips made from
/// it listed under it, each opening its own chapter.
struct LongStayCard: View {
    let stay: LongStayChapter
    let covers: [MediaItem]
    let outingCover: (LongStayOuting) -> MediaItem?
    let companions: [PeopleStripEntry]
    /// Ask whether a stay photographed like a trip was one.
    let asksAboutTravel: Bool
    let onOpen: () -> Void
    let onOpenOuting: (String) -> Void
    let onAnswer: (LongStayAnswer) -> Void
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous) }
    private var trip: TimelineTrip { stay.trip }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                content(printScale: 0.8, showsWeeks: true)
                content(printScale: 0.8, showsWeeks: false)
                content(printScale: 0.62, showsWeeks: false)
            }
            if asksAboutTravel && stay.looksLikeTravel {
                LongStayAskBar(onAnswer: onAnswer)
            }
            if !stay.outings.isEmpty {
                outings
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: 880, alignment: .leading)
        .background(Paper.raised, in: shape)
        .contentShape(shape)
        .onTapGesture(perform: onOpen)
        .shadow(color: Paper.shadow.opacity(isHovering ? 0.07 : 0.04), radius: 1, y: 1)
        .shadow(color: Paper.shadow.opacity(isHovering ? 0.08 : 0.03), radius: isHovering ? 12 : 6, y: isHovering ? 4 : 2)
        .onHover { (hovering: Bool) in
            withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) { isHovering = hovering }
        }
        .help(String(localized: "Open this long stay"))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(TripText.name(trip)))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen() }
        .accessibilityIdentifier("trips.card.\(stay.id)")
    }

    private func content(printScale: CGFloat, showsWeeks: Bool) -> some View {
        HStack(alignment: .top, spacing: 22 * printScale) {
            TripPrints(covers: covers, lifted: isHovering, scale: printScale, flightID: stay.id)
                .frame(width: 262 * printScale, height: 186 * printScale)

            VStack(alignment: .leading, spacing: 7) {
                dates
                Text(TripText.name(trip))
                    .font(PaperType.title)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.bottom, 4)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .stroke(Paper.rule, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                            .frame(height: 1)
                    }
                    .accessibilityIdentifier("trips.card.name.\(stay.id)")
                if !trip.cityNames.isEmpty {
                    Text(trip.cityNames.joined(separator: " → "))
                        .font(.callout)
                        .foregroundStyle(Paper.ink)
                        .lineLimit(2)
                }
                Text(TripText.counts(trip))
                    .font(.caption)
                    .rollingDigits(trip.itemCount)
                    .foregroundStyle(Paper.muted)
                    .lineLimit(1)
                CompanionFaces(entries: companions)
                    .padding(.top, 1)
            }
            .padding(.top, 4)
            .frame(minWidth: 210, idealWidth: 230, maxWidth: .infinity, alignment: .leading)

            if showsWeeks {
                LongStayWeeksChart(weeks: stay.weeks)
                    .frame(width: 200, height: 148 * printScale / 0.8)
            }
        }
    }

    private var dates: some View {
        HStack(spacing: 6) {
            Label(String(localized: "Long stay"), systemImage: "house")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(Paper.accent)
            if let span = TripText.dateSpan(trip, locale: locale) {
                Text(verbatim: "·")
                Text(TripText.dateLine(span: span, trip: trip))
            }
        }
        .font(.caption)
        .foregroundStyle(Paper.muted)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
    }

    /// The trips made from the stay, newest first, each opening its own chapter.
    private var outings: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "While living in \(stay.placeName) you went to"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(Paper.muted)
            ForEach(stay.outings) { (outing: LongStayOuting) in
                LongStayOutingRow(outing: outing, cover: outingCover(outing)) { onOpenOuting(outing.id) }
            }
        }
        .padding(.top, 10)
        .overlay(alignment: .top) {
            Rectangle()
                .stroke(Paper.rule, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                .frame(height: 1)
        }
    }
}

/// One trip made from a long stay, on the stay's card.
private struct LongStayOutingRow: View {
    let outing: LongStayOuting
    let cover: MediaItem?
    let onOpen: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 12) {
            if let cover {
                ThumbnailView(item: cover, width: 88, height: 68)
                    .frame(width: 44, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(outing.name)
                    .font(.system(.callout, design: .serif).weight(.medium))
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                Text(LongStayText.outingLine(outing, locale: locale))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Paper.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onOpen) {
                Label(String(localized: "Open"), systemImage: "chevron.right")
                    .labelStyle(TrailingIconLabelStyle())
                    .font(.callout)
                    .foregroundStyle(Paper.accent)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("trips.stay.outing.\(outing.id)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Paper.well.opacity(0.7), in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
    }
}

/// A trip made from the long stay, between the stay's days: a click opens it.
struct LongStayOutingLine: View {
    let outing: LongStayOuting
    let onOpen: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "arrow.up.right")
                    .foregroundStyle(Paper.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(outing.name)
                        .font(.system(.body, design: .serif).weight(.medium))
                        .foregroundStyle(Paper.ink)
                    Text(verbatim: "\(LongStayText.outingLine(outing, locale: locale)) · \(String(localized: "Own chapter"))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Paper.muted)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: 640, alignment: .leading)
            .background(Paper.well.opacity(0.7), in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Open"))
        .accessibilityIdentifier("trips.stay.line.\(outing.id)")
    }
}

/// "Was this one trip?" for a stay photographed like one; answered once
/// for all stays like it.
private struct LongStayAskBar: View {
    let onAnswer: (LongStayAnswer) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(String(localized: "I sorted this as a long stay: photos almost every day, many a day, so it may also have been one long trip. Right?"))
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(String(localized: "Yes, a long stay")) { onAnswer(.stay) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("trips.stay.answer.stay")
            Button(String(localized: "It was one trip")) { onAnswer(.trip) }
                .accessibilityIdentifier("trips.stay.answer.trip")
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .paperCard(padding: 0)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("trips.stay.ask")
    }
}

/// The stay week by week: a bar for the days with photos, dark in the
/// weeks with an outing, and the months underneath.
struct LongStayWeeksChart: View {
    let weeks: [LongStayLayout.Week]
    @Environment(\.locale) private var locale

    /// The first week of each month, with the month's short name.
    private var monthMarks: [(index: Int, label: String)] {
        let calendar = Calendar.current
        var marks: [(index: Int, label: String)] = []
        var previous: Int?
        for (index, week) in weeks.enumerated() {
            let month: Int = calendar.component(.month, from: week.start)
            if month != previous {
                marks.append((index: index, label: week.start.formatted(.dateTime.month(.abbreviated).locale(locale))))
            }
            previous = month
        }
        return marks
    }

    var body: some View {
        let count: Int = max(weeks.count, 1)
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { (proxy: GeometryProxy) in
                let gap: CGFloat = count > 30 ? 1 : 2
                let width: CGFloat = max((proxy.size.width - gap * CGFloat(count - 1)) / CGFloat(count), 1)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .bottom, spacing: gap) {
                        ForEach(Array(weeks.enumerated()), id: \.offset) { (entry: (offset: Int, element: LongStayLayout.Week)) in
                            RoundedRectangle(cornerRadius: min(width / 2, 2), style: .continuous)
                                .fill(Self.colour(of: entry.element))
                                .frame(width: width, height: Self.height(of: entry.element, in: proxy.size.height - 16))
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    ZStack(alignment: .topLeading) {
                        ForEach(monthMarks, id: \.index) { (mark: (index: Int, label: String)) in
                            Text(mark.label)
                                .font(.caption2)
                                .foregroundStyle(Paper.muted)
                                .fixedSize()
                                .offset(x: CGFloat(mark.index) * (width + gap))
                        }
                    }
                    .frame(height: 12, alignment: .topLeading)
                }
            }
            Text(String(localized: "Days with photos each week · dark is an outing"))
                .font(.caption2)
                .foregroundStyle(Paper.muted)
                .lineLimit(2)
        }
        .padding(14)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private static func colour(of week: LongStayLayout.Week) -> Color {
        if week.hasOuting { return Paper.accent }
        if week.photoDays == 0 { return Paper.rule.opacity(0.6) }
        return Paper.accent.opacity(0.25 + 0.35 * Double(week.photoDays) / 7)
    }

    private static func height(of week: LongStayLayout.Week, in height: CGFloat) -> CGFloat {
        if week.hasOuting { return max(4, height) }
        if week.photoDays == 0 { return 2 }
        return max(4, height * CGFloat(week.photoDays) / 7)
    }
}

/// A place visited again and again, on the Chapters shelf: one card with
/// each visit a line in it. Its label ("Frequent place") can be renamed,
/// and a visit made a chapter of its own.
struct FrequentPlaceCard: View {
    let place: FrequentPlaceChapter
    /// The name the person gave the place, if any.
    let label: String?
    let covers: [MediaItem]
    let companions: [PeopleStripEntry]
    let onOpen: () -> Void
    let onOpenVisit: (String) -> Void
    let onOwnChapter: (String) -> Void
    let onRename: (String) -> Void
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false
    @State private var isRenaming = false
    @State private var typed = ""

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous) }
    private var trip: TimelineTrip { place.trip }
    private var shownLabel: String { label ?? String(localized: "Frequent place") }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                content(printScale: 0.8, showsStrip: true)
                content(printScale: 0.8, showsStrip: false)
                content(printScale: 0.62, showsStrip: false)
            }
            visits
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: 880, alignment: .leading)
        .background(Paper.raised, in: shape)
        .contentShape(shape)
        .onTapGesture(perform: onOpen)
        .shadow(color: Paper.shadow.opacity(isHovering ? 0.07 : 0.04), radius: 1, y: 1)
        .shadow(color: Paper.shadow.opacity(isHovering ? 0.08 : 0.03), radius: isHovering ? 12 : 6, y: isHovering ? 4 : 2)
        .onHover { (hovering: Bool) in
            withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) { isHovering = hovering }
        }
        .help(String(localized: "Open every visit"))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(TripText.name(trip)))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen() }
        .accessibilityIdentifier("trips.card.\(place.id)")
    }

    private func content(printScale: CGFloat, showsStrip: Bool) -> some View {
        HStack(alignment: .top, spacing: 22 * printScale) {
            TripPrints(covers: covers, lifted: isHovering, scale: printScale, flightID: place.id)
                .frame(width: 262 * printScale, height: 186 * printScale)

            VStack(alignment: .leading, spacing: 7) {
                kindLine
                Text(TripText.name(trip))
                    .font(PaperType.title)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.bottom, 4)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .stroke(Paper.rule, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                            .frame(height: 1)
                    }
                    .accessibilityIdentifier("trips.card.name.\(place.id)")
                if let kilometres = place.distanceKilometres {
                    Text(String(localized: "About \(kilometres) km from home"))
                        .font(.callout)
                        .foregroundStyle(Paper.ink)
                        .lineLimit(1)
                }
                Text(TripText.counts(trip))
                    .font(.caption)
                    .rollingDigits(trip.itemCount)
                    .foregroundStyle(Paper.muted)
                    .lineLimit(1)
                CompanionFaces(entries: companions)
                    .padding(.top, 1)
            }
            .padding(.top, 4)
            .frame(minWidth: 210, idealWidth: 230, maxWidth: .infinity, alignment: .leading)

            if showsStrip {
                FrequentVisitsStrip(visits: place.visits)
                    .frame(width: 200, height: 148 * printScale / 0.8)
            }
        }
    }

    /// "↻ Frequent place · 2026 · 4 visits · 11 days"; the label renames.
    private var kindLine: some View {
        HStack(spacing: 6) {
            Button {
                typed = label ?? ""
                isRenaming = true
            } label: {
                Label(shownLabel, systemImage: "arrow.triangle.2.circlepath")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(Paper.accent)
                    .padding(.bottom, 2)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .stroke(Paper.rule, style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                            .frame(height: 1)
                    }
            }
            .buttonStyle(.plain)
            .help(String(localized: "Rename"))
            .accessibilityIdentifier("trips.often.label.\(place.id)")
            .popover(isPresented: $isRenaming, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    PaperFormLabel(String(localized: "What do you call this place?"))
                    TextField(String(localized: "Frequent place"), text: $typed)
                        .textFieldStyle(.paper)
                        .frame(width: 220)
                        .onSubmit(save)
                        .accessibilityIdentifier("trips.often.name")
                    HStack {
                        Spacer()
                        Button(String(localized: "Cancel")) { isRenaming = false }
                        Button(String(localized: "Save"), action: save)
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("trips.often.save")
                    }
                }
                .padding(14)
            }
            Text(verbatim: "·")
            Text(LongStayText.frequentLine(place, locale: locale))
                .accessibilityIdentifier("trips.often.line.\(place.id)")
        }
        .font(.caption)
        .foregroundStyle(Paper.muted)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
    }

    private func save() {
        onRename(typed)
        isRenaming = false
    }

    /// Each visit, newest first: it opens, or becomes a chapter of its own.
    private var visits: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "The visits"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(Paper.muted)
            ForEach(place.visits) { (visit: LongStayOuting) in
                HStack(spacing: 12) {
                    Text(LongStayText.outingLine(visit, locale: locale))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Paper.ink)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(String(localized: "Make it its own chapter")) { onOwnChapter(visit.id) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .help(String(localized: "Show this visit as a chapter of its own"))
                        .accessibilityIdentifier("trips.often.own.\(visit.id)")
                    Button {
                        onOpenVisit(visit.id)
                    } label: {
                        Label(String(localized: "Open"), systemImage: "chevron.right")
                            .labelStyle(TrailingIconLabelStyle())
                            .font(.caption)
                            .foregroundStyle(Paper.accent)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("trips.often.open.\(visit.id)")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Paper.well.opacity(0.7), in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { onOpenVisit(visit.id) }
            }
        }
        .padding(.top, 10)
        .overlay(alignment: .top) {
            Rectangle()
                .stroke(Paper.rule, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                .frame(height: 1)
        }
    }
}

/// When the visits were: a line from the first to the last, a mark at each
/// visit, the months underneath.
struct FrequentVisitsStrip: View {
    let visits: [LongStayOuting]
    @Environment(\.locale) private var locale

    private var dates: [Date] { visits.compactMap(\.startDate).sorted() }

    var body: some View {
        let dates: [Date] = self.dates
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { (proxy: GeometryProxy) in
                let first: Date = dates.first ?? .now
                let last: Date = dates.last ?? first
                let span: Double = max(last.timeIntervalSince(first), 1)
                let width: CGFloat = proxy.size.width
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Paper.rule)
                        .frame(width: width, height: 2)
                        .offset(y: proxy.size.height / 2 - 8)
                    ForEach(Array(dates.enumerated()), id: \.offset) { (entry: (offset: Int, element: Date)) in
                        Circle()
                            .fill(Paper.accent)
                            .frame(width: 10, height: 10)
                            .offset(
                                x: CGFloat(entry.element.timeIntervalSince(first) / span) * (width - 10),
                                y: proxy.size.height / 2 - 12
                            )
                    }
                    HStack {
                        Text(first, format: .dateTime.month(.abbreviated).year().locale(locale))
                        Spacer()
                        if dates.count > 1 {
                            Text(last, format: .dateTime.month(.abbreviated).year().locale(locale))
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(Paper.muted)
                    .frame(width: width)
                    .offset(y: proxy.size.height / 2 + 2)
                }
            }
            Text(String(localized: "When the visits were"))
                .font(.caption2)
                .foregroundStyle(Paper.muted)
                .lineLimit(2)
        }
        .padding(14)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// A label with its icon after the title, like "Open ›".
private struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.title
            configuration.icon.imageScale(.small)
        }
    }
}

enum LongStayText {
    /// "October 10 – 11, 2026 · 2 days · 48 photos", the outing's own
    /// chapter's dates and counts, written as its card writes them.
    static func outingLine(_ outing: LongStayOuting, locale: Locale) -> String {
        var parts: [String] = []
        if let days = outing.days {
            parts.append(ChapterDateRange.text(days, locale: locale))
            parts.append(TripText.words(.days(days.count)))
        }
        parts.append(TripText.counts(outing.media))
        return parts.joined(separator: " · ")
    }

    /// "2025 – 2026 · 4 visits · 11 days", for a frequent place.
    static func frequentLine(_ place: FrequentPlaceChapter, locale: Locale, calendar: Calendar = .current) -> String {
        var parts: [String] = []
        let years: [Int] = place.visits.compactMap(\.startDate).map { (date: Date) -> Int in calendar.component(.year, from: date) }
        if let first = years.min(), let last = years.max() {
            parts.append(first == last ? "\(first)" : "\(first) – \(last)")
        }
        parts.append(String(localized: "\(place.visits.count) visits"))
        parts.append(String(localized: "\(place.dayCount) days"))
        return parts.joined(separator: " · ")
    }

    /// "14 days with photos · 80 photos · 8 videos", for a month of a long stay.
    static func monthLine(days: Int, media: MediaCounts) -> String {
        "\(String(localized: "\(days) days with photos")) · \(TripText.counts(media))"
    }
}
