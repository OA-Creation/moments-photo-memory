import AppKit
import Foundation
import MomentsCore
import Observation
import SwiftData
import SwiftUI

@MainActor
@Observable
final class ImportController {
    /// How the folder imports ended, for tests and the page probe: importing
    /// while one runs, then how the last one ended. The status rows read
    /// `line` instead.
    enum State: Equatable {
        case idle
        case importing
        case cancelled
        case finished
        case failed(String)
    }

    /// One folder import, as the person asked for it.
    enum Job: Hashable, Sendable {
        case folder(URL)
        /// Photos dropped on the window, all from one folder.
        case files(in: URL, [URL])
        /// An imported folder that moved, at its new place.
        case relocate(sourceID: String, URL)
        /// Screenshots an import of this folder left out, brought in after
        /// all with "Also Import".
        case screenshots(in: URL, [URL])

        /// The same folder asked for twice is one import, however its
        /// address is written.
        private var key: [String] {
            switch self {
            case .folder(let url): return ["folder", Self.path(url)]
            case .files(let folder, let files): return ["files", Self.path(folder)] + files.map(Self.path).sorted()
            case .relocate(let sourceID, let url): return ["relocate", sourceID, Self.path(url)]
            case .screenshots(let folder, let files): return ["screenshots", Self.path(folder)] + files.map(Self.path).sorted()
            }
        }

        static func == (lhs: Job, rhs: Job) -> Bool { lhs.key == rhs.key }

        func hash(into hasher: inout Hasher) { hasher.combine(key) }

        private static func path(_ url: URL) -> String { url.standardizedFileURL.path }

        var folder: URL {
            switch self {
            case .folder(let url), .files(let url, _), .relocate(_, let url), .screenshots(let url, _): return url
            }
        }
    }

    typealias Line = FolderImportQueue<Job>

    private(set) var state: State = .idle
    /// The running import's progress; once the line is done, how many
    /// photos it brought in (`completed`).
    private(set) var progress = ImportProgress(phase: .scanning, completed: 0, total: 0, message: "")
    /// The imports asked for: the one running, the ones waiting, how the
    /// ones before ended.
    private(set) var line = Line()
    /// "Imported N photos" shows, until it goes by itself or another
    /// import starts.
    private(set) var showsSummary = false
    /// The pointer is over the summary: it stays until the pointer leaves.
    var summaryIsHovered = false
    /// Times the line of imports ended with an import that ran to its end
    /// (photos in, or a problem to say), not only ones the person stopped.
    private(set) var finishedImportCount = 0
    /// Imported folders Moments can't find any more, without those whose
    /// note was closed.
    private(set) var missingFolders: [FolderLocations.Missing] = []
    @ObservationIgnored private var diskObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var diskCheck: Task<Void, Never>?
    /// Runs the imports in the line, one after another.
    @ObservationIgnored private var lineTask: Task<Void, Never>?
    /// The running import; cancelling it stops only that one.
    @ObservationIgnored private var importTask: Task<ImportSummary, Error>?
    /// The running import's entry: progress from any other is dropped.
    @ObservationIgnored private var runningEntryID: Int?
    /// Cancel came before the running import's task was made.
    @ObservationIgnored private var cancelBeforeStart: Int?
    @ObservationIgnored private var summaryHideTask: Task<Void, Never>?
    /// Since the line last started: how the last import ended, whether any
    /// ended on its own, whether a moved folder was found again.
    @ObservationIgnored private var lastOutcome: State = .idle
    @ObservationIgnored private var endedOnItsOwn = false
    @ObservationIgnored private var relocated = false
    private var modelContainer: ModelContainer?
    /// Whose photos the imports make; the app sets it, tests that need it too.
    /// Made anew for each line, so that Resume waits again.
    @ObservationIgnored var makeOwner: (() -> FolderImportOwner)?
    @ObservationIgnored private var lineOwner: FolderImportOwner?
    private let userDefaults: UserDefaults
    private let makeImporter: () -> FolderImporter
    /// How long "Imported N photos" stays.
    private let summaryShownFor: Duration

    init(
        userDefaults: UserDefaults = .standard,
        summaryShownFor: Duration = .seconds(10),
        makeImporter: @escaping () -> FolderImporter = { FolderImporter() }
    ) {
        self.userDefaults = userDefaults
        self.summaryShownFor = summaryShownFor
        self.makeImporter = makeImporter
    }

    var isRunning: Bool { line.isRunning }
    /// A stopped or failed import can run again.
    var canRetry: Bool { !line.stopped.isEmpty || line.failed.contains { $0.entry != nil } }

    /// `startsBackgroundWork` false is for tests: no trip regrouping, place
    /// lookups or folder check of their own.
    func configure(container: ModelContainer, startsBackgroundWork: Bool = true) {
        modelContainer = container
        guard startsBackgroundWork else { return }
        regroupOldTrips(in: container)
        PlaceNameBackfillScheduler.shared.start(container: container)
        if Self.checksFolderLocationsAtLaunch {
            Task { await checkFolderLocations() }
            watchDisks()
        }
    }

    /// UI tests and unit tests bring their own folders.
    private static var checksFolderLocationsAtLaunch: Bool {
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") { return false }
        #if DEBUG
        if UnitTestHostDelegate.isUnitTestHost { return false }
        #endif
        return true
    }

    /// Once, before any import or backfill can start (see `TripRegrouping`).
    /// UI tests keep their seeded trips; unit tests call it directly.
    private func regroupOldTrips(in container: ModelContainer) {
        guard !ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") else { return }
        #if DEBUG
        if UnitTestHostDelegate.isUnitTestHost { return }
        #endif
        // Daily life left its trips, so its big days can become events.
        if (try? TripRegrouping.runOnce(context: container.mainContext)) != nil {
            EventSuggestions.suggest(in: container.mainContext)
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Import")
        // "Also import screenshots" beside the panel's buttons, where the
        // eye is before clicking Import; the first time with a line saying
        // what it is for.
        let defaults: UserDefaults = ScreenshotImportChoice.store
        let accessory = NSHostingView(rootView: ScreenshotChoiceAccessory(
            includes: ScreenshotImportChoice.includesScreenshots(defaults),
            explains: !ScreenshotImportChoice.hintSeen(defaults)
        ) { (includes: Bool) -> Void in
            ScreenshotImportChoice.set(includes, defaults)
        })
        accessory.frame = NSRect(origin: .zero, size: accessory.fittingSize)
        accessory.autoresizingMask = [.width]
        panel.accessoryView = accessory
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        ScreenshotImportChoice.noteHintSeen(defaults)
        start(panel.urls.map { .folder($0) })
    }

    func start(folder: URL) {
        start([.folder(folder)])
    }

    /// Files and folders dropped on the window: each folder is imported,
    /// and loose photos and videos with the folder they are in.
    func importDropped(_ urls: [URL]) {
        let items = urls.map { url in
            DroppedImport.Item(url: url, isDirectory: (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true)
        }
        let jobs: [Job] = DroppedImport.jobs(items).map { job in
            switch job {
            case .folder(let url): return .folder(url)
            case .files(let folder, let files): return .files(in: folder, files)
            }
        }
        guard !jobs.isEmpty else {
            // Said in its own line, with nothing to run again.
            let reason = FolderImportError.noSupportedFiles.localizedDescription
            line.note(reason)
            if !isRunning { state = .failed(reason) }
            return
        }
        start(jobs)
    }

    /// Adds imports to the end of the line. One that is running already
    /// goes on: the new ones wait their turn.
    func start(_ jobs: [Job]) {
        guard modelContainer != nil, !jobs.isEmpty else { return }
        run(line.add(jobs.map { ($0, $0.folder.lastPathComponent) }))
    }

    /// Stops the running import. Nothing of it is in Moments yet; Resume on
    /// its line goes on from the files it read. The ones waiting go on.
    func cancel() {
        if let importTask {
            importTask.cancel()
        } else {
            // Cancel shows as soon as the line starts, a moment before the
            // first import's task does.
            cancelBeforeStart = line.running?.id
        }
    }

    /// Runs a stopped import again, reading only what it had not read.
    func resume(_ stopped: Line.Stopped) {
        run(line.resume(stopped.id))
    }

    /// Runs an import that could not be done again.
    func retry(_ failed: Line.Failed) {
        run(line.retry(failed.id))
    }

    /// Runs every stopped and failed import again.
    func resume() {
        run(line.resumeAll())
    }

    func dismiss(_ stopped: Line.Stopped) {
        line.dismissStopped(stopped.id)
    }

    func dismiss(_ failed: Line.Failed) {
        line.dismissFailed(failed.id)
    }

    func dismiss(_ leftOut: Line.LeftOut) {
        line.dismissLeftOut(leftOut.id)
    }

    /// "Also Import" beside the summary: brings in the screenshots the last
    /// imports left out, just these, whatever the box says next time.
    func importLeftOutScreenshots() {
        let jobs: [Job] = line.leftOutScreenshots.map { (found: (entry: Line.Entry, files: [URL])) -> Job in
            Job.screenshots(in: found.entry.job.folder, found.files)
        }
        guard !jobs.isEmpty else { return }
        dismissSummary()
        start(jobs)
    }

    /// "Also Import" on the line of a folder that had only screenshots.
    func importScreenshots(_ leftOut: Line.LeftOut) {
        guard !leftOut.screenshotFiles.isEmpty else { return }
        let job: Job = .screenshots(in: leftOut.entry.job.folder, leftOut.screenshotFiles)
        dismiss(leftOut)
        start([job])
    }

    /// Closes the line of the files that could not be read. Beside the
    /// summary, its × closes the summary too.
    func dismissUnreadable() {
        line.dismissUnreadable()
    }

    /// Shows files Moments could not read in the Finder: at most the first
    /// few folders' worth, as each folder opens a Finder window of its own.
    func showInFinder(_ files: [URL]) {
        NSWorkspace.shared.activateFileViewerSelecting(Self.toShowInFinder(files))
    }

    static func toShowInFinder(_ files: [URL], folders: Int = 5) -> [URL] {
        var shown: [String] = []
        return files.filter { (file: URL) -> Bool in
            let folder: String = file.deletingLastPathComponent().standardizedFileURL.path
            if shown.contains(folder) { return true }
            guard shown.count < folders else { return false }
            shown.append(folder)
            return true
        }
    }

    /// The photos the last imports brought in.
    var importedItemIDs: [String] {
        line.imported.flatMap(\.itemIDs)
    }

    /// Starts the line when `entry` is the first of it; one already
    /// running picks the new ones up itself. The line hands out a first
    /// entry only when nothing runs, and a running loop moves from one
    /// import to the next without letting go of the main actor, so no loop
    /// is driving an import here.
    private func run(_ entry: Line.Entry?) {
        guard let entry else { return }
        summaryHideTask?.cancel()
        showsSummary = false
        // The summary goes from under the pointer without telling it.
        summaryIsHovered = false
        lastOutcome = .idle
        endedOnItsOwn = false
        relocated = false
        lineOwner = makeOwner?()
        // Running from now on, before the first import's task gets going.
        state = .importing
        progress = Self.startingProgress(of: entry)
        PlaceNameBackfillScheduler.shared.beginImport()
        lineTask = Task { [weak self] in
            var next: Line.Entry? = entry
            while let current = next {
                guard let self else { return }
                let outcome = await self.importOne(current)
                next = self.end(current, with: outcome)
            }
        }
    }

    private static func startingProgress(of entry: Line.Entry) -> ImportProgress {
        ImportProgress(phase: .scanning, completed: 0, total: 0, message: String(localized: "Scanning “\(entry.name)”"))
    }

    private enum Outcome {
        case imported(ImportSummary)
        case stopped(read: Int?, total: Int?)
        case failed(String)
    }

    /// Runs one import to its end. Its progress shows until it ends; a
    /// stopped one's late updates never reach the next.
    private func importOne(_ entry: Line.Entry) async -> Outcome {
        guard let modelContainer else { return .failed(FolderImportError.noSupportedMedia.localizedDescription) }
        var made = makeImporter()
        // Review item 16, behind its switch: chapters of the same trip
        // already in Moments take the photos. Tests set their own.
        if made.sameTrip == nil, SameTripImport.isOn {
            made.sameTrip = SameTripImport.setting(context: modelContainer.mainContext)
        }
        if made.owner == nil { made.owner = lineOwner }
        let importer: FolderImporter = made
        let id = entry.id
        runningEntryID = id
        state = .importing
        progress = Self.startingProgress(of: entry)
        let report: @Sendable (ImportProgress) -> Void = { progress in
            Task { @MainActor [weak self] in
                guard let self, self.runningEntryID == id else { return }
                self.progress = progress
            }
        }
        let job = entry.job
        let task = Task { () async throws -> ImportSummary in
            switch job {
            case .folder(let folder):
                return try await importer.importFolder(folder, container: modelContainer, progress: report)
            case .files(let folder, let files):
                return try await importer.importFiles(files, in: folder, container: modelContainer, progress: report)
            case .relocate(let sourceID, let folder):
                return try await importer.importFolder(folder, relocatingSourceID: sourceID, container: modelContainer, progress: report)
            case .screenshots(let folder, let files):
                // A folder found again from its bookmark is only readable
                // inside its access.
                let access = folder.startAccessingSecurityScopedResource()
                defer { if access { folder.stopAccessingSecurityScopedResource() } }
                return try await importer.importFiles(files, in: folder, includingScreenshots: true, container: modelContainer, progress: report)
            }
        }
        importTask = task
        if cancelBeforeStart == id { task.cancel() }
        cancelBeforeStart = nil
        let result = await task.result
        importTask = nil
        runningEntryID = nil
        switch result {
        case .success(let summary):
            // Saved, even when stopped at the very end: its photos are in.
            return .imported(summary)
        case .failure(let error):
            if error is CancellationError || task.isCancelled {
                // How far it read, when it stopped while reading.
                let reading = progress.phase == .readingMetadata && progress.total > 0
                return .stopped(read: reading ? progress.completed : nil, total: reading ? progress.total : nil)
            }
            return .failed(error.localizedDescription)
        }
    }

    /// Notes how `entry` ended and returns the next import to run; the line
    /// is done when there is none.
    private func end(_ entry: Line.Entry, with outcome: Outcome) -> Line.Entry? {
        let next: Line.Entry?
        switch outcome {
        case .imported(let summary):
            next = line.finish(
                count: summary.importedCount,
                alreadyThere: summary.skippedCount,
                itemIDs: summary.importedItemIDs,
                screenshots: summary.screenshotCount,
                screenshotFiles: summary.screenshotFiles,
                unreadable: summary.unreadableFiles,
                joined: summary.joined
            )
            lastOutcome = .finished
            endedOnItsOwn = true
            if case .relocate = entry.job { relocated = true }
        case .stopped(let read, let total):
            next = line.stop(read: read, total: total)
            lastOutcome = .cancelled
        case .failed(let reason):
            next = line.fail(reason: reason)
            lastOutcome = .failed(reason)
            endedOnItsOwn = true
        }
        if next == nil { lineEnded() }
        return next
    }

    /// Nothing runs and nothing waits any more.
    private func lineEnded() {
        lineTask = nil
        PlaceNameBackfillScheduler.shared.endImport()
        state = lastOutcome
        if !line.imported.isEmpty {
            let count = line.importedCount
            progress = ImportProgress(phase: .finished, completed: count, total: count, message: "")
            showsSummary = true
            hideSummaryLater()
            // No results sheet to work through: the photos are in the
            // Library, sorted into trips, and people are found on their own.
            // After a regroup still running on the edit worker, which
            // suggests events too: the two never read the same days at once.
            // The library may be closed by then: nothing to suggest.
            if count > 0, let container = modelContainer {
                BackgroundTripEdits.perform(container: container) { (worker: ModelContext) -> Void in
                    EventSuggestions.suggest(in: worker)
                }
                NotificationCenter.default.post(name: .momentsPeopleScanRequested, object: nil)
            }
        }
        if endedOnItsOwn { finishedImportCount += 1 }
        // A relocated folder is found again.
        if relocated {
            Task { await checkFolderLocations() }
        }
    }

    /// "Imported N photos" goes by itself after a while, not while the
    /// pointer is on it (its View button would move away).
    private func hideSummaryLater() {
        summaryHideTask?.cancel()
        let wait = summaryShownFor
        summaryHideTask = Task { [weak self] in
            do {
                try await Task.sleep(for: wait)
                while self?.summaryIsHovered == true {
                    try await Task.sleep(for: .seconds(1))
                }
            } catch {
                return
            }
            self?.dismissSummary()
        }
    }

    /// Undo on "Imported 186 photos, 120 of them joined “Kyoto”": the photos
    /// these imports put into chapters already there go back to chapters of
    /// their own (`SameTripImport.undo`), queued after the chapter edits
    /// before it. The summary stays, without the join.
    func undoJoins() {
        guard let modelContainer else { return }
        let joined = line.joined
        guard !joined.isEmpty else { return }
        line.forgetJoins()
        SameTripImport.undoLater(joined, container: modelContainer)
    }

    /// Closes "Imported N photos".
    func dismissSummary() {
        summaryHideTask?.cancel()
        guard showsSummary else { return }
        showsSummary = false
        line.dismissSummary()
    }

    /// Looks for imported folders that can't be found any more, off the
    /// main thread. Folders moved on the same disk are followed quietly.
    func checkFolderLocations() async {
        guard let modelContainer else { return }
        let container = modelContainer
        let missing = await Task.detached(priority: .utility) {
            FolderLocations.check(in: container)
        }.value
        let dismissed = Set(userDefaults.stringArray(forKey: Self.dismissedMissingFoldersKey) ?? [])
        // A folder that is back, or gone for good, needn't stay closed.
        let stillMissing = Set(missing.map(\.id))
        let keptDismissed = dismissed.intersection(stillMissing)
        if keptDismissed != dismissed { userDefaults.set(keptDismissed.sorted(), forKey: Self.dismissedMissingFoldersKey) }
        let byID = Dictionary(missing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        missingFolders = FolderLocationCheck.toShow(missing: missing.map { (id: $0.id, name: $0.name) }, dismissed: keptDismissed)
            .compactMap { byID[$0.id] }
    }

    /// Checks the folders again whenever a disk is mounted or unmounted, so
    /// a disk someone ejects shows as not connected at once, and one plugged
    /// back in stops showing. Several changes close together check once.
    private func watchDisks() {
        guard diskObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            diskObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.disksChanged() }
            })
        }
    }

    private func disksChanged() {
        diskCheck?.cancel()
        diskCheck = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            await self?.checkFolderLocations()
        }
    }

    /// Asks where a missing folder is now and imports it from there: its
    /// photos open from the new place, and new files in it are added.
    func locate(_ folder: FolderLocations.Missing) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Where is the folder “\(folder.name)” now?")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        relocate(folder, to: url)
    }

    func relocate(_ folder: FolderLocations.Missing, to url: URL) {
        missingFolders.removeAll { $0.id == folder.id }
        start([.relocate(sourceID: folder.id, url)])
    }

    func dismissMissingFolder(_ folder: FolderLocations.Missing) {
        missingFolders.removeAll { $0.id == folder.id }
        var dismissed = Set(userDefaults.stringArray(forKey: Self.dismissedMissingFoldersKey) ?? [])
        dismissed.insert(folder.id)
        userDefaults.set(dismissed.sorted(), forKey: Self.dismissedMissingFoldersKey)
    }

    private static let dismissedMissingFoldersKey = "Moments.folderImport.dismissedMissingFolders"
}

#if DEBUG
/// Marks when the import status rows appear or go, for the page probe.
@MainActor
private enum ImportStatusProbe {
    static var shown: Bool?

    static func note(shown now: Bool) {
        PageProbe.tally("body: import status")
        guard shown != now else { return }
        shown = now
        PageProbe.event("import status rows " + (now ? "shown" : "gone"))
    }
}
#endif

/// The window's import status bar above the photos: folder imports, then
/// Apple Photos. Takes no room when there is nothing to say.
struct ImportStatusView: View {
    @Environment(ImportController.self) private var controller
    @Environment(PhotosImportController.self) private var photos

    var body: some View {
        let showsFolders: Bool = FolderImportStatusRows.hasContent(controller)
        let showsPhotos: Bool = PhotosImportStatusRows.hasContent(photos)
        #if DEBUG
        // Rows coming or going above the Library's photos move every
        // section below them: marked, so the probe can match a stall to it.
        let _ = ImportStatusProbe.note(shown: showsFolders || showsPhotos)
        #endif
        if showsFolders || showsPhotos {
            VStack(alignment: .leading, spacing: 4) {
                if showsFolders { FolderImportStatusRows() }
                PhotosImportStatusRows()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

#if DEBUG
/// UI tests only: how many times the folder imports ran out since launch
/// with one that went to its end (not only ones the person stopped), so a
/// test knows when the ones it started are done.
struct ImportFinishedProbe: View {
    @Environment(ImportController.self) private var controller

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .accessibilityElement()
            .accessibilityLabel(Text(verbatim: "finished=\(controller.finishedImportCount)"))
            .accessibilityIdentifier("import.finished")
    }
}
#endif
