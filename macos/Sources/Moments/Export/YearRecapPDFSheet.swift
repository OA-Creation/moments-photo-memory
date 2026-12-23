import AppKit
import MomentsCore
import Observation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Off-main loader, live layout planner, and cancellable PDF exporter for the year memory book sheet.
@MainActor
@Observable
final class YearRecapPDFModel {
    enum Phase: Equatable {
        case loading, ready, stopped, failed(String)
        case exporting(MemoryBookProgress)
        case saved(URL, thumbnailsUsed: Int)
    }

    var phase = Phase.loading
    var data: YearRecapPDFData?
    var plan: YearRecapPDFPlan?
    var pickerPlan: YearRecapPDFPlan?
    var isPlanning = false
    private(set) var desiredYear: Int?
    private(set) var desiredOptions = YearRecapPDFOptions()
    private(set) var desiredLocale: Locale = .autoupdatingCurrent
    private(set) var plannedYear: Int?
    private(set) var plannedOptions: YearRecapPDFOptions?
    private var cache: [Int: YearRecapPDFData] = [:]
    private var planTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var planGeneration: UInt64 = 0

    var isExporting: Bool {
        if case .exporting = phase { return true }
        return false
    }

    var canExport: Bool {
        guard phase != .loading, !isExporting, !isPlanning, let plan else { return false }
        return plannedYear == desiredYear && plannedOptions == desiredOptions && plan.pageCount > 0
    }

    func load(
        year: Int, options: YearRecapPDFOptions, store: LibraryStore, container: ModelContainer,
        coverIDs: Set<String>, myName: String, partnerName: String, locale: Locale
    ) async {
        let relations = store.relations
        let couple = RecapCouplePeople(mePersonID: relations.personID(for: .me), partnerPersonID: relations.personID(for: .partner))
        await load(year: year, options: options, locale: locale) {
            let our = ChapterCoverRunner.ourPhotos(index: await store.peopleIndex(), relations: relations)
            return await Self.collectYearData(
                year: year, container: container, couple: couple, myPhotoIDs: our.mine,
                partnerPhotoIDs: our.theirs, coverIDs: coverIDs, myName: myName, partnerName: partnerName
            )
        }
    }

    /// Loads one year's recap data using an injectable async loader (used by production and unit tests)
    /// while always planning with the *latest* `desiredOptions` / `desiredLocale` after `await`.
    func load(
        year: Int, options: YearRecapPDFOptions, locale: Locale,
        loader: @escaping @Sendable () async -> YearRecapPDFData?
    ) async {
        pickerPlan = nil
        desiredYear = year
        desiredOptions = options
        desiredLocale = locale
        planTask?.cancel()
        plan = nil; plannedYear = nil; plannedOptions = nil; isPlanning = false
        loadGeneration &+= 1
        let gen = loadGeneration

        if let cached = cache[year] {
            data = cached; phase = .ready
            replan(options: desiredOptions, locale: desiredLocale)
            return
        }
        data = nil
        phase = .loading
        let loaded = await loader()
        guard !Task.isCancelled, loadGeneration == gen, desiredYear == year else { return }
        if let loaded {
            cache[year] = loaded; data = loaded; phase = .ready
            replan(options: desiredOptions, locale: desiredLocale)
        } else {
            data = nil; plan = nil
            phase = .failed(String(localized: "The year recap could not be read.", table: "Review"))
        }
    }

    func updateOptions(_ options: YearRecapPDFOptions, locale: Locale) {
        desiredOptions = options
        desiredLocale = locale
        replan(options: options, locale: locale)
    }

    func replan(options: YearRecapPDFOptions, locale: Locale) {
        planTask?.cancel()
        plan = nil; plannedYear = nil; plannedOptions = nil
        if !isExporting {
            switch phase {
            case .saved, .stopped, .failed: phase = .ready
            case .loading, .ready, .exporting: break
            }
        }
        guard let data, data.year == desiredYear else {
            isPlanning = false
            return
        }
        isPlanning = true
        planGeneration &+= 1
        let gen = planGeneration
        let snapshotYear = data.year
        let snapshotOptions = options
        let snapshotLocale = locale
        planTask = Task { [weak self] in
            let built = await Task.detached(priority: .utility) {
                MemoryBookPDF.yearRecapPlan(data: data, options: snapshotOptions, locale: snapshotLocale)
            }.value
            guard !Task.isCancelled, let self,
                  self.planGeneration == gen,
                  self.desiredYear == snapshotYear,
                  self.desiredOptions == snapshotOptions else { return }
            self.pickerPlan = built
            self.plan = built
            self.plannedYear = snapshotYear
            self.plannedOptions = snapshotOptions
            self.isPlanning = false
        }
    }

    func export(to url: URL, revealInFinder: Bool = true) {
        let snapshotYear = desiredYear
        let snapshotOptions = desiredOptions
        let snapshotLocale = desiredLocale
        guard !isExporting, let data, data.year == snapshotYear else { return }
        let readyPlan = (plannedYear == snapshotYear && plannedOptions == snapshotOptions) ? plan : nil
        let sources = data.sources
        let initialTotal = max(readyPlan?.pageCount ?? 1, 1)
        let initialTitle = readyPlan?.title ?? String(format: MemoryBookPDF.localizedReview("Our %lld", locale: snapshotLocale), Int64(data.year))
        phase = .exporting(MemoryBookProgress(done: 0, total: initialTotal, dayLabel: initialTitle))
        let report: @Sendable (MemoryBookProgress) -> Void = { [weak self] progress in
            let model = self
            Task { @MainActor in
                guard let model, case .exporting = model.phase else { return }
                model.phase = .exporting(progress)
            }
        }
        exportTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                let planToExport = readyPlan ?? MemoryBookPDF.yearRecapPlan(data: data, options: snapshotOptions, locale: snapshotLocale)
                return try await MemoryBookPDF.exportYearRecap(planToExport, sources: sources, to: url, progress: report)
            }
            let outcome = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard let self else { return }
            switch outcome {
            case let .success(result):
                self.phase = .saved(result.url, thumbnailsUsed: result.thumbnailsUsed)
                if revealInFinder { NSWorkspace.shared.activateFileViewerSelecting([result.url]) }
            case let .failure(error):
                self.phase = error is CancellationError ? .stopped
                    : .failed(String(localized: "Couldn’t save the year memory book: \(error.localizedDescription)", table: "Review"))
            }
        }
    }

    func waitForCurrentTasksForTesting() async {
        await planTask?.value
        await exportTask?.value
    }

    func stop() { exportTask?.cancel() }
    func cancelAll() { exportTask?.cancel(); planTask?.cancel() }

    nonisolated static func collectYearData(
        year: Int, container: ModelContainer, couple: RecapCouplePeople = RecapCouplePeople(),
        myPhotoIDs: Set<String> = [], partnerPhotoIDs: Set<String> = [], coverIDs: Set<String> = [],
        myName: String = "", partnerName: String = "", calendar: Calendar = .autoupdatingCurrent,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) async -> YearRecapPDFData? {
        await MemoryBookCollector.collectYearRecapData(
            year: year, container: container, couple: couple, myPhotoIDs: myPhotoIDs,
            partnerPhotoIDs: partnerPhotoIDs, coverIDs: coverIDs, myName: myName,
            partnerName: partnerName, calendar: calendar, ritualsEnabled: ritualsEnabled
        )
    }
}

/// Native `PaperSheet` for exporting a year's recap as a printable memory book PDF (Batch 5 PR R3).
struct YearRecapPDFSheet: View {
    let availableYears: [Int]
    let coverIDs: Set<String>
    let itemByID: [String: MediaItem]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.locale) private var locale
    @Environment(LibraryStore.self) private var store
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @State private var picking = true
    @State private var selectedYear: Int
    @State private var options = YearRecapPDFOptions()
    @State private var model = YearRecapPDFModel()
    @State private var spread = 0
    @State private var selectedPage: AlbumPageInfo?
    @State private var bookSize = CGSize(width: 870, height: 520)
    private let showsWholeBook = AlbumPreviewFlag.isEnabled()

    init(initialYear: Int, availableYears: [Int], coverIDs: Set<String>, itemByID: [String: MediaItem]) {
        self.availableYears = availableYears.contains(initialYear) ? availableYears : [initialYear] + availableYears
        self.coverIDs = coverIDs; self.itemByID = itemByID
        _selectedYear = State(initialValue: initialYear)
    }

    var body: some View {
        PaperSheet(picking ? String(localized: "Choose photos for your memory book", table: "Review")
                   : String(localized: "Save Year as Memory Book PDF", table: "Review"), subtitle: sheetSubtitle) {
            if picking, let data = model.data, data.year == selectedYear, let plan = model.pickerPlan {
                AnnualAlbumPicker(data: data, plan: plan, options: $options, couple: RecapCouplePeople(
                    mePersonID: store.relations.personID(for: .me), partnerPersonID: store.relations.personID(for: .partner)
                )).id(data.year)
            } else if picking && !isFailed {
                WaitingIndicator().frame(maxWidth: .infinity, minHeight: 240)
            } else if showsWholeBook {
                HStack(alignment: .top, spacing: 20) {
                    AlbumBookView(book: book, isWaiting: model.phase == .loading || model.isPlanning, spread: $spread, selectedPage: $selectedPage)
                    Group { if let pageEditor { pageEditor } else { settingsColumn } }.frame(width: 238)
                }.disabled(model.isExporting)
            } else {
                HStack(alignment: .top, spacing: 20) { spreadPreview; settingsColumn }.disabled(model.isExporting)
            }
        } footer: { footer }
        .frame(width: picking ? 870 : showsWholeBook ? bookSize.width : 720,
               height: picking ? 520 : showsWholeBook ? bookSize.height : nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recapPDF.sheet")
        .task(id: selectedYear) {
            picking = true
            spread = 0
            selectedPage = nil
            options.edits = AnnualAlbumChoices.read(year: selectedYear)
            await model.load(year: selectedYear, options: options, store: store, container: modelContext.container,
                             coverIDs: coverIDs, myName: myName, partnerName: partnerName, locale: locale)
        }
        .onChange(of: model.data?.year) { _, year in
            if year == selectedYear, let data = model.data {
                options.edits = options.edits.available(in: Set(data.sources.keys))
            }
        }
        .onChange(of: options) { _, updated in model.updateOptions(updated, locale: locale) }
        .onChange(of: model.plannedOptions) {
            // The page being changed stays in view when the pages move.
            guard let page = selectedPage, let pages = model.plan?.pages else { return }
            guard let index = page.index(in: pages) else { return selectedPage = nil }
            selectedPage = pages[index].album
            spread = (index + 1) / 2
        }
        .onDisappear { model.cancelAll() }
    }

    /// The whole book. The last layout stays while a new one is worked out.
    private var book: AlbumBook? {
        guard let plan = model.plan ?? model.pickerPlan, let data = model.data, data.year == selectedYear else { return nil }
        return AlbumBook(
            pages: plan.pages, metrics: plan.metrics, routeStops: plan.routeStops, sources: data.sources,
            headings: Dictionary(plan.document.days.map { ($0.id, plan.strings.heading(for: $0)) }, uniquingKeysWith: { first, _ in first }),
            caption: { [locale] id in
                guard let photo = data.photosByID[id] else { return "" }
                let zone = data.photoTimeZoneOffsets[id].flatMap { TimeZone(secondsFromGMT: $0 * 60) } ?? .current
                return AnnualAlbum.caption(date: photo.date, timeZone: zone, placeName: photo.placeName, locale: locale)
            }
        )
    }

    /// The selected page in the right column; the settings when none is.
    private var pageEditor: AlbumPageEditor? {
        guard let selectedPage, let book, let data = model.data,
              let index = selectedPage.index(in: book.pages), let page = book.pages[index].album else { return nil }
        let includesPartner = options.includesPartnerWriting
        return AlbumPageEditor(
            book: book, index: index, page: page, spares: (model.plan ?? model.pickerPlan)?.spares[page.sectionID] ?? [],
            hasWords: page.photoIDs.contains { id in
                data.photosByID[id]?.memories.contains { includesPartner || $0.isOwn } ?? false
            },
            edits: Binding(get: { options.edits }, set: { edits in
                options.edits = edits
                AnnualAlbumChoices.save(edits, year: data.year)
            }),
            close: { self.selectedPage = nil }
        )
    }

    /// As large as the window allows, never smaller than the picker.
    private static func bookSize(in window: CGSize?) -> CGSize {
        guard let window else { return CGSize(width: 870, height: 520) }
        return CGSize(width: min(1_040, max(870, window.width - 60)), height: min(690, max(520, window.height - 80)))
    }

    private var sheetSubtitle: String? {
        if picking {
            guard let plan = model.pickerPlan else { return nil }
            return String(localized: "\(plan.automaticIDs.count) photos chosen for memories, favorites, both of you and sharpness. Click to add or remove photos. You can reset anytime.", table: "Review")
        }
        if showsWholeBook {
            guard let book else { return nil }
            let hint = String(localized: "\(book.pages.count) pages. Click a page to change it.", table: "Review")
            let changed = book.pages.compactMap(\.album).filter { options.edits.changes($0) }.count
            return changed == 0 ? hint : hint + " · " + String(localized: "\(changed) pages changed", table: "Review")
        }
        guard let pages = model.plan?.pageCount else { return nil }
        return String(localized: LocalizedStringResource("Live print spread preview (\(pages) pages · warm-paper print layout)", table: "Review", locale: locale))
    }

    private var spreadPreview: some View {
        HStack(spacing: 10) {
            miniPage {
                VStack(spacing: 8) {
                    Text(verbatim: "MOMENTS · \(selectedYear)").font(.caption.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1)
                    previewThumbnail(id: model.plan?.pages.first?.photoIDs.first)
                    Spacer(minLength: 4)
                    Text(model.plan?.title ?? String(format: MemoryBookPDF.localizedReview("Our %lld", locale: locale), Int64(selectedYear)))
                        .font(PaperType.heading).foregroundStyle(Paper.ink).lineLimit(1)
                    if !coverMetaLine.isEmpty { Text(coverMetaLine).font(.caption).foregroundStyle(Paper.muted).lineLimit(1) }
                    Spacer(minLength: 2)
                }
            }
            miniPage {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.plan?.previewMonthHeading ?? String(selectedYear)).font(.caption.weight(.semibold)).foregroundStyle(Paper.ink).lineLimit(1)
                    if let dateLine = model.plan?.previewDateCaption { Text(dateLine).font(.caption).foregroundStyle(Paper.muted).lineLimit(1) }
                    previewThumbnail(id: model.plan?.previewPhotoID)
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array((model.plan?.previewLines ?? []).enumerated()), id: \.offset) { _, line in
                            let sep = line.author.unicodeScalars.contains { (0x3040...0x9FFF).contains($0.value) } ? "：" : ": "
                            (Text(line.author + sep).foregroundStyle(line.isOwn ? Paper.accent : Paper.partner) + Text(line.text).foregroundStyle(Paper.ink))
                                .font(.caption).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if let plan = model.plan {
                        Text(verbatim: "\(plan.previewPageNumber) / \(plan.pageCount)").font(.caption.monospacedDigit()).foregroundStyle(Paper.muted)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
        }
        .padding(14).frame(width: 344)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
        .accessibilityElement(children: .combine).accessibilityIdentifier("recapPDF.preview")
    }

    private func miniPage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content().padding(10).frame(maxWidth: .infinity).aspectRatio(options.pageSize.aspectRatio, contentMode: .fit)
            .background(Paper.printPaper, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
            .shadow(color: Paper.shadow.opacity(0.08), radius: 6, y: 2)
    }

    private func previewThumbnail(id: String?) -> some View {
        Color.clear.aspectRatio(4 / 3, contentMode: .fit)
            .overlay {
                if let id, let item = itemByID[id] ?? store.liveItem(id: id) { ThumbnailView(item: item, width: 320, height: 240) }
                else { Rectangle().fill(Paper.well) }
            }
            .clipped().clipShape(RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous))
    }

    private var coverMetaLine: String {
        guard let data = model.data else { return "" }
        let names = [data.myName, options.includesPartnerWriting ? data.partnerName : ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var parts = names.isEmpty ? [] : [names.joined(separator: " & ")]
        if data.recap.summary.cityCount > 0 {
            parts.append(String(localized: LocalizedStringResource("\(data.recap.summary.cityCount) cities", table: "Review", locale: locale)))
        }
        return parts.joined(separator: " · ")
    }

    private var settingsColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                settingRow(String(localized: "Year", table: "Review")) {
                    Picker(String(localized: "Year", table: "Review"), selection: $selectedYear) {
                        ForEach(availableYears, id: \.self) { y in
                            Text(String(format: MemoryBookPDF.localizedReview("%lld", locale: locale), Int64(y))).tag(y)
                        }
                    }.pickerStyle(.menu).labelsHidden().accessibilityIdentifier("recapPDF.year")
                }
                rowDivider
                settingRow(String(localized: "Include partner’s memories & replies", table: "Review")) {
                    Toggle("", isOn: $options.includesPartnerWriting).labelsHidden().toggleStyle(.switch)
                        .accessibilityLabel(String(localized: "Include partner’s memories & replies", table: "Review"))
                        .accessibilityIdentifier("recapPDF.partnerToggle")
                }
                rowDivider
                settingRow(String(localized: "Include year footprints summary", table: "Review")) {
                    Toggle("", isOn: $options.includesFootprintsSummary).labelsHidden().toggleStyle(.switch)
                        .accessibilityLabel(String(localized: "Include year footprints summary", table: "Review"))
                        .accessibilityIdentifier("recapPDF.footprintsToggle")
                }
                rowDivider
                settingRow(String(localized: "Page size", table: "Review")) {
                    Picker(String(localized: "Page size", table: "Review"), selection: $options.pageSize) {
                        ForEach(MemoryBookPageSize.allCases) { sz in Text(L10nTable.review.localized(sz.labelKey)).tag(sz) }
                    }.pickerStyle(.menu).labelsHidden().accessibilityIdentifier("recapPDF.pageSize")
                }
            }
            .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
            .shadow(color: Paper.shadow.opacity(0.05), radius: 4, y: 1)

            Text(String(localized: "Generated on this Mac. No camera EXIF or exact GPS coordinates are included.", table: "Review"))
                .font(.caption).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("recapPDF.privacyNote")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingRow<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.callout).foregroundStyle(Paper.ink).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            control()
        }.padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var rowDivider: some View { Paper.line.frame(height: 0.5).padding(.horizontal, 14) }

    private var footer: some View {
        HStack(spacing: 10) {
            if picking && !isFailed {
                pickerFooter
            } else {
                footerContent
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var pickerFooter: some View {
        if let plan = model.pickerPlan {
            let count = options.edits.added.count + options.edits.removed.count
            Text(String(localized: "\(plan.uniquePhotoCount) selected · About \(plan.pageCount) pages", table: "Review"))
            Text(L10nTable.review.localized(options.pageSize.labelKey))
            if count > 0 { Text(String(localized: "You changed \(count) photos", table: "Review")) }
        }
        Spacer(minLength: 0)
        Button(String(localized: "Cancel", table: "Review")) { dismiss() }
            .keyboardShortcut(.cancelAction).accessibilityIdentifier("recapPDF.cancel")
        Button(String(localized: "Next: Preview Layout", table: "Review")) {
            bookSize = Self.bookSize(in: NSApp.windows.first { $0.attachedSheet != nil }?.frame.size)
            picking = false
        }
            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            .disabled(!model.canExport || model.plan?.uniquePhotoCount == 0 || model.plannedOptions != options)
            .accessibilityIdentifier("recapPDF.next")
    }

    @ViewBuilder
    private var footerContent: some View {
        switch model.phase {
        case let .exporting(progress):
            ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1))).frame(width: 120).accessibilityIdentifier("recapPDF.progressBar")
            Text(progress.isFetchingPhotos
                 ? String(localized: "Downloading full-quality photos \(progress.done) of \(progress.total)…", table: "Review")
                 : String(localized: "Laying out page \(progress.done) of \(progress.total)…", table: "Review"))
                .font(.callout.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1).accessibilityIdentifier("recapPDF.progress")
            Spacer(minLength: 0)
            Button(String(localized: "Stop", table: "Review")) { model.stop() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("recapPDF.stop")
        case let .saved(url, thumbnails):
            VStack(alignment: .leading, spacing: 2) {
                PaperStatus(.done, String(localized: "Saved to “\(FileManager.default.displayName(atPath: url.deletingLastPathComponent().path))”", table: "Review"))
                    .font(.callout.weight(.semibold)).accessibilityIdentifier("recapPDF.saved")
                if thumbnails > 0 {
                    Text(String(localized: "\(thumbnails) photos couldn’t be read in full, so thumbnails were used", table: "Review")).font(.caption).foregroundStyle(Paper.muted)
                }
            }
            Spacer(minLength: 0)
            Button(String(localized: "Show in Finder", table: "Review")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button(String(localized: "Done", table: "Review")) { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).accessibilityIdentifier("recapPDF.done")
        default:
            if model.data != nil {
                Button(String(localized: "Choose Photos", table: "Review")) {
                    picking = true
                    selectedPage = nil
                }
                .accessibilityIdentifier("recapPDF.back")
            }
            footerLeftStatus
            Spacer(minLength: 0)
            Button(String(localized: "Cancel", table: "Review")) { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("recapPDF.cancel")
            Button(isFailed ? String(localized: "Try Again", table: "Review") : String(localized: "Save PDF…", table: "Review")) { chooseDestination() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!model.canExport || model.plan?.uniquePhotoCount == 0).accessibilityIdentifier("recapPDF.export")
        }
    }

    private var isFailed: Bool { if case .failed = model.phase { return true }; return false }

    @ViewBuilder
    private var footerLeftStatus: some View {
        switch model.phase {
        case .stopped:
            Text(String(localized: "Stopped. No half-finished file was left behind.", table: "Review"))
                .font(.callout).foregroundStyle(Paper.muted).accessibilityIdentifier("recapPDF.stopped")
        case let .failed(text):
            PaperStatus(.problem, text).font(.callout).lineLimit(2).accessibilityIdentifier("recapPDF.error")
        default:
            if let bytes = model.plan?.estimatedBytes {
                let formatted = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                Text(String(localized: "Estimated file size: about \(formatted) (print quality)", table: "Review"))
                    .font(.caption.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1).accessibilityIdentifier("recapPDF.estimate")
            }
        }
    }

    private func chooseDestination() {
        guard model.canExport, let plan = model.plan else { return }
        let expectedYear = selectedYear
        let expectedOptions = options
        let panel = NSSavePanel()
        panel.canCreateDirectories = true; panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = MemoryBookExporter.fileName(plan.title) + ".pdf"
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url,
                  selectedYear == expectedYear, options == expectedOptions, model.canExport else { return }
            model.export(to: url)
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: finish) }
        else { finish(panel.runModal()) }
    }
}
