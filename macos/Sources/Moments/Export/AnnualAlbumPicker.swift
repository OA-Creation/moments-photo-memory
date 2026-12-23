import MomentsCore
import SwiftUI

enum AnnualAlbumChoices {
    static func read(year: Int, store: LibraryDecisions = .shared) -> AnnualAlbumEdits { read("annualAlbum.\(year)", store: store) }

    static func save(_ edits: AnnualAlbumEdits, year: Int, store: LibraryDecisions = .shared) { save(edits, "annualAlbum.\(year)", store: store) }

    /// The page changes of a chapter's book.
    static func read(chapter: String, store: LibraryDecisions = .shared) -> AnnualAlbumEdits { read("chapterAlbum.\(chapter)", store: store) }

    static func save(_ edits: AnnualAlbumEdits, chapter: String, store: LibraryDecisions = .shared) { save(edits, "chapterAlbum.\(chapter)", store: store) }

    private static func read(_ key: String, store: LibraryDecisions) -> AnnualAlbumEdits {
        guard let data = store.data(forKey: key),
              let edits = try? JSONDecoder().decode(AnnualAlbumEdits.self, from: data) else { return .init() }
        return edits
    }

    private static func save(_ edits: AnnualAlbumEdits, _ key: String, store: LibraryDecisions) {
        if edits == AnnualAlbumEdits() { store.removeObject(forKey: key) }
        else if let data = try? JSONEncoder().encode(edits) { store.set(data, forKey: key) }
    }
}

struct AnnualAlbumPicker: View {
    let data: YearRecapPDFData
    let plan: YearRecapPDFPlan
    @Binding var options: YearRecapPDFOptions
    let couple: RecapCouplePeople
    @Environment(\.locale) private var locale
    @State private var months: [Month] = []
    @State private var expanded: Set<Int> = []
    @State private var mode = Mode.suggestions
    @State private var favorites = false
    @State private var memories = false
    @State private var together = false
    @State private var choosingCover = false
    @State private var zoom: String?
    @State private var hovered: String?

    private enum Mode { case suggestions, all, selected }
    private struct Month: Identifiable, Sendable {
        let id: Int
        let title: String
        let photos: [RecapMomentInput]
        let suggested: Set<String>
    }

    private var cover: String? { plan.pages.first?.photoIDs.first }

    var body: some View {
        let selected = Set(plan.pages.flatMap(\.photoIDs))
        VStack(spacing: 10) {
            toolbar(count: selected.count)
            ScrollViewReader { proxy in
                HStack(alignment: .top, spacing: 12) {
                    ScrollView {
                        VStack(spacing: 6) {
                            if let cover, let photo = data.photosByID[cover] {
                                HStack {
                                    thumbnail(cover).frame(width: 46, height: 58)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("Cover", tableName: "Review").bold()
                                        Text(caption(photo)).font(.caption).lineLimit(1)
                                        Button(String(localized: "Change Photo…", table: "Review")) {
                                            choosingCover.toggle()
                                        }.buttonStyle(.link).accessibilityIdentifier("recapPDF.changeCover")
                                    }
                                }.paperCard(padding: 6, selected: choosingCover)
                            }
                            ForEach(months) { month in
                                Button {
                                    proxy.scrollTo(month.id, anchor: .top)
                                } label: {
                                    HStack {
                                        Text(month.title)
                                        Spacer()
                                        Text(verbatim: "\(count(month, selected)) / \(month.photos.count)").monospacedDigit()
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).padding(.horizontal, 6)
                            }
                        }.padding(6)
                    }.frame(width: 164).background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(months) { month in
                                section(month, selected: selected).id(month.id)
                            }
                        }.padding(2)
                    }
                }
            }
        }
        .overlay {
            if let zoom, let source = data.sources[zoom]?.thumbnail {
                Button { self.zoom = nil } label: {
                    ThumbnailView(source: source, width: 960, height: 640)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Paper.canvas).clipped()
                }.buttonStyle(.plain)
            }
        }
        .onKeyPress(.space) {
            guard zoom != nil || hovered != nil else { return .ignored }
            zoom = zoom == nil ? hovered : nil
            return .handled
        }
        .task {
            let snapshot = data, language = locale
            months = await Task.detached {
                var calendar = Calendar(identifier: .gregorian)
                calendar.locale = language
                let grouped = Dictionary(grouping: snapshot.moments.filter { $0.isEligible && snapshot.sources[$0.id] != nil }) {
                    MemoryBookPDF.resolvedYearMonth(of: $0, calendar: calendar)?.month ?? 0
                }
                return (1...12).compactMap { number -> Month? in
                    guard let photos = grouped[number] else { return nil }
                    let suggested = Set(snapshot.selection?.picks(month: number, limit: 14) ?? [])
                    return Month(id: number, title: calendar.standaloneMonthSymbols[number - 1],
                                 photos: photos.sorted { ($0.captureDate ?? .distantFuture, $0.id) < ($1.captureDate ?? .distantFuture, $1.id) },
                                 suggested: suggested)
                }
            }.value
        }
    }

    private func count(_ month: Month, _ selected: Set<String>) -> Int {
        month.photos.lazy.filter { selected.contains($0.id) }.count
    }

    private func toolbar(count: Int) -> some View {
        VStack(spacing: 8) {
            HStack {
                Picker(String(localized: "Include", table: "Review"), selection: $options.scope) {
                    ForEach(YearRecapPDFContentScope.allCases) { scope in Text(L10nTable.review.localized(scope.labelKey)).tag(scope) }
                }.fixedSize().accessibilityIdentifier("recapPDF.scope")
                Spacer()
                if options.scope != .allWithMemories {
                    Picker(String(localized: "Monthly maximum", table: "Review"), selection: Binding(
                        get: { options.monthlyLimit ?? YearRecapPDFPolicy.default.maxPhotosPerMonth },
                        set: { options.monthlyLimit = $0 }
                    )) {
                        ForEach(1...12, id: \.self) { n in Text(verbatim: String(n)).tag(n) }
                    }.fixedSize()
                }
                Button(String(localized: "Restore Automatic Selection", table: "Review")) {
                    choosingCover = false
                    options.monthlyLimit = nil
                    save(.init())
                }.accessibilityIdentifier("recapPDF.reset")
            }
            HStack {
                Picker("", selection: $mode) {
                    Text("Suggested", tableName: "Review").tag(Mode.suggestions)
                    Text("All Photos", tableName: "Review").tag(Mode.all)
                    Text(String(localized: "Selected \(count)", table: "Review")).tag(Mode.selected)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Toggle("Favorites", isOn: $favorites)
                Toggle(String(localized: "With Memories", table: "Review"), isOn: $memories)
                Toggle(String(localized: "Both in Frame", table: "Review"), isOn: $together)
                Spacer()
                if choosingCover { Text("Set as Cover", tableName: "Review").foregroundStyle(Paper.accent) }
            }.toggleStyle(.button)
        }.controlSize(.small)
    }

    private func section(_ month: Month, selected: Set<String>) -> some View {
        let all = mode == .all || expanded.contains(month.id) && mode == .suggestions
        let visible = month.photos.filter { photo in
            (all || selected.contains(photo.id) || (mode == .suggestions && month.suggested.contains(photo.id)))
            && (!favorites || photo.isOwnFavorite || photo.isPartnerFavorite)
            && (!memories || photo.memoryCount > 0) && (!together || couple.containsBoth(photo.personIDs))
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(month.title).font(PaperType.heading)
                Text(String(localized: "\(count(month, selected)) selected · \(month.photos.count) this month", table: "Review"))
                    .foregroundStyle(Paper.muted)
                Spacer()
                if !all && mode == .suggestions && visible.count < month.photos.count {
                    Button(String(localized: "Show all \(month.photos.count) photos this month", table: "Review")) {
                        expanded.insert(month.id)
                        favorites = false
                        memories = false
                        together = false
                    }.buttonStyle(.link)
                }
            }.font(.callout)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 82), spacing: 6)], spacing: 6) {
                ForEach(visible, id: \.id) { photo in
                    tile(photo.id, selected: selected.contains(photo.id))
                }
            }
        }
    }

    private func thumbnail(_ id: String) -> some View {
        Paper.well.overlay {
            if let source = data.sources[id]?.thumbnail {
                ThumbnailView(source: source, width: 224, height: 224)
            }
        }.clipShape(RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
    }

    private func tile(_ id: String, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
        return Button {
            if choosingCover { choose(id) }
            else {
                var edits = options.edits
                edits.set(id, selected: !selected, automatic: plan.automaticIDs, standIns: plan.standIns)
                save(edits)
            }
        } label: {
            thumbnail(id).aspectRatio(1, contentMode: .fit)
                .padding(2).background(selected ? Paper.accent : Paper.canvas, in: shape)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Paper.accent : Paper.muted).background(Paper.printPaper, in: Circle()).padding(5)
                }
        }.buttonStyle(.plain)
        .accessibilityLabel(data.photosByID[id].map(caption) ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(selected ? "recapPDF.checked" : "recapPDF.unchecked")
        .overlay(alignment: .topLeading) {
            if id == cover {
                Label(String(localized: "Cover", table: "Review"), systemImage: "star.fill")
                    .font(.caption).padding(4).foregroundStyle(Paper.printPaper).background(Paper.accent, in: Capsule()).padding(4)
            } else if hovered == id {
                Button(String(localized: "Set as Cover", table: "Review")) { choose(id) }
                    .controlSize(.mini).padding(4)
            }
        }
        .help(String(localized: "Enlarge (Space)", table: "Review"))
        .onHover { inside in
            if inside { hovered = id } else if hovered == id { hovered = nil }
        }
    }

    private func caption(_ photo: MemoryBookPhoto) -> String {
        let zone = data.photoTimeZoneOffsets[photo.id].flatMap { TimeZone(secondsFromGMT: $0 * 60) } ?? .current
        return AnnualAlbum.caption(date: photo.date, timeZone: zone, placeName: photo.placeName, locale: locale)
    }

    private func choose(_ id: String) {
        var edits = options.edits
        edits.chooseCover(id, automatic: plan.automaticIDs, standIns: plan.standIns)
        choosingCover = false
        save(edits)
    }

    private func save(_ edits: AnnualAlbumEdits) {
        options.edits = edits
        AnnualAlbumChoices.save(edits, year: data.year)
    }
}
