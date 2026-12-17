import Foundation
import MomentsCore
import SwiftData
import SwiftUI

/// Top-level segment on Mac Chapters: the chapter shelf or the permanent year recap.
enum ChaptersMode: String, CaseIterable, Identifiable {
    case shelf, recap
    var id: String { rawValue }
    var label: String {
        self == .shelf ? String(localized: "Shelf", table: "Review") : String(localized: "Recap", table: "Review")
    }
}

/// Compact native year switcher for `Chapters › Recap` (segmented up to 4 years, menu beyond).
struct YearRecapYearPicker: View {
    let years: [Int]
    @Binding var selection: Int

    var body: some View {
        let picker = Picker(String(localized: "Year", table: "Review"), selection: $selection) {
            ForEach(years, id: \.self) { year in Text(verbatim: String(year)).tag(year) }
        }
        if years.count <= 4 {
            picker.pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("trips.recap.yearPicker")
        } else {
            picker.pickerStyle(.menu).accessibilityIdentifier("trips.recap.yearPicker")
        }
    }
}

/// Bridges `MomentsCore.YearRecapHintPolicy` with local decision storage so the
/// Dec–Jan shelf hint window, surface rule, and warm copy live in one place.
enum YearRecapHintStore {
    static let testDateArgument = "-MomentsUITestRecapHintDate"

    static func dismissedYears(from store: any DecisionStore = LibraryDecisions.shared) -> Set<Int> {
        Set((store.stringArray(forKey: YearRecapHintPolicy.dismissalDecisionKey) ?? []).compactMap(Int.init))
    }

    @discardableResult
    static func dismiss(year: Int, in store: any DecisionStore = LibraryDecisions.shared) -> Set<Int> {
        let updated = YearRecapHintPolicy.recordDismissal(year: year, into: dismissedYears(from: store))
        store.set(updated.sorted().map(String.init), forKey: YearRecapHintPolicy.dismissalDecisionKey)
        return updated
    }

    static func referenceDate(arguments: [String] = ProcessInfo.processInfo.arguments, calendar: Calendar = .autoupdatingCurrent) -> Date {
        #if DEBUG
        if let i = arguments.firstIndex(of: testDateArgument), i + 1 < arguments.count, let d = parseDay(arguments[i + 1], calendar: calendar) { return d }
        #endif
        return Date()
    }

    static func activeHint(
        availableYears: Set<Int>, surface: YearRecapHintSurface = .chaptersShelf, date: Date? = nil,
        calendar: Calendar = .autoupdatingCurrent, policy: YearRecapHintPolicy = .default,
        dismissedYears: Set<Int>? = nil, store: any DecisionStore = LibraryDecisions.shared
    ) -> YearRecapShelfHint? {
        policy.hint(
            for: surface, on: date ?? referenceDate(calendar: calendar),
            availableYears: availableYears, dismissedYears: dismissedYears ?? self.dismissedYears(from: store), calendar: calendar
        )
    }

    static func availableYears(in document: TimelineDocument, calendar: Calendar = .autoupdatingCurrent) -> [Int] {
        let inputs = document.trips.flatMap { $0.days.map { RecapMomentInput(id: $0.id, captureDate: $0.date, localDayKey: $0.places.first?.items.first?.dayKey) } }
        return YearRecapBuilder.availableYears(from: inputs, calendar: calendar)
    }

    static func localized(_ key: String, table: String = YearRecapHintPolicy.default.stringTable, year: Int? = nil, bundle: Bundle = .main) -> String {
        let template = bundle.localizedString(forKey: key, value: nil, table: table)
        return year.map { String(format: template, Int64($0)) } ?? template
    }

    private static func parseDay(_ raw: String, calendar: Calendar) -> Date? {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        guard p.count == 3, let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]) else { return nil }
        var g = Calendar(identifier: .gregorian); g.timeZone = calendar.timeZone
        guard let date = g.date(from: DateComponents(year: y, month: m, day: d, hour: 12)) else { return nil }
        let c = g.dateComponents([.year, .month, .day], from: date)
        return (c.year == y && c.month == m && c.day == d) ? date : nil
    }
}

/// Quiet one-line collapsible hint shown at the top of Chapters › Shelf in Dec–Jan only.
struct YearRecapShelfHintBar: View {
    let hint: YearRecapShelfHint
    let onOpen: (Int) -> Void
    let onDismiss: (Int) -> Void

    var body: some View {
        let p = hint.policy
        let dismissLabel = YearRecapHintStore.localized(p.dismissActionKey, table: p.stringTable)
        HStack(spacing: 10) {
            Image(systemName: "sparkles").foregroundStyle(Paper.accent).inlineIcon().accessibilityHidden(true)
            Text(YearRecapHintStore.localized(p.shelfHintKey, table: p.stringTable, year: hint.year))
                .font(.callout).foregroundStyle(Paper.ink).lineLimit(2)
            Spacer(minLength: 8)
            Button { onOpen(hint.year) } label: {
                HStack(spacing: 4) {
                    Text(YearRecapHintStore.localized(p.openRecapActionKey, table: p.stringTable))
                    Image(systemName: "chevron.right").imageScale(.small)
                }
                .font(.callout.weight(.medium)).foregroundStyle(Paper.accent)
            }
            .buttonStyle(.plain).accessibilityIdentifier("trips.recapHint.open")
            Button { onDismiss(hint.year) } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(Paper.muted)
                    .frame(width: 24, height: 24).contentShape(Circle())
            }
            .buttonStyle(.plain).help(dismissLabel).accessibilityLabel(dismissLabel)
            .accessibilityIdentifier("trips.recapHint.dismiss")
        }
        .padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: 880)
        .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
        .shadow(color: Paper.shadow.opacity(0.05), radius: 1, y: 1)
        .shadow(color: Paper.shadow.opacity(0.05), radius: 6, y: 2)
        .accessibilityElement(children: .contain).accessibilityIdentifier("trips.recapHint")
    }
}

struct YearRecapLibrarySnapshot: Sendable {
    let moments: [RecapMomentInput]
    let couple: RecapCouplePeople
    let availableYears: [Int]
}

/// Loads `RecapMomentInput` off the main thread from `PhotoReplica` (falling back
/// to a background `ModelContext` for small in-memory stores).
enum YearRecapLoader {
    private final class SnapshotHandOff: @unchecked Sendable {
        private var snapshot: ReplicaSnapshot?
        init(_ snapshot: ReplicaSnapshot) { self.snapshot = snapshot }
        func take() -> ReplicaSnapshot? { defer { snapshot = nil }; return snapshot }
    }

    @MainActor
    static func load(store: LibraryStore, container: ModelContainer, coverIDs: Set<String>, calendar: Calendar = .autoupdatingCurrent) async -> YearRecapLibrarySnapshot {
        let relations = store.relations
        let couple = RecapCouplePeople(mePersonID: relations.personID(for: .me), partnerPersonID: relations.personID(for: .partner))
        let our = ChapterCoverRunner.ourPhotos(index: await store.peopleIndex(), relations: relations)
        let regularIDs = store.regularIDs
        let handOff = store.photoReplica.isReady ? store.photoReplica.photosSnapshot().map(SnapshotHandOff.init) : nil
        return await buildOffMain(
            regularIDs: regularIDs, handOff: handOff, container: container,
            couple: couple, myPhotoIDs: our.mine, partnerPhotoIDs: our.theirs, coverIDs: coverIDs, calendar: calendar
        )
    }

    nonisolated static func loadFromContainer(
        container: ModelContainer, couple: RecapCouplePeople = RecapCouplePeople(),
        myPhotoIDs: Set<String> = [], partnerPhotoIDs: Set<String> = [],
        coverIDs: Set<String> = [], calendar: Calendar = .autoupdatingCurrent
    ) async -> YearRecapLibrarySnapshot {
        await buildOffMain(
            regularIDs: [], handOff: nil, container: container,
            couple: couple, myPhotoIDs: myPhotoIDs, partnerPhotoIDs: partnerPhotoIDs, coverIDs: coverIDs, calendar: calendar
        )
    }

    nonisolated private static func buildOffMain(
        regularIDs: [String], handOff: SnapshotHandOff?, container: ModelContainer,
        couple: RecapCouplePeople, myPhotoIDs: Set<String>, partnerPhotoIDs: Set<String>,
        coverIDs: Set<String>, calendar: Calendar
    ) async -> YearRecapLibrarySnapshot {
        await Task.detached(priority: .userInitiated) {
            let bgContext = ModelContext(container)
            var replies: [String: (own: Int, partner: Int)] = [:]
            for c in (try? bgContext.fetch(FetchDescriptor<Comment>())) ?? [] {
                var e = replies[c.memoryID] ?? (0, 0)
                if AuthorNames.isLocal(c.authorAccountID) { e.own += 1 } else { e.partner += 1 }
                replies[c.memoryID] = e
            }
            let favs = (try? bgContext.fetch(FetchDescriptor<Favorite>(predicate: #Predicate { $0.isFavorite }))) ?? []
            let partnerFavs = Set(favs.compactMap { AuthorNames.isLocal($0.accountID) ? nil : ($0.mediaID ?? $0.mediaItem?.id) })
            let offline = OfflinePlaces.shipped
            var countryCache: [Int: String?] = [:]

            func makeMoment(
                id: String, date: Date?, dayKey: String?, isVideo: Bool, isFavorite: Bool, tripID: String?,
                lat: Double?, lon: Double?, city: String?, isPortrait: Bool, memories: [(String, String, Bool)]
            ) -> RecapMomentInput {
                var hasOwn = false, hasPartner = false, ownR = 0, partnerR = 0, snippet: String?
                for (mid, raw, isOwn) in memories {
                    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { if isOwn { hasOwn = true } else { hasPartner = true }; if snippet == nil { snippet = t } }
                    if let r = replies[mid] { ownR += r.own; partnerR += r.partner }
                }
                var people = Set<String>()
                if let me = couple.mePersonID, myPhotoIDs.contains(id) { people.insert(me) }
                if let p = couple.partnerPersonID, partnerPhotoIDs.contains(id) { people.insert(p) }
                var country: String?
                if let lat, let lon, let offline {
                    let key = (Int((lat * 100).rounded()) &* 100_003) ^ Int((lon * 100).rounded())
                    if let cached = countryCache[key] { country = cached } else {
                        country = offline.place(at: GeoPoint(latitude: lat, longitude: lon))?.countryCode
                        countryCache[key] = country
                    }
                }
                return RecapMomentInput(
                    id: id, captureDate: date, localDayKey: dayKey, isVideo: isVideo,
                    isOwnFavorite: isFavorite, isPartnerFavorite: partnerFavs.contains(id),
                    hasOwnMemory: hasOwn, hasPartnerMemory: hasPartner, ownReplyCount: ownR, partnerReplyCount: partnerR,
                    featuredMemoryText: snippet, countryKey: country, cityName: city,
                    chapterID: tripID == TimelineBuilder.unassignedTripID ? nil : tripID,
                    personIDs: people, isChapterCover: coverIDs.contains(id), isPortrait: isPortrait
                )
            }

            let moments: [RecapMomentInput]
            if let snapshot = handOff?.take() {
                moments = regularIDs.compactMap { id in
                    guard let r = snapshot.tables.record(for: id), !r.isDeleted, !r.isScreenshot else { return nil }
                    return makeMoment(
                        id: id, date: r.effectiveCaptureDate, dayKey: r.dayKey, isVideo: r.kind == .video,
                        isFavorite: r.isFavorite, tripID: r.tripID, lat: r.latitude, lon: r.longitude,
                        city: PlacePhotoSource.cityName(of: r, places: snapshot.tables.placeTable),
                        isPortrait: r.height > r.width, memories: snapshot.tables.memories(ofPhoto: id).map { ($0.id, $0.text, $0.isOwn) }
                    )
                }
            } else {
                let items = (try? bgContext.fetch(FetchDescriptor<MediaItem>())) ?? []
                moments = items.compactMap { item in
                    guard !item.isDeleted, !item.isScreenshot else { return nil }
                    return makeMoment(
                        id: item.id, date: item.effectiveCaptureDate, dayKey: PhotoNoteDay.key(for: item),
                        isVideo: item.kind == .video, isFavorite: item.isFavorite, tripID: item.tripID,
                        lat: item.latitude, lon: item.longitude, city: item.place.flatMap(PlaceDisplayName.preferredCityName(of:)),
                        isPortrait: item.height > item.width, memories: item.memories.map { ($0.id, $0.text, $0.isOwn) }
                    )
                }
            }
            return YearRecapLibrarySnapshot(moments: moments, couple: couple, availableYears: YearRecapBuilder.availableYears(from: moments, calendar: calendar))
        }.value
    }
}

/// Mac `Chapters › Recap` year recap reading page (Batch 5 PR R2a).
struct YearRecapView: View {
    let coverIDs: Set<String>
    let itemByID: [String: MediaItem]
    @Binding var selectedYear: Int?
    @Binding var availableYears: [Int]

    @Environment(LibraryStore.self) private var store
    @Environment(SelectionModel.self) private var selection
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @State private var snapshot: YearRecapLibrarySnapshot?

    private var refreshKey: Int {
        var h = Hasher()
        h.combine(store.serial); h.combine(store.photoPlaceRevision); h.combine(store.writtenTextRevision)
        h.combine(store.favoriteRevision); h.combine(store.relationRevision); h.combine(store.photoFaceRevision)
        return h.finalize()
    }

    private var activeRecap: YearRecap? {
        guard let snapshot, !snapshot.availableYears.isEmpty else { return nil }
        let year = selectedYear.flatMap { snapshot.availableYears.contains($0) ? $0 : nil } ?? snapshot.availableYears[0]
        return YearRecapBuilder.build(year: year, from: snapshot.moments, couple: snapshot.couple, calendar: .autoupdatingCurrent)
    }

    var body: some View {
        Group {
            if snapshot == nil {
                ZStack { Paper.canvas; WaitingIndicator() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityIdentifier("recap.loading")
            } else if let recap = activeRecap {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) { heroCard(recap); monthlySection(recap) }
                        .frame(maxWidth: 880, alignment: .leading).frame(maxWidth: .infinity, alignment: .center)
                        .padding(.horizontal, PaperMetrics.screenInset).padding(.top, PaperMetrics.screenTopInset).padding(.bottom, 32)
                }
                .scrollIndicators(.automatic).background(Paper.canvas)
                .accessibilityElement(children: .contain).accessibilityIdentifier("recap.page")
            } else {
                PaperEmptyState(
                    symbol: "sparkles",
                    title: String(localized: "No year recap yet", table: "Review"),
                    message: String(localized: "Once you have dated photos, your year recap will gather here on its own.", table: "Review")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Paper.canvas).accessibilityIdentifier("recap.empty")
            }
        }
        .task(id: refreshKey) {
            let loaded = await YearRecapLoader.load(store: store, container: modelContext.container, coverIDs: coverIDs)
            guard !Task.isCancelled else { return }
            snapshot = loaded
            availableYears = loaded.availableYears
            if selectedYear == nil || !loaded.availableYears.contains(selectedYear ?? -1) { selectedYear = loaded.availableYears.first }
        }
    }

    private func heroCard(_ recap: YearRecap) -> some View {
        let s = recap.summary
        return HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Year in Review · Generated on device", table: "Review")).font(.caption.weight(.medium)).foregroundStyle(Paper.accent)
                    Text(YearRecapHintStore.localized(YearRecapHintPolicy.default.yearHeadingKey, year: s.year))
                        .font(PaperType.hero).foregroundStyle(Paper.ink).accessibilityAddTraits(.isHeader).accessibilityIdentifier("recap.heading")
                    Text(summarySentence(s)).font(.callout).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    statWell(s.countryCount, String(localized: "Countries visited", table: "Review"), Paper.accent)
                    statWell(s.cityCount, String(localized: "Cities explored", table: "Review"), Paper.ink)
                    statWell(s.memoryCount, String(localized: "Memories written", table: "Review"), Paper.partner)
                    statWell(s.replyCount, String(localized: "Replies exchanged", table: "Review"), Paper.positive)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            coverPrint(recap)
        }
        .paperCard(padding: 24).accessibilityElement(children: .contain).accessibilityIdentifier("recap.hero")
    }

    private func statWell(_ value: Int, _ label: String, _ tint: Color) -> some View {
        VStack(spacing: 4) {
            Text(verbatim: "\(value)").font(PaperType.title).rollingDigits(value).foregroundStyle(tint)
            Text(label).font(.caption).foregroundStyle(Paper.muted).lineLimit(1).minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity).paperWell(cornerRadius: PaperRadius.group, padding: 10)
    }

    private func coverPrint(_ recap: YearRecap) -> some View {
        let coverCard = recap.months.first { $0.representativePhotoID == recap.coverPhotoID }
        let subtitle = [coverCard?.placeName, coverCard.map { monthLabel($0.month) }].compactMap { $0 }.joined(separator: " · ")
        let yearOrder = (snapshot?.moments ?? []).filter { $0.isEligible && $0.localDayKey?.hasPrefix("\(recap.summary.year)-") == true }.map(\.id)
        return printCard(photoID: recap.coverPhotoID, size: (440, 330), order: yearOrder) {
            Text(String(format: L10nTable.review.localized("%lld cover"), Int64(recap.summary.year)))
                .font(.caption.weight(.medium)).foregroundStyle(Paper.ink).lineLimit(1)
            if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(Paper.muted).lineLimit(1) }
        }
        .frame(width: 210).rotationEffect(.degrees(reduceMotion ? 0 : -1.5)).accessibilityIdentifier("recap.cover")
    }

    private func monthlySection(_ recap: YearRecap) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(localized: "Moments through the year", table: "Review")).font(PaperType.heading).foregroundStyle(Paper.ink).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text(String(localized: "Click any print to open that day", table: "Review")).font(.caption).foregroundStyle(Paper.muted)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 185, maximum: 260), spacing: 14)], spacing: 14) {
                ForEach(recap.months) { card in
                    let meta = [monthLabel(card.month), card.placeName].compactMap { $0 }.joined(separator: " · ")
                    let dayOrder = card.dayKey.map { key in (snapshot?.moments ?? []).filter { $0.isEligible && $0.localDayKey == key }.map(\.id) } ?? []
                    printCard(photoID: card.representativePhotoID, size: (480, 360), order: dayOrder) {
                        if let snippet = card.highlightSnippet {
                            Text(snippet).font(PaperType.comment).foregroundStyle(Paper.ink).lineLimit(1)
                        } else {
                            Text(String(format: L10nTable.review.localized("%lld moments"), Int64(card.photoCount + card.videoCount)))
                                .font(.callout).foregroundStyle(Paper.ink).lineLimit(1)
                        }
                        Text(meta).font(.caption).foregroundStyle(Paper.muted).lineLimit(1)
                    }
                    .accessibilityIdentifier("recap.month.\(card.id)")
                }
            }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("recap.months")
    }

    private func printCard<Caption: View>(photoID: String, size: (Int, Int), order: [String], @ViewBuilder caption: () -> Caption) -> some View {
        Button {
            selection.select(photoID)
            selection.openViewer(photoID, in: order.contains(photoID) ? order : [photoID])
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Color.clear.aspectRatio(4 / 3, contentMode: .fit)
                    .overlay {
                        if let item = itemByID[photoID] ?? store.liveItem(id: photoID) { ThumbnailView(item: item, width: size.0, height: size.1) }
                        else { Rectangle().fill(Paper.well) }
                    }
                    .clipped().clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                VStack(alignment: .leading, spacing: 2) { caption() }.padding(.horizontal, 4)
            }
            .padding(8).padding(.bottom, 4)
            .background(Paper.printPaper, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
            .shadow(color: Paper.shadow.opacity(0.06), radius: 1, y: 1)
            .shadow(color: Paper.shadow.opacity(0.07), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
    }

    private func monthLabel(_ month: Int) -> String {
        var c = Calendar(identifier: .gregorian); c.locale = locale
        return (1...c.shortMonthSymbols.count).contains(month) ? c.shortMonthSymbols[month - 1] : "\(month)"
    }

    private func summarySentence(_ s: YearRecapSummary) -> String {
        let n = Int64(s.photoCount + s.videoCount)
        if let a = s.firstHighlightCity, let b = s.lastHighlightCity, a != b, s.cityCount > 0 {
            return String(format: L10nTable.review.localized("From %1$@ to %2$@, %3$lld moments and %4$lld memories across %5$lld cities."), a, b, n, Int64(s.memoryCount), Int64(s.cityCount))
        }
        if s.cityCount > 0 {
            return String(format: L10nTable.review.localized("%1$lld moments and %2$lld memories across %3$lld cities this year."), n, Int64(s.memoryCount), Int64(s.cityCount))
        }
        if s.memoryCount > 0 {
            return String(format: L10nTable.review.localized("%1$lld moments and %2$lld memories this year."), n, Int64(s.memoryCount))
        }
        return String(format: L10nTable.review.localized("%lld moments this year."), n)
    }
}
