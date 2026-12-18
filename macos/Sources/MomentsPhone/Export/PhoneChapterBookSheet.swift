import MomentsCore
import SwiftUI

/// Precomputed off-main preview and bounded document snapshot so `PhoneChapterBookSheet.body`
/// stays O(1) across progress ticks and huge chapters stay within `MemoryBookPlan.iOSMaxPhotos`.
struct PhoneChapterBookSnapshot: Sendable {
    let options: MemoryBookOptions
    let prepared: MemoryBookDocument
    let pageEstimate, omittedPhotos, withMemoriesCount, allPhotosCount: Int
    let coverPhotoID, sampleHeading: String
    let sampleCaption, samplePhotoID: String?
    let sampleLines: [YearRecapPDFPreviewLine]

    nonisolated static func build(
        book: MemoryBookCollector.Book, options: MemoryBookOptions, words: MemoryBookStrings,
        offsets: [String: Int], preferredCover: String?, maxPhotos: Int = MemoryBookPlan.iOSMaxPhotos
    ) -> Self {
        let counts = MemoryBookPlan.photoCounts(book.document, includePartner: options.includesPartnerWriting)
        let bounded = MemoryBookPlan.bounded(MemoryBookPlan.prepared(book.document, options: options), maxPhotos: maxPhotos)
        let prepared = bounded.document, coverID = preferredCover ?? prepared.photos.first?.id ?? ""
        let input = MemoryBookLayout.Input(
            document: prepared, strings: words, aspectRatios: book.sources.compactMapValues(\.aspectRatio),
            coverPhotoID: coverID.isEmpty ? nil : coverID, madeWith: "",
            photoTimeZoneOffsets: offsets, includesRouteMap: MemoryBookCollector.hasDistinctRoute(book.routeStops)
        )
        let pageCount = MemoryBookLayout.pages(input, metrics: MemoryBookPDF.metrics, measure: MemoryBookPDF.measure).count
        let sampleDay = prepared.days.first, samplePhoto = sampleDay?.photos.first(where: \.hasMemory) ?? sampleDay?.photos.first
        let sampleLines = (samplePhoto?.memories ?? []).prefix(2).map { YearRecapPDFPreviewLine(author: words.author($0.isOwn), text: $0.text, isOwn: $0.isOwn) }
        return Self(
            options: options, prepared: prepared, pageEstimate: max(pageCount, 1), omittedPhotos: bounded.omittedPhotos,
            withMemoriesCount: counts.withMemories, allPhotosCount: counts.all, coverPhotoID: coverID,
            sampleHeading: sampleDay.map(words.heading(for:)) ?? book.document.title,
            sampleCaption: samplePhoto?.placeName, samplePhotoID: samplePhoto?.id ?? (coverID.isEmpty ? nil : coverID), sampleLines: sampleLines
        )
    }
}

/// Native half-height iPhone sheet for exporting one chapter as a printable A4 memory book PDF.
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
    @State private var snapshot: PhoneChapterBookSnapshot?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var runner = PhoneTempExportRunner()
    @State private var planTask: Task<Void, Never>?
    @State private var planGeneration: UInt64 = 0

    private var includeNotesAndReplies: Binding<Bool> {
        Binding(get: { options.includesPlaceNotes || options.includesComments }, set: { options.includesPlaceNotes = $0; options.includesComments = $0 })
    }

    private func strings(for opts: MemoryBookOptions) -> MemoryBookStrings {
        let zone = ChapterEvidenceBuilder.modeTimeZoneOffset(of: Array(tzOffsets.values)).flatMap { TimeZone(secondsFromGMT: $0 * 60) }
        return MemoryBookExporter.strings(myName: myName, partnerName: opts.includesPartnerWriting ? partnerName : "", timeZone: zone, hasPartnerWriting: opts.includesPartnerWriting && (book?.document.hasPartnerWriting ?? false))
    }

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                if isLoading && book == nil { WaitingIndicator().frame(maxWidth: .infinity, minHeight: 180) }
                else {
                    VStack(alignment: .leading, spacing: 12) {
                        spreadPreview; optionsGroup
                        if let omitted = snapshot?.omittedPhotos, omitted > 0 {
                            Text(PhoneExportStatus.iOSPhotoCapNote(omitted: omitted)).font(.footnote).foregroundStyle(Paper.muted)
                                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("phone.chapterBook.capNote")
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                PhoneExportFooter(
                    isExporting: runner.isExporting, progressValue: runner.progress.map { Double($0.done) / Double(max($0.total, 1)) },
                    progressLabel: runner.progress.map { String(localized: "Laying out \($0.dayLabel) · \($0.done) / \($0.total)") },
                    statusMessage: loadError ?? runner.statusText, isError: loadError != nil || runner.isError,
                    actionDisabled: book == nil, privacyNote: PhoneExportStatus.privacyNote,
                    actionTitle: String(localized: "Share PDF…", table: "Review"), actionID: "phone.chapterBook.share", onAction: startExport, onStop: { runner.stop() }
                )
            }
            .navigationTitle(Text("Make Memory Book PDF", tableName: "Review"))
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() }.accessibilityIdentifier("phone.chapterBook.close") } }
            .accessibilityElement(children: .contain).accessibilityIdentifier("phone.chapterBook.sheet")
        }
        .sheet(item: $runner.sharePayload, onDismiss: { runner.cleanupShare() }) { PhoneShareActivityBridge(url: $0.url) { runner.cleanupShare() } }
        .task { await loadBook() }
        .onChange(of: options) { _, _ in replan() }
        .onDisappear { planTask?.cancel(); runner.cancelAndCleanup() }
    }

    private var spreadPreview: some View {
        let pages = snapshot?.pageEstimate ?? 1, coverID = (snapshot?.coverPhotoID.isEmpty == false ? snapshot?.coverPhotoID : coverPhotoID)
        return PhoneSpreadPreview(
            kicker: "MOMENTS", coverTitle: chapter.name, coverMeta: strings(for: options).dateRange(chapter.startDate, chapter.endDate),
            sampleHeading: snapshot?.sampleHeading ?? chapter.name, pageBadge: "\(min(2, pages)) / \(pages)",
            summaryLine: String(localized: "About \(pages) pages", table: "Review"), coverPhotoID: coverID,
            sampleCaption: snapshot?.sampleCaption, samplePhotoID: snapshot?.samplePhotoID ?? coverID,
            sampleLines: snapshot?.sampleLines ?? [], aspectRatio: MemoryBookPageSize.a4.aspectRatio
        ).accessibilityElement(children: .combine).accessibilityIdentifier("phone.chapterBook.preview")
    }

    private var optionsGroup: some View {
        let withMemories = snapshot?.withMemoriesCount ?? 0, allCount = snapshot?.allPhotosCount ?? chapter.orderedItems.count
        return VStack(spacing: 0) {
            PhoneExportRow(label: String(localized: "Photos")) {
                Picker(String(localized: "Photos"), selection: $options.photos) {
                    Text("Only photos with memories (\(withMemories))").tag(MemoryBookOptions.Photos.withMemories)
                    Text("All photos (\(allCount))").tag(MemoryBookOptions.Photos.all)
                }.pickerStyle(.menu).labelsHidden().accessibilityIdentifier("phone.chapterBook.photos")
            }; PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Include partner’s memories & replies", table: "Review")) {
                Toggle("", isOn: $options.includesPartnerWriting).labelsHidden()
                    .accessibilityLabel(Text("Include partner’s memories & replies", tableName: "Review")).accessibilityIdentifier("phone.chapterBook.partner")
            }; PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Chapter and day memories")) {
                Toggle("", isOn: $options.includesChapterAndDayMemories).labelsHidden()
                    .accessibilityLabel(Text("Chapter and day memories")).accessibilityIdentifier("phone.chapterBook.collection")
            }; PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Place descriptions and replies", table: "Review")) {
                Toggle("", isOn: includeNotesAndReplies).labelsHidden()
                    .accessibilityLabel(Text("Place descriptions and replies", tableName: "Review")).accessibilityIdentifier("phone.chapterBook.details")
            }
        }.phoneGroup().disabled(runner.isExporting)
    }

    private func loadBook() async {
        isLoading = true; loadError = nil
        let loaded = await exportService.loadChapterBook(chapter: chapter)
        guard !Task.isCancelled else { return }
        book = loaded.book; tzOffsets = loaded.photoTimeZoneOffsets; isLoading = false
        if loaded.book == nil { loadError = String(localized: "The chapter could not be read.") } else { replan() }
    }

    private func replan() {
        planTask?.cancel(); guard let book else { return }
        planGeneration &+= 1; let gen = planGeneration, opts = options, words = strings(for: opts), offsets = tzOffsets, preferredCover = coverPhotoID
        planTask = Task {
            let work = Task.detached(priority: .utility) { PhoneChapterBookSnapshot.build(book: book, options: opts, words: words, offsets: offsets, preferredCover: preferredCover) }
            let built = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, planGeneration == gen, options == opts else { return }; snapshot = built
        }
    }

    private func startExport() {
        guard let book, !runner.isExporting else { return }
        let opts = options, words = strings(for: opts), offsets = tzOffsets, cover = coverPhotoID, focus = coverFocus
        let ready = snapshot?.options == opts ? snapshot?.prepared : nil, loader = exportService.makePDFImageLoader(sources: book.sources)
        runner.startPDF(fileName: chapter.name, initialProgress: MemoryBookProgress(done: 0, total: max(ready?.photos.count ?? 1, 1), dayLabel: chapter.name)) { destination, report in
            let prepared = ready ?? MemoryBookPlan.bounded(MemoryBookPlan.prepared(book.document, options: opts), maxPhotos: MemoryBookPlan.iOSMaxPhotos).document
            try Task.checkCancellation()
            return try await MemoryBookExporter.export(prepared, sources: book.sources, format: .pdf, strings: words, to: destination, coverPhotoID: cover, coverFocus: focus, photoTimeZoneOffsets: offsets, routeStops: book.routeStops, imageLoader: loader, progress: report).url
        }
    }
}
