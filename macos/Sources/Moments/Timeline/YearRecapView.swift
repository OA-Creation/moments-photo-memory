import Foundation
import MomentsCore
import SwiftData
import SwiftUI

/// Top-level segment on Mac Chapters: the chapter shelf or the permanent year recap.
enum ChaptersMode: String, CaseIterable, Identifiable {
    case shelf, recap
    var id: String { rawValue }
    var label: String {
        self == .shelf
            ? String(localized: "Shelf", table: "Review")
            : String(localized: "Recap", table: "Review")
    }
}

/// Compact native year switcher for `Chapters › Recap` (segmented up to 4 years, menu beyond).
struct YearRecapYearPicker: View {
    let years: [Int]
    @Binding var selection: Int

    var body: some View {
        let picker = Picker(String(localized: "Year", table: "Review"), selection: $selection) {
            ForEach(years, id: \.self) { year in
                Text(verbatim: String(year)).tag(year)
            }
        }
        if years.count <= 4 {
            picker
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("trips.recap.yearPicker")
        } else {
            picker
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityIdentifier("trips.recap.yearPicker")
        }
    }
}

/// Quiet one-line collapsible hint shown at the top of Chapters › Shelf in Dec–Jan only.
struct YearRecapShelfHintBar: View {
    let hint: YearRecapShelfHint
    let onOpen: (Int) -> Void
    let onDismiss: (Int) -> Void

    var body: some View {
        let policy = hint.policy
        let dismissLabel = YearRecapHintStore.localized(policy.dismissActionKey, table: policy.stringTable)
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(Paper.accent)
                .inlineIcon()
                .accessibilityHidden(true)
            Text(YearRecapHintStore.localized(policy.shelfHintKey, table: policy.stringTable, year: hint.year))
                .font(.callout)
                .foregroundStyle(Paper.ink)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button { onOpen(hint.year) } label: {
                HStack(spacing: 4) {
                    Text(YearRecapHintStore.localized(policy.openRecapActionKey, table: policy.stringTable))
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(Paper.accent)
                .fixedSize()
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("trips.recapHint.open")
            Button { onDismiss(hint.year) } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Paper.muted)
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(dismissLabel)
            .accessibilityLabel(dismissLabel)
            .accessibilityIdentifier("trips.recapHint.dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 880)
        .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
        .shadow(color: Paper.shadow.opacity(0.05), radius: 1, y: 1)
        .shadow(color: Paper.shadow.opacity(0.05), radius: 6, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("trips.recapHint")
    }
}

/// Mac `Chapters › Recap` year recap reading page (Batch 5 PR R2a).
struct YearRecapView: View {
    private struct LoadKey: Hashable {
        let refreshKey: Int
        let requestedYear: Int?
    }

    let coverIDs: Set<String>
    let itemByID: [String: MediaItem]
    @Binding var selectedYear: Int?
    @Binding var availableYears: [Int]
    var onOpenSmartCollection: (SmartCollectionKind) -> Void = { _ in }

    @Environment(LibraryStore.self) private var store
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @State private var builtPage: YearRecapBuiltPage?
    @State private var smartCollections: [SmartCollectionResult] = []
    @State private var loadedEmptyKey: Int?
    @State private var showingPDFSheet = false

    private var refreshKey: Int { YearRecapLoader.refreshKey(for: store) }

    private var shownPage: YearRecapBuiltPage? {
        if let cached = YearRecapLoader.cachedPage(refreshKey: refreshKey, requestedYear: selectedYear) {
            return cached
        }
        guard let builtPage else { return nil }
        if selectedYear == nil || builtPage.year == selectedYear {
            return builtPage
        }
        return nil
    }

    private var shownSmartCollections: [SmartCollectionResult] {
        YearRecapLoader.cachedSmartCollections(refreshKey: refreshKey) ?? smartCollections
    }

    private var isKnownEmpty: Bool {
        loadedEmptyKey == refreshKey
            || YearRecapLoader.cachedAvailableYears(refreshKey: refreshKey)?.isEmpty == true
    }

    var body: some View {
        Group {
            if let page = shownPage {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        heroCard(page)
                        monthlySection(page)
                        if !shownSmartCollections.isEmpty {
                            SmartCollectionsSection(
                                collections: shownSmartCollections,
                                itemByID: itemByID,
                                onOpen: onOpenSmartCollection
                            )
                        }
                    }
                    .frame(maxWidth: 880, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, PaperMetrics.screenInset)
                    .padding(.top, PaperMetrics.screenTopInset)
                    .padding(.bottom, 32)
                }
                .scrollIndicators(.automatic)
                .background(Paper.canvas)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("recap.page")
            } else if isKnownEmpty {
                PaperEmptyState(
                    symbol: "sparkles",
                    title: String(localized: "No year recap yet", table: "Review"),
                    message: String(localized: "Once you have dated photos, your year recap will gather here on its own.", table: "Review")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Paper.canvas)
                .accessibilityIdentifier("recap.empty")
            } else {
                ZStack {
                    Paper.canvas
                    WaitingIndicator()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("recap.loading")
            }
        }
        .toolbar {
            if shownPage != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { showingPDFSheet = true } label: {
                        Text(YearRecapHintStore.localized(YearRecapHintPolicy.default.saveBookActionKey))
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("recap.exportPDF")
                }
            }
        }
        .sheet(isPresented: $showingPDFSheet) {
            if let year = shownPage?.year ?? selectedYear ?? availableYears.first {
                YearRecapPDFSheet(
                    initialYear: year,
                    availableYears: availableYears.isEmpty ? [year] : availableYears,
                    coverIDs: coverIDs,
                    itemByID: itemByID
                )
            }
        }
        .task(id: LoadKey(refreshKey: refreshKey, requestedYear: selectedYear)) {
            let key = refreshKey
            let result = await YearRecapLoader.loadPage(
                refreshKey: key,
                requestedYear: selectedYear,
                store: store,
                container: modelContext.container,
                coverIDs: coverIDs
            )
            guard !Task.isCancelled else { return }
            builtPage = result.page
            smartCollections = result.smartCollections
            loadedEmptyKey = result.page == nil ? key : nil
            availableYears = result.availableYears
            if selectedYear == nil || !result.availableYears.contains(selectedYear ?? -1) {
                selectedYear = result.availableYears.first
            }
        }
    }

    private func heroCard(_ page: YearRecapBuiltPage) -> some View {
        let summary = page.recap.summary
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 24) {
                heroCopyAndStats(summary)
                    .frame(minWidth: 300, idealWidth: 300, maxWidth: .infinity, alignment: .leading)
                coverPrint(page)
            }
            VStack(alignment: .leading, spacing: 20) {
                heroCopyAndStats(summary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                coverPrint(page)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .paperCard(padding: 24)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recap.hero")
    }

    private func heroCopyAndStats(_ summary: YearRecapSummary) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Year in Review · Generated on device", table: "Review"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Paper.accent)
                Text(YearRecapHintStore.localized(YearRecapHintPolicy.default.yearHeadingKey, year: summary.year))
                    .font(PaperType.hero)
                    .foregroundStyle(Paper.ink)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("recap.heading")
                Text(Self.summarySentence(summary, locale: locale))
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            heroStats(summary)
        }
    }

    private func heroStats(_ summary: YearRecapSummary) -> some View {
        let countries = String(localized: "Countries visited", table: "Review")
        let cities = String(localized: "Cities explored", table: "Review")
        let memories = String(localized: "Memories written", table: "Review")
        let replies = String(localized: "Replies exchanged", table: "Review")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                statWell(summary.countryCount, countries, Paper.accent, singleLine: true)
                statWell(summary.cityCount, cities, Paper.ink, singleLine: true)
                statWell(summary.memoryCount, memories, Paper.partner, singleLine: true)
                statWell(summary.replyCount, replies, Paper.positive, singleLine: true)
            }
            .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    statWell(summary.countryCount, countries, Paper.accent, singleLine: false)
                    statWell(summary.cityCount, cities, Paper.ink, singleLine: false)
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    statWell(summary.memoryCount, memories, Paper.partner, singleLine: false)
                    statWell(summary.replyCount, replies, Paper.positive, singleLine: false)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recap.stats")
    }

    private func statWell(_ value: Int, _ label: String, _ tint: Color, singleLine: Bool) -> some View {
        VStack(spacing: 4) {
            Text(verbatim: "\(value)")
                .font(PaperType.title)
                .rollingDigits(value)
                .foregroundStyle(tint)
            if singleLine {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .paperWell(cornerRadius: PaperRadius.group, padding: 10)
        .accessibilityElement(children: .combine)
    }

    private func coverPrint(_ page: YearRecapBuiltPage) -> some View {
        let recap = page.recap
        let coverCard = recap.months.first { $0.representativePhotoID == recap.coverPhotoID }
        let subtitle = [coverCard?.placeName, coverCard.map { monthLabel($0.month) }]
            .compactMap { $0 }
            .joined(separator: " · ")
        return printCard(photoID: recap.coverPhotoID, size: (440, 330), order: page.yearOrder) {
            Text(String(format: L10nTable.review.localized("%lld cover"), Int64(recap.summary.year)))
                .font(.caption.weight(.medium))
                .foregroundStyle(Paper.ink)
                .lineLimit(1)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .lineLimit(1)
            }
        }
        .frame(width: 210)
        .rotationEffect(.degrees(reduceMotion ? 0 : -1.5))
        .accessibilityIdentifier("recap.cover")
    }

    private func monthlySection(_ page: YearRecapBuiltPage) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(localized: "Moments through the year", table: "Review"))
                    .font(PaperType.heading)
                    .foregroundStyle(Paper.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text(String(localized: "Click any print to open that day", table: "Review"))
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 185, maximum: 260), spacing: 14)], spacing: 14) {
                ForEach(page.recap.months) { card in
                    let meta = [monthLabel(card.month), card.placeName].compactMap { $0 }.joined(separator: " · ")
                    let dayOrder = card.dayKey.flatMap { page.dayOrders[$0] } ?? []
                    printCard(photoID: card.representativePhotoID, size: (480, 360), order: dayOrder) {
                        if let snippet = card.highlightSnippet {
                            Text(snippet)
                                .font(PaperType.comment)
                                .foregroundStyle(Paper.ink)
                                .lineLimit(1)
                        } else {
                            Text(Self.momentCountText(card.photoCount + card.videoCount, locale: locale))
                                .font(.callout)
                                .foregroundStyle(Paper.ink)
                                .lineLimit(1)
                        }
                        Text(meta)
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                            .lineLimit(1)
                    }
                    .accessibilityIdentifier("recap.month.\(card.id)")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recap.months")
    }

    private func printCard<Caption: View>(
        photoID: String,
        size: (Int, Int),
        order: [String],
        @ViewBuilder caption: () -> Caption
    ) -> some View {
        RecapPrintCard(photoID: photoID, itemByID: itemByID, size: size, order: order, caption: caption)
    }

    private func monthLabel(_ month: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        return (1...calendar.shortMonthSymbols.count).contains(month)
            ? calendar.shortMonthSymbols[month - 1]
            : "\(month)"
    }

    static func momentCountText(_ count: Int, locale: Locale = .current) -> String {
        String(localized: LocalizedStringResource("\(count) moments", table: "Review", locale: locale))
    }

    static func summarySentence(_ summary: YearRecapSummary, locale: Locale = .current) -> String {
        let moments = summary.photoCount + summary.videoCount
        let memories = summary.memoryCount
        let cities = summary.cityCount

        if let first = summary.firstHighlightCity, let last = summary.lastHighlightCity, first != last, cities > 0 {
            if memories > 0 {
                return String(localized: LocalizedStringResource(
                    "From \(first) to \(last), \(moments) moments and \(memories) memories across \(cities) cities.",
                    table: "Review",
                    locale: locale
                ))
            }
            return String(localized: LocalizedStringResource(
                "From \(first) to \(last), \(moments) moments across \(cities) cities.",
                table: "Review",
                locale: locale
            ))
        }
        if cities > 0 {
            if memories > 0 {
                return String(localized: LocalizedStringResource(
                    "\(moments) moments and \(memories) memories across \(cities) cities this year.",
                    table: "Review",
                    locale: locale
                ))
            }
            return String(localized: LocalizedStringResource(
                "\(moments) moments across \(cities) cities this year.",
                table: "Review",
                locale: locale
            ))
        }
        if memories > 0 {
            return String(localized: LocalizedStringResource(
                "\(moments) moments and \(memories) memories this year.",
                table: "Review",
                locale: locale
            ))
        }
        return String(localized: LocalizedStringResource(
            "\(moments) moments this year.",
            table: "Review",
            locale: locale
        ))
    }
}

/// Shared 4:3 warm-paper print card used by `YearRecapView` and `SmartCollectionsDetailView`.
struct RecapPrintCard<Overlay: View, Caption: View>: View {
    let photoID: String
    let itemByID: [String: MediaItem]
    let size: (Int, Int)
    let order: [String]
    let overlay: Overlay
    let caption: Caption
    @Environment(LibraryStore.self) private var store
    @Environment(SelectionModel.self) private var selection

    init(
        photoID: String, itemByID: [String: MediaItem], size: (Int, Int), order: [String],
        @ViewBuilder overlay: () -> Overlay = { EmptyView() },
        @ViewBuilder caption: () -> Caption
    ) {
        self.photoID = photoID; self.itemByID = itemByID; self.size = size
        self.order = order; self.overlay = overlay(); self.caption = caption()
    }

    var body: some View {
        Button {
            selection.select(photoID)
            selection.openViewer(photoID, in: order.contains(photoID) ? order : [photoID])
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Color.clear
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .overlay {
                        if let item = itemByID[photoID] ?? store.liveItem(id: photoID) {
                            ThumbnailView(item: item, width: size.0, height: size.1)
                        } else {
                            Rectangle().fill(Paper.well)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) { overlay }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                VStack(alignment: .leading, spacing: 2) { caption }.padding(.horizontal, 4)
            }
            .padding(8)
            .padding(.bottom, 4)
            .background(Paper.printPaper, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
            .shadow(color: Paper.shadow.opacity(0.06), radius: 1, y: 1)
            .shadow(color: Paper.shadow.opacity(0.07), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
    }
}
