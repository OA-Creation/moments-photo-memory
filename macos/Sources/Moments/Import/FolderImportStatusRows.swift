import MomentsCore
import SwiftUI

/// Folder imports in the window's import status bar. While one runs: what
/// it does to which folder, how far it is, how many folders wait behind it,
/// and Cancel, which stops only that folder. Once none runs: how many photos
/// came in from which folder, with View, gone by itself after a few seconds.
/// A folder the person stopped keeps a line with Resume, which goes on with
/// that folder; one that could not be imported keeps a line with the reason
/// and Try Again. Same row style as Apple Photos' lines below.
struct FolderImportStatusRows: View {
    @Environment(ImportController.self) private var controller
    @Environment(SelectionModel.self) private var selection

    /// Whether there is anything to show, so an empty bar takes no room.
    static func hasContent(_ controller: ImportController) -> Bool {
        controller.isRunning
            || controller.showsSummary
            || !controller.line.stopped.isEmpty
            || !controller.line.failed.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let running = controller.line.running {
                FolderImportProgressRow(running: running)
            } else if controller.showsSummary {
                summaryRow
            }
            // A few at most, so the bar stays small at 900×600; closing one
            // brings up the next.
            ForEach(controller.line.stopped.prefix(3)) { stopped in
                stoppedRow(stopped)
            }
            ForEach(controller.line.failed.prefix(3)) { failed in
                failedRow(failed)
            }
        }
    }

    // MARK: - Done

    /// "Imported 6,500 photos: 6,000 from “Camera 2024”, 500 from
    /// “Weekend”  View", as every line that says a thing is done.
    private var summaryRow: some View {
        let imported: [ImportController.Line.Imported] = controller.line.imported
        let count: Int = controller.line.importedCount
        return HStack(spacing: 10) {
            PaperStatus(.done, Self.summary(imported, count: count, alreadyThere: controller.line.alreadyThereCount))
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
            if count > 0 {
                Button("View") {
                    let names: [String] = imported.filter { $0.count > 0 }.map(\.entry.name)
                    selection.showInLibrary(controller.importedItemIDs, title: Self.joined(names))
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Show the imported photos"))
                .accessibilityIdentifier("import.summary.view")
            }
        }
        .font(.caption)
        // It stays while the pointer is on it, so View doesn't slip away.
        .onHover { controller.summaryIsHovered = $0 }
        .onDisappear { controller.summaryIsHovered = false }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("import.summary")
    }

    /// One folder: "Imported 500 photos". Several with photos: each one's
    /// count after the total. None new: how many were there already.
    static func summary(_ imported: [ImportController.Line.Imported], count: Int, alreadyThere: Int) -> String {
        guard count > 0 else {
            return String(localized: "Nothing new: \(alreadyThere) photos were already in Moments")
        }
        let parts: [String] = imported.filter { $0.count > 0 }.map { (folder: ImportController.Line.Imported) -> String in
            String(localized: "\(folder.count) from “\(folder.entry.name)”")
        }
        guard parts.count > 1 else {
            return String(localized: "Imported \(count) photos")
        }
        return String(localized: "Imported \(count) photos: \(joined(parts))")
    }

    /// "a, b, c", with the language's own comma.
    static func joined(_ parts: [String]) -> String {
        guard var text = parts.first else { return "" }
        for part in parts.dropFirst() {
            text = String(localized: "\(text), \(part)")
        }
        return text
    }

    // MARK: - Stopped and failed

    /// "“Camera 2024” stopped at 1,564/6,000 and isn't in Moments yet  Resume"
    private func stoppedRow(_ stopped: ImportController.Line.Stopped) -> some View {
        HStack(spacing: 10) {
            Text(Self.stoppedText(stopped))
                .monospacedDigit()
                .foregroundStyle(Paper.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            Button("Resume") { controller.resume(stopped) }
                .buttonStyle(.borderless)
                .help(String(localized: "Go on importing “\(stopped.entry.name)”"))
                .accessibilityIdentifier("import.resume")
            closeButton("import.stopped.close") { controller.dismiss(stopped) }
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("import.stopped")
    }

    static func stoppedText(_ stopped: ImportController.Line.Stopped) -> String {
        let name: String = stopped.entry.name
        if let read = stopped.read, let total = stopped.total {
            return String(localized: "“\(name)” stopped at \(read)/\(total) and isn't in Moments yet")
        }
        return String(localized: "“\(name)” was stopped and isn't in Moments yet")
    }

    /// The reason, and Try Again when there is a folder to try again.
    private func failedRow(_ failed: ImportController.Line.Failed) -> some View {
        HStack(spacing: 10) {
            PaperStatus(.problem, Self.failedText(failed))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(failed.reason)
            if failed.entry != nil {
                Button("Try Again") { controller.retry(failed) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("import.retry")
            }
            closeButton("import.failed.close") { controller.dismiss(failed) }
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("import.failed")
    }

    static func failedText(_ failed: ImportController.Line.Failed) -> String {
        guard let entry = failed.entry else { return failed.reason }
        return String(localized: "“\(entry.name)” wasn't imported: \(failed.reason)")
    }

    private func closeButton(_ identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .imageScale(.small)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Paper.muted)
        .help(String(localized: "Close"))
        .accessibilityLabel(String(localized: "Close"))
        .accessibilityIdentifier(identifier)
    }
}

/// A running folder import: the bar, what it does to which folder, how far
/// it is, how many folders wait behind it, and Cancel, which stops only that
/// folder. Over the photos it is one line of the status bar. On the
/// first-launch page the words stand above it as the page's own line, so
/// it leaves them out and is set larger (review item 1).
struct FolderImportProgressRow: View {
    @Environment(ImportController.self) private var controller
    let running: ImportController.Line.Entry
    var showsMessage: Bool = true
    var barWidth: CGFloat = 120
    var font: Font = .caption

    /// "Reading dates and places in “Camera 2024” 1,564/6,000 · 1 more
    /// folder waiting  Cancel"
    var body: some View {
        let progress: ImportProgress = controller.progress
        let waiting: Int = controller.line.waiting.count
        HStack(spacing: 10) {
            ProgressView(value: progress.fraction ?? 0)
                .frame(width: barWidth)
                .accessibilityIdentifier("import.progress.indicator")
            // The words in the muted tone of a thing under way; the button
            // keeps the accent.
            HStack(spacing: 10) {
                if showsMessage {
                    Text(progress.message)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                // Nothing counted yet while it looks for files.
                if progress.total > 0 {
                    Text("\(progress.completed)/\(progress.total)")
                        .monospacedDigit()
                        .accessibilityIdentifier("import.progress.count")
                }
                if waiting > 0 {
                    Text(verbatim: "·")
                        .accessibilityHidden(true)
                    Text(String(localized: "\(waiting) more folders waiting"))
                        .monospacedDigit()
                        .lineLimit(1)
                        .accessibilityIdentifier("import.waiting")
                }
            }
            .foregroundStyle(Paper.muted)
            Button("Cancel") { controller.cancel() }
                .buttonStyle(.borderless)
                .help(String(localized: "Stop importing “\(running.name)”"))
                .accessibilityIdentifier("import.cancel")
        }
        .font(font)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("import.progress")
    }
}
