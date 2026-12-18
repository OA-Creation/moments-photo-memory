import MomentsCore
import SwiftUI

/// Native half-height iPhone sheet for exporting one chapter as a printable A4 memory book PDF,
/// reusing Mac's `MemoryBookCollector`, `MemoryBookPlan`, `MemoryBookLayout`, and `MemoryBookPDF`.
struct PhoneChapterBookSheet: View {
    let chapter: TimelineTrip
    let coverPhotoID: String?
    let coverFocus: CoverFocus?

    @Environment(PhoneExportService.self) private var exportService
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @State private var book: MemoryBookCollector.Book?
    @State private var tzOffsets: [String: Int] = [:]
    @State private var options = MemoryBookOptions()
    @State private var pageEstimate: Int?
    @State private var isLoading = true
    @State private var progress: MemoryBookProgress?
    @State private var statusText: String?
    @State private var isError = false
    @State private var sharePayload: PhoneSharePayload?
    @State private var estimateTask: Task<Void, Never>?
    @State private var exportTask: Task<Void, Never>?

    private var includeNotesAndReplies: Binding<Bool> {
        Binding(get: { options.includesPlaceNotes || options.includesComments }, set: { options.includesPlaceNotes = $0; options.includesComments = $0 })
    }

    private var strings: MemoryBookStrings {
        let modeZone = ChapterEvidenceBuilder.modeTimeZoneOffset(of: Array(tzOffsets.values)).flatMap { TimeZone(secondsFromGMT: $0 * 60) }
        return MemoryBookExporter.strings(
            myName: myName, partnerName: options.includesPartnerWriting ? partnerName : "",
            timeZone: modeZone, hasPartnerWriting: options.includesPartnerWriting && (book?.document.hasPartnerWriting ?? false)
        )
    }

    private var counts: (withMemories: Int, all: Int) {
        book.map { MemoryBookPlan.photoCounts($0.document) } ?? (0, chapter.orderedItems.count)
    }

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                if isLoading && book == nil { WaitingIndicator().frame(maxWidth: .infinity, minHeight: 180) }
                else { VStack(alignment: .leading, spacing: 12) { spreadPreview; optionsGroup } }
            }
            .safeAreaInset(edge: .bottom) {
                PhoneExportFooter(
                    isExporting: progress != nil,
                    progressValue: progress.map { Double($0.done) / Double(max($0.total, 1)) },
                    progressLabel: progress.map { String(localized: "Laying out \($0.dayLabel) · \($0.done) / \($0.total)") },
                    statusMessage: statusText, isError: isError, privacyNote: PhoneExportStatus.privacyNote,
                    actionTitle: String(localized: "Share PDF…", table: "Review"), actionDisabled: book == nil,
                    actionID: "phone.chapterBook.share", onAction: startExport, onStop: { exportTask?.cancel() }
                )
            }
            .navigationTitle(Text("Make Memory Book PDF", tableName: "Review"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }.accessibilityIdentifier("phone.chapterBook.close")
                }
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("phone.chapterBook.sheet")
        }
        .sheet(item: $sharePayload) { payload in PhoneShareActivityBridge(url: payload.url) { sharePayload = nil } }
        .task { await loadBook() }
        .onChange(of: options) { _, _ in estimatePages() }
        .onDisappear { estimateTask?.cancel(); exportTask?.cancel(); PhoneExportService.cleanupTemporaryFile(sharePayload?.url) }
    }

    private var spreadPreview: some View {
        let prepared = book.map { MemoryBookPlan.prepared($0.document, options: options) }
        let sampleDay = prepared?.days.first
        let samplePhoto = sampleDay?.photos.first(where: \.hasMemory) ?? sampleDay?.photos.first
        let sampleLines = (samplePhoto?.memories ?? []).prefix(2).map {
            YearRecapPDFPreviewLine(author: strings.author($0.isOwn), text: $0.text, isOwn: $0.isOwn)
        }
        let pages = pageEstimate ?? 1
        return PhoneSpreadPreview(
            kicker: "MOMENTS", coverTitle: chapter.name, coverMeta: strings.dateRange(chapter.startDate, chapter.endDate),
            sampleHeading: sampleDay.map(strings.heading(for:)) ?? chapter.name, pageBadge: "\(min(2, pages)) / \(pages)",
            summaryLine: String(localized: "About \(pages) pages", table: "Review"),
            coverPhotoID: coverPhotoID ?? prepared?.photos.first?.id, sampleCaption: samplePhoto?.placeName,
            samplePhotoID: samplePhoto?.id ?? coverPhotoID, sampleLines: sampleLines, aspectRatio: MemoryBookPageSize.a4.aspectRatio
        )
        .accessibilityElement(children: .combine).accessibilityIdentifier("phone.chapterBook.preview")
    }

    private var optionsGroup: some View {
        VStack(spacing: 0) {
            PhoneExportRow(label: String(localized: "Photos")) {
                Picker(String(localized: "Photos"), selection: $options.photos) {
                    Text("Only photos with memories (\(counts.withMemories))").tag(MemoryBookOptions.Photos.withMemories)
                    Text("All photos (\(counts.all))").tag(MemoryBookOptions.Photos.all)
                }
                .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("phone.chapterBook.photos")
            }
            PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Include partner’s memories & replies", table: "Review")) {
                Toggle("", isOn: $options.includesPartnerWriting).labelsHidden()
                    .accessibilityLabel(Text("Include partner’s memories & replies", tableName: "Review")).accessibilityIdentifier("phone.chapterBook.partner")
            }
            PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Chapter and day memories")) {
                Toggle("", isOn: $options.includesChapterAndDayMemories).labelsHidden()
                    .accessibilityLabel(Text("Chapter and day memories")).accessibilityIdentifier("phone.chapterBook.collection")
            }
            PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Place descriptions and replies", table: "Review")) {
                Toggle("", isOn: includeNotesAndReplies).labelsHidden()
                    .accessibilityLabel(Text("Place descriptions and replies", tableName: "Review")).accessibilityIdentifier("phone.chapterBook.details")
            }
        }
        .phoneGroup().disabled(progress != nil)
    }

    private func loadBook() async {
        isLoading = true
        let loaded = await exportService.loadChapterBook(chapter: chapter)
        guard !Task.isCancelled else { return }
        book = loaded.book; tzOffsets = loaded.photoTimeZoneOffsets; isLoading = false
        if loaded.book == nil { isError = true; statusText = String(localized: "The chapter could not be read.") }
        else { estimatePages() }
    }

    private func estimatePages() {
        estimateTask?.cancel(); guard let book else { return }
        let opts = options, words = strings, offsets = tzOffsets, preferredCover = coverPhotoID
        let includesRouteMap = MemoryBookCollector.hasDistinctRoute(book.routeStops)
        estimateTask = Task {
            let count = await Task.detached(priority: .utility) { () -> Int in
                let prepared = MemoryBookPlan.prepared(book.document, options: opts)
                let input = MemoryBookLayout.Input(
                    document: prepared, strings: words, aspectRatios: book.sources.compactMapValues(\.aspectRatio),
                    coverPhotoID: preferredCover ?? prepared.photos.first?.id, madeWith: "",
                    photoTimeZoneOffsets: offsets, includesRouteMap: includesRouteMap
                )
                return MemoryBookLayout.pages(input, metrics: MemoryBookPDF.metrics, measure: MemoryBookPDF.measure).count
            }.value
            guard !Task.isCancelled else { return }
            pageEstimate = count
        }
    }

    private func startExport() {
        guard let book, progress == nil else { return }
        let prepared = MemoryBookPlan.prepared(book.document, options: options)
        let words = strings, offsets = tzOffsets, cover = coverPhotoID, focus = coverFocus
        let loader = exportService.makePDFImageLoader(sources: book.sources)
        statusText = nil; isError = false
        progress = MemoryBookProgress(done: 0, total: max(prepared.photos.count, 1), dayLabel: chapter.name)
        exportTask = Task {
            let work = Task.detached(priority: .userInitiated) { () throws -> URL in
                let destination = try PhoneExportService.makeTemporaryExportURL(fileName: chapter.name, ext: "pdf")
                return try await MemoryBookExporter.export(
                    prepared, sources: book.sources, format: .pdf, strings: words, to: destination,
                    coverPhotoID: cover, coverFocus: focus, photoTimeZoneOffsets: offsets,
                    routeStops: book.routeStops, imageLoader: loader, progress: { p in Task { @MainActor in progress = p } }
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
