import AppKit
import MomentsCore
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Settings › Backup's "Written words" row: "Save Memories as Text…".
struct MemoryArchiveSettingsRow: View {
    @Environment(\.modelContext) private var modelContext
    @State private var showingExport = false

    var body: some View {
        LabeledContent(String(localized: "Written words")) {
            Button(String(localized: "Save Memories as Text…")) { showingExport = true }
                .accessibilityIdentifier("settings.export-memories")
        }
        .sheet(isPresented: $showingExport) {
            MemoryArchiveSheet()
                .modelContext(modelContext)
        }
    }
}

/// Everything both people wrote, as one Markdown file without photos, that
/// any text app can open: photo memories, trip and day memories, place
/// notes and comments, each with who wrote it.
struct MemoryArchiveSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @State private var input: MemoryArchive.Input?
    @State private var didLoad = false
    @State private var order = MemoryArchive.Order.byChapter
    @State private var options = MemoryBookOptions()
    @State private var isSaving = false
    @State private var savedURL: URL?
    @State private var errorText: String?

    private var hasPartnerWriting: Bool {
        guard let input else { return false }
        if input.chapters.contains(where: { $0.memories.contains { !$0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }) {
            return true
        }
        if input.dayMemories.contains(where: { $0.memories.contains { !$0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }) {
            return true
        }
        if input.placeNotes.contains(where: { !$0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return true
        }
        return input.photos.contains { entry in
            entry.photo.memories.contains { memory in
                (!memory.isOwn && !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    || memory.comments.contains { !$0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
        }
    }

    var body: some View {
        PaperSheet(String(localized: "Save Memories as Text"), subtitle: String(localized: "Saves what you both wrote as one text file, without photos.")) {
            if input == nil, errorText == nil {
                WaitingIndicator()
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                form
            }
        } footer: {
            footer
        }
        .frame(width: 560)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("memoryArchive.sheet")
        .task { await load() }
    }

    private var form: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 12) {
            GridRow {
                PaperFormLabel(String(localized: "Contents"))
                Text(contents)
                    .font(.callout.monospacedDigit())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("memoryArchive.contents")
            }
            GridRow {
                PaperFormLabel(String(localized: "Order"))
                Picker(String(localized: "Order"), selection: $order) {
                    Text(String(localized: "By chapter, then by date")).tag(MemoryArchive.Order.byChapter)
                    Text(String(localized: "By date only")).tag(MemoryArchive.Order.byDate)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .accessibilityIdentifier("memoryArchive.order")
            }
            GridRow {
                PaperFormLabel(String(localized: "Include"))
                VStack(alignment: .leading, spacing: 5) {
                    Toggle(String(localized: "Chapter and day memories"), isOn: $options.includesChapterAndDayMemories)
                    Toggle(String(localized: "Place descriptions"), isOn: $options.includesPlaceNotes)
                    Toggle(String(localized: "Replies to memories"), isOn: $options.includesComments)
                }
                .toggleStyle(.checkbox)
            }
            GridRow {
                PaperFormLabel(String(localized: "Names"))
                HStack(spacing: 8) {
                    TextField(String(localized: "Your name"), text: $myName)
                        .textFieldStyle(.paper)
                        .frame(width: 150)
                        .accessibilityIdentifier("memoryArchive.myName")
                    TextField(String(localized: "Your partner's name"), text: $partnerName)
                        .textFieldStyle(.paper)
                        .frame(width: 150)
                        .accessibilityIdentifier("memoryArchive.partnerName")
                }
            }
        }
        .disabled(isSaving)
    }

    private var contents: String {
        let counts = input.map(MemoryArchive.counts) ?? MemoryArchive.counts(MemoryArchive.Input())
        return String(localized: "Photo memories: \(counts.photoMemories) · Chapter and day memories: \(counts.chapterAndDayMemories) · Place descriptions: \(counts.placeNotes) · Replies: \(counts.comments)")
    }

    @ViewBuilder
    private var footer: some View {
        if let savedURL {
            PaperStatus(.done, String(localized: "Saved to “\(FileManager.default.displayName(atPath: savedURL.deletingLastPathComponent().path))”"))
                .font(.callout.weight(.semibold))
                .accessibilityIdentifier("memoryArchive.saved")
            Button(String(localized: "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([savedURL]) }
            Button(String(localized: "Done")) { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("memoryArchive.done")
        } else {
            if let errorText {
                PaperStatus(.problem, errorText)
                    .font(.callout)
                    .lineLimit(2)
            }
            Button(String(localized: "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("memoryArchive.cancel")
            Button(String(localized: "Save…")) { export() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(input == nil || isSaving)
                .accessibilityIdentifier("memoryArchive.export")
        }
    }

    private func load() async {
        guard !didLoad else { return }
        didLoad = true
        let container = modelContext.container
        let currentMy = myName
        let currentPartner = partnerName
        let sharing = SharingController.current
        let partnerPrivateNames: PrivateChapterNameLedger? = (sharing?.phase == .shared(isOwner: false)) ? sharing?.privateChapterNameLedger() : nil
        let partnerSharedTripIDs: Set<String> = (sharing?.phase == .shared(isOwner: false)) ? (sharing?.syncedSharedTripIDs ?? []) : []
        let (loaded, prefilled) = await Task.detached(priority: .userInitiated) {
            let archive = try? MemoryBookCollector.archive(
                container: container,
                partnerPrivateNames: partnerPrivateNames,
                partnerSharedTripIDs: partnerSharedTripIDs
            )
            let names = MemoryBookCollector.resolvedAuthorNames(myName: currentMy, partnerName: currentPartner, container: container)
            return (archive, names)
        }.value
        if myName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !prefilled.myName.isEmpty {
            myName = prefilled.myName
        }
        if partnerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !prefilled.partnerName.isEmpty {
            partnerName = prefilled.partnerName
        }
        if let loaded {
            input = loaded
        } else {
            errorText = String(localized: "The library could not be read.")
        }
    }

    private func export() {
        guard let input, !isSaving else { return }
        errorText = nil
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = String(localized: "Our memories") + ".md"
        let includesPartner = !partnerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasPartnerWriting
        let book = MemoryBookExporter.strings(myName: myName, partnerName: partnerName, hasPartnerWriting: includesPartner)
        let mine = AuthorNames.label(isOwn: true, myName: myName, partnerName: partnerName)
        let theirs = AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName)
        let today = Date.now.formatted(date: .long, time: .omitted)
        let subtitle = includesPartner
            ? String(localized: "\(mine) and \(theirs) · exported on \(today)")
            : "\(mine) · \(today)"
        let strings = MemoryArchive.Strings(
            book: book,
            title: String(localized: "Our memories"),
            subtitle: subtitle,
            notInAChapter: String(localized: "Memories not in a chapter"),
            placeNotes: String(localized: "Place descriptions")
        )
        let order = order
        let options = options
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            isSaving = true
            Task {
                let result = await Task.detached(priority: .userInitiated) { () -> Result<Void, Error> in
                    let text = MemoryArchive.markdown(input, order: order, options: options, strings: strings)
                    return Result { try MemoryBookExporter.exportArchive(text, to: url) }
                }.value
                isSaving = false
                switch result {
                case .success:
                    savedURL = url
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                case let .failure(error):
                    errorText = "\(String(localized: "Couldn't save the file.")) \(error.localizedDescription)"
                }
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }
}
