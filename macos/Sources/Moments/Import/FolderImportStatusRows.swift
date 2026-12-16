import MomentsCore
import SwiftUI

/// Folder imports in the window's import status bar. While one runs: what
/// it does to which folder, how far it is, how many folders wait behind it,
/// and Cancel, which stops only that folder. Once none runs: how many photos
/// came in from which folder, with View, gone by itself after a few seconds.
/// Files those imports could not read are said beside it, with View (in the
/// Finder), and stay on a line of their own until closed. A folder with only screenshots, or only
/// files that can't be read, keeps a line saying so. A folder the person
/// stopped keeps a line with Resume, which goes on with that folder; one
/// that could not be imported keeps a line with the reason and Try Again.
/// Same row style as Apple Photos' lines below.
struct FolderImportStatusRows: View {
    @Environment(ImportController.self) private var controller
    @Environment(SelectionModel.self) private var selection

    /// Whether there is anything to show, so an empty bar takes no room.
    static func hasContent(_ controller: ImportController) -> Bool {
        controller.isRunning
            || controller.showsSummary
            || !controller.line.unreadable.isEmpty
            || !controller.line.leftOut.isEmpty
            || !controller.line.stopped.isEmpty
            || !controller.line.failed.isEmpty
    }

    var body: some View {
        let unreadable: [URL] = controller.line.unreadableFiles
        let besideSummary: Bool = !controller.isRunning && controller.showsSummary
            && Self.unreadableIsTheSummarys(controller.line)
        VStack(alignment: .leading, spacing: 4) {
            if let running = controller.line.running {
                FolderImportProgressRow(running: running)
            } else if controller.showsSummary {
                summaryRow(unreadableBeside: besideSummary)
            }
            // Beside the summary of the imports that left them out; on a
            // line of their own after it goes, while the next import runs,
            // and beside a later import's summary.
            if !unreadable.isEmpty, !besideSummary {
                unreadablePart(unreadable, closesSummary: false)
            }
            // A few at most, so the bar stays small at 900×600; closing one
            // brings up the next.
            ForEach(controller.line.leftOut.prefix(3)) { leftOut in
                leftOutRow(leftOut)
            }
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
    /// “Weekend”  View", as every line that says a thing is done. With
    /// files these imports could not read, "Imported 30 photos  10 files
    /// couldn't be read and weren't imported  View ×", View showing those
    /// files and × closing the line. Photos that went into a chapter of the
    /// same trip already in Moments are said with Undo: "Imported 186
    /// photos, 120 of them joined “Kyoto”  Undo  View".
    private func summaryRow(unreadableBeside: Bool) -> some View {
        let imported: [ImportController.Line.Imported] = controller.line.imported
        let count: Int = controller.line.importedCount
        let joined: [SameTripJoin.Joined] = controller.line.joined
        let summary: String = Self.summary(
            imported,
            count: count,
            alreadyThere: controller.line.alreadyThereCount,
            screenshots: controller.line.screenshotCount,
            joined: joined
        )
        return HStack(spacing: 10) {
            PaperStatus(.done, summary)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
                .help(summary)
            if !joined.isEmpty {
                Button("Undo") { controller.undoJoins() }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Put these photos back in chapters of their own"))
                    .accessibilityIdentifier("import.summary.undoJoins")
            }
            // "· 7 screenshots skipped  Also Import": just those, once.
            if !controller.line.leftOutScreenshots.isEmpty {
                alsoImportButton("import.summary.alsoImport") { controller.importLeftOutScreenshots() }
            }
            if unreadableBeside {
                unreadablePart(controller.line.unreadableFiles, closesSummary: true)
            } else if count > 0 {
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

    /// Whether every file that couldn't be read is from the imports the
    /// summary counts: only then are they said beside it, in place of its
    /// View. Ones an earlier line of imports left out stay on their own line.
    static func unreadableIsTheSummarys(_ line: ImportController.Line) -> Bool {
        let summarized: Set<Int> = Set(line.imported.map(\.entry.id))
        return !line.unreadable.isEmpty && line.unreadable.allSatisfy { summarized.contains($0.entry.id) }
    }

    /// One folder: "Imported 500 photos". Several with photos: each one's
    /// count after the total. None new: how many were there already.
    /// Photos that joined chapters already in Moments follow: "Imported 186
    /// photos, 120 of them joined “Kyoto”", or after several folders, so it
    /// does not read as the last one's, "… 500 from “Weekend” · 120 joined
    /// “Kyoto”". Screenshots left out after that: "Imported 30 photos · 7
    /// screenshots skipped".
    static func summary(
        _ imported: [ImportController.Line.Imported],
        count: Int,
        alreadyThere: Int,
        screenshots: Int = 0,
        joined: [SameTripJoin.Joined] = []
    ) -> String {
        var text: String = photosSummary(imported, count: count, alreadyThere: alreadyThere)
        let severalFolders: Bool = imported.filter { (folder: ImportController.Line.Imported) -> Bool in folder.count > 0 }.count > 1
        if severalFolders, let part = joinedPart(joined, ofThem: false) {
            text += " · " + part
        } else if let part = joinedPart(joined) {
            text = String(localized: "\(text), \(part)")
        }
        guard screenshots > 0 else { return text }
        return text + " · " + String(localized: "\(screenshots) screenshots skipped")
    }

    /// "120 of them joined “Kyoto”", or "… joined 2 chapters"; without
    /// `ofThem`, "120 joined “Kyoto”". Nothing when no photo joined a chapter
    /// already in Moments.
    static func joinedPart(_ joined: [SameTripJoin.Joined], ofThem: Bool = true) -> String? {
        let count: Int = Set(joined.flatMap(\.photoIDs)).count
        guard count > 0 else { return nil }
        let chapters: Set<String> = Set(joined.map(\.chapterID))
        if chapters.count == 1, let name = joined.first?.chapterName {
            return ofThem ? String(localized: "\(count) of them joined “\(name)”") : String(localized: "\(count) joined “\(name)”")
        }
        return ofThem
            ? String(localized: "\(count) of them joined \(chapters.count) chapters")
            : String(localized: "\(count) joined \(chapters.count) chapters")
    }

    private static func photosSummary(_ imported: [ImportController.Line.Imported], count: Int, alreadyThere: Int) -> String {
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

    // MARK: - Left out

    /// "10 files couldn't be read and weren't imported  View ×": stays
    /// until closed, so the person can look at them. Beside the summary, ×
    /// closes the summary too.
    private func unreadablePart(_ files: [URL], closesSummary: Bool) -> some View {
        let text: String = String(localized: "\(files.count) files couldn't be read and weren't imported")
        return HStack(spacing: 10) {
            PaperStatus(.problem, text)
                .monospacedDigit()
                .lineLimit(1)
                .help(text)
            showInFinderButton(files, identifier: "import.unreadable.view")
            closeButton("import.unreadable.close") {
                controller.dismissUnreadable()
                if closesSummary { controller.dismissSummary() }
            }
        }
        .font(.caption)
        .layoutPriority(1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("import.unreadable")
    }

    /// A folder that held nothing to bring in: "“shots” has only 7
    /// screenshots, so nothing was imported.  Also Import" or "None of the
    /// 5 files in “junk” can be read (…), so nothing was imported.  View".
    private func leftOutRow(_ leftOut: ImportController.Line.LeftOut) -> some View {
        let text: String = Self.leftOutText(leftOut)
        return HStack(spacing: 10) {
            // The whole sentence on hover: a long folder name cuts it short.
            if leftOut.unreadable.isEmpty {
                PaperStatus(.info, text)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(text)
                if !leftOut.screenshotFiles.isEmpty {
                    alsoImportButton("import.leftOut.alsoImport") { controller.importScreenshots(leftOut) }
                }
            } else {
                PaperStatus(.problem, text)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(text)
                showInFinderButton(leftOut.unreadable, identifier: "import.leftOut.view")
            }
            closeButton("import.leftOut.close") { controller.dismiss(leftOut) }
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("import.leftOut")
    }

    static func leftOutText(_ leftOut: ImportController.Line.LeftOut) -> String {
        let name: String = leftOut.entry.name
        let unreadable: Int = leftOut.unreadable.count
        if unreadable > 0 {
            let sentence: String = unreadable == 1
                ? String(localized: "The file in “\(name)” can't be read (it isn't a photo, or it's damaged), so nothing was imported.")
                : String(localized: "None of the \(unreadable) files in “\(name)” can be read (they aren't photos, or they're damaged), so nothing was imported.")
            guard leftOut.screenshots > 0 else { return sentence }
            // Screenshots beside them follow, as in the summary.
            let skipped: String = String(localized: "\(leftOut.screenshots) screenshots skipped")
            return sentence.trimmingCharacters(in: CharacterSet(charactersIn: ".。")) + " · " + skipped
        }
        if leftOut.screenshots == 1 {
            return String(localized: "“\(name)” has only one screenshot, so nothing was imported.")
        }
        return String(localized: "“\(name)” has only \(leftOut.screenshots) screenshots, so nothing was imported.")
    }

    /// Brings in the screenshots an import left out, after all. The box in
    /// the folder picker stays as it was.
    private func alsoImportButton(_ identifier: String, action: @escaping () -> Void) -> some View {
        Button("Also Import", action: action)
            .buttonStyle(.borderless)
            .help(String(localized: "Import the screenshots that were skipped"))
            .accessibilityIdentifier(identifier)
    }

    private func showInFinderButton(_ files: [URL], identifier: String) -> some View {
        Button("View") { controller.showInFinder(files) }
            .buttonStyle(.borderless)
            .help(String(localized: "Show the files Moments couldn't read in the Finder"))
            .accessibilityIdentifier(identifier)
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
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
                    .frame(width: barWidth)
                    .accessibilityIdentifier("import.progress.indicator")
            } else {
                WaitingLine()
                    .frame(width: barWidth)
                    .accessibilityIdentifier("import.progress.indicator")
            }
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
