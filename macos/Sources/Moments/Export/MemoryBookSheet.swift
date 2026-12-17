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
    var pageEstimate: Int?
    var resolvedCoverPhotoID: String?
    var resolvedCoverFocus: CoverFocus?
    var photoTimeZoneOffsets: [String: Int] = [:]
    var modeTimeZone: TimeZone?
    private var exportTask: Task<Void, Never>?
    private var estimateTask: Task<Void, Never>?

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
            let collected = try? MemoryBookCollector.book(
                trip,
                title: title,
                startDate: startDate,
                endDate: endDate,
                visits: visits,
                container: container,
                collapseBursts: true,
                stackAnalysis: stackAnalysis
            )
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

    /// The PDF's page count for these choices, worked out off the main actor.
    func estimatePages(_ options: MemoryBookOptions, strings: MemoryBookStrings) {
        estimateTask?.cancel()
        guard let book else { return }
        let preferredCover = resolvedCoverPhotoID
        let tzOffsets = photoTimeZoneOffsets
        let includesRouteMap = MemoryBookCollector.hasDistinctRoute(book.routeStops)
        estimateTask = Task { [weak self] in
            let count = await Task.detached(priority: .utility) { () -> Int in
                let prepared = MemoryBookPlan.prepared(book.document, options: options)
                var ratios: [String: Double] = [:]
                for (id, source) in book.sources { if let ratio = source.aspectRatio { ratios[id] = ratio } }
                let coverID = preferredCover.flatMap { book.sources[$0] != nil ? $0 : nil } ?? prepared.photos.first?.id
                let input = MemoryBookLayout.Input(
                    document: prepared,
                    strings: strings,
                    aspectRatios: ratios,
                    coverPhotoID: coverID,
                    madeWith: "",
                    photoTimeZoneOffsets: tzOffsets,
                    includesRouteMap: includesRouteMap
                )
                return MemoryBookLayout.pages(input, metrics: MemoryBookPDF.metrics, measure: MemoryBookPDF.measure).count
            }.value
            guard !Task.isCancelled else { return }
            self?.pageEstimate = count
        }
    }

    func export(format: MemoryBookFormat, options: MemoryBookOptions, strings: MemoryBookStrings, to url: URL) {
        guard let book, !isExporting else { return }
        let prepared = MemoryBookPlan.prepared(book.document, options: options)
        let sources = book.sources
        let coverPhotoID = resolvedCoverPhotoID
        let coverFocus = resolvedCoverFocus
        let tzOffsets = photoTimeZoneOffsets
        let routeStops = book.routeStops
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
        estimateTask?.cancel()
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
            } else {
                form
            }
        } footer: {
            footer
        }
        .frame(width: 600)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("memoryBook.sheet")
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
            model.estimatePages(options, strings: strings)
        }
        .onChange(of: options) { _, _ in model.estimatePages(options, strings: strings) }
        .onDisappear { model.cancelAll() }
    }

    private var subtitle: String? {
        let range = strings.dateRange(startDate, endDate)
        return range.isEmpty ? title : "\(title) · \(range)"
    }

    // MARK: Form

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
                    Picker(String(localized: "Photos"), selection: $options.photos) {
                        Text(String(localized: "Only photos with memories (\(counts.withMemories))")).tag(MemoryBookOptions.Photos.withMemories)
                        Text(String(localized: "All photos (\(counts.all))")).tag(MemoryBookOptions.Photos.all)
                    }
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
                    TextField(String(localized: "Your name"), text: $myName)
                        .textFieldStyle(.paper)
                        .frame(width: 150)
                        .accessibilityIdentifier("memoryBook.myName")
                    TextField(String(localized: "Your partner's name"), text: $partnerName)
                        .textFieldStyle(.paper)
                        .frame(width: 150)
                        .accessibilityIdentifier("memoryBook.partnerName")
                }
            } else {
                HStack(spacing: 8) {
                    Text(hasPartnerName ? String(localized: "\(myName) and \(partnerName)") : myName)
                        .accessibilityIdentifier("memoryBook.names")
                    Button(String(localized: "Change…")) { editingNames = true }
                        .buttonStyle(.link)
                        .foregroundStyle(Paper.accent)
                        .accessibilityIdentifier("memoryBook.changeNames")
                }
            }
            Text(String(localized: "Each memory in the book shows who wrote it. Change the names once and “Save Memories as Text” uses them too."))
                .font(.caption)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("memoryBook.namesNote")
        }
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
            Button(String(localized: "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("memoryBook.cancel")
            Button(isFailed ? String(localized: "Try Again") : String(localized: "Save…")) { chooseDestination() }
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
            EmptyView()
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
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            model.export(format: chosenFormat, options: chosenOptions, strings: words, to: url)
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
