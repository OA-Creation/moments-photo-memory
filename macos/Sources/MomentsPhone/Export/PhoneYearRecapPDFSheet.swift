import MomentsCore
import Observation
import SwiftUI

/// State machine mirroring Mac's `YearRecapPDFModel`: toggling options invalidates any stale
/// plan immediately and snapshots options at export start, backed by `PhoneTempExportRunner`.
@MainActor
@Observable
final class PhoneYearRecapPDFModel {
    var data: YearRecapPDFData?
    var plan: YearRecapPDFPlan?
    /// The last layout of this year; it stays on screen while a new one is
    /// worked out, but not once the partner's words are to be left out. Only
    /// `plan` is ever exported.
    private(set) var shownPlan: YearRecapPDFPlan?
    private var shownWithPartner = false
    var isLoading = true
    var isPlanning = false
    var loadError: String?
    private(set) var desiredYear: Int?
    private(set) var plannedYear: Int?
    private(set) var desiredOptions = YearRecapPDFOptions()
    private(set) var plannedOptions: YearRecapPDFOptions?
    private(set) var desiredLocale: Locale = .autoupdatingCurrent
    let runner = PhoneTempExportRunner()
    let policy: YearRecapPDFPolicy
    private var cache: [Int: YearRecapPDFData] = [:]
    private var planTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var planGeneration: UInt64 = 0
    init(policy: YearRecapPDFPolicy = .iOSDefault) { self.policy = policy }

    var sharePayload: PhoneSharePayload? { get { runner.sharePayload } set { runner.sharePayload = newValue } }
    var canExport: Bool {
        guard !isLoading, !isPlanning, !runner.isExporting, let plan else { return false }
        return plannedYear == desiredYear && plannedOptions == desiredOptions && plan.pageCount > 0
    }

    func load(year: Int, options: YearRecapPDFOptions, locale: Locale, loader: @escaping @Sendable () async -> YearRecapPDFData?) async {
        desiredYear = year; desiredOptions = options; desiredLocale = locale
        planTask?.cancel(); planTask = nil; plan = nil; plannedYear = nil; plannedOptions = nil; isPlanning = false; loadError = nil; shownPlan = nil
        if !runner.isExporting { runner.clearStatus() }
        loadGeneration &+= 1; let gen = loadGeneration
        if let cached = cache[year] { data = cached; isLoading = false; replan(options: desiredOptions, locale: desiredLocale); return }
        data = nil; isLoading = true
        let loaded = await loader()
        guard !Task.isCancelled, loadGeneration == gen, desiredYear == year else { return }
        isLoading = false
        if let loaded { cache[year] = loaded; data = loaded; replan(options: desiredOptions, locale: desiredLocale) }
        else { data = nil; plan = nil; loadError = String(localized: "The year recap could not be read.", table: "Review") }
    }

    func updateOptions(_ options: YearRecapPDFOptions, locale: Locale) { desiredOptions = options; desiredLocale = locale; replan(options: options, locale: locale) }

    func replan(options: YearRecapPDFOptions, locale: Locale) {
        planTask?.cancel(); planTask = nil; plan = nil; plannedYear = nil; plannedOptions = nil
        if shownWithPartner, !options.includesPartnerWriting { shownPlan = nil }
        if !runner.isExporting { runner.clearStatus() }
        guard let data, data.year == desiredYear else { isPlanning = false; return }
        isPlanning = true; planGeneration &+= 1
        let gen = planGeneration, snapYear = data.year, snapOpts = options, snapLoc = locale, snapPolicy = policy
        planTask = Task { [weak self] in
            let work = Task.detached(priority: .utility) { MemoryBookPDF.yearRecapPlan(data: data, options: snapOpts, locale: snapLoc, policy: snapPolicy) }
            let built = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self, self.planGeneration == gen, self.desiredYear == snapYear, self.desiredOptions == snapOpts else { return }
            self.plan = built; self.shownPlan = built; self.shownWithPartner = snapOpts.includesPartnerWriting; self.plannedYear = snapYear; self.plannedOptions = snapOpts; self.isPlanning = false
        }
    }

    func startExport(imageLoader: @escaping MemoryBookPDFImageLoader) {
        let snapYear = desiredYear, snapOpts = desiredOptions, snapLoc = desiredLocale, snapPolicy = policy
        guard !runner.isExporting, let data, data.year == snapYear else { return }
        let readyPlan = (plannedYear == snapYear && plannedOptions == snapOpts) ? plan : nil
        let title = readyPlan?.title ?? String(format: MemoryBookPDF.localizedReview("Our %lld", locale: snapLoc), Int64(data.year))
        runner.startPDF(fileName: title, initialProgress: MemoryBookProgress(done: 0, total: max(readyPlan?.pageCount ?? 1, 1), dayLabel: title)) { destination, report in
            let planToExport = readyPlan ?? MemoryBookPDF.yearRecapPlan(data: data, options: snapOpts, locale: snapLoc, policy: snapPolicy)
            try Task.checkCancellation()
            return try await MemoryBookPDF.exportYearRecap(planToExport, sources: data.sources, to: destination, imageLoader: imageLoader, progress: report).url
        }
    }

    func cancelAll() { planTask?.cancel(); planTask = nil; runner.cancelAndCleanup() }
    func waitForCurrentTasksForTesting() async { await planTask?.value; await runner.waitForExportForTesting() }
}

/// Public native half-height iPhone sheet for exporting a year's recap as a printable PDF.
public struct PhoneYearRecapPDFSheet: View {
    let availableYears: [Int]
    let coverIDs: Set<String>
    @Environment(PhoneExportService.self) private var exportService
    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var selectedYear: Int
    @State private var options = YearRecapPDFOptions()
    @State private var model = PhoneYearRecapPDFModel()
    @State private var browsing = PhoneAlbumBrowsing()

    public init(initialYear: Int, availableYears: [Int], coverIDs: Set<String> = []) {
        self.availableYears = Array(Set(availableYears + [initialYear])).sorted(by: >)
        self.coverIDs = coverIDs; _selectedYear = State(initialValue: initialYear)
    }

    public var body: some View {
        PhoneNavigationSheet(path: $browsing.path) {
            PhoneSheetPage {
                if model.isLoading && model.data == nil { WaitingIndicator().frame(maxWidth: .infinity, minHeight: 180) }
                else {
                    VStack(alignment: .leading, spacing: 12) {
                        if model.loadError == nil { bookPreview }
                        optionsGroup
                        if let omitted = model.plan?.omittedPhotoCount, omitted > 0 {
                            Text(PhoneExportStatus.iOSPhotoCapNote(omitted: omitted)).font(.footnote).foregroundStyle(Paper.muted)
                                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("phone.yearPDF.capNote")
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                PhoneExportFooter(
                    isExporting: model.runner.isExporting,
                    progressValue: model.runner.progress.map { Double($0.done) / Double(max($0.total, 1)) },
                    progressLabel: model.runner.progress.map { String(localized: "Laying out page \($0.done) of \($0.total)…", table: "Review") },
                    statusMessage: model.loadError ?? model.runner.statusText, isError: model.loadError != nil || model.runner.isError,
                    actionDisabled: !model.canExport, privacyNote: PhoneExportStatus.privacyNote,
                    actionTitle: String(localized: "Share PDF…", table: "Review"), actionID: "phone.yearPDF.share",
                    onAction: {
                        if let sources = model.data?.sources {
                            let imageLoader: MemoryBookPDFImageLoader = exportService.makePDFImageLoader(sources: sources)
                            model.startExport(imageLoader: imageLoader)
                        }
                    },
                    onStop: { model.runner.stop() }
                )
            }
            .navigationTitle(Text("Save Year as Memory Book PDF", tableName: "Review"))
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() }.accessibilityIdentifier("phone.yearPDF.close") } }
            .accessibilityElement(children: .contain).accessibilityIdentifier("phone.yearPDF.sheet")
        } destination: { route in
            PhoneAlbumPageEditor(route: route, context: pageContext(for:), browsing: $browsing)
        }
        .sheet(item: $model.sharePayload, onDismiss: { model.runner.cleanupShare() }) { PhoneShareActivityBridge(url: $0.url) { model.runner.cleanupShare() } }
        .task(id: selectedYear) {
            let service = exportService, year = selectedYear, covers = coverIDs, me = myName, partner = partnerName
            browsing = PhoneAlbumBrowsing()
            options.edits = AnnualAlbumChoices.read(year: year)
            await model.load(year: year, options: options, locale: locale) { await service.loadYearRecapData(year: year, coverIDs: covers, myName: me, partnerName: partner) }
        }
        .onChange(of: model.data?.year) { _, year in
            if year == selectedYear, let data = model.data { options.edits = options.edits.available(in: Set(data.sources.keys)) }
        }
        .onChange(of: options) { _, updated in model.updateOptions(updated, locale: locale) }
        .onChange(of: model.plannedOptions) { if let plan = model.plan { browsing.follow(in: plan.pages) } }
        .onDisappear { model.cancelAll() }
    }

    private var bookPreview: some View {
        var notes: [String] = []
        if let plan = model.shownPlan {
            notes = [
                PhoneAlbumWords.summary(plan.pages, edits: options.edits),
                String(localized: "Estimated file size: about \(ByteCountFormatter.string(fromByteCount: plan.estimatedBytes, countStyle: .file)) (print quality)", table: "Review"),
            ]
        }
        return PhoneAlbumBookView(book: album, isWaiting: model.isLoading || model.isPlanning, notes: notes, browsing: $browsing)
            // New page views, so no drawn page keeps the partner's words.
            .id(options.includesPartnerWriting)
            .disabled(model.runner.isExporting).accessibilityElement(children: .contain).accessibilityIdentifier("phone.yearPDF.preview")
    }

    private var album: AlbumBook? {
        guard let plan = model.shownPlan, let data = model.data, data.year == selectedYear else { return nil }
        return AlbumBook(
            pages: plan.pages, metrics: plan.metrics, routeStops: plan.routeStops, sources: data.sources,
            headings: Dictionary(plan.document.days.map { ($0.id, plan.strings.heading(for: $0)) }, uniquingKeysWith: { first, _ in first }),
            frontTitle: String(localized: "Footprints", table: "MainWindow"),
            caption: { [locale] id in
                guard let photo = data.photosByID[id] else { return "" }
                let zone = data.photoTimeZoneOffsets[id].flatMap { TimeZone(secondsFromGMT: $0 * 60) } ?? .current
                return AnnualAlbum.caption(date: photo.date, timeZone: zone, placeName: photo.placeName, locale: locale)
            },
            loader: thumbnails.albumPageLoader
        )
    }

    private func pageContext(for open: AlbumPageInfo?) -> PhoneAlbumPageContext? {
        guard let album, let data = model.data, let index = open?.index(in: album.pages), let page = album.pages[index].album else { return nil }
        let includesPartner = options.includesPartnerWriting
        return PhoneAlbumPageContext(
            book: album, index: index, page: page, spares: model.shownPlan?.spares[page.sectionID] ?? [],
            written: Set(page.photoIDs.filter { id in data.photosByID[id]?.memories.contains { includesPartner || $0.isOwn } ?? false }),
            edits: Binding(get: { options.edits }, set: { edits in
                options.edits = edits
                AnnualAlbumChoices.save(edits, year: data.year)
            })
        )
    }

    private var optionsGroup: some View {
        VStack(spacing: 0) {
            if availableYears.count > 1 {
                PhoneExportRow(label: String(localized: "Year", table: "Review")) {
                    PhoneExportMenu(label: String(localized: "Year", table: "Review"), chosen: String(selectedYear),
                                    selection: $selectedYear, identifier: "phone.yearPDF.year") {
                        ForEach(availableYears, id: \.self) { Text(String($0)).tag($0) }
                    }
                }; PhoneExportRowDivider()
            }
            PhoneExportRow(label: String(localized: "Include", table: "Review")) {
                PhoneExportMenu(label: String(localized: "Include", table: "Review"), chosen: L10nTable.review.localized(options.scope.labelKey),
                                selection: $options.scope, identifier: "phone.yearPDF.scope") {
                    ForEach(YearRecapPDFContentScope.allCases) { Text(L10nTable.review.localized($0.labelKey)).tag($0) }
                }
            }; PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Include partner’s memories & replies", table: "Review")) {
                Toggle("", isOn: $options.includesPartnerWriting).labelsHidden()
                    .accessibilityLabel(Text("Include partner’s memories & replies", tableName: "Review")).accessibilityIdentifier("phone.yearPDF.partner")
            }; PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Include year footprints summary", table: "Review")) {
                Toggle("", isOn: $options.includesFootprintsSummary).labelsHidden()
                    .accessibilityLabel(Text("Include year footprints summary", tableName: "Review")).accessibilityIdentifier("phone.yearPDF.footprints")
            }; PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Page size", table: "Review")) {
                PhoneExportMenu(label: String(localized: "Page size", table: "Review"), chosen: L10nTable.review.localized(options.pageSize.labelKey),
                                selection: $options.pageSize, identifier: "phone.yearPDF.pageSize") {
                    ForEach(MemoryBookPageSize.allCases) { Text(L10nTable.review.localized($0.labelKey)).tag($0) }
                }
            }
        }.phoneGroup().disabled(model.runner.isExporting)
    }
}
