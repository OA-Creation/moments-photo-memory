import MomentsCore
import SwiftUI

/// Public native half-height iPhone sheet for exporting a year's recap as a printable
/// memory book PDF, mirroring Mac R3 (`YearRecapPDFSheet`) and reusing `MemoryBookPDF`.
/// R4's `PhoneYearRecapView` can present this directly or call `router.showYearRecapPDF(...)`.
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
    @State private var data: YearRecapPDFData?
    @State private var plan: YearRecapPDFPlan?
    @State private var isLoading = true
    @State private var progress: MemoryBookProgress?
    @State private var statusText: String?
    @State private var isError = false
    @State private var sharePayload: PhoneSharePayload?
    @State private var planTask: Task<Void, Never>?
    @State private var exportTask: Task<Void, Never>?

    public init(initialYear: Int, availableYears: [Int], coverIDs: Set<String> = []) {
        self.availableYears = availableYears.contains(initialYear) ? availableYears : [initialYear] + availableYears
        self.coverIDs = coverIDs
        _selectedYear = State(initialValue: initialYear)
    }

    public var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                if isLoading && data == nil { WaitingIndicator().frame(maxWidth: .infinity, minHeight: 180) }
                else { VStack(alignment: .leading, spacing: 12) { spreadPreview; optionsGroup } }
            }
            .safeAreaInset(edge: .bottom) {
                PhoneExportFooter(
                    isExporting: progress != nil,
                    progressValue: progress.map { Double($0.done) / Double(max($0.total, 1)) },
                    progressLabel: progress.map { String(localized: "Laying out page \($0.done) of \($0.total)…", table: "Review") },
                    statusMessage: statusText, isError: isError, privacyNote: PhoneExportStatus.privacyNote,
                    actionTitle: String(localized: "Share PDF…", table: "Review"),
                    actionDisabled: plan == nil || (plan?.pageCount ?? 0) == 0,
                    actionID: "phone.yearPDF.share", onAction: startExport, onStop: { exportTask?.cancel() }
                )
            }
            .navigationTitle(Text("Save Year as Memory Book PDF", tableName: "Review"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }.accessibilityIdentifier("phone.yearPDF.close")
                }
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("phone.yearPDF.sheet")
        }
        .sheet(item: $sharePayload) { payload in PhoneShareActivityBridge(url: payload.url) { sharePayload = nil } }
        .task(id: selectedYear) { await loadYear() }
        .onChange(of: options) { _, _ in replan() }
        .onDisappear { planTask?.cancel(); exportTask?.cancel(); PhoneExportService.cleanupTemporaryFile(sharePayload?.url) }
    }

    private var spreadPreview: some View {
        let sizeText = plan.map {
            let formatted = ByteCountFormatter.string(fromByteCount: $0.estimatedBytes, countStyle: .file)
            return String(localized: "Estimated file size: about \(formatted) (print quality)", table: "Review")
        } ?? ""
        let cityMeta = (data?.recap.summary.cityCount ?? 0) > 0
            ? String(localized: LocalizedStringResource("\(data?.recap.summary.cityCount ?? 0) cities", table: "Review", locale: locale))
            : ""
        return PhoneSpreadPreview(
            kicker: "MOMENTS · \(selectedYear)",
            coverTitle: plan?.title ?? String(format: MemoryBookPDF.localizedReview("Our %lld", locale: locale), Int64(selectedYear)),
            coverMeta: cityMeta, sampleHeading: plan?.previewMonthHeading ?? String(selectedYear),
            pageBadge: plan.map { "\($0.previewPageNumber) / \($0.pageCount)" } ?? "", summaryLine: sizeText,
            coverPhotoID: data?.recap.coverPhotoID, sampleCaption: plan?.previewDateCaption,
            samplePhotoID: plan?.previewPhotoID, sampleLines: plan?.previewLines ?? [], aspectRatio: options.pageSize.aspectRatio
        )
        .accessibilityElement(children: .combine).accessibilityIdentifier("phone.yearPDF.preview")
    }

    private var optionsGroup: some View {
        VStack(spacing: 0) {
            if availableYears.count > 1 {
                PhoneExportRow(label: String(localized: "Year", table: "Review")) {
                    Picker(String(localized: "Year", table: "Review"), selection: $selectedYear) {
                        ForEach(availableYears, id: \.self) { Text(String($0)).tag($0) }
                    }
                    .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("phone.yearPDF.year")
                }
                PhoneExportRowDivider()
            }
            PhoneExportRow(label: String(localized: "Include", table: "Review")) {
                Picker(String(localized: "Include", table: "Review"), selection: $options.scope) {
                    ForEach(YearRecapPDFContentScope.allCases) { Text(L10nTable.review.localized($0.labelKey)).tag($0) }
                }
                .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("phone.yearPDF.scope")
            }
            PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Include partner’s memories & replies", table: "Review")) {
                Toggle("", isOn: $options.includesPartnerWriting).labelsHidden()
                    .accessibilityLabel(Text("Include partner’s memories & replies", tableName: "Review")).accessibilityIdentifier("phone.yearPDF.partner")
            }
            PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Include year footprints summary", table: "Review")) {
                Toggle("", isOn: $options.includesFootprintsSummary).labelsHidden()
                    .accessibilityLabel(Text("Include year footprints summary", tableName: "Review")).accessibilityIdentifier("phone.yearPDF.footprints")
            }
            PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Page size", table: "Review")) {
                Picker(String(localized: "Page size", table: "Review"), selection: $options.pageSize) {
                    ForEach(MemoryBookPageSize.allCases) { Text(L10nTable.review.localized($0.labelKey)).tag($0) }
                }
                .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("phone.yearPDF.pageSize")
            }
        }
        .phoneGroup().disabled(progress != nil)
    }

    private func loadYear() async {
        isLoading = true; data = nil; plan = nil; statusText = nil; isError = false
        let loaded = await exportService.loadYearRecapData(year: selectedYear, coverIDs: coverIDs, myName: myName, partnerName: partnerName)
        guard !Task.isCancelled else { return }
        data = loaded; isLoading = false
        if loaded == nil { isError = true; statusText = String(localized: "The year recap could not be read.", table: "Review") }
        else { replan() }
    }

    private func replan() {
        planTask?.cancel(); guard let data else { return }
        let opts = options, loc = locale
        planTask = Task {
            let built = await Task.detached(priority: .utility) { MemoryBookPDF.yearRecapPlan(data: data, options: opts, locale: loc) }.value
            guard !Task.isCancelled else { return }
            plan = built
        }
    }

    private func startExport() {
        guard let data, let plan, progress == nil else { return }
        let loader = exportService.makePDFImageLoader(sources: data.sources)
        statusText = nil; isError = false
        progress = MemoryBookProgress(done: 0, total: max(plan.pages.count, 1), dayLabel: plan.title)
        exportTask = Task {
            let work = Task.detached(priority: .userInitiated) { () throws -> URL in
                let destination = try PhoneExportService.makeTemporaryExportURL(fileName: plan.title, ext: "pdf")
                return try await MemoryBookPDF.exportYearRecap(
                    plan, sources: data.sources, to: destination, imageLoader: loader,
                    progress: { p in Task { @MainActor in progress = p } }
                ).url
            }
            let outcome = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            progress = nil
            switch outcome {
            case let .success(url): sharePayload = PhoneSharePayload(url: url)
            case let .failure(err): let r = PhoneExportStatus.failureMessage(for: err); statusText = r.message; isError = r.isError
            }
        }
    }
}
