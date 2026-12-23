import AppKit
import MomentsCore
import Observation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The state of one memory book export: the chapter as read from the
/// library, then the export's progress. Lives on the main actor; the
/// reading and writing happen in tasks of their own.
@MainActor
@Observable
final class MemoryBookExportModel {
    enum Phase: Equatable {
        case loading
        case ready
        case exporting(MemoryBookProgress)
        case saved(URL, thumbnailsUsed: Int)
        case stopped
        case failed(String)
    }

    var phase = Phase.loading
    var book: MemoryBookCollector.Book?
    var plan: ChapterBookPlan?
    private(set) var isPlanning = false
    /// Counts the layouts, so the sheet knows when a new one is there.
    private(set) var planCount = 0
    var pageEstimate: Int? { plan?.pages.count }
    var resolvedCoverPhotoID: String?
    var resolvedCoverFocus: CoverFocus?
    var photoTimeZoneOffsets: [String: Int] = [:]
    var modeTimeZone: TimeZone?
    private var exportTask: Task<Void, Never>?
    private var planTask: Task<Void, Never>?

    var isExporting: Bool {
        if case .exporting = phase { return true }
        return false
    }

    func load(_ trip: TimelineTrip, title: String, startDate: Date?, endDate: Date?, visits: [ChapterDays] = [], container: ModelContainer) async {
        guard book == nil else { return }
        // Resolve preferred chapter cover: manual TripCoverChoice > Vision pick > fallback first photo.
        let manualChoices = TripCoverChoice.decode(TripAssignmentLocks.store.string(forKey: TripCoverChoice.defaultsKey) ?? "")
        let coverBook = ChapterCoverStore.book()
        let preferredCoverID = manualChoices[trip.id] ?? coverBook.picks[trip.id]?.itemID
        let preferredFocus = preferredCoverID.flatMap { id in
            TripCoverFocusChoice.focus(for: trip.id, itemID: id) ?? coverBook.focus[id]
        }
        let itemIDs = trip.orderedItems.map(\.id)
        let stackAnalysis = PhotoStackAnalysisStore.shared.entries
        let loaded = await Task.detached(priority: .userInitiated) { () -> (MemoryBookCollector.Book?, [String: Int]) in
            var collected = try? MemoryBookCollector.book(
                trip,
                title: title,
                startDate: startDate,
                endDate: endDate,
                visits: visits,
                container: container,
                collapseBursts: true,
                stackAnalysis: stackAnalysis
            )
            if let sources = collected?.sources { collected?.facts = MemoryBookCollector.facts(on: sources, container: container) }
            let context = ModelContext(container)
            var offsets: [String: Int] = [:]
            var start = 0
            while start < itemIDs.count {
                let chunk = Array(itemIDs[start..<min(itemIDs.count, start + 400)])
                start += 400
                let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { chunk.contains($0.id) })
                for item in (try? context.fetch(descriptor)) ?? [] where item.deletedAt == nil {
                    if let offset = item.localTimeZoneOffsetMinutes {
                        offsets[item.id] = offset
                    }
                }
            }
            return (collected, offsets)
        }.value
        book = loaded.0
        photoTimeZoneOffsets = loaded.1
        if let modeOffset = ChapterEvidenceBuilder.modeTimeZoneOffset(of: Array(loaded.1.values)) {
            modeTimeZone = TimeZone(secondsFromGMT: modeOffset * 60)
        }
        if let collected = loaded.0, let preferred = preferredCoverID, collected.sources[preferred] != nil {
            resolvedCoverPhotoID = preferred
            resolvedCoverFocus = preferredFocus
        } else {
            resolvedCoverPhotoID = nil
            resolvedCoverFocus = nil
        }
        if loaded.0 == nil {
            phase = .failed(String(localized: "The chapter could not be read."))
        } else {
            phase = .ready
        }
    }

    /// The PDF's pages for these choices, worked out off the main actor. The
    /// last ones stay while new ones are laid out.
    func replan(_ options: MemoryBookOptions, strings: MemoryBookStrings, pageSize: MemoryBookPageSize = .a4, edits: AnnualAlbumEdits = AnnualAlbumEdits()) {
        planTask?.cancel()
        guard let book else { return }
        let preferredCover = resolvedCoverPhotoID
        let tzOffsets = photoTimeZoneOffsets
        let includesRouteMap = MemoryBookCollector.hasDistinctRoute(book.routeStops)
        isPlanning = true
        planTask = Task { [weak self] in
            let built = await Task.detached(priority: .utility) { () -> ChapterBookPlan in
                let prepared = MemoryBookPlan.prepared(book.document, options: options)
                let coverID = preferredCover.flatMap { book.sources[$0] != nil ? $0 : nil } ?? prepared.photos.first?.id
                return ChapterBookPlan(
                    prepared, sources: book.sources, facts: book.facts, strings: strings, coverPhotoID: coverID,
                    photoTimeZoneOffsets: tzOffsets, includesRouteMap: includesRouteMap, pageSize: pageSize,
                    edits: edits, everything: Self.everything(in: book, options: options)
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.plan = built
            self.planCount += 1
            self.isPlanning = false
        }
    }

    func reopen() {
        guard book != nil else { return }
        switch phase {
        case .saved, .stopped, .failed: phase = .ready
        case .loading, .ready, .exporting: break
        }
    }

    /// The chapter with all its photos, whichever of them are chosen.
    nonisolated private static func everything(in book: MemoryBookCollector.Book, options: MemoryBookOptions) -> MemoryBookDocument {
        var options = options
        options.photos = .all
        return MemoryBookPlan.prepared(book.document, options: options)
    }

    func export(format: MemoryBookFormat, options: MemoryBookOptions, strings: MemoryBookStrings, pageSize: MemoryBookPageSize = .a4, edits: AnnualAlbumEdits = AnnualAlbumEdits(), to url: URL) {
        guard let book, !isExporting else { return }
        let prepared = MemoryBookPlan.prepared(book.document, options: options)
        let sources = book.sources
        let coverPhotoID = resolvedCoverPhotoID
        let coverFocus = resolvedCoverFocus
        let tzOffsets = photoTimeZoneOffsets
        let routeStops = book.routeStops
        let facts = book.facts
        let everything = Self.everything(in: book, options: options)
        phase = .exporting(MemoryBookProgress(done: 0, total: prepared.photos.count, dayLabel: ""))
        let report: @Sendable (MemoryBookProgress) -> Void = { [weak self] progress in
            let model = self
            Task { @MainActor in
                guard let model, case .exporting = model.phase else { return }
                model.phase = .exporting(progress)
            }
        }
        exportTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                try await MemoryBookExporter.export(
                    prepared,
                    sources: sources,
                    format: format,
                    strings: strings,
                    to: url,
                    coverPhotoID: coverPhotoID,
                    coverFocus: coverFocus,
                    photoTimeZoneOffsets: tzOffsets,
                    routeStops: routeStops,
                    facts: facts,
                    pageSize: pageSize,
                    edits: edits,
                    everything: everything,
                    progress: report
                )
            }
            let outcome = await withTaskCancellationHandler {
                await work.result
            } onCancel: {
                work.cancel()
            }
            guard let self else { return }
            switch outcome {
            case let .success(result):
                self.phase = .saved(result.url, thumbnailsUsed: result.thumbnailsUsed)
                NSWorkspace.shared.activateFileViewerSelecting([result.url])
            case let .failure(error):
                if error is CancellationError {
                    self.phase = .stopped
                } else {
                    self.phase = .failed(String(localized: "Couldn’t save the memory book: \(error.localizedDescription)"))
                }
            }
        }
    }

    func stop() {
        exportTask?.cancel()
    }

    func cancelAll() {
        exportTask?.cancel()
        planTask?.cancel()
    }
}

/// "Make a Memory Book…" from a chapter's More menu: the chapter as a PDF
/// ready to print, or a Markdown folder of text and smaller pictures.
struct MemoryBookSheet: View {
    let trip: TimelineTrip
    let title: String
    let startDate: Date?
    let endDate: Date?
    /// For a place visited again and again, each visit's days (see
    /// `MemoryBookDocument.visits`).
    var visits: [ChapterDays] = []

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @State private var model = MemoryBookExportModel()
    @State private var format = MemoryBookFormat.pdf
    @State private var options = MemoryBookOptions()
    @State private var editingNames = false
    @State private var pageSize = MemoryBookPageSize.a4
    @State private var edits = AnnualAlbumEdits()
    @State private var spread = 0
    @State private var selectedPage: AlbumPageInfo?
    @State private var bookSize = CGSize(width: 870, height: 520)
    private let showsWholeBook = AlbumPreviewFlag.isEnabled()

    private var hasMyName: Bool {
        !myName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasPartnerName: Bool {
        !partnerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var strings: MemoryBookStrings {
        MemoryBookExporter.strings(
            myName: myName,
            partnerName: partnerName,
            timeZone: model.modeTimeZone,
            hasPartnerWriting: model.book?.document.hasPartnerWriting ?? false
        )
    }

    var body: some View {
        PaperSheet(String(localized: "Make a Memory Book"), subtitle: subtitle) {
            if model.book == nil, model.phase == .loading {
                WaitingIndicator()
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else if showsWholeBook {
                wholeBook.disabled(model.isExporting)
            } else {
                form
            }
        } footer: {
            HStack(spacing: 10) { footer }.frame(maxWidth: showsWholeBook ? .infinity : nil, alignment: .trailing)
        }
        .frame(width: showsWholeBook ? bookSize.width : 600, height: showsWholeBook ? bookSize.height : nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("memoryBook.sheet")
        .onAppear {
            guard showsWholeBook else { return }
            bookSize = AlbumBookView.sheetSize(in: NSApp.windows.first { $0.attachedSheet != nil }?.frame.size ?? NSApp.mainWindow?.frame.size)
            pageSize = .a5
        }
        .task {
            let currentMy = myName
            let currentPartner = partnerName
            let container = modelContext.container
            let prefilled = await Task.detached(priority: .userInitiated) {
                MemoryBookCollector.resolvedAuthorNames(myName: currentMy, partnerName: currentPartner, container: container)
            }.value
            if myName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !prefilled.myName.isEmpty {
                myName = prefilled.myName
            }
            if partnerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !prefilled.partnerName.isEmpty {
                partnerName = prefilled.partnerName
            }
            if !hasMyName { editingNames = true }
            await model.load(trip, title: title, startDate: startDate, endDate: endDate, visits: visits, container: modelContext.container)
            if showsWholeBook, let book = model.book {
                edits = AnnualAlbumChoices.read(chapter: trip.id).available(in: Set(book.sources.keys))
            }
            replan()
        }
        .onChange(of: options) { replan() }
        .onChange(of: pageSize) { replan() }
        .onChange(of: edits) { replan() }
        .onChange(of: format) { if showsWholeBook { model.reopen() } }
        .onChange(of: [myName, partnerName]) { if showsWholeBook { replan() } }
        .onChange(of: model.planCount) {
            // The page being changed stays in view when the pages move.
            guard let page = selectedPage, let pages = model.plan?.pages else { return }
            guard let index = page.index(in: pages) else { return selectedPage = nil }
            selectedPage = pages[index].album
            spread = (index + 1) / 2
        }
        .onDisappear { model.cancelAll() }
    }

    private func replan() {
        // A change after saving is not in the file yet, so it can be saved again.
        if showsWholeBook { model.reopen() }
        model.replan(options, strings: strings, pageSize: pageSize, edits: edits)
    }

    private var subtitle: String? {
        if showsWholeBook, format == .pdf {
            guard let plan = model.plan else { return nil }
            let hint = String(localized: "\(plan.pages.count) pages. Click a page to change it.", table: "Review")
            let changed = plan.pages.compactMap(\.album).filter { edits.changes($0) }.count
            return changed == 0 ? hint : hint + " · " + String(localized: "\(changed) pages changed", table: "Review")
        }
        let range = strings.dateRange(startDate, endDate)
        return range.isEmpty ? title : "\(title) · \(range)"
    }

    // MARK: The whole book

    private var wholeBook: some View {
        HStack(alignment: .top, spacing: 20) {
            if format == .pdf {
                AlbumBookView(book: book, isWaiting: model.phase == .loading || model.isPlanning, spread: $spread, selectedPage: $selectedPage,
                              usesArrowKeys: hasMyName && !editingNames)
            } else {
                Text(specLine)
                    .font(.callout).foregroundStyle(Paper.muted).multilineTextAlignment(.center)
                    .padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
                    .accessibilityIdentifier("memoryBook.spec")
            }
            Group { if let pageEditor { pageEditor } else { ScrollView { settingsColumn.padding(3) } } }.frame(width: 238)
        }
    }

    private var book: AlbumBook? {
        guard let plan = model.plan, let book = model.book else { return nil }
        let offsets = model.photoTimeZoneOffsets, usual = ChapterEvidenceBuilder.modeTimeZoneOffset(of: Array(offsets.values))
        return AlbumBook(
            pages: plan.pages, metrics: plan.metrics, routeStops: book.routeStops, sources: book.sources, headings: plan.headings,
            frontTitle: String(localized: "Footprints", table: "MainWindow"),
            caption: { id in
                guard let photo = plan.photos[id] else { return "" }
                return ChapterBookPlan.caption(date: photo.date, offsetMinutes: offsets[id] ?? usual, placeName: photo.placeName)
            },
            coverFocus: model.resolvedCoverFocus
        )
    }

    /// The selected page in the right column; the settings when none is.
    private var pageEditor: AlbumPageEditor? {
        guard format == .pdf, let selectedPage, let book, let plan = model.plan,
              let index = selectedPage.index(in: book.pages), let page = book.pages[index].album else { return nil }
        return AlbumPageEditor(
            book: book, index: index, page: page, spares: plan.spares[page.sectionID] ?? [],
            hasWords: page.photoIDs.contains { plan.photos[$0]?.hasMemory ?? false },
            edits: Binding(get: { edits }, set: { changed in
                edits = changed
                AnnualAlbumChoices.save(changed, chapter: trip.id)
            }),
            close: { self.selectedPage = nil }
        )
    }

    private var settingsColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingsCard {
                AlbumSettingRow(label: String(localized: "Format")) {
                    Picker(String(localized: "Format"), selection: $format) {
                        Text(verbatim: "PDF").tag(MemoryBookFormat.pdf)
                        Text(String(localized: "Text and pictures")).tag(MemoryBookFormat.markdown)
                    }.pickerStyle(.menu).labelsHidden().accessibilityIdentifier("memoryBook.format")
                }
                rowDivider
                AlbumSettingRow(label: String(localized: "Photos")) {
                    Picker(String(localized: "Photos"), selection: $options.photos) { photoChoices }
                        .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("memoryBook.photos")
                }
                if format == .pdf {
                    rowDivider
                    AlbumSettingRow(label: String(localized: "Page size", table: "Review")) {
                        Picker(String(localized: "Page size", table: "Review"), selection: $pageSize) {
                            ForEach(MemoryBookPageSize.allCases) { size in Text(L10nTable.review.localized(size.labelKey)).tag(size) }
                        }.pickerStyle(.menu).labelsHidden().accessibilityIdentifier("memoryBook.pageSize")
                    }
                }
            }
            settingsCard {
                toggle(String(localized: "Chapter and day memories"), $options.includesChapterAndDayMemories, id: "memoryBook.includeCollection")
                rowDivider
                toggle(String(localized: "Place descriptions"), $options.includesPlaceNotes, id: "memoryBook.includePlaceNotes")
                rowDivider
                toggle(String(localized: "Replies to memories"), $options.includesComments, id: "memoryBook.includeComments")
            }
            settingsCard {
                if editingNames || !hasMyName {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(localized: "Names")).font(.callout).foregroundStyle(Paper.ink)
                        myNameField
                        partnerNameField
                        namesNote
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                } else {
                    AlbumSettingRow(label: String(localized: "Names")) {
                        shownNames.font(.callout).foregroundStyle(Paper.muted).lineLimit(2)
                        changeNames
                    }
                }
            }
            if let notice {
                Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("memoryBook.notice")
            }
            Text(String(localized: "Generated on this Mac. No camera EXIF or exact GPS coordinates are included.", table: "Review"))
                .font(.caption).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("memoryBook.privacyNote")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
            .shadow(color: Paper.shadow.opacity(0.05), radius: 4, y: 1)
    }

    private var rowDivider: some View { Paper.line.frame(height: 0.5).padding(.horizontal, 14) }

    private func toggle(_ label: String, _ isOn: Binding<Bool>, id: String) -> some View {
        AlbumSettingRow(label: label) {
            Toggle("", isOn: isOn).labelsHidden().toggleStyle(.switch).accessibilityLabel(label).accessibilityIdentifier(id)
        }
    }

    // MARK: Form

    @ViewBuilder
    private var photoChoices: some View {
        Text(String(localized: "Only photos with memories (\(counts.withMemories))")).tag(MemoryBookOptions.Photos.withMemories)
        Text(String(localized: "All photos (\(counts.all))")).tag(MemoryBookOptions.Photos.all)
    }

    private var myNameField: some View {
        TextField(String(localized: "Your name"), text: $myName)
            .textFieldStyle(.paper)
            .accessibilityIdentifier("memoryBook.myName")
    }

    private var partnerNameField: some View {
        TextField(String(localized: "Your partner's name"), text: $partnerName)
            .textFieldStyle(.paper)
            .accessibilityIdentifier("memoryBook.partnerName")
    }

    private var shownNames: some View {
        Text(hasPartnerName ? String(localized: "\(myName) and \(partnerName)") : myName)
            .accessibilityIdentifier("memoryBook.names")
    }

    private var changeNames: some View {
        Button(String(localized: "Change…")) { editingNames = true }
            .buttonStyle(.link)
            .foregroundStyle(Paper.accent)
            .accessibilityIdentifier("memoryBook.changeNames")
    }

    private var counts: (withMemories: Int, all: Int) {
        model.book.map { MemoryBookPlan.photoCounts($0.document) } ?? (0, 0)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    PaperFormLabel(String(localized: "Format"))
                    HStack(spacing: 8) {
                        formatCard(.pdf, title: "PDF", detail: String(localized: "Ready to print, laid out as a book"))
                        formatCard(.markdown, title: String(localized: "Text and pictures"), detail: String(localized: "Text with smaller pictures, for keeping long term"))
                    }
                }
                GridRow {
                    PaperFormLabel(String(localized: "Photos"))
                    Picker(String(localized: "Photos"), selection: $options.photos) { photoChoices }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    .accessibilityIdentifier("memoryBook.photos")
                }
                GridRow {
                    PaperFormLabel(String(localized: "Also include"))
                    VStack(alignment: .leading, spacing: 5) {
                        Toggle(String(localized: "Chapter and day memories"), isOn: $options.includesChapterAndDayMemories)
                            .accessibilityIdentifier("memoryBook.includeCollection")
                        Toggle(String(localized: "Place descriptions"), isOn: $options.includesPlaceNotes)
                            .accessibilityIdentifier("memoryBook.includePlaceNotes")
                        Toggle(String(localized: "Replies to memories"), isOn: $options.includesComments)
                            .accessibilityIdentifier("memoryBook.includeComments")
                    }
                    .toggleStyle(.checkbox)
                }
                GridRow {
                    PaperFormLabel(String(localized: "Names"))
                    names
                }
            }
            .disabled(model.isExporting)

            if let notice {
                Text(notice)
                    .font(.callout)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Paper.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("memoryBook.notice")
            }
            Text(specLine)
                .font(.caption.monospacedDigit())
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("memoryBook.spec")
        }
    }

    private func formatCard(_ value: MemoryBookFormat, title: String, detail: String) -> some View {
        MemoryBookFormatCard(
            value: value,
            title: title,
            detail: detail,
            selected: format == value
        ) {
            format = value
        }
    }

    @ViewBuilder
    private var names: some View {
        VStack(alignment: .leading, spacing: 5) {
            if editingNames || !hasMyName {
                HStack(spacing: 8) {
                    myNameField.frame(width: 150)
                    partnerNameField.frame(width: 150)
                }
            } else {
                HStack(spacing: 8) {
                    shownNames
                    changeNames
                }
            }
            namesNote
        }
    }

    private var namesNote: some View {
        Text(String(localized: "Each memory in the book shows who wrote it. Change the names once and “Save Memories as Text” uses them too."))
            .font(.caption)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("memoryBook.namesNote")
    }

    /// One thing worth knowing before exporting, if any.
    private var notice: String? {
        guard let book = model.book else { return nil }
        if MemoryBookPlan.hasNoWriting(book.document) {
            return String(localized: "No one has written a memory in this chapter yet, so the book will have only photos and dates.")
        }
        let shown = Set(MemoryBookPlan.prepared(book.document, options: options).photos.map(\.id))
        let previews = book.previewOnlyIDs.intersection(shown).count
        if previews > 0, format == .pdf {
            let name = AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName)
            return String(localized: "\(name)’s photos that are only shared previews on this Mac: \(previews). The previews are used and may print a little soft.")
        }
        return nil
    }

    private var specLine: String {
        let count = model.book.map { MemoryBookPlan.prepared($0.document, options: options).photos.count } ?? 0
        switch format {
        case .pdf:
            return String(localized: "A4 portrait · about \(model.pageEstimate ?? 1) pages · ready to print · no location or camera data")
        case .markdown:
            return String(localized: "A text file and \(count) smaller pictures, for keeping long term · no location or camera data")
        }
    }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        switch model.phase {
        case let .exporting(progress):
            ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                .frame(width: 120)
                .accessibilityIdentifier("memoryBook.progressBar")
            Text(String(localized: "Laying out \(progress.dayLabel) · \(progress.done) / \(progress.total)"))
                .font(.callout.monospacedDigit())
                .foregroundStyle(Paper.muted)
                .lineLimit(1)
                .accessibilityIdentifier("memoryBook.progress")
            Spacer(minLength: 0)
            Button(String(localized: "Stop")) { model.stop() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("memoryBook.stop")
        case let .saved(url, thumbnails):
            VStack(alignment: .trailing, spacing: 2) {
                PaperStatus(.done, String(localized: "Saved to “\(FileManager.default.displayName(atPath: url.deletingLastPathComponent().path))”"))
                    .font(.callout.weight(.semibold))
                    .accessibilityIdentifier("memoryBook.saved")
                if thumbnails > 0 {
                    Text(String(localized: "\(thumbnails) photos couldn’t be read in full, so thumbnails were used"))
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .accessibilityIdentifier("memoryBook.thumbnails")
                }
            }
            Button(String(localized: "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button(String(localized: "Done")) { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("memoryBook.done")
        default:
            message
            if showsWholeBook { Spacer(minLength: 0) }
            Button(String(localized: "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("memoryBook.cancel")
            Button(isFailed ? String(localized: "Try Again") : showsWholeBook && format == .pdf ? String(localized: "Save PDF…", table: "Review") : String(localized: "Save…")) { chooseDestination() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.book == nil)
                .accessibilityIdentifier("memoryBook.export")
        }
    }

    private var isFailed: Bool {
        if case .failed = model.phase { return true }
        return false
    }

    @ViewBuilder
    private var message: some View {
        switch model.phase {
        case .stopped:
            Text(String(localized: "Stopped. No half-finished file was left behind."))
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .accessibilityIdentifier("memoryBook.stopped")
        case let .failed(text):
            PaperStatus(.problem, text)
                .font(.callout)
                .lineLimit(2)
                .accessibilityIdentifier("memoryBook.error")
        default:
            if showsWholeBook, format == .pdf, let bytes = model.plan?.estimatedBytes {
                let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                Text(String(localized: "Estimated file size: about \(size) (print quality)", table: "Review"))
                    .font(.caption.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1).accessibilityIdentifier("memoryBook.estimate")
            }
        }
    }

    // MARK: Export

    private func chooseDestination() {
        guard model.book != nil else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let name = MemoryBookExporter.fileName(title)
        switch format {
        case .pdf:
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = name + ".pdf"
        case .markdown:
            panel.nameFieldStringValue = String(localized: "\(name) Memory Book")
        }
        let chosenFormat = format
        let chosenOptions = options
        let words = strings
        let chosenSize = pageSize, chosenEdits = edits
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            model.export(format: chosenFormat, options: chosenOptions, strings: words, pageSize: chosenSize, edits: chosenEdits, to: url)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }
}

private struct MemoryBookFormatCard: View {
    let value: MemoryBookFormat
    let title: String
    let detail: String
    let selected: Bool
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .foregroundStyle(selected ? Paper.accent : Paper.ink)
            .background(
                selected ? Paper.accent.opacity(0.10) : (isHovered ? Paper.wellHover : Paper.well),
                in: shape
            )
            .overlay(shape.strokeBorder(Paper.accent.opacity(selected ? 0.35 : 0), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: isHovered)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("memoryBook.format.\(value.rawValue)")
    }
}
