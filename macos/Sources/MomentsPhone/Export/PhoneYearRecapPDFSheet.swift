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
        planTask?.cancel(); planTask = nil; plan = nil; plannedYear = nil; plannedOptions = nil; isPlanning = false; loadError = nil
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
        if !runner.isExporting { runner.clearStatus() }
        guard let data, data.year == desiredYear else { isPlanning = false; return }
        isPlanning = true; planGeneration &+= 1
        let gen = planGeneration, snapYear = data.year, snapOpts = options, snapLoc = locale, snapPolicy = policy
        planTask = Task { [weak self] in
            let work = Task.detached(priority: .utility) { MemoryBookPDF.yearRecapPlan(data: data, options: snapOpts, locale: snapLoc, policy: snapPolicy) }
            let built = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self, self.planGeneration == gen, self.desiredYear == snapYear, self.desiredOptions == snapOpts else { return }
            self.plan = built; self.plannedYear = snapYear; self.plannedOptions = snapOpts; self.isPlanning = false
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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var selectedYear: Int
    @State private var options = YearRecapPDFOptions()
    @State private var model = PhoneYearRecapPDFModel()

    public init(initialYear: Int, availableYears: [Int], coverIDs: Set<String> = []) {
        self.availableYears = Array(Set(availableYears + [initialYear])).sorted(by: >)
        self.coverIDs = coverIDs; _selectedYear = State(initialValue: initialYear)
    }

    public var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                if model.isLoading && model.data == nil { WaitingIndicator().frame(maxWidth: .infinity, minHeight: 180) }
                else {
                    VStack(alignment: .leading, spacing: 12) {
                        spreadPreview; optionsGroup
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
        }
        .sheet(item: $model.sharePayload, onDismiss: { model.runner.cleanupShare() }) { PhoneShareActivityBridge(url: $0.url) { model.runner.cleanupShare() } }
        .task(id: selectedYear) {
            let service = exportService, year = selectedYear, covers = coverIDs, me = myName, partner = partnerName
            await model.load(year: year, options: options, locale: locale) { await service.loadYearRecapData(year: year, coverIDs: covers, myName: me, partnerName: partner) }
        }
        .onChange(of: options) { _, updated in model.updateOptions(updated, locale: locale) }
        .onDisappear { model.cancelAll() }
    }

    private var spreadPreview: some View {
        let plan = model.plan, data = model.data
        let sizeText = plan.map { String(localized: "Estimated file size: about \(ByteCountFormatter.string(fromByteCount: $0.estimatedBytes, countStyle: .file)) (print quality)", table: "Review") } ?? ""
        let cityMeta = (data?.recap.summary.cityCount ?? 0) > 0 ? String(localized: LocalizedStringResource("\(data?.recap.summary.cityCount ?? 0) cities", table: "Review", locale: locale)) : ""
        return PhoneSpreadPreview(
            kicker: "MOMENTS · \(selectedYear)", coverTitle: plan?.title ?? String(format: MemoryBookPDF.localizedReview("Our %lld", locale: locale), Int64(selectedYear)),
            coverMeta: cityMeta, sampleHeading: plan?.previewMonthHeading ?? String(selectedYear), pageBadge: plan.map { "\($0.previewPageNumber) / \($0.pageCount)" } ?? "",
            summaryLine: sizeText, coverPhotoID: data?.recap.coverPhotoID, sampleCaption: plan?.previewDateCaption,
            samplePhotoID: plan?.previewPhotoID, sampleLines: plan?.previewLines ?? [], aspectRatio: options.pageSize.aspectRatio
        ).accessibilityElement(children: .combine).accessibilityIdentifier("phone.yearPDF.preview")
    }

    private var optionsGroup: some View {
        VStack(spacing: 0) {
            if availableYears.count > 1 {
                PhoneExportRow(label: String(localized: "Year", table: "Review")) {
                    Picker(String(localized: "Year", table: "Review"), selection: $selectedYear) { ForEach(availableYears, id: \.self) { Text(String($0)).tag($0) } }
                        .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("phone.yearPDF.year")
                }; PhoneExportRowDivider()
            }
            PhoneExportRow(label: String(localized: "Include", table: "Review")) {
                Picker(String(localized: "Include", table: "Review"), selection: $options.scope) { ForEach(YearRecapPDFContentScope.allCases) { Text(L10nTable.review.localized($0.labelKey)).tag($0) } }
                    .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("phone.yearPDF.scope")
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
                Picker(String(localized: "Page size", table: "Review"), selection: $options.pageSize) { ForEach(MemoryBookPageSize.allCases) { Text(L10nTable.review.localized($0.labelKey)).tag($0) } }
                    .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("phone.yearPDF.pageSize")
            }
        }.phoneGroup().disabled(model.runner.isExporting)
    }
}
