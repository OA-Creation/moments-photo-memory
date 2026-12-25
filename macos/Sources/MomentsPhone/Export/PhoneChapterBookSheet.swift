import MomentsCore
import SwiftUI

/// Precomputed off-main preview and bounded document snapshot so `PhoneChapterBookSheet.body`
/// stays O(1) across progress ticks and huge chapters stay within `MemoryBookPlan.iOSMaxPhotos`.
struct PhoneChapterBookSnapshot: Sendable {
    /// What the person chose; a layout is only used for the same choices.
    struct Choices: Equatable, Sendable {
        var options = MemoryBookOptions()
        var pageSize = MemoryBookPageSize.a5
        var edits = AnnualAlbumEdits()
    }

    let choices: Choices
    let prepared, everything: MemoryBookDocument
    let plan: ChapterBookPlan
    let omittedPhotos, withMemoriesCount, allPhotosCount: Int

    nonisolated static func build(
        book: MemoryBookCollector.Book, choices: Choices, words: MemoryBookStrings,
        offsets: [String: Int], preferredCover: String?, maxPhotos: Int = MemoryBookPlan.iOSMaxPhotos
    ) -> Self {
        let options = choices.options
        let counts = MemoryBookPlan.photoCounts(book.document, includePartner: options.includesPartnerWriting)
        let bounded = MemoryBookPlan.bounded(MemoryBookPlan.prepared(book.document, options: options), maxPhotos: maxPhotos)
        let prepared = bounded.document, everything = Self.everything(in: book, options: options)
        let plan = ChapterBookPlan(
            prepared, sources: book.sources, facts: book.facts, strings: words, coverPhotoID: preferredCover ?? prepared.photos.first?.id,
            photoTimeZoneOffsets: offsets, includesRouteMap: MemoryBookCollector.hasDistinctRoute(book.routeStops), pageSize: choices.pageSize,
            edits: choices.edits, everything: everything
        )
        return Self(
            choices: choices, prepared: prepared, everything: everything, plan: plan, omittedPhotos: bounded.omittedPhotos,
            withMemoriesCount: counts.withMemories, allPhotosCount: counts.all
        )
    }

    /// Whether this layout may stay on screen while the one for `wanted` is
    /// worked out: not once the partner's words are to be left out.
    func canStay(for wanted: Choices) -> Bool {
        wanted.options.includesPartnerWriting || !choices.options.includesPartnerWriting
    }

    /// The chapter with all its photos, for swapping one.
    nonisolated static func everything(in book: MemoryBookCollector.Book, options: MemoryBookOptions) -> MemoryBookDocument {
        var options = options
        options.photos = .all
        return MemoryBookPlan.prepared(book.document, options: options)
    }
}

/// Native half-height iPhone sheet for exporting one chapter as a printable memory book PDF.
struct PhoneChapterBookSheet: View {
    let chapter: TimelineTrip
    let coverPhotoID: String?
    let coverFocus: CoverFocus?
    @Environment(PhoneExportService.self) private var exportService
    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var book: MemoryBookCollector.Book?
    @State private var tzOffsets: [String: Int] = [:]
    @State private var choices = PhoneChapterBookSnapshot.Choices()
    @State private var browsing = PhoneAlbumBrowsing()
    @State private var snapshot: PhoneChapterBookSnapshot?
    @State private var isLoading = true
    @State private var isPlanning = false
    @State private var loadError: String?
    @State private var runner = PhoneTempExportRunner()
    @State private var planTask: Task<Void, Never>?
    @State private var planGeneration: UInt64 = 0

    private var includeNotesAndReplies: Binding<Bool> {
        Binding(get: { choices.options.includesPlaceNotes || choices.options.includesComments }, set: { choices.options.includesPlaceNotes = $0; choices.options.includesComments = $0 })
    }

    private func strings(for opts: MemoryBookOptions) -> MemoryBookStrings {
        let zone = ChapterEvidenceBuilder.modeTimeZoneOffset(of: Array(tzOffsets.values)).flatMap { TimeZone(secondsFromGMT: $0 * 60) }
        return MemoryBookExporter.strings(myName: myName, partnerName: opts.includesPartnerWriting ? partnerName : "", timeZone: zone, hasPartnerWriting: opts.includesPartnerWriting && (book?.document.hasPartnerWriting ?? false))
    }

    var body: some View {
        PhoneNavigationSheet(path: $browsing.path) {
            PhoneSheetPage {
                if isLoading && book == nil { WaitingIndicator().frame(maxWidth: .infinity, minHeight: 180) }
                else {
                    VStack(alignment: .leading, spacing: 12) {
                        if book != nil { bookPreview }
                        optionsGroup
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
        } destination: { route in
            PhoneAlbumPageEditor(route: route, context: pageContext(for:), browsing: $browsing)
        }
        .sheet(item: $runner.sharePayload, onDismiss: { runner.cleanupShare() }) { PhoneShareActivityBridge(url: $0.url) { runner.cleanupShare() } }
        .task { await loadBook() }
        .onChange(of: choices) { _, _ in replan() }
        .onDisappear { planTask?.cancel(); runner.cancelAndCleanup() }
    }

    private var bookPreview: some View {
        PhoneAlbumBookView(
            book: album, isWaiting: isPlanning,
            notes: snapshot.map { [PhoneAlbumWords.summary($0.plan.pages, edits: choices.edits)] } ?? [], browsing: $browsing
        )
        // New page views, so no drawn page keeps the partner's words.
        .id(choices.options.includesPartnerWriting)
        .disabled(runner.isExporting).accessibilityElement(children: .contain).accessibilityIdentifier("phone.chapterBook.preview")
    }

    /// The last layout stays while a new one is worked out.
    private var album: AlbumBook? {
        guard let snapshot, snapshot.canStay(for: choices), let book else { return nil }
        let plan = snapshot.plan, offsets = tzOffsets, usual = ChapterEvidenceBuilder.modeTimeZoneOffset(of: Array(offsets.values))
        return AlbumBook(
            pages: plan.pages, metrics: plan.metrics, routeStops: book.routeStops, sources: book.sources, headings: plan.headings,
            frontTitle: String(localized: "Footprints", table: "MainWindow"),
            caption: { id in
                guard let photo = plan.photos[id] else { return "" }
                return ChapterBookPlan.caption(date: photo.date, offsetMinutes: offsets[id] ?? usual, placeName: photo.placeName)
            },
            coverFocus: coverFocus, loader: thumbnails.albumPageLoader
        )
    }

    private func pageContext(for open: AlbumPageInfo?) -> PhoneAlbumPageContext? {
        guard let album, let plan = snapshot?.plan, let index = open?.index(in: album.pages), let page = album.pages[index].album else { return nil }
        return PhoneAlbumPageContext(
            book: album, index: index, page: page, spares: plan.spares[page.sectionID] ?? [],
            written: Set(page.photoIDs.filter { plan.photos[$0]?.hasMemory ?? false }),
            edits: Binding(get: { choices.edits }, set: { edits in
                choices.edits = edits
                AnnualAlbumChoices.save(edits, chapter: chapter.id)
            })
        )
    }

    private var optionsGroup: some View {
        let withMemories = snapshot?.withMemoriesCount ?? 0, allCount = snapshot?.allPhotosCount ?? chapter.orderedItems.count
        return VStack(spacing: 0) {
            PhoneExportRow(label: String(localized: "Photos")) {
                PhoneExportMenu(label: String(localized: "Photos"),
                                chosen: choices.options.photos == .all ? String(localized: "All photos (\(allCount))") : String(localized: "Only photos with memories (\(withMemories))"),
                                selection: $choices.options.photos, identifier: "phone.chapterBook.photos") {
                    Text("Only photos with memories (\(withMemories))").tag(MemoryBookOptions.Photos.withMemories)
                    Text("All photos (\(allCount))").tag(MemoryBookOptions.Photos.all)
                }
            }; PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Include partner’s memories & replies", table: "Review")) {
                Toggle("", isOn: $choices.options.includesPartnerWriting).labelsHidden()
                    .accessibilityLabel(Text("Include partner’s memories & replies", tableName: "Review")).accessibilityIdentifier("phone.chapterBook.partner")
            }; PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Chapter and day memories")) {
                Toggle("", isOn: $choices.options.includesChapterAndDayMemories).labelsHidden()
                    .accessibilityLabel(Text("Chapter and day memories")).accessibilityIdentifier("phone.chapterBook.collection")
            }; PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Place descriptions and replies", table: "Review")) {
                Toggle("", isOn: includeNotesAndReplies).labelsHidden()
                    .accessibilityLabel(Text("Place descriptions and replies", tableName: "Review")).accessibilityIdentifier("phone.chapterBook.details")
            }; PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Page size", table: "Review")) {
                PhoneExportMenu(label: String(localized: "Page size", table: "Review"), chosen: L10nTable.review.localized(choices.pageSize.labelKey),
                                selection: $choices.pageSize, identifier: "phone.chapterBook.pageSize") {
                    ForEach(MemoryBookPageSize.allCases) { Text(L10nTable.review.localized($0.labelKey)).tag($0) }
                }
            }
        }.phoneGroup().disabled(runner.isExporting)
    }

    private func loadBook() async {
        isLoading = true; loadError = nil
        let loaded = await exportService.loadChapterBook(chapter: chapter)
        guard !Task.isCancelled else { return }
        if let sources = loaded.book?.sources { choices.edits = AnnualAlbumChoices.read(chapter: chapter.id).available(in: Set(sources.keys)) }
        book = loaded.book; tzOffsets = loaded.photoTimeZoneOffsets; isLoading = false
        if loaded.book == nil { loadError = String(localized: "The chapter could not be read.") } else { replan() }
    }

    private func replan() {
        planTask?.cancel(); guard let book else { return }
        planGeneration &+= 1; let gen = planGeneration, wanted = choices, words = strings(for: wanted.options), offsets = tzOffsets, preferredCover = coverPhotoID
        isPlanning = true
        planTask = Task {
            let work = Task.detached(priority: .utility) { PhoneChapterBookSnapshot.build(book: book, choices: wanted, words: words, offsets: offsets, preferredCover: preferredCover) }
            let built = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, planGeneration == gen, choices == wanted else { return }
            snapshot = built; isPlanning = false; browsing.follow(in: built.plan.pages)
        }
    }

    private func startExport() {
        guard let book, !runner.isExporting else { return }
        let wanted = choices, words = strings(for: wanted.options), offsets = tzOffsets, cover = coverPhotoID, focus = coverFocus
        let ready = snapshot?.choices == wanted ? snapshot : nil, loader = exportService.makePDFImageLoader(sources: book.sources)
        runner.startPDF(fileName: chapter.name, initialProgress: MemoryBookProgress(done: 0, total: max(ready?.prepared.photos.count ?? 1, 1), dayLabel: chapter.name)) { destination, report in
            let prepared = ready?.prepared ?? MemoryBookPlan.bounded(MemoryBookPlan.prepared(book.document, options: wanted.options), maxPhotos: MemoryBookPlan.iOSMaxPhotos).document
            let everything = ready?.everything ?? PhoneChapterBookSnapshot.everything(in: book, options: wanted.options)
            try Task.checkCancellation()
            return try await MemoryBookExporter.export(prepared, sources: book.sources, format: .pdf, strings: words, to: destination, coverPhotoID: cover, coverFocus: focus, photoTimeZoneOffsets: offsets, routeStops: book.routeStops, facts: book.facts, pageSize: wanted.pageSize, edits: wanted.edits, everything: everything, imageLoader: loader, progress: report).url
        }
    }
}
